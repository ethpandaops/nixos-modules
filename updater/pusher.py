#!/usr/bin/env python3
"""The updater's pusher: the one process on the host that holds the GitHub
App keys, and the only way the updater's tasks write to a remote.

systemd runs one per connection on the pusher's socket (Accept=yes), as its
own user, with the connection as stdin and stdout and each repository's App
key as a credential (<name>-key). It reads one JSON request line and writes
one JSON answer line:

  {"op": "read-token"}
      a token that can read the caller's repository (contents, metadata and
      actions) and nothing else, and when it expires
  {"op": "push", "task": T, "updates": [{"ref", "old", "new", "toplevel"?,
   "delete"?}], "bundle": <base64 git bundle of the objects the remote lacks>}
      checks every update against the task's rules (rules.py), and refuses
      them all while the repository's hold file is on the default branch;
      when every one passes, pushes them all in one atomic push with a token
      that can write that repository alone. Where the repository doesn't
      apply, it rehearses that push instead: the same write token, and the
      same git push with --dry-run, which GitHub answers only for a token
      that may push but which changes nothing, so a dry run finds a key or
      installation that can't write before the repository applies
  {"op": "propose", "task": T, "action": "open", "head": R, "base": B,
   "title", "body", "issue_body"}
      opens the pull request from R into B, or updates the open one; where
      pull requests can't be opened, the issue that proposes R (found and
      marked as ci/lib.sh's proposal_marker does), with issue_body
  {"op": "propose", "task": T, "action": "close", "head": R, "base": B,
   "comment"}
      closes R's open pull request or issue with the comment
  {"op": "propose", "task": T, "action": "find", "head": R, "base": B}
      says which pull request or issue is open for R, if any, with a token
      that reads them, and changes nothing, so it answers with apply off.
      Each acts only for a branch R under the task's proposal prefix, and
      a base B that is the repository's default branch, with a token for
      that repository's pull requests and issues alone. Where the
      repository doesn't apply, open and close mint that token and change
      nothing.

Who asks decides what they may ask about: the peer's uid (SO_PEERCRED) is
one repository's decider user, and a push or proposal must come from that
task's own unit, so one task's job can't push or propose under another's
rules by mistake. A repository's tasks share that user and its state
directory, so code acting as the user can change what another task runs:
against that, the limit is what any of the repository's tasks may push.
Every push, proposal and refusal is a JSON line in the journal; refusals
under the rules are also counted in refusals.json, which the unit's
ExecStopPost turns into updater_pusher_refusals_total. A push whose ref
moved since the task read it lost a race, and isn't counted.

  pusher.py <config.json>
"""

from __future__ import annotations

import base64
import binascii
import contextlib
import fcntl
import functools
import json
import os
import pwd
import select
import socket
import struct
import subprocess
import sys
import tempfile
import urllib.parse
from dataclasses import dataclass
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import github  # noqa: E402
import rules  # noqa: E402

# The client caps a bundle at MAX_BUNDLE bytes; base64 makes it 4/3 larger.
MAX_BUNDLE = 32 * 1024 * 1024
MAX_REQUEST = MAX_BUNDLE * 4 // 3 + 1024 * 1024
MAX_UPDATES = 32
# GitHub's limits on a pull request's or issue's title, and on a body or
# comment.
MAX_TITLE = 256
MAX_BODY = 65536
# The fields of a proposal request, by its action; any other is refused.
PROPOSAL_FIELDS = {
    "open": {"op", "task", "action", "head", "base", "title", "body", "issue_body"},
    "close": {"op", "task", "action", "head", "base", "comment"},
    "find": {"op", "task", "action", "head", "base"},
}
# How many pages of open issues to look through for a proposal's.
ISSUE_PAGES = 10
# How long a caller may take to send its request.
READ_TIMEOUT = 120
GIT_TIMEOUT = 600
SO_PEERPIDFD = getattr(socket, "SO_PEERPIDFD", 77)


def log(**record) -> None:
    """One JSON line on stderr, which is the journal. Never a token."""
    print(json.dumps(record, sort_keys=True), file=sys.stderr, flush=True)


def run(*cmd: str, env: dict | None = None, check: bool = True) -> subprocess.CompletedProcess:
    # stdin is the caller's connection; no child may read from it.
    proc = subprocess.run(cmd, env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=GIT_TIMEOUT)
    if check and proc.returncode != 0:
        raise RuntimeError(f"{' '.join(cmd[:3])} failed ({proc.returncode}): {proc.stderr.strip()[-1000:]}")
    return proc


@dataclass(frozen=True)
class Peer:
    uid: int
    # The systemd unit the peer's process ran in, if that could be told,
    # and otherwise why not.
    unit: str | None
    unknown: str = "outside a service"


def unit_of(pid: int) -> str | None:
    """The unit whose cgroup a process is in, from /proc/<pid>/cgroup
    (0::/system.slice/<unit>)."""
    try:
        for line in Path(f"/proc/{pid}/cgroup").read_text().splitlines():
            if line.startswith("0::"):
                name = line[3:].rstrip("/").rsplit("/", 1)[-1]
                return name if name.endswith(".service") else None
    except OSError:
        pass
    return None


def peer_of(sock: socket.socket) -> Peer:
    """The connecting process's uid and unit. The unit is read through its
    pid and then the pidfd taken at connect is checked to still be running,
    so a pid reused by another process after the caller exited can't lend
    its unit; when that can't be told, the unit is unknown and no push
    passes."""
    pid, uid, _ = struct.unpack("iII", sock.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("iII")))
    try:
        pidfd = sock.getsockopt(socket.SOL_SOCKET, SO_PEERPIDFD)
    except OSError:
        return Peer(uid, None, "a process the kernel can't pin (SO_PEERPIDFD needs Linux 6.5)")
    try:
        unit = unit_of(pid)
        poller = select.poll()
        poller.register(pidfd, select.POLLIN)
        exited = bool(poller.poll(0))
    finally:
        os.close(pidfd)
    if exited:
        return Peer(uid, None, "a process that exited before it was asked")
    return Peer(uid, unit)


def auth_env(git_url: str, token: str) -> dict:
    """git's environment with the token as an Authorization header for the
    remote's host only, never in argv or a file."""
    basic = base64.b64encode(f"x-access-token:{token}".encode()).decode()
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    env.update(
        GIT_TERMINAL_PROMPT="0",
        GIT_CONFIG_COUNT="1",
        GIT_CONFIG_KEY_0=f"http.{git_url.rstrip('/')}/.extraHeader",
        GIT_CONFIG_VALUE_0=f"Authorization: Basic {basic}",
    )
    return env


def toplevel_valid(path: str) -> bool:
    return run("nix-store", "--check-validity", path, check=False).returncode == 0


class Refused(Exception):
    def __init__(self, reasons: list[str], task: str = ""):
        super().__init__("; ".join(reasons))
        self.reasons, self.task = reasons, task


class Pusher:
    def __init__(self, config: dict, state: Path, credentials: Path, toplevel_valid=toplevel_valid):
        self.config, self.state, self.credentials = config, state, credentials
        self.toplevel_valid = toplevel_valid

    # Requests

    def serve(self, sock: socket.socket) -> None:
        """Answer the one request on a connection."""
        sock.settimeout(READ_TIMEOUT)
        peer = peer_of(sock)
        name = self.repository_of(peer.uid)
        try:
            answer = self.handle(peer, name, read_request(sock))
        except Refused as e:
            answer = self.refused(name or "", e.task, [], e.reasons)
        except Exception as e:  # noqa: BLE001 - every failure gets an answer
            log(repository=name, result="error", reasons=[str(e)])
            answer = {"result": "error", "reasons": [str(e)]}
        sock.settimeout(None)
        sock.sendall((json.dumps(answer) + "\n").encode())

    def repository_of(self, uid: int) -> str | None:
        try:
            user = pwd.getpwuid(uid).pw_name
        except KeyError:
            return None
        return next((n for n, r in self.config["repositories"].items() if r["user"] == user), None)

    def handle(self, peer: Peer, name: str | None, request) -> dict:
        if name is None:
            raise Refused([f"uid {peer.uid} isn't an updater repository's user"])
        if not isinstance(request, dict) or request.get("op") not in ("read-token", "push", "propose"):
            raise Refused(["the request isn't a read-token, push or propose"])
        if request["op"] == "read-token":
            return self.read_token(name)
        if request["op"] == "propose":
            return self.propose(name, peer, request)
        return self.push(name, peer, request)

    def read_token(self, name: str) -> dict:
        try:
            token = self.token(name, github.READ)
        except RuntimeError as e:
            log(op="read-token", repository=name, installation_ok=False, result="error", reasons=[str(e)])
            return {"result": "error", "reasons": [str(e)]}
        log(op="read-token", repository=name, installation_ok=True, result="ok", expires_at=token["expires_at"])
        return {"result": "ok", "token": token["token"], "expires_at": token["expires_at"]}

    def push(self, name: str, peer: Peer, request: dict) -> dict:
        repo = self.config["repositories"][name]
        task = request.get("task")
        if not isinstance(task, str) or task not in repo["tasks"]:
            raise Refused([f"{name} has no task {task!r}"])
        policy = repo["tasks"][task]
        if peer.unit != policy["unit"]:
            raise Refused([f"a push for {task} comes from {policy['unit']}, not from {peer.unit or peer.unknown}"], task)
        updates, problems = parse_updates(request.get("updates"))
        bundle = request.get("bundle")
        if bundle is not None:
            try:
                bundle = base64.b64decode(bundle, validate=True) if isinstance(bundle, str) else None
            except binascii.Error:
                bundle = None
            if bundle is None:
                problems.append("the bundle isn't base64")
            elif len(bundle) > MAX_BUNDLE:
                problems.append(f"the bundle is over {MAX_BUNDLE} bytes")
        if problems:
            raise Refused(problems, task)

        with self.locked(name):
            git = rules.Git(str(self.mirror(name)))
            reasons = [r for u in updates for r in rules.rule_ref(git, u, policy)]
            if reasons:
                return self.refused(name, task, updates, reasons)
            try:
                read = self.token(name, github.READ)["token"]
                env = auth_env(self.config["gitUrl"], read)
                remote = ls_remote(repo["remote"], env)
                default_ref = f"refs/heads/{repo['defaultBranch']}"
                have = [r for r in dict.fromkeys([default_ref] + [u.ref for u in updates]) if r in remote]
                if have:
                    specs = [f"+{r}:refs/remotes/origin/{r.removeprefix('refs/heads/')}" for r in have]
                    run("git", "-C", git.path, "fetch", "--quiet", "--no-tags", "--no-write-fetch-head", repo["remote"], *specs, env=env)
            except (RuntimeError, subprocess.TimeoutExpired) as e:
                return self.failed(name, task, updates, str(e))
            # Before the bundle, whose prerequisites a request made against
            # an older remote may lack: then the ref moved is the reason.
            # A ref that moved lost a race (a person or another writer went
            # first), which the task's next run picks up: logged, not counted
            # as a refusal, which is a request the rules don't allow.
            reasons = [r for u in updates for r in rules.rule_unmoved(u, remote)]
            if reasons:
                return self.refused(name, task, updates, reasons, counted=False)
            reasons = rules.rule_hold(git, repo["defaultBranch"], remote.get(default_ref), repo.get("holdFile"))
            if reasons:
                return self.refused(name, task, updates, reasons)
            if bundle:
                problem = unbundle(git.path, bundle, self.state)
                if problem:
                    return self.refused(name, task, updates, [problem])
            # One question to GitHub per input and commit, however many
            # commits and lock files ask it.
            upstream = functools.cache(functools.partial(github.on_ref, self.config["apiUrl"], read))
            try:
                reasons = [r for u in updates for r in rules.check(git, policy, repo["defaultBranch"], u, remote, self.toplevel_valid, upstream)]
            except (RuntimeError, subprocess.TimeoutExpired) as e:
                return self.failed(name, task, updates, str(e))
            if reasons:
                return self.refused(name, task, updates, reasons)
            plan = [{"ref": u.ref, "old": u.old, "new": u.new, "delete": u.delete, "proposal": rules.is_proposal(u.ref, policy)} for u in updates]
            try:
                write = self.token(name, github.WRITE)
            except RuntimeError as e:
                return self.failed(name, task, updates, str(e))
            # Without apply, the same push with --dry-run: GitHub checks the
            # token may push and git the leases, and no ref moves.
            cmd = ["git", "-C", git.path, "push", "--atomic", "--porcelain"] + ([] if repo["apply"] else ["--dry-run"])
            for u in updates:
                # A proposal may be rewritten or deleted, but only from where
                # the rules saw it: the lease is the compare-and-swap.
                if rules.is_proposal(u.ref, policy):
                    cmd.append(f"--force-with-lease={u.ref}:{'' if u.old == rules.ZERO else u.old}")
            cmd.append(repo["remote"])
            cmd += [f":{u.ref}" if u.delete else f"{u.new}:{u.ref}" for u in updates]
            try:
                proc = run(*cmd, env=auth_env(self.config["gitUrl"], write["token"]), check=False)
            except subprocess.TimeoutExpired as e:
                return self.failed(name, task, updates, str(e))
            what = "git push" if repo["apply"] else "git push --dry-run"
            if proc.returncode != 0:
                return self.failed(name, task, updates, f"{what} failed ({proc.returncode}): {(proc.stdout + proc.stderr).strip()[-1000:]}")
            result = "pushed" if repo["apply"] else "dry-run"
            for u in updates:
                log(repository=name, task=task, ref=u.ref, old=u.old, new=u.new, result=result, reasons=[])
            return {"result": result, "updates": plan}

    def propose(self, name: str, peer: Peer, request: dict) -> dict:
        """Open, update, close or find the pull request (or issue) that
        proposes one of the task's proposal branches."""
        repo = self.config["repositories"][name]
        task = request.get("task")
        head = request.get("head") if isinstance(request.get("head"), str) else None
        action = request.get("action") if isinstance(request.get("action"), str) else None
        if not isinstance(task, str) or task not in repo["tasks"]:
            return self.proposal_refused(name, "", head, action, [f"{name} has no task {task!r}"])
        policy = repo["tasks"][task]
        if peer.unit != policy["unit"]:
            return self.proposal_refused(name, task, head, action, [f"a proposal for {task} comes from {policy['unit']}, not from {peer.unit or peer.unknown}"])
        reasons = proposal_problems(request, policy, repo["defaultBranch"])
        if reasons:
            return self.proposal_refused(name, task, head, action, reasons)
        branch = head.removeprefix("refs/heads/")
        # Finding changes nothing, so it looks with the apply off too.
        dry = not repo["apply"] and action != "find"
        act = self.rehearse_proposal if dry else {"open": self.open_proposal, "close": self.close_proposal, "find": self.find_proposal}[action]
        try:
            done = act(name, branch, request)
        except (RuntimeError, KeyError, TypeError, ValueError) as e:
            reason = f"{action} {head}: {e}"
            log(op="propose", repository=name, task=task, head=head, action=action, result="error", reasons=[reason])
            return {"result": "error", "reasons": [reason]}
        result = "dry-run" if dry else "ok"
        log(op="propose", repository=name, task=task, head=head, result=result, reasons=[], **done)
        return {"result": result, "head": head, **done}

    def rehearse_proposal(self, name: str, branch: str, request: dict) -> dict:
        """A dry run's open or close: the token it would act with, minted
        to show the installation grants it, and nothing done with it."""
        self.proposal_api(name)
        return {"action": request["action"]}

    def proposal_api(self, name: str, write: bool = True):
        """A REST caller for the repository, with a token for its pull
        requests and issues (read-only unless write), and whether it covers
        pull requests: an installation that wasn't granted them (GitHub
        answers 422) still proposes with an issue."""
        repo = self.config["repositories"][name]
        both, issues = (github.PROPOSE, github.ISSUES) if write else (github.FIND, github.FIND_ISSUES)
        try:
            token, pulls = self.token(name, both)["token"], True
        except github.APIError as e:
            if e.status != 422:
                raise
            token, pulls = self.token(name, issues)["token"], False

        def call(method: str, path: str, body: dict | None = None):
            return github.api(self.config["apiUrl"], token, method, f"/repos/{repo['slug']}{path}", body)

        return call, pulls

    def open_proposal(self, name: str, branch: str, request: dict) -> dict:
        """ci/lib.sh's propose, from the pusher: update the open pull request
        from the branch, or else the open issue that proposes it; or open a
        pull request, and where pull requests can't be opened, an issue."""
        repo = self.config["repositories"][name]
        base, owner = repo["defaultBranch"], repo["slug"].split("/", 1)[0]
        call, pulls = self.proposal_api(name)
        title, body = request["title"], request["body"]
        issue_body = with_marker(request["issue_body"], branch, base)
        if pulls:
            pull = open_pull(call, owner, branch, base)
            if pull:
                call("PATCH", f"/pulls/{pull}", {"title": title, "body": body})
                return {"action": "edited", "kind": "pull request", "number": pull}
        issue = open_issue(call, branch, base)
        if issue:
            call("PATCH", f"/issues/{issue}", {"title": title, "body": issue_body})
            return {"action": "edited", "kind": "issue", "number": issue}
        if pulls:
            try:
                created = call("POST", "/pulls", {"title": title, "head": branch, "base": base, "body": body})
                return {"action": "opened", "kind": "pull request", "number": number_of(created)}
            except github.APIError as e:
                # Not allowed to open pull requests here: an issue instead.
                if e.status != 403:
                    raise
        created = call("POST", "/issues", {"title": title, "body": issue_body})
        return {"action": "opened", "kind": "issue", "number": number_of(created)}

    def find_proposal(self, name: str, branch: str, request: dict) -> dict:
        """The branch's open pull request, or else the open issue that
        proposes it, or none: how a task tells a proposal a person closed,
        leaving its branch, from an open one. And declined, the number of a
        pull request from the branch that a person closed unmerged, whether
        or not another is open since."""
        repo = self.config["repositories"][name]
        base, owner = repo["defaultBranch"], repo["slug"].split("/", 1)[0]
        call, pulls = self.proposal_api(name, write=False)
        pull = open_pull(call, owner, branch, base) if pulls else None
        refused = declined_pull(call, owner, branch, base) if pulls else None
        said = {"declined": refused} if refused else {}
        if pull:
            return {"action": "found", "kind": "pull request", "number": pull, **said}
        issue = open_issue(call, branch, base)
        if issue:
            return {"action": "found", "kind": "issue", "number": issue, **said}
        return {"action": "none", **said}

    def close_proposal(self, name: str, branch: str, request: dict) -> dict:
        """Close the branch's open pull request, or else the open issue that
        proposes it, with the comment; nothing when neither is open."""
        repo = self.config["repositories"][name]
        base, owner = repo["defaultBranch"], repo["slug"].split("/", 1)[0]
        call, pulls = self.proposal_api(name)
        pull = open_pull(call, owner, branch, base) if pulls else None
        if pull:
            call("POST", f"/issues/{pull}/comments", {"body": request["comment"]})
            call("PATCH", f"/pulls/{pull}", {"state": "closed"})
            return {"action": "closed", "kind": "pull request", "number": pull}
        issue = open_issue(call, branch, base)
        if issue:
            call("POST", f"/issues/{issue}/comments", {"body": request["comment"]})
            call("PATCH", f"/issues/{issue}", {"state": "closed"})
            return {"action": "closed", "kind": "issue", "number": issue}
        return {"action": "none"}

    def proposal_refused(self, name: str, task: str, head: str | None, action: str | None, reasons: list[str]) -> dict:
        log(op="propose", repository=name or None, task=task or None, head=head, action=action, result="refused", reasons=reasons)
        self.count_refusal(name, task)
        return {"result": "refused", "reasons": reasons}

    def refused(self, name: str, task: str, updates: list, reasons: list[str], counted: bool = True) -> dict:
        for u in updates or [None]:
            log(
                repository=name or None,
                task=task or None,
                ref=u and u.ref,
                old=u and u.old,
                new=u and u.new,
                result="refused",
                reasons=reasons,
            )
        if counted:
            self.count_refusal(name, task)
        return {"result": "refused", "reasons": reasons}

    def failed(self, name: str, task: str, updates: list, reason: str) -> dict:
        for u in updates:
            log(repository=name, task=task, ref=u.ref, old=u.old, new=u.new, result="error", reasons=[reason])
        return {"result": "error", "reasons": [reason]}

    # State

    def token(self, name: str, permissions: dict) -> dict:
        repo = self.config["repositories"][name]
        key = self.credentials / f"{name}-key"
        return github.mint(self.config["apiUrl"], repo["appId"], repo["installationId"], str(key), repo["slug"], permissions)

    def mirror(self, name: str) -> Path:
        """The pusher's own bare copy of the repository, which the rules
        read: the remote's refs as fetched for each request, and the objects
        requests brought. No decider can write to it."""
        path = self.state / "mirrors" / f"{name}.git"
        if not (path / "HEAD").exists():
            path.parent.mkdir(parents=True, exist_ok=True)
            run("git", "init", "--quiet", "--bare", str(path))
        return path

    @contextlib.contextmanager
    def locked(self, name: str):
        """One request per repository at a time: its mirror, the remote's
        refs as read and the push are one step."""
        with open(self.state / f"{name}.lock", "w") as f:
            fcntl.flock(f, fcntl.LOCK_EX)
            yield

    def count_refusal(self, name: str, task: str) -> None:
        """refusals.json: {repository: {task: count}}. A name or task that
        isn't configured counts under "", so a caller can't add series."""
        repo = self.config["repositories"].get(name)
        name, task = (name, task if task in repo["tasks"] else "") if repo else ("", "")
        with open(self.state / "refusals.lock", "w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            path = self.state / "refusals.json"
            try:
                counts = json.loads(path.read_text())
            except (OSError, ValueError):
                counts = {}
            by_task = counts.setdefault(name, {})
            by_task[task] = by_task.get(task, 0) + 1
            tmp = path.with_suffix(".tmp")
            tmp.write_text(json.dumps(counts, sort_keys=True))
            tmp.replace(path)


def read_request(sock: socket.socket):
    line = sock.makefile("rb").readline(MAX_REQUEST + 1)
    if len(line) > MAX_REQUEST:
        raise Refused([f"the request is over {MAX_REQUEST} bytes"])
    if not line.endswith(b"\n"):
        raise Refused(["the request ended before its newline"])
    try:
        return json.loads(line)
    except ValueError:
        raise Refused(["the request isn't JSON"]) from None


def parse_updates(data) -> tuple[list, list[str]]:
    if not isinstance(data, list) or not data:
        return [], ["the request has no updates"]
    if len(data) > MAX_UPDATES:
        return [], [f"the request has over {MAX_UPDATES} updates"]
    updates, problems = [], []
    for item in data:
        update, why = rules.parse_update(item)
        problems += why
        if update:
            updates.append(update)
    refs = [u.ref for u in updates]
    if len(set(refs)) != len(refs):
        problems.append("the request updates a ref twice")
    return updates, problems


def proposal_problems(request: dict, policy: dict, default_branch: str) -> list[str]:
    """Why a proposal request isn't one the task may make: a branch under its
    proposal prefix and among its refs, into the default branch, with text
    GitHub takes, and nothing else."""
    action = request.get("action")
    if action not in PROPOSAL_FIELDS:
        return ["a proposal's action is open, close or find"]
    problems = []
    extra = sorted(set(request) - PROPOSAL_FIELDS[action])
    if extra:
        problems.append(f"a proposal to {action} takes no {', '.join(extra)}")
    head = request.get("head")
    if not isinstance(head, str) or not head.startswith("refs/heads/") or not rules.Git(".").valid_ref_name(head):
        problems.append(f"{head!r} isn't a valid branch ref")
    elif not rules.is_proposal(head, policy):
        # A proposal is one of the task's refs, of the proposal class alone.
        proposals = [p for p, c in policy["refs"].items() if c == "proposal"]
        problems.append(f"{head} isn't one of the task's proposals ({', '.join(proposals) or 'it has none'})")
    if request.get("base") != default_branch:
        problems.append(f"a proposal's base is the default branch, {default_branch}, not {request.get('base')!r}")
    if action == "open":
        title = request.get("title")
        if not isinstance(title, str) or not title.strip() or "\n" in title or len(title) > MAX_TITLE:
            problems.append(f"a proposal's title is one line of 1 to {MAX_TITLE} characters")
        # The issue's body gets its marker line on top.
        mark = marker(head.removeprefix("refs/heads/"), default_branch) if isinstance(head, str) else ""
        for field, room in (("body", MAX_BODY), ("issue_body", MAX_BODY - len(mark) - 1)):
            if not isinstance(request.get(field), str) or len(request[field]) > room:
                problems.append(f"a proposal's {field} is text of up to {room} characters")
    elif action == "close":
        comment = request.get("comment")
        if not isinstance(comment, str) or not comment.strip() or len(comment) > MAX_BODY:
            problems.append(f"a proposal's closing comment is text of 1 to {MAX_BODY} characters")
    return problems


def marker(branch: str, base: str) -> str:
    """The line that marks the issue proposing a branch: ci/lib.sh's
    proposal_marker, so either finds the other's."""
    return f"<!-- proposal: {branch} -> {base} -->"


def with_marker(body: str, branch: str, base: str) -> str:
    mark = marker(branch, base)
    return body if body.split("\n", 1)[0] == mark else f"{mark}\n{body}"


def number_of(item) -> int:
    if not isinstance(item, dict) or not isinstance(item.get("number"), int):
        raise RuntimeError("GitHub's answer has no number")
    return item["number"]


def pulls_from(call, owner: str, branch: str, base: str, state: str) -> list[dict]:
    """The pull requests from the branch into base in that state, newest first."""
    query = urllib.parse.urlencode({"state": state, "head": f"{owner}:{branch}", "base": base, "per_page": 100})
    pulls = call("GET", f"/pulls?{query}")
    if not isinstance(pulls, list):
        raise RuntimeError("GitHub's list of pull requests isn't a list")
    return [p for p in pulls if isinstance(p, dict) and (p.get("head") or {}).get("ref") == branch and (p.get("base") or {}).get("ref") == base]


def open_pull(call, owner: str, branch: str, base: str) -> int | None:
    """The number of the open pull request from the branch into base."""
    pulls = pulls_from(call, owner, branch, base, "open")
    return number_of(pulls[0]) if pulls else None


def declined_pull(call, owner: str, branch: str, base: str) -> int | None:
    """The number of a pull request from the branch into base that somebody
    other than a bot closed without merging it. The App closes its own when
    another supersedes them. An issue names who closed it, and every pull
    request is one; a closing whose author GitHub doesn't name is a person's."""
    for p in pulls_from(call, owner, branch, base, "closed"):
        if p.get("merged_at"):
            continue
        issue = call("GET", f"/issues/{number_of(p)}")
        if not isinstance(issue, dict):
            raise RuntimeError("GitHub's answer about a pull request isn't one")
        if (issue.get("closed_by") or {}).get("type") != "Bot":
            return number_of(p)
    return None


def open_issue(call, branch: str, base: str) -> int | None:
    """The number of the open issue a bot opened to propose the branch: its
    body has the branch's marker. A person's issue that quotes the marker
    isn't one."""
    mark = marker(branch, base)
    for page in range(1, ISSUE_PAGES + 1):
        issues = call("GET", f"/issues?state=open&per_page=100&page={page}")
        if not isinstance(issues, list):
            raise RuntimeError("GitHub's list of issues isn't a list")
        for i in issues:
            if isinstance(i, dict) and "pull_request" not in i and (i.get("user") or {}).get("type") == "Bot" and mark in (i.get("body") or ""):
                return number_of(i)
        if len(issues) < 100:
            break
    return None


def ls_remote(url: str, env: dict) -> dict[str, str]:
    """The remote's branches, ref name to commit."""
    out = run("git", "ls-remote", "--heads", url, env=env).stdout
    refs = {}
    for line in out.splitlines():
        sha, _, ref = line.partition("\t")
        refs[ref] = sha
    return refs


def unbundle(mirror: str, bundle: bytes, state: Path) -> str | None:
    """Unpack the request's objects into the mirror, or say why not."""
    with tempfile.NamedTemporaryFile(dir=state, suffix=".bundle") as f:
        f.write(bundle)
        f.flush()
        verify = run("git", "-C", mirror, "bundle", "verify", "--quiet", f.name, check=False)
        if verify.returncode != 0:
            return f"the bundle doesn't apply: {verify.stderr.strip()[-500:]}"
        run("git", "-C", mirror, "bundle", "unbundle", f.name)
    return None


def main() -> int:
    config = json.loads(Path(sys.argv[1]).read_text())
    credentials = os.environ.get("CREDENTIALS_DIRECTORY")
    state = os.environ.get("STATE_DIRECTORY")
    if not credentials or not state:
        print("pusher.py runs under systemd, with LoadCredential and StateDirectory", file=sys.stderr)
        return 1
    sock = socket.socket(fileno=0)
    Pusher(config, Path(state), Path(credentials)).serve(sock)
    return 0


if __name__ == "__main__":
    sys.exit(main())
