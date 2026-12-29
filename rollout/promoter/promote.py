#!/usr/bin/env python3
"""Move a fleet's hosts to a target commit, one at a time or in a plan's
batches, behind gates.

One run, for one environment, in a checkout of the fleet repo:

  1. reads the plan (`nix eval --json .#rolloutPlan`), each host's
     deploy/<host> branch, the cluster (read-only kubectl), and every
     environment's state from the rollout-state branch;
  2. keeps the environment's target until it converges or halts, then takes
     the newest eligible commit: the first environment the newest master
     commit whose check passed, a later one the newest commit the one before
     it converged on whose promote soak (and every earlier one's) is over;
  3. asks logic.plan_step what to do and repeats until it has to wait,
     filling in what the step needs (a class from fingerprints, a commit
     range's provenance);
  4. with --apply, records a move in rollout-state before it pushes the
     host's branch, so a failed push is retried and never lost, and stops
     without pushing when another run of the environment wrote its state
     since this one read it.

It never writes to a cluster. comin on the host applies the commit; kured
drains and reboots. Every host is a Kubernetes node: the promoter reads what
a host runs and how it is from the annotations on its Node.

  host-promote --env staging [--apply]
  host-promote --env production --action resume|abandon [--apply]
  host-promote --env production --action approve --commit <sha> [--apply]
  host-promote requests --requesters FILE [--workflow request.yaml]
               [--max-age-hours 24] [--context [ENV=]CONTEXT ...] [--apply]
  host-promote gate --node <node> pre|post [--target <sha>]

From the environment:
  ROLLOUT_DISCORD_WEBHOOK  a plain Discord webhook URL for the notices; a run
                           with --apply (a run, any action or requests)
                           refuses to start without one, as nobody would hear
                           of what it did.
  ROLLOUT_DISCORD_WEBHOOK_FILE
                           a file holding that URL, read when
                           ROLLOUT_DISCORD_WEBHOOK isn't set: an updater
                           task's credential.
  ROLLOUT_RUN_URL          a link to this run's log, for the notices; without
                           it they link the GitHub Actions run, when there is
                           one (GITHUB_RUN_ID).
  KUBECONFIG               as kubectl reads it.

Under the updater (nixosModules.updater sets UPDATER_TASK) the run holds no
credential, so:
  - nothing fetches: the run's own fetch brought every branch, as
    <remote>/<branch>;
  - gh reads with updater-read-token's token, which only gh's own
    environment gets, and GH_REPO names the repository;
  - a deploy branch moves with updater-push, from where this run read it,
    with the system the run built for the host at the target
    (--toplevel); rollout-state likewise, on the commit this run built its
    write on. A refused state write stops the run without pushing anything:
    one updater task runs a fleet's environments in order (as the
    workflow's matrix runs one at a time), so its own runs never race, and
    a refusal means a run outside it, such as one by hand, wrote first. The
    next run starts from a fresh fetch. After each push the checkout's
    <remote>/<branch> moves as git push would move it, for the next
    environment in the same task to read;
  - with the repository's apply off every write answers dry-run: the run
    succeeds having moved nothing, and posts no notice;
  - notices tell people to ask with the request workflow, which `requests`
    reads (below), instead of running the promote workflow;
  - for the task's metrics, the run adds to UPDATER_FACTS since when the
    roll has waited on what no budget or soak ends: source branch commits
    whose check hasn't passed (from when it first saw them), a host its
    blockers keep from moving, or a commit that waits for a person's
    approval (waiting_since), and the hold file (held_since), 0 for each
    that doesn't wait. The task's environments share the file, so it keeps
    the earliest of each.

`requests` replaces GitHub's "Run workflow" button for resume, abandon and
approve where the promoter runs as an updater task. A person dispatches the
fleet's request workflow (--workflow, a workflow_dispatch workflow on the
default branch whose one job never runs, so it needs no runner) with a
run-name of `<environment> resume`, `<environment> abandon` or
`<environment> approve <full commit id>`. requests lists that workflow's
runs, oldest first, and acts on each once, through the actions above,
crediting who asked, when the run was dispatched on the default branch from
the workflow's file there, by a login in the requesters file (one per
line, # comments; it belongs to whoever runs the promoter, never to the
fleet repository) who also triggered it, under --max-age-hours ago, with a
run-name exactly of that form. The run's id goes into the environment's
state in the same write as the action, so neither a second reader nor a
fresh checkout acts on it again; one it refuses gets one notice saying who
asked for what and why not, and its id goes into the reader's own record,
_requests.json on the state branch. Each keeps the last 200 ids; a run older
than the window is never acted on, which bounds what a lost record could
replay. Runs on other branches, from other events or files are ignored. A
resume the cluster doesn't answer is refused like any other: one notice,
and its id recorded, so a person asks again once the cluster answers. A
state write that fails stops the pass with that run unrecorded, for the next
pass to try.
"""

from __future__ import annotations

import argparse
import calendar
import json
import os
import re
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import logic  # noqa: E402

ZERO = "0" * 40


def run(*cmd: str, check: bool = True, input: str | None = None, env: dict | None = None) -> str:
    proc = subprocess.run(cmd, check=False, text=True, capture_output=True, input=input, env=env)
    if check and proc.returncode != 0:
        raise RuntimeError(f"{' '.join(cmd[:4])} failed ({proc.returncode}): {proc.stderr.strip()[-2000:]}")
    return proc.stdout


class Repo:
    def __init__(self, path: str, remote: str, task: str | None = None):
        # task: the updater task this run is (UPDATER_TASK), which writes
        # through the pusher; None in GitHub Actions, which pushes itself.
        self.path, self.remote, self.task = path, remote, task
        # Each environment's state file as this run read it or last wrote it
        # (its blob, None for no file), which write_state expects to find.
        self.seen: dict[str, str | None] = {}

    def git(self, *args: str, check: bool = True, input: str | None = None) -> str:
        return run("git", "-C", self.path, *args, check=check, input=input).strip()

    def ok(self, *args: str) -> bool:
        return subprocess.run(["git", "-C", self.path, *args], capture_output=True).returncode == 0

    def fetch(self) -> None:
        self.git("fetch", "--quiet", "--prune", self.remote, f"+refs/heads/*:refs/remotes/{self.remote}/*")

    def ref(self, branch: str) -> str | None:
        return self.git("rev-parse", "--verify", "--quiet", f"{self.remote}/{branch}^{{commit}}", check=False) or None

    def branches(self, pattern: str) -> list[str]:
        out = self.git("for-each-ref", "--format=%(refname:strip=3)", f"refs/remotes/{self.remote}/{pattern}")
        return [b for b in out.splitlines() if b]

    def has(self, rev: str) -> bool:
        return self.ok("cat-file", "-e", f"{rev}^{{commit}}")

    def ancestor(self, old: str, new: str) -> bool:
        return self.ok("merge-base", "--is-ancestor", old, new)

    def file(self, rev: str, path: str) -> str | None:
        out = subprocess.run(["git", "-C", self.path, "show", f"{rev}:{path}"], capture_output=True, text=True)
        return out.stdout if out.returncode == 0 else None

    def commits(self, old: str | None, new: str) -> list[str]:
        """Commits in old..new, oldest first."""
        spec = f"{old}..{new}" if old else new
        return self.git("rev-list", "--reverse", spec).split()

    def blob(self, rev: str | None, path: str) -> str | None:
        """The file's blob in the commit; None when there's no such file."""
        if not rev:
            return None
        return self.git("rev-parse", "--verify", "--quiet", f"{rev}:{path}", check=False) or None

    def read_state(self, branch: str, env: str) -> dict:
        self.seen[env] = self.blob(self.ref(branch), f"{env}.json")
        out = self.file(f"{self.remote}/{branch}", f"{env}.json")
        return json.loads(out) if out else {}

    def push_via_updater(self, branch: str, old: str | None, new: str, toplevel: str | None = None) -> bool:
        """Ask the updater's pusher to move the branch from old, where this
        run read it, to new (updater-push, in the checkout, which sends what
        the remote lacks). True when it pushed, and the checkout's
        <remote>/<branch> moves as git push would move it; False when it
        answered dry-run (the updater doesn't apply the repository), and
        nothing moves. A refusal or an error raises."""
        ref = f"refs/heads/{branch}"
        cmd = ["updater-push", "--task", self.task, "--ref", ref, "--old", old or ZERO, "--new", new] + (["--toplevel", toplevel] if toplevel else [])
        proc = subprocess.run(cmd, cwd=self.path, capture_output=True, text=True, stdin=subprocess.DEVNULL)
        try:
            answer = json.loads(proc.stdout.strip().splitlines()[-1])
        except (IndexError, ValueError):
            answer = None
        if not isinstance(answer, dict):
            raise RuntimeError(f"the updater's pusher gave no answer for {ref} (updater-push exited {proc.returncode}): {proc.stderr.strip()[-500:]}")
        print(f"updater-push {ref}: {json.dumps(answer)}")
        result = answer.get("result")
        if proc.returncode == 0 and result == "pushed":
            self.git("update-ref", f"refs/remotes/{self.remote}/{branch}", new)
            return True
        if proc.returncode == 0 and result == "dry-run":
            print(f"updater-push {ref}: a dry run, as the updater doesn't apply this repository: {branch} stays at {(old or ZERO)[:12]}")
            return False
        reasons = answer.get("reasons") if isinstance(answer.get("reasons"), list) else []
        raise RuntimeError(f"the updater's pusher didn't move {ref} ({result}): {'; '.join(str(r) for r in reasons)}")

    def state_commit(self, parent: str | None, env: str, blob: str, message: str) -> str:
        """A commit on the parent with <env>.json at the blob."""
        entries = self.git("ls-tree", parent).splitlines() if parent else []
        entries = [e for e in entries if not e.endswith(f"\t{env}.json")] + [f"100644 blob {blob}\t{env}.json"]
        tree = self.git("mktree", input="\n".join(entries) + "\n")
        return self.git("commit-tree", tree, *(["-p", parent] if parent else []), "-m", message)

    def write_state(self, branch: str, env: str, state: dict, message: str, attempts: int = 4) -> None:
        """Commit <env>.json on the state branch with plumbing and push it.

        Each environment writes only its own file, so when another
        environment's run pushed first, the commit is rebuilt on the new
        parent and pushed again. When the environment's own file isn't what
        this run read (or last wrote), another run of the same environment
        wrote it, by hand or on a second runner, though the workflow's
        concurrency group keeps its own runs apart: rebuilding would drop
        that run's move, so this one stops without pushing.

        Under the updater the pusher writes it, from the commit this run
        built on; the run can't fetch, so a refusal stops it (write_state_via_updater)."""
        blob = self.git("hash-object", "-w", "--stdin", input=json.dumps(state, indent=2, sort_keys=True) + "\n")
        if self.task:
            self.write_state_via_updater(branch, env, blob, message)
            return
        for attempt in range(attempts):
            parent = self.ref(branch)
            if self.blob(parent, f"{env}.json") != self.seen.get(env):
                raise RuntimeError(f"{env}.json on {branch} changed since this run read it: another run of {env} wrote it, so this one stops without pushing")
            commit = self.state_commit(parent, env, blob, message)
            if self.ok("push", "--quiet", self.remote, f"{commit}:refs/heads/{branch}"):
                self.git("update-ref", f"refs/remotes/{self.remote}/{branch}", commit)
                self.seen[env] = blob
                return
            if attempt + 1 == attempts:
                break
            time.sleep(2 * (attempt + 1))
            self.git("fetch", "--quiet", self.remote, f"+refs/heads/{branch}:refs/remotes/{self.remote}/{branch}", check=False)
        raise RuntimeError(f"couldn't push {branch} after {attempts} tries")

    def write_state_via_updater(self, branch: str, env: str, blob: str, message: str) -> None:
        """The pusher moves the state branch from the commit this run built
        on, as its fetch saw it or its own last write left it, which is what
        the remote must still have. The run has no credential to fetch with
        and rebuild on what's there now, so a refusal stops it without
        pushing anything; the next run starts from a fresh fetch."""
        parent = self.ref(branch)
        if not parent:
            raise RuntimeError(
                f"there's no {branch} branch on {self.remote}, and the updater creates no branch outside a proposal prefix: create it once (an empty commit will do)"
            )
        if self.blob(parent, f"{env}.json") != self.seen.get(env):
            raise RuntimeError(f"{env}.json on {branch} changed since this run read it: another run of {env} wrote it, so this one stops without pushing")
        commit = self.state_commit(parent, env, blob, message)
        try:
            pushed = self.push_via_updater(branch, parent, commit)
        except RuntimeError as err:
            raced = (
                f" {branch} moved since this run's fetch: one updater task runs the fleet's environments in order, so a run outside it, "
                "such as one by hand, wrote first."
                if " moved: " in str(err)
                else ""
            )
            raise RuntimeError(
                f"{err}. So this run stops without pushing anything: it can't fetch to build on what {branch} has now, and the next run "
                f"starts from a fresh fetch.{raced}"
            ) from None
        if pushed:
            self.seen[env] = blob


# Facts


def nix_eval(repo: Repo, attr: str, rev: str | None = None, apply: str | None = None):
    flake = f"git+file://{Path(repo.path).resolve()}" + (f"?rev={rev}" if rev else "")
    cmd = ["nix", "eval", "--json", f"{flake}#{attr}"] + (["--apply", apply] if apply else [])
    return json.loads(run(*cmd))


def nix_build(repo: Repo, attr: str, rev: str) -> str:
    """The store path of the attribute built at the commit."""
    out = run("nix", "build", "--no-link", "--print-out-paths", f"git+file://{Path(repo.path).resolve()}?rev={rev}#{attr}").split()
    if len(out) != 1 or not out[0].startswith("/nix/store/"):
        raise RuntimeError(f"nix build of {attr} at {rev[:12]} printed no one store path: {' '.join(out)[:300]!r}")
    return out[0]


def under_updater() -> bool:
    return bool(os.environ.get("UPDATER_TASK"))


def report_since(name: str, since: int) -> None:
    """A fact for the updater task's metrics (nixosModules.updater's
    metrics.sh), in UPDATER_FACTS: since when the roll has waited on
    something, 0 for nothing. One task runs every environment of a fleet in
    turn, each adding to the same file, so the earliest time stays, and 0
    only where no environment waits. A 0 rather than nothing, so a failed
    run's carry-over doesn't keep a wait that ended."""
    path = os.environ.get("UPDATER_FACTS")
    if not under_updater() or not path:
        return
    try:
        facts = json.loads(Path(path).read_text() or "{}")
    except (OSError, ValueError):
        facts = {}
    if not isinstance(facts, dict):
        facts = {}
    old = facts.get(name)
    if not (isinstance(old, int) and old > 0 and (since == 0 or old <= since)):
        facts[name] = since
    Path(path).write_text(json.dumps(facts) + "\n")


# Under the updater: gh's read token from the pusher, and when to ask for
# another. It's kept in this process, never in its environment, so only the
# gh processes it's handed to get it.
READ_TOKEN: dict = {}


def read_token() -> str:
    """The pusher's read token (updater-read-token), asked for again with
    under 10 minutes left, as ci/lib.sh's gh does: a run can outlast the
    hour a token lasts."""
    if READ_TOKEN.get("token") and time.time() < READ_TOKEN.get("until", 0):
        return READ_TOKEN["token"]
    proc = subprocess.run(["updater-read-token"], capture_output=True, text=True, stdin=subprocess.DEVNULL)
    try:
        answer = json.loads(proc.stdout)
    except ValueError:
        answer = None
    token = answer.get("token") if isinstance(answer, dict) else None
    if proc.returncode != 0 or not isinstance(token, str) or not token:
        shown = {k: answer.get(k) for k in ("result", "reasons")} if isinstance(answer, dict) else proc.stderr.strip()[-300:]
        raise RuntimeError(f"the updater's pusher gave no read token: {json.dumps(shown)}")
    try:
        # No expiry to go by: a new token for each call.
        until = calendar.timegm(time.strptime(answer.get("expires_at") or "", "%Y-%m-%dT%H:%M:%SZ")) - 600
    except (TypeError, ValueError):
        until = 0
    READ_TOKEN.update(token=token, until=until)
    return token


def gh(*args: str) -> str:
    """gh; under the updater, gh with the pusher's read token in its own
    environment alone."""
    if not under_updater():
        return run("gh", *args)
    return run("gh", *args, env={**os.environ, "GH_TOKEN": read_token()})


def repository() -> str:
    """The repository, owner/name: GitHub Actions' GITHUB_REPOSITORY, or the
    updater's GH_REPO."""
    if under_updater():
        name = os.environ.get("GH_REPO")
        if not name:
            raise RuntimeError("under the updater GH_REPO names the repository, and it isn't set")
        return name
    return os.environ.get("GITHUB_REPOSITORY") or run("gh", "repo", "view", "--json", "nameWithOwner", "--jq", ".nameWithOwner").strip()


class Fingerprints:
    """Fingerprints per commit, evaluated once per commit for every host
    asked, `batch` hosts to a `nix eval`: one holds every system it
    evaluated until it exits, so a large fleet's hosts in one would need
    that much more memory."""

    def __init__(self, repo: Repo, batch: int = 10):
        self.repo, self.batch, self.cache = repo, batch, {}

    def get(self, rev: str, hosts: list[str]) -> dict[str, dict]:
        have = self.cache.setdefault(rev, {})
        missing = [h for h in hosts if h not in have]
        for i in range(0, len(missing), self.batch):
            names = " ".join(json.dumps(h) for h in missing[i : i + self.batch])
            have.update(
                nix_eval(
                    self.repo,
                    "nixosConfigurations",
                    rev,
                    f"cs: builtins.listToAttrs (map (n: {{ name = n; value = cs.${{n}}.config.ethpandaops.fingerprint; }}) [ {names} ])",
                )
            )
        return {h: have[h] for h in hosts}


def check_passed(repo_name: str, workflow: str, sha: str, cache: dict) -> bool:
    """Whether the check workflow passed on the commit. A lookup that fails
    raises, and the run stops before it moves anything: gh prints an HTTP
    error's response body to stdout, which must not read as a pass, and
    taking it for a failed check would halt the roll on a commit that
    passed."""
    if sha not in cache:
        out = gh("api", f"repos/{repo_name}/actions/workflows/{workflow}/runs?head_sha={sha}&status=success&per_page=1", "--jq", ".total_count").strip()
        if not out.isdigit():
            raise RuntimeError(f"can't tell whether {workflow} passed on {sha[:12]}: gh answered {out[:200]!r}")
        cache[sha] = int(out) > 0
    return cache[sha]


def lost_runner(repo_name: str, workflow: str, sha: str) -> dict | None:
    """The commit's newest check run when it failed only because the runner
    of each job that didn't succeed stopped answering: every such job
    failed, stopped with a step unfinished or before its first, and has no
    failed step. GitHub fails a job some minutes after its runner goes
    silent and leaves its steps as they were, whether GitHub lost the
    runner or the job ran it out of memory. A job that ran out of time, or
    was cancelled, ends with another conclusion, and a check that failed on
    its own merits has a failed step: any of them beside a silent runner
    makes the run a real failure. None for
    any other run, one still going, none, or one with more jobs than one
    page of them holds, which it doesn't judge."""
    runs = json.loads(gh("api", f"repos/{repo_name}/actions/workflows/{workflow}/runs?head_sha={sha}&per_page=1"))["workflow_runs"]
    if not runs or runs[0]["status"] != "completed" or runs[0]["conclusion"] != "failure":
        return None
    run = runs[0]
    page = json.loads(gh("api", f"repos/{repo_name}/actions/runs/{run['id']}/attempts/{run['run_attempt']}/jobs?per_page=100"))
    jobs = page["jobs"]
    if page["total_count"] > len(jobs):
        return None
    failed = [j for j in jobs if j["conclusion"] not in ("success", "skipped", "neutral")]

    def lost(job: dict) -> bool:
        steps = job.get("steps") or []
        return not any(s["conclusion"] == "failure" for s in steps) and (not steps or any(s["status"] != "completed" for s in steps))

    if not failed or not all(j["conclusion"] == "failure" and lost(j) for j in failed):
        return None
    return {"id": run["id"], "attempt": run["run_attempt"], "url": run.get("html_url") or "", "jobs": [j["name"] for j in failed]}


# The end of a file's first armored block, whatever its type: comin reads
# that block alone, and doesn't start when it isn't a public key.
FIRST_ARMOR = re.compile(r"-----END PGP [A-Z ]+-----")


def unsigned(repo: Repo, plan: dict, commits: list[str]) -> list[str]:
    """Commits not signed by an allowed key: one in the hosts' allowed
    signers (SSH) or GPG public key files. Of a GPG key file only its first
    armored block counts, all comin reads. A fleet whose hosts set neither
    deploys any commit on its branch, write access being its trust line, so
    nothing counts as unsigned there."""
    ssh, gpg = plan.get("allowedSigners"), plan.get("gpgPublicKeys") or []
    if not commits or not (ssh or gpg):
        return []
    with tempfile.TemporaryDirectory() as tmp:
        signers = Path(tmp, "allowed_signers")
        signers.write_text(ssh or "")
        home = Path(tmp, "gnupg")
        home.mkdir(mode=0o700)
        env = {**os.environ, "GNUPGHOME": str(home)}
        try:
            # comin doesn't start on a file it reads no key from, so a file
            # gpg doesn't import stops the run, before anything moves.
            for i, key in enumerate(gpg, 1):
                first = FIRST_ARMOR.search(key)
                imported = subprocess.run(
                    ["gpg", "--batch", "--quiet", "--import"], input=key[: first.end()] if first else key, text=True, env=env, capture_output=True
                )
                if imported.returncode != 0:
                    raise RuntimeError(f"the hosts' GPG key file {i} of {len(gpg)} doesn't import: {imported.stderr.strip()[-500:]}")
            verify = ["git", "-C", repo.path, "-c", f"gpg.ssh.allowedSignersFile={signers}", "verify-commit"]
            return [c for c in commits if subprocess.run([*verify, c], env=env, capture_output=True).returncode != 0]
        finally:
            if gpg:
                subprocess.run(["gpgconf", "--kill", "all"], env=env, capture_output=True)


def trailers(repo: Repo, commit: str) -> dict[str, list[str]]:
    out = repo.git("log", "-1", "--format=%(trailers:only,unfold)", commit)
    found: dict[str, list[str]] = {}
    for line in out.splitlines():
        if ":" in line:
            key, value = line.split(":", 1)
            found.setdefault(key.strip().lower(), []).append(value.strip())
    return found


def security_only(repo: Repo, commit: str, whitelist: str | None) -> bool:
    """The commit changes the nixpkgs entry of flake.lock, and of any nested
    flake's lock that follows it, and nothing else, apart from the vulnix
    whitelist."""
    files = set(repo.git("diff-tree", "--no-commit-id", "--name-only", "-r", f"{commit}^", commit).split())
    locks = {f for f in files if f == "flake.lock" or f.endswith("/flake.lock")}
    if not files or not files - locks <= ({whitelist} if whitelist else set()):
        return False
    if not locks:
        return True
    taken = json.loads(repo.file(commit, "flake.lock") or "{}").get("nodes", {}).get("nixpkgs")
    for lock in locks:
        old, new = (json.loads(repo.file(c, lock) or "{}") for c in (f"{commit}^", commit))
        old.get("nodes", {}).pop("nixpkgs", None)
        if new.get("nodes", {}).pop("nixpkgs", None) != taken or old != new:
            return False
    return True


def urgent_range(repo: Repo, plan: dict, fps: Fingerprints, env: str, start: str | None, end: str, restore: str | None) -> str:
    """'' unless every commit in start..end carries an Urgency: trailer backed
    by evidence; then 'security' or 'revert'. A revert counts only when every
    host's fingerprint at `end` equals its fingerprint at `restore`, the
    commit the environment last converged on. A commit that changes only the
    hold file, which pauses or resumes a roll and changes no host, counts for
    neither."""
    if not start or not repo.ancestor(start, end):
        return ""
    commits = repo.commits(start, end)
    if not commits or unsigned(repo, plan, commits):
        return ""
    kinds = set()
    for c in commits:
        if repo.git("diff-tree", "--no-commit-id", "--name-only", "-r", f"{c}^", c).split() == [plan["holdFile"]]:
            continue
        urgency = [u.lower() for u in trailers(repo, c).get("urgency", [])]
        if urgency == ["security"] and security_only(repo, c, plan["vulnixWhitelist"]):
            kinds.add("security")
        elif urgency == ["revert"]:
            kinds.add("revert")
        else:
            return ""
    if "revert" in kinds:
        hosts = [h for h, info in plan["hosts"].items() if info["env"] == env]
        if not restore:
            return ""
        try:
            if fps.get(end, hosts) != fps.get(restore, hosts):
                return ""
        except RuntimeError:
            return ""
        return "revert"
    return "security" if kinds else ""


class Unreachable(RuntimeError):
    """kubectl exited non-zero: the cluster's API didn't answer, or answered
    with an error, as while a single server restarts. An answer that
    doesn't parse is another error."""


def kubectl_get(context: str | None, *kinds: str) -> dict[str, list[dict]]:
    """Read-only: one `kubectl get -A -o json` per kind."""
    base = ["kubectl", "--request-timeout=60s"] + (["--context", context] if context else [])
    got = {}
    for kind in kinds:
        try:
            out = run(*base, "get", kind, "-A", "-o", "json")
        except RuntimeError as err:
            raise Unreachable(str(err)) from None
        got[kind] = json.loads(out)["items"]
    return got


def load_cluster(context: str | None) -> logic.Cluster:
    got = kubectl_get(context, "nodes", "pods", "poddisruptionbudgets", "replicasets", "deployments", "statefulsets")
    return logic.Cluster(
        nodes={n["metadata"]["name"]: n for n in got["nodes"]},
        pods=got["pods"],
        pdbs=got["poddisruptionbudgets"],
        replicasets=got["replicasets"],
        deployments=got["deployments"],
        statefulsets=got["statefulsets"],
    )


# Notices the webhook refused or never got; main fails the run on them once
# its state is saved.
NOTIFY_FAILED: list[str] = []

# Discord's Cloudflare refuses urllib's default User-Agent (Python-urllib/x.y)
# with a 403, "error code: 1010", before the request reaches the webhook.
# This is the form Discord's API documentation asks clients to send.
USER_AGENT = "DiscordBot (https://github.com/ethpandaops/nixos-modules, 1)"


# nixhost-notify's colours, by severity.
COLORS = {"critical": 15548997, "warning": 15770634, "ok": 5763719, "info": 5793266}


def discord_webhook(url: str) -> bool:
    """Whether the URL is a plain Discord webhook,
    <scheme>://<host>/api[/v<n>]/webhooks/<id>/<token>, with any query. Its
    /slack and /github forms take another body."""
    parts = urllib.parse.urlsplit(url)
    return (
        parts.scheme in ("http", "https") and bool(parts.netloc) and re.fullmatch(r"/api(/v[0-9]+)?/webhooks/[0-9]+/[A-Za-z0-9_-]+/?", parts.path) is not None
    )


def webhook() -> str:
    """The notices' webhook URL: ROLLOUT_DISCORD_WEBHOOK, or else what the
    file ROLLOUT_DISCORD_WEBHOOK_FILE names holds, as an updater task's
    credentials arrive. An unreadable file raises OSError."""
    url = os.environ.get("ROLLOUT_DISCORD_WEBHOOK")
    path = os.environ.get("ROLLOUT_DISCORD_WEBHOOK_FILE")
    if url or not path:
        return url or ""
    with open(path, encoding="utf-8") as f:
        return f.read().strip()


def updater_dry_run() -> bool:
    """Under the updater with the repository's apply off, where the pusher
    answers every write with what it would do: nothing moves, so nothing is
    news, and each run would post the same notices again."""
    return under_updater() and os.environ.get("UPDATER_APPLY") == "0"


def notify(username: str, embed: dict, apply: bool) -> None:
    """Print, and with --apply post to the webhook too (webhook()): a
    Discord embed under the username, as nixhost-notify posts, with mentions
    that never ping. main refuses a run with --apply and no webhook, and a
    URL of another form, before the run."""
    text = embed["title"] + (f": {embed['description']}" if embed.get("description") else "")
    if apply and updater_dry_run():
        print(f"(dry run, as the updater doesn't apply this repository) {text}")
        return
    print(text if apply else f"(dry run) {text}")
    url = webhook()
    if not url or not apply:
        return
    req = urllib.request.Request(
        url,
        data=json.dumps({"username": username, "allowed_mentions": {"parse": []}, "embeds": [embed]}).encode(),
        headers={"Content-Type": "application/json", "User-Agent": USER_AGENT},
    )
    try:
        urllib.request.urlopen(req, timeout=10).read()
    except urllib.error.HTTPError as err:
        # Neither error's text holds the URL, which is a secret.
        NOTIFY_FAILED.append(f"HTTP {err.code}: {err.read()[:300].decode(errors='replace')}")
    except OSError as err:
        NOTIFY_FAILED.append(str(err))


def embed_of(title: str, severity: str, description: str, fields: list[tuple[str, str]], now: int) -> dict:
    """A notice as a Discord embed, laid out as nixhost-notify's: the fields
    given, then a link to the run."""
    server = os.environ.get("GITHUB_SERVER_URL", "https://github.com")
    fields = list(fields)
    if os.environ.get("ROLLOUT_RUN_URL"):
        fields.append(("Run", f"[log]({os.environ['ROLLOUT_RUN_URL']})"))
    elif os.environ.get("GITHUB_RUN_ID") and os.environ.get("GITHUB_REPOSITORY"):
        fields.append(("Run", f"[GitHub Actions]({server}/{os.environ['GITHUB_REPOSITORY']}/actions/runs/{os.environ['GITHUB_RUN_ID']})"))
    embed = {
        "title": title[:250],
        "color": COLORS[severity],
        "fields": [{"name": n, "value": v[:1000], "inline": True} for n, v in fields if v],
        "timestamp": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now)),
    }
    if description:
        embed["description"] = description[:3900]
    return embed


def sentence(text: str) -> str:
    """A reason, which reads as a phrase in the run log, as a sentence."""
    return text[:1].upper() + text[1:]


def duration(seconds: int) -> str:
    """A duration for people: 45 min, 3 h 20 min, 2 d 5 h."""
    minutes = max(0, seconds) // 60
    if minutes < 60:
        return f"{minutes} min"
    hours, minutes = divmod(minutes, 60)
    if hours < 24:
        return f"{hours} h {minutes} min" if minutes else f"{hours} h"
    days, hours = divmod(hours, 24)
    return f"{days} d {hours} h" if hours else f"{days} d"


def views(plan: dict, cluster: logic.Cluster, hosts: list[str]) -> dict[str, logic.NodeView | None]:
    """Each host's Node, or None when the cluster has no such Node."""
    nodes = {h: plan["hosts"][h]["node"] for h in hosts}
    return {h: logic.NodeView(n, cluster.nodes[n]) if n in cluster.nodes else None for h, n in nodes.items()}


# One run


class Promoter:
    def __init__(self, args):
        self.args = args
        self.repo = Repo(args.repo, args.remote, os.environ.get("UPDATER_TASK") or None)
        # Under the updater the run's own fetch brought every branch, and
        # the task has no credential to fetch with.
        if not self.repo.task:
            self.repo.fetch()
        # A request the reader acts on (requests): its run's id, recorded in
        # the state with the action, and who asked, credited in the notice.
        self.request: dict | None = getattr(args, "request", None)
        self.plan = nix_eval(self.repo, args.plan)
        self.env = args.env
        self.source = self.plan["sourceBranch"]
        self.branch = self.plan["stateBranch"]
        self.now = int(time.time())
        self.fps = Fingerprints(self.repo, args.eval_batch)
        self.checks: dict[str, bool] = {}
        self.state = self.repo.read_state(self.branch, self.env)
        self.saved = json.dumps(self.state, sort_keys=True)
        # The environment before's, which stages this one's commits: none for
        # the first.
        order = self.plan["environmentOrder"]
        i = order.index(self.env)
        self.before = self.repo.read_state(self.branch, order[i - 1]) if i else {}
        self.hosts = [h for w in logic.waves_of(self.plan, self.env) for h in w["hosts"]]
        self.repo_name = repository()
        # A run waits on an API that doesn't answer while a host is in flight
        # (logic.plan_step). Of the actions only resume reads the cluster
        # (its new baseline), so only resume stops; approve and abandon
        # change the state alone.
        self.unreachable = ""
        self.unchecked_since = 0
        try:
            self.cluster = load_cluster(args.context)
        except Unreachable as err:
            if args.action == "resume":
                raise
            self.cluster, self.unreachable = logic.Cluster(nodes={}), str(err)
        self.nodes = views(self.plan, self.cluster, self.hosts)

    @property
    def first(self) -> bool:
        return logic.env_index(self.plan, self.env) == 0

    def log(self, message: str) -> None:
        """A line for the run's log only: what happened to one host."""
        line = f"{self.plan['fleet']} {self.env}: {message}"
        print(line if self.args.apply else f"(dry run) {line}")

    def say(self, title: str, severity: str, description: str = "", fields: list[tuple[str, str]] = ()) -> None:
        """A notice for people: posted as a Discord embed, laid out as
        nixhost-notify's, with the fields given, then the fleet, environment
        and severity, and the run."""
        all_fields = list(fields) + [("Fleet", self.plan["fleet"]), ("Environment", self.env), ("Severity", severity)]
        notify(f"{self.plan['fleet']} promoter", embed_of(title, severity, description, all_fields, self.now), self.args.apply)

    def commit(self, sha: str) -> str:
        """A commit as a link to it."""
        server = os.environ.get("GITHUB_SERVER_URL") or os.environ.get("UPDATER_GIT_URL", "").rstrip("/") or "https://github.com"
        return f"[{sha[:12]}]({server}/{self.repo_name}/commit/{sha})"

    def subject(self, sha: str) -> str:
        return self.repo.git("log", "-1", "--format=%s", sha, check=False)

    def save(self, message: str) -> None:
        if self.request:
            # In the same write as the action, so it's done once.
            done = [i for i in self.state.get("requests", []) if i != self.request["id"]] + [self.request["id"]]
            self.state["requests"] = done[-KEEP_REQUESTS:]
        self.saved = json.dumps(self.state, sort_keys=True)
        if self.args.apply:
            self.repo.write_state(self.branch, self.env, self.state, f"{self.env}: {message}")
        else:
            print(f"(dry run) state: {message}")

    def push(self, host: str, target: str) -> None:
        if not self.args.apply:
            return
        branch = self.plan["hosts"][host]["deployBranch"]
        if not self.repo.task:
            self.repo.git("push", "--quiet", self.repo.remote, f"{target}:refs/heads/{branch}")
            return
        # The pusher moves a deploy branch only with the system this host
        # built from the commit, and only from where this run read it.
        toplevel = nix_build(self.repo, f"nixosConfigurations.{host}.config.system.build.toplevel", target)
        self.repo.push_via_updater(branch, self.repo.ref(branch), target, toplevel)

    def asked(self) -> list[tuple[str, str]]:
        """Who asked for this action, for its notice: the request's actor,
        linked to its run."""
        if not self.request:
            return []
        return [("Asked by", self.request["by"])]

    def candidate(self) -> str | None:
        abandoned = set(self.state.get("abandoned", []))
        if self.first:
            head = self.repo.ref(self.source)
            newer = []
            for c in self.repo.git("rev-list", "--first-parent", "-n", "30", head).split():
                if check_passed(self.repo_name, self.plan["checkWorkflow"], c, self.checks):
                    break
                newer.append(c)
            else:
                c = None
            # The commits after the newest that passed haven't passed theirs
            # yet: for report, since this promoter first saw the oldest of
            # them, which a commit's own dates don't tell (a fast-forward
            # keeps a commit's committer date, however old).
            if newer:
                seen = self.state.get("unchecked") or {}
                # A streak longer than the commits read here keeps its start
                # while nothing in them passed.
                kept = seen.get("commit") in newer or (c is None and seen.get("commit") and self.repo.ancestor(seen["commit"], head))
                if not kept:
                    seen = {"commit": newer[-1], "since": self.now}
                self.state["unchecked"] = seen
                self.unchecked_since = seen["since"]
                self.lost_runner_notice(newer[0])
            else:
                self.state.pop("unchecked", None)
                self.state.pop("lostRunner", None)
            return None if c is None or c in abandoned else c
        if self.args.no_new_target:
            return None
        target = logic.promote_target(self.before, self.state, self.plan, self.now, self.env)
        return None if target in abandoned else target

    def held_back(self) -> str:
        """Why the commit the environment before staged last isn't taken, when
        that is because of how that environment is doing."""
        staged = self.before.get("staged", [])
        if not staged or staged[-1]["commit"] == self.state.get("convergedTarget"):
            return ""
        return logic.failing_before(self.before, staged[-1]["commit"])

    def lost_runner_notice(self, sha: str) -> None:
        """A notice, once per run attempt, when the newest source commit's
        check failed only because its runner stopped answering (lost_runner):
        no commit rolls until a person re-runs it. From the second attempt
        on, it asks for the job's memory to be checked first, as a job that
        runs its runner out of memory fails the same way every time. It only
        reads, and leaves the wait report() counts as it is; a lookup that
        fails is logged and posts nothing."""
        try:
            lost = lost_runner(self.repo_name, self.plan["checkWorkflow"], sha)
        except (RuntimeError, ValueError, KeyError, TypeError, IndexError) as err:
            self.log(f"couldn't tell whether {sha[:12]}'s check lost its runner: {err}")
            return
        key = lost and f"{lost['id']}/{lost['attempt']}"
        if not lost or self.state.get("lostRunner") == key:
            return
        self.state["lostRunner"] = key
        jobs = ", ".join(lost["jobs"])
        rerun = f"`gh run rerun {lost['id']} --failed -R {self.repo_name}`"
        if lost["attempt"] == 1:
            title = f"{sha[:12]}'s check lost its runner"
            what = (
                f"The runner of {jobs} stopped answering, and no step failed: GitHub lost the runner, "
                "or the job ran its own runner out of memory. "
                f"Until the check passes, {self.env} takes nothing newer. Re-run its failed jobs:\n{rerun}"
            )
        else:
            title = f"{sha[:12]}'s check lost its runner again"
            what = (
                f"On attempt {lost['attempt']}, the runner of {jobs} stopped answering again, and no step failed. "
                "Check the job's memory before another re-run: a job that runs its runner out of memory fails this way every time. "
                f"Until the check passes, {self.env} takes nothing newer. To re-run its failed jobs:\n{rerun}"
            )
        self.say(
            title,
            "warning",
            f"{self.subject(sha)}\n{what}",
            [("Commit", self.commit(sha)), ("Run", f"[{lost['id']}]({lost['url']})" if lost["url"] else str(lost["id"]))],
        )

    def new_roll(self, target: str, lane: list[str], why: str) -> None:
        keep = {
            k: self.state[k]
            for k in ("staged", "convergedTarget", "approved", "abandoned", "superseded", "requests", "unchecked", "lostRunner", "heldSince")
            if k in self.state
        }
        # Each host's "from" is a record for people reading rollout-state; the
        # promoter reads startedAt only to say how long the roll took.
        self.state = {**keep, "target": target, "startedAt": self.now, "baseline": logic.baseline(self.cluster), "hosts": {}, "lane": lane}
        self.say(
            f"Rolling {target[:12]} to {self.env}",
            "info",
            self.subject(target),
            [("Target", self.commit(target)), ("Why", why), ("Hosts", str(len(self.hosts)))],
        )

    def choose_target(self) -> str | None:
        current = self.state.get("target")
        if self.unreachable:
            # A new roll's baseline is read from the cluster: keep the
            # target, for a host in flight on it.
            return None if current in self.state.get("abandoned", []) else current
        candidate = self.candidate()
        if current in self.state.get("abandoned", []):
            if candidate and candidate != current and self.repo.ancestor(current, candidate):
                self.new_roll(candidate, [], f"after {current[:12]} was abandoned")
                return candidate
            return None
        if not candidate or candidate == current or (current and not self.repo.ancestor(current, candidate)):
            return current
        halted = self.state.get("halted")
        urgency = urgent_range(self.repo, self.plan, self.fps, self.env, current, candidate, self.state.get("convergedTarget")) if current else ""
        on_bad = [h for h, hs in self.state.get("hosts", {}).items() if hs.get("target") == current and hs.get("advancedAt") and not hs.get("skipped")]
        if halted:
            hs = self.state.get("hosts", {}).get(halted.get("host") or "", {})
            in_flight = hs.get("target") == current and hs.get("advancedAt") and not hs.get("settledAt")
            if in_flight or urgency == "revert":
                self.state.setdefault("superseded", []).append(current)
                self.new_roll(candidate, on_bad, f"supersedes the halt on {current[:12]}")
                return candidate
            return current
        if self.before and current in logic.given_up(self.before) and current != self.state.get("convergedTarget"):
            in_flight = any(hs.get("target") == current and hs.get("advancedAt") and not hs.get("settledAt") for hs in self.state.get("hosts", {}).values())
            if not in_flight:
                self.new_roll(candidate, on_bad, f"the environment before gave up on {current[:12]}")
                return candidate
        if logic.newer_target(candidate, self.state, bool(urgency)):
            lane = on_bad if urgency == "revert" else []
            self.new_roll(candidate, lane, f"urgent: {urgency}" if urgency and current != self.state.get("convergedTarget") else "new target")
            return candidate
        return current

    def manual(self) -> int:
        action, target = self.args.action, self.state.get("target")
        if action == "approve":
            if self.first or not self.args.commit:
                raise SystemExit("approve takes --commit and applies to a later environment")
            commit = self.repo.git("rev-parse", "--verify", f"{self.args.commit}^{{commit}}")
            self.state.setdefault("approved", []).append(commit)
            self.say(f"{commit[:12]} approved for {self.env}", "info", self.subject(commit), [("Commit", self.commit(commit))] + self.asked())
            self.save(f"approve {commit[:12]}")
            return 0
        if action == "resume":
            halted = self.state.pop("halted", None)
            if not halted:
                raise SystemExit("not halted")
            self.state["baseline"] = logic.baseline(self.cluster)
            self.state.pop("regressionSince", None)
            for h, hs in self.state.get("hosts", {}).items():
                view = self.nodes.get(h)
                hs["counts"] = view.counts if view and view.trusted else None
                hs.pop("watchSince", None)
                if hs.get("state"):
                    hs["stateSince"] = self.now
            self.say(
                f"{self.env} resumed" + (f" on {target[:12]}" if target else ""),
                "ok",
                f"It was halted at {halted.get('host') or 'the roll'}: {halted['reason']}",
                [("Target", self.commit(target) if target else "none")] + self.asked(),
            )
            self.save("resume")
            return 0
        if action == "abandon":
            if not target:
                raise SystemExit("no target to abandon")
            self.state.setdefault("abandoned", []).append(target)
            self.state.pop("halted", None)
            self.say(f"{self.env} abandoned {target[:12]}", "info", "It waits for the next eligible commit.", [("Target", self.commit(target))] + self.asked())
            self.save(f"abandon {target[:12]}")
            return 0
        raise SystemExit(f"unknown action {action}")

    def classify(self, host: str, snap: logic.Snapshot) -> str | None:
        """Fill snap.classes[host]; a reason to halt if a commit won't evaluate."""
        view = self.nodes.get(host)
        running = view.revision if view else None
        if running and not self.repo.has(running):
            running = None
        try:
            new = self.fingerprint(snap.target, host)
            old = self.fingerprint(running, host) if running else None
        except RuntimeError as err:
            return f"a commit doesn't evaluate for {host}: {err}"
        snap.classes[host] = logic.classify(self.plan, old, new)
        snap.mixed[host] = logic.mixed(self.plan, snap.classes[host], old, new)
        return None

    def change_class(self, host: str, start: str | None, end: str) -> str:
        """The class of a host's change from one commit to another, best
        effort: an unknown start, or one the host doesn't evaluate at, counts
        as a reboot (logic.classify), and an end it doesn't evaluate at as the
        most disruptive class (its own environment halts on it)."""
        if not start:
            return logic.classify(self.plan, None, {})
        try:
            new = self.fingerprint(end, host)
        except RuntimeError:
            return logic.class_names(self.plan)[-1]
        try:
            old = self.fingerprint(start, host)
        except RuntimeError:
            old = None
        return logic.classify(self.plan, old, new)

    def fingerprint(self, rev: str, host: str) -> dict:
        """One host's fingerprint at a commit, evaluated with the rest of the
        environment's hosts, --eval-batch at a time; alone if that fails, to
        name the host."""
        env = self.plan["hosts"][host]["env"]
        batch = [h for h, info in self.plan["hosts"].items() if info["env"] == env]
        try:
            return self.fps.get(rev, batch)[host]
        except RuntimeError:
            return self.fps.get(rev, [host])[host]

    def evaluates(self, host: str, rev: str) -> bool:
        try:
            self.fingerprint(rev, host)
        except RuntimeError:
            return False
        return True

    def provenance(self, host: str, snap: logic.Snapshot) -> str:
        branch, target = snap.refs[host], snap.target
        if not self.repo.ancestor(target, self.repo.ref(self.source)):
            return f"{target[:12]} isn't on {self.source}"
        if not self.repo.ancestor(branch, target):
            return f"{target[:12]} isn't a fast-forward of {branch[:12]}"
        if not check_passed(self.repo_name, self.plan["checkWorkflow"], target, self.checks):
            return f"check didn't pass on {target[:12]}"
        bad = unsigned(self.repo, self.plan, self.repo.commits(branch, target))
        if bad:  # only when the fleet's hosts set allowedSignersFile or gpgPublicKeyFiles
            return f"not signed by an allowed key: {', '.join(c[:12] for c in bad[:5])}"
        return ""

    def converge(self, target: str, snap: logic.Snapshot) -> None:
        """Record that every host runs the target; for any environment that
        has one after it, stage the commit for the next one, with the worst
        class it brings to this or any later environment.

        The next one needs a person's approval for a change this one didn't
        try. Both sides are compared from the commit this environment
        converged on before, where the later host is on that one or an
        earlier one: what a commit in between brings was judged when it was
        staged, so a kernel both already saw then doesn't hide a change only
        the later host gets now. Otherwise from the commit the later host is
        on. A host of this environment that doesn't evaluate there shows
        nothing."""
        mine = logic.worst(self.plan, [hs.get("class", "reboot") for hs in self.state["hosts"].values() if hs.get("target") == target])
        before = self.state.get("convergedTarget")
        self.state["convergedTarget"] = target
        order = self.plan["environmentOrder"]
        later = set(order[logic.env_index(self.plan, self.env) + 1 :])
        if not later:
            self.say(f"{self.env} converged on {target[:12]}", "ok", self.subject(target), self.roll_fields(target, mine))
            return
        classes, untried, seen = [], [], [mine]
        for h in (h for h, info in self.plan["hosts"].items() if info["env"] in later):
            # A later host whose branch already has the target never moves to it.
            ref = self.repo.ref(self.plan["hosts"][h]["deployBranch"])
            if ref and not self.repo.ancestor(target, ref):
                classes.append(self.change_class(h, ref, target))
                start = before if before and self.repo.ancestor(ref, before) else ref
                untried.append(self.change_class(h, start, target))
                seen += [self.change_class(m, start, target) for m in self.hosts if self.evaluates(m, start)]
        theirs = logic.worst(self.plan, untried)
        entry = {"commit": target, "at": self.now, "class": logic.worst(self.plan, [mine, *classes]), "urgent": snap.urgent}
        if logic.rank(self.plan, theirs) > logic.rank(self.plan, logic.worst(self.plan, seen)):
            entry["needsApproval"] = True
        self.state.setdefault("staged", []).append(entry)
        nxt = order[logic.env_index(self.plan, self.env) + 1]
        # approveEvery isn't recorded as needsApproval: promote_target reads
        # it from the plan, so turning it on covers commits already staged.
        if entry.get("needsApproval") or nxt in self.plan["approveEvery"]:
            if self.repo.task:
                run_it = f"asks for `{nxt} approve {target}` with the request workflow"
            else:
                run_it = f"runs the promote workflow with action `approve` and commit `{target[:12]}`"
            if entry.get("needsApproval"):
                why = f"It changes {nxt} more than {self.env} ({theirs}), so {nxt} takes it only once a person {run_it}."
            else:
                why = f"{nxt} takes a commit only once a person approves it (approveEvery): it takes this one once a person {run_it}."
            self.say(
                f"{self.env} converged on {target[:12]}; {nxt} needs approval",
                "warning",
                f"{why}\n{self.subject(target)}",
                self.roll_fields(target, mine),
            )
        else:
            self.say(f"{self.env} converged on {target[:12]}", "ok", self.subject(target), self.roll_fields(target, mine))

    def roll_fields(self, target: str, cls: str) -> list[tuple[str, str]]:
        """The converged roll's commit, hosts and duration."""
        mine = [hs for hs in self.state["hosts"].values() if hs.get("target") == target]
        moved = sum(1 for hs in mine if not hs.get("skipped") and not hs.get("outside"))
        unchanged = sum(1 for hs in mine if hs.get("skipped"))
        outside = len(mine) - moved - unchanged
        took = self.now - self.state["startedAt"] if self.state.get("startedAt") else None
        return [
            ("Target", self.commit(target)),
            ("Hosts", f"{moved} moved, {unchanged} unchanged" + (f", {outside} moved outside the promoter" if outside else "")),
            ("Class", cls),
            ("Took", duration(took) if took is not None else ""),
        ]

    def wait(self, action: logic.Action) -> None:
        """Record a wait; post a notice when the same wait lasts long, and
        again every `repost` minutes while it lasts."""
        key = f"{action.host or ''}: {action.reason.split(':')[0]}"
        wait = self.state.get("wait") or {}
        if wait.get("key") != key:
            self.state["wait"] = wait = {"key": key, "since": self.now}
        budgets = self.plan["budgets"]
        if not wait.get("notified"):
            due = wait["since"] + 60 * budgets["waitNotice"]
        else:  # a record from before notifiedAt counts from the wait's start
            due = wait.get("notifiedAt", wait["since"]) + 60 * budgets["repost"]
        if self.now >= due:
            wait.update({"notified": True, "notifiedAt": self.now})
            target = self.state.get("target") or ""
            self.say(
                f"{action.host or self.env} waiting for {duration(self.now - wait['since'])}",
                "warning",
                sentence(action.reason),
                [("Host", action.host or ""), ("Target", self.commit(target) if target else "")],
            )

    def halt(self, action: logic.Action, target: str) -> None:
        """Record a halt and post it; post it again every `repost` minutes
        until a person resumes or abandons, as one post is easy to miss."""
        halted = self.state.get("halted")
        again = bool(halted)
        if not halted:
            halted = self.state["halted"] = {"reason": action.reason, "host": action.host, "state": action.data.get("state", ""), "at": self.now}
        elif self.now < halted.get("postedAt", halted.get("at", 0)) + 60 * self.plan["budgets"]["repost"]:
            return
        halted["postedAt"] = self.now
        rolled_back = "rolled back" in halted["reason"]
        if self.repo.task:
            how = f"Fix it, then ask for `{self.env} resume` with the request workflow, or `{self.env} abandon` to drop {target[:12]}."
        else:
            how = f"Fix it, then run the promote workflow with action `resume`, or `abandon` to drop {target[:12]}."
        self.say(
            f"{self.env} {'still halted' if again else 'halted'}: {halted.get('host') or 'the roll'} " + ("rolled back" if rolled_back else "needs a person"),
            "critical",
            (f"Halted for {duration(self.now - halted.get('at', self.now))}. " if again else "") + f"{sentence(halted['reason'])}.\n{how}",
            [("Host", halted.get("host") or ""), ("Target", self.commit(target)), ("State", halted.get("state", ""))],
        )

    def report(self, action: logic.Action | None) -> None:
        """For the updater task's metrics, what the roll waits on that no
        budget or soak ends: since when the source branch's newest commits
        have gone without a passed check (the first environment), the host
        its blockers keep from moving has been blocked, or the next commit
        has waited for a person's approval (waiting_since), and since when
        the hold file has held the roll (held_since); 0 for each that
        doesn't wait. A soak, a bake, a promotion window or a state a budget
        bounds (which halts once spent) is no such wait."""
        waiting, held = [self.unchecked_since], 0
        if action and action.kind == "wait" and action.data.get("held"):
            # Its own record, not the wait's, which outlives a hold lifted
            # while nothing moved.
            held = self.state.setdefault("heldSince", self.now)
        else:
            self.state.pop("heldSince", None)
        if action and action.kind == "wait" and action.data.get("blocked"):
            waiting.append(self.state["hosts"][action.host]["blockedSince"])
        elif not self.first and (action is None or action.kind == "done"):
            waiting.append(logic.approval_wait(self.before, self.state, self.plan, self.now, self.env))
        report_since("waiting_since", min((t for t in waiting if t), default=0))
        report_since("held_since", held)

    def fail(self, reason: str) -> int:
        """The run can't go on: an error in its log, and a failed run, which
        an alarm on the last successful one sees. Nothing moved."""
        print(f"::error::{self.plan['fleet']} {self.env}: {sentence(reason)}", file=sys.stderr)
        return 1

    def step(self) -> int:
        if self.args.action != "run":
            return self.manual()
        refs = {h: self.repo.ref(self.plan["hosts"][h]["deployBranch"]) for h in self.hosts}
        # A host without a deploy branch doesn't run NixOS yet, unless the
        # plan says it's installed (lib.mkFleet's host.json; `fleet install`
        # pushes the branch first): then its branch is gone, or the token
        # can't read it, and converging without it would stage a commit it
        # never ran. A host the plan can't tell about (installed null) may
        # not be migrated yet; when none of those has its branch either,
        # it's the wrong remote or a token that can't read them. A host that
        # isn't installed yet has none, and a fleet's scheduled run covers
        # its environments whose hosts all wait to be: those roll nothing.
        hosts = self.plan["hosts"]
        lost = [h for h in self.hosts if hosts[h].get("installed") is True and not refs[h]]
        if lost:
            return self.fail(
                f"{', '.join(lost)} {'is' if len(lost) == 1 else 'are'} installed but {self.repo.remote} has no "
                f"{', '.join(hosts[h]['deployBranch'] for h in lost)}: check the remote, and that the token can read them"
            )
        installed = [h for h in self.hosts if hosts[h].get("installed") is not False]
        if not installed:
            # Nothing to roll, and no target to choose: one chosen now would be
            # older than the commit `fleet install` puts on each host's
            # branch, and halt the first real roll as no fast-forward of it.
            # An environment the plan lists no host for is the same.
            if self.hosts:
                print(f"{self.env}: none of {self.env}'s hosts is installed yet, so nothing rolls")
            else:
                print(f"{self.env}: the plan lists no host for {self.env}, so nothing rolls")
            return 0
        if installed and not any(refs[h] for h in installed):
            branches = ", ".join(hosts[h]["deployBranch"] for h in installed[:3]) + (", …" if len(installed) > 3 else "")
            return self.fail(
                f"none of {self.env}'s installed hosts in the plan has its deploy branch on {self.repo.remote} ({branches}): "
                "check the remote, and that the token can read them"
            )
        if not (self.plan.get("allowedSigners") or self.plan.get("gpgPublicKeys")):
            print(f"{self.env}: the hosts set no allowedSignersFile or gpgPublicKeyFiles, so commits aren't checked for signatures")
        if self.unreachable:
            print(f"{self.env}: the cluster API doesn't answer: {self.unreachable}")
        target = self.choose_target()
        if not target:
            if self.unreachable:
                return self.fail("the cluster API doesn't answer and no host is in flight, so nothing moves")
            print(f"{self.env}: nothing to roll" + (f", as {why}" if (why := self.held_back()) else ""))
            try:
                self.report(None)
            finally:
                if json.dumps(self.state, sort_keys=True) != self.saved:
                    self.save("nothing to roll")
            return 0
        lane = set(self.state.get("lane", []))
        start = self.state.get("convergedTarget")
        waits = self.args.hold or logic.failing_before(self.before, target)
        if self.args.no_new_target and not any(hs.get("target") == target and hs.get("advancedAt") for hs in self.state.get("hosts", {}).values()):
            waits = waits or "the run of the environment before failed, and this roll has moved no host yet"
        snap = logic.Snapshot(
            env=self.env,
            plan=self.plan,
            target=target,
            state=self.state,
            now=self.now,
            refs=refs,
            nodes=self.nodes,
            cluster=self.cluster,
            past={h for h, ref in refs.items() if ref and ref != target and self.repo.ancestor(target, ref)},
            held=self.repo.file(self.repo.ref(self.source), self.plan["holdFile"]) is not None,
            waits=waits,
            testing=self.repo.branches(logic.TESTING_BRANCHES),
            urgent=bool(start and start != target and urgent_range(self.repo, self.plan, self.fps, self.env, start, target, start)),
            lane=lane,
            unreachable=bool(self.unreachable),
        )
        for h, hs in self.state.get("hosts", {}).items():
            view = self.nodes.get(h)
            if hs.get("target") == target and hs.get("counts") is None and view and view.trusted:
                hs["counts"] = view.counts
        # max_steps counts the steps that act: a run's skips, moves, settles
        # and the wait or halt it ends on. A need only fills a fact the next
        # step reads (a host's class or provenance, once each), so it doesn't
        # count: 60 steps skip 60 hosts, not 20.
        action, status, steps = logic.Action("done"), 0, 0
        while steps < self.args.max_steps:
            action = logic.plan_step(snap)
            print(f"{self.env}: {action.kind} {action.host or ''} {action.reason}".rstrip())
            hs = self.state["hosts"].setdefault(action.host, {}) if action.host else {}
            if action.kind == "need":
                need = action.data["need"]
                if need == "class":
                    error = self.classify(action.host, snap)
                    if error:
                        action = logic.Action("halt", action.host, error)
                    else:
                        # Classifying can take minutes, so decide on what the hosts report now.
                        self.cluster.nodes = {n["metadata"]["name"]: n for n in kubectl_get(self.args.context, "nodes")["nodes"]}
                        self.nodes.update(views(self.plan, self.cluster, self.hosts))
                        # Judge those reports against now, not the run's start.
                        self.now = snap.now = int(time.time())
                        continue
                elif need == "provenance":
                    snap.provenance[action.host] = self.provenance(action.host, snap)
                    continue
            steps += 1
            if action.kind == "push":
                self.push(action.host, target)
                refs[action.host] = target
                continue
            if action.kind in ("advance", "skip"):
                view = self.nodes.get(action.host)
                trusted = bool(view and view.trusted)
                hs.clear()
                hs.update(
                    {
                        "target": target,
                        "class": action.reason if action.kind == "advance" else "none",
                        "intent": True,
                        "advancedAt": self.now,
                        "from": view.revision if trusted else None,
                        "counts": view.counts if trusted else None,
                        "bootId": view.boot_id if view else None,
                        "workloads": action.data.get("workloads", []),
                        "state": "deploy",
                        "stateSince": self.now,
                    }
                )
                if action.kind == "skip":
                    hs.update({"skipped": True, "settledAt": self.now})
                self.state.pop("wait", None)
                self.save(f"move {action.host} to {target[:12]}")
                self.push(action.host, target)
                refs[action.host] = target
                if action.kind == "skip":
                    self.log(f"{action.host} skipped: its system doesn't change at {target[:12]}")
                    continue
                self.log(f"moved {action.host} to {target[:12]} ({action.reason}), from {(hs['from'] or 'unknown')[:12]}")
                # A class the plan batches: the next host may join it now.
                if logic.batch_limit(self.plan, [action.reason]) > 1:
                    continue
                break
            if action.kind == "defer":
                first = not (hs.get("deferred") and hs.get("target") == target)
                hs.update({"target": target, "deferred": True})
                self.log(f"{action.host} deferred: {action.reason}")
                # An alarm is something on the host a person has to fix; a
                # host that isn't ready yet usually gets there by itself, and
                # if it doesn't, the wait notice says so.
                if first and "alarms:" in action.reason:
                    self.say(f"{action.host} deferred", "warning", sentence(action.reason), [("Host", action.host), ("Target", self.commit(target))])
                continue
            if action.kind == "adopt":
                # Moved outside the promoter: watched from now as a host it
                # moved, on its branch's commit, with the class of the change
                # from what the environment last converged on.
                view = self.nodes.get(action.host)
                trusted = bool(view and view.trusted)
                branch = action.data["branch"]
                hs.clear()
                hs.update(
                    {
                        "target": target,
                        "branch": branch,
                        "outside": True,
                        "class": self.change_class(action.host, self.state.get("convergedTarget"), branch),
                        "advancedAt": self.now,
                        "counts": view.counts if trusted else None,
                        "bootId": view.boot_id if view else None,
                        "workloads": action.data["workloads"],
                    }
                )
                hs.update({"settledAt": self.now} if action.data["settled"] else {"state": "deploy", "stateSince": self.now})
                past = f", past the target {target[:12]}" if branch != target else ""
                done = "already settled" if action.data["settled"] else "watched until it settles"
                self.log(f"{action.host} was moved outside the promoter to {branch[:12]}{past} ({hs['class']}): {done}")
                continue
            if action.kind == "settle":
                hs["settledAt"] = self.now
                hs.pop("state", None)
                self.log(f"{action.host} settled on {hs.get('branch', target)[:12]}, {duration(self.now - hs['advancedAt'])} after it moved")
                continue
            if action.kind == "converge":
                self.converge(target, snap)
                break
            if action.kind == "halt":
                self.halt(action, target)
                break
            if action.kind == "fail":
                status = self.fail(action.reason)
                break
            if action.kind == "wait":
                if "state" in action.data and action.host:
                    hs["state"], hs["stateSince"] = action.data["state"], action.data["stateSince"]
                for h, flight in action.data.get("flight", {}).items():
                    self.state["hosts"][h].update(flight)
                if "watchSince" in action.data:
                    hs["watchSince"] = action.data["watchSince"]
                if "regressionSince" in action.data:
                    self.state["regressionSince"] = action.data["regressionSince"]
                else:
                    self.state.pop("regressionSince", None)
                if action.data.get("blocked"):
                    # Until the host moves (which clears its record) or a
                    # new roll starts, whichever blockers it has.
                    hs.setdefault("blockedSince", self.now)
                self.wait(action)
                break
            break  # done
        # The state is saved even when reporting fails, which then fails the run.
        try:
            self.report(action)
        finally:
            if json.dumps(self.state, sort_keys=True) != self.saved:
                self.save(f"{action.kind} {action.host or ''}".strip())
        return 1 if self.state.get("halted") else status


def gate(args) -> int:
    """Read-only: what blocks moving one node now (pre), or why it isn't back
    on a commit and settled (post), for a person or a script moving a node by
    hand, such as a fleet's migration onto NixOS. post checks what the
    promoter does before it settles a host: first the host itself, then its
    pods and the workloads with a pod on it, which pre required ready."""
    cluster = load_cluster(args.context)
    if args.node not in cluster.nodes:
        print(f"no Node {args.node}")
        return 1
    if args.phase == "pre":
        problems = logic.pdb_blockers(args.node, cluster) + [f"not ready: {w}" for w in logic.workloads_not_ready_on(args.node, cluster)]
    else:
        if not args.target:
            raise SystemExit("post needs --target")
        problems = logic.host_problems(logic.NodeView(args.node, cluster.nodes[args.node]), args.target, 0)
        if not problems:
            problems = logic.unsettled(args.node, cluster, cluster.workloads_on(args.node))
    for p in problems:
        print(p)
    if not problems:
        print(f"{args.node}: {args.phase} gates pass")
    return 1 if problems else 0


# Requests

# The reader's own record on the state branch, of the requests it refused,
# kept as an environment's state is (_requests.json): no environment's name
# starts with _.
REQUESTS = "_requests"
# The run ids each record keeps.
KEEP_REQUESTS = 200


def code(text: str, limit: int = 100) -> str:
    """Text a person typed, as inline code in a notice."""
    return "`" + text.replace("`", "'")[:limit] + "`"


def parse_request(title: str, plan: dict) -> tuple[dict | None, str]:
    """A run-name as a request, strictly: `<environment> resume`,
    `<environment> abandon` or `<environment> approve <full commit id>`, one
    space apart and nothing else; or why it isn't one."""
    parts = title.split(" ")
    if len(parts) < 2 or parts[1] not in ("resume", "abandon", "approve") or len(parts) != (3 if parts[1] == "approve" else 2):
        return None, f"the run-name {code(title)} isn't `<environment> resume`, `<environment> abandon` or `<environment> approve <full commit id>`"
    env, action = parts[0], parts[1]
    if env not in plan["environmentOrder"]:
        return None, f"the plan has no environment {code(env)} (it has {', '.join(plan['environmentOrder'])})"
    if action != "approve":
        return {"env": env, "action": action, "commit": None}, ""
    if logic.env_index(plan, env) == 0:
        return None, f"approve is for an environment after the first, and {env} is the first"
    if not re.fullmatch(r"[0-9a-f]{40}", parts[2]):
        return None, f"approve takes a commit's full 40-character id, not {code(parts[2], 50)}"
    return {"env": env, "action": action, "commit": parts[2]}, ""


def read_requesters(path: str) -> set[str]:
    """The logins that may ask, lowercased (GitHub's logins ignore case):
    one per line; # starts a comment."""
    logins = set()
    with open(path, encoding="utf-8") as f:
        for n, line in enumerate(f, 1):
            login = line.split("#", 1)[0].strip()
            if not login:
                continue
            if not re.fullmatch(r"[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?", login):
                raise SystemExit(f"{path}:{n}: {login!r} isn't a GitHub login")
            logins.add(login.lower())
    return logins


def request_runs(repo_name: str, workflow: str, branch: str, since: int) -> list[dict]:
    """The workflow's runs dispatched on the branch since then, as GitHub
    lists them (up to 1000), oldest first."""
    query = urllib.parse.urlencode(
        {"event": "workflow_dispatch", "branch": branch, "created": ">=" + time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(since)), "per_page": 100}
    )
    runs = []
    for page in range(1, 11):
        out = gh("api", f"repos/{repo_name}/actions/workflows/{workflow}/runs?{query}&page={page}")
        try:
            batch = json.loads(out)["workflow_runs"]
        except (ValueError, KeyError, TypeError):
            batch = None
        if not isinstance(batch, list):
            raise RuntimeError(f"gh's answer for {workflow}'s runs has no list of runs: {out[:200]!r}")
        runs += [r for r in batch if isinstance(r, dict) and isinstance(r.get("id"), int)]
        if len(batch) < 100:
            break
    return sorted(runs, key=lambda r: (logic.parse_time(r.get("created_at")), r["id"]))


class Reader:
    """One pass over the request workflow's runs (host-promote requests)."""

    def __init__(self, args):
        self.args = args
        self.logins = read_requesters(args.requesters)
        self.repo = Repo(args.repo, args.remote, os.environ.get("UPDATER_TASK") or None)
        if not self.repo.task:
            self.repo.fetch()
        self.plan = nix_eval(self.repo, args.plan)
        self.name = repository()
        self.default = (os.environ.get("UPDATER_DEFAULT_BRANCH") if self.repo.task else None) or gh(
            "api", f"repos/{self.name}", "--jq", ".default_branch"
        ).strip()
        self.now = int(time.time())
        branch = self.plan["stateBranch"]
        self.done: set[int] = set()
        for env in self.plan["environmentOrder"]:
            self.done.update(self.repo.read_state(branch, env).get("requests", []))
        self.record = self.repo.read_state(branch, REQUESTS)
        self.done.update(self.record.get("refused", []))
        # [ENV=]CONTEXT: one environment's kubectl context, or every one's.
        self.contexts = dict(("", c) if "=" not in c else c.split("=", 1) for c in args.context)

    def pass_(self) -> int:
        since = self.now - int(self.args.max_age_hours * 3600)
        paths = {f".github/workflows/{self.args.workflow}{at}" for at in ("", f"@{self.default}", f"@refs/heads/{self.default}")}
        for r in request_runs(self.name, self.args.workflow, self.default, since):
            # Anything else, or older, isn't a request: no notice, no record.
            if r.get("event") != "workflow_dispatch" or r.get("head_branch") != self.default or r.get("path") not in paths:
                continue
            if logic.parse_time(r.get("created_at")) <= since or r["id"] in self.done:
                continue
            if not self.handle(r):
                return 1
        return 0

    def handle(self, r: dict) -> bool:
        """Act on the run or refuse it; False when its refusal didn't post,
        which stops the pass with the run unrecorded, to post next time."""
        title = r.get("display_title") or ""
        actor = (r.get("actor") or {}).get("login") or ""
        trigger = (r.get("triggering_actor") or {}).get("login") or ""
        who = (actor or "nobody") + (f", run by {trigger}" if trigger and trigger.lower() != actor.lower() else "")
        by = f"[{who}]({r['html_url']})" if str(r.get("html_url", "")).startswith("https://") else who
        unlisted = [w or "nobody" for w in dict.fromkeys([actor, trigger]) if not w or w.lower() not in self.logins]
        if unlisted:
            request, reason = None, f"the requesters file doesn't list {' or '.join(unlisted)}"
        else:
            request, reason = parse_request(title, self.plan)
        if request and request["commit"] and not self.repo.has(request["commit"]):
            request, reason = None, f"the repository has no commit {request['commit']}"
        if request:
            print(f"request {r['id']} by {who}: {title}")
            env = request["env"]
            args = argparse.Namespace(
                env=env,
                action=request["action"],
                commit=request["commit"],
                context=self.contexts.get(env, self.contexts.get("")),
                repo=self.args.repo,
                remote=self.args.remote,
                plan=self.args.plan,
                apply=self.args.apply,
                max_steps=0,
                no_new_target=False,
                hold="",
                eval_batch=10,
                request={"id": r["id"], "by": by},
            )
            try:
                Promoter(args).step()
                return True
            except SystemExit as err:  # not halted, no target to abandon
                reason = f"{request['action']} on {env}: {err}"
            except Unreachable as err:  # resume's baseline is the cluster's
                reason = f"{request['action']} on {env}: the cluster API doesn't answer ({err}), and resume reads its new baseline from it. Ask again once it answers"
        print(f"request {r['id']} by {who} refused: {reason}")
        failed = len(NOTIFY_FAILED)
        embed = embed_of(
            f"Request refused: {title[:100]}",
            "warning",
            f"{sentence(reason)}.",
            [("Asked by", by), ("Request", code(title, 200)), ("Fleet", self.plan["fleet"]), ("Severity", "warning")],
            self.now,
        )
        notify(f"{self.plan['fleet']} promoter", embed, self.args.apply)
        if len(NOTIFY_FAILED) > failed:
            return False
        self.record["refused"] = ([i for i in self.record.get("refused", []) if i != r["id"]] + [r["id"]])[-KEEP_REQUESTS:]
        if self.args.apply:
            self.repo.write_state(self.plan["stateBranch"], REQUESTS, self.record, f"requests: refuse {r['id']}")
        else:
            print(f"(dry run) state: refuse {r['id']}")
        return True


def webhook_refused(apply: bool) -> bool:
    """Whether the notices' webhook stops the run before it reads anything:
    none with --apply, unless the updater doesn't apply the repository
    (updater_dry_run: nothing is posted), or one that isn't a plain Discord
    webhook URL."""
    try:
        url = webhook()
    except OSError as err:
        print(f"::error::ROLLOUT_DISCORD_WEBHOOK_FILE can't be read ({err.strerror}), so notices would be lost. Nothing ran.", file=sys.stderr)
        return True
    if apply and not url and not updater_dry_run():
        print(
            "::error::No discord-webhook (the fleet's CI_WEBHOOK, or ROLLOUT_DISCORD_WEBHOOK_FILE): a run that moves hosts posts what it "
            "does, and this one's notices would reach nobody. Nothing ran.",
            file=sys.stderr,
        )
        return True
    if url and not discord_webhook(url):
        print(
            "::error::discord-webhook isn't a plain Discord webhook URL (https://discord.com/api/webhooks/<id>/<token>, without /slack), "
            "so its notices would be lost. Nothing ran.",
            file=sys.stderr,
        )
        return True
    return False


def notices_failed(status: int) -> int:
    for err in NOTIFY_FAILED:
        print(f"::error::A notice didn't post to the webhook (discord-webhook), so nobody saw it: {err}", file=sys.stderr)
    return status or (1 if NOTIFY_FAILED else 0)


def main() -> int:
    if len(sys.argv) > 1 and sys.argv[1] == "gate":
        ap = argparse.ArgumentParser(prog="host-promote gate")
        ap.add_argument("phase", choices=["pre", "post"])
        ap.add_argument("--node", required=True)
        ap.add_argument("--context")
        ap.add_argument("--target")
        return gate(ap.parse_args(sys.argv[2:]))
    if len(sys.argv) > 1 and sys.argv[1] == "requests":
        ap = argparse.ArgumentParser(
            prog="host-promote requests", description="Act on the resume, abandon and approve requests made with the request workflow."
        )
        ap.add_argument("--workflow", default="request.yaml", help="the request workflow's file name, in .github/workflows on the default branch")
        ap.add_argument("--requesters", required=True, help="the GitHub logins that may ask, one per line (# comments), from outside the fleet repository")
        ap.add_argument("--max-age-hours", type=float, default=24, help="act only on runs dispatched less than this long ago")
        ap.add_argument("--context", action="append", default=[], help="[ENV=]CONTEXT: the kubectl context for one environment's actions, or every one's")
        ap.add_argument("--repo", default=".")
        ap.add_argument("--remote", default="origin")
        ap.add_argument("--plan", default="rolloutPlan", help="the flake attribute holding the plan")
        ap.add_argument("--apply", action="store_true", help="act and record; without it, only print")
        args = ap.parse_args(sys.argv[2:])
        if not re.fullmatch(r"[A-Za-z0-9._-]+\.ya?ml", args.workflow):
            ap.error("--workflow takes a workflow's file name, such as request.yaml")
        if not args.max_age_hours > 0:
            ap.error("--max-age-hours takes a positive number")
        if webhook_refused(args.apply):
            return 1
        return notices_failed(Reader(args).pass_())
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--env", required=True)
    ap.add_argument("--action", default="run", choices=["run", "resume", "abandon", "approve"])
    ap.add_argument("--commit", help="approve: the commit a later environment may take")
    ap.add_argument("--context", help="kubectl context, read-only")
    ap.add_argument("--repo", default=".")
    ap.add_argument("--remote", default="origin")
    ap.add_argument("--plan", default="rolloutPlan", help="the flake attribute holding the plan")
    ap.add_argument("--apply", action="store_true", help="push branches and state; without it, only print")
    ap.add_argument("--max-steps", type=int, default=60)
    ap.add_argument(
        "--no-new-target",
        action="store_true",
        help="a later environment takes no other commit, and starts moving hosts to none, for a caller whose run of the environment before just failed",
    )
    ap.add_argument(
        "--hold",
        default="",
        metavar="REASON",
        help="move no host in this run, for a caller that knows why not now, such as another cluster this one depends on restarting; hosts in flight stay watched",
    )
    ap.add_argument("--eval-batch", type=int, default=10, help="hosts' fingerprints per nix eval, which holds them all until it exits")
    args = ap.parse_args()
    if args.eval_batch < 1:
        ap.error("--eval-batch takes 1 or more")
    if webhook_refused(args.apply):
        return 1
    return notices_failed(Promoter(args).step())


if __name__ == "__main__":
    sys.exit(main())
