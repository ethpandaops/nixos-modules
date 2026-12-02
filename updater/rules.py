"""The pusher's rules: whether one requested ref update may reach the remote.

Each rule reads a local git repository that has every object involved (the
pusher's mirror of the remote, fetched for the request, with the request's
bundle unpacked into it) and the task's policy, and returns the reasons it
refuses the update: an empty list allows it. pusher.py gathers the facts
these can't (the remote's refs, read with git ls-remote; whether a store path
is valid on the host) and passes them in, so test_rules.py checks every rule
against real temporary repositories, without a remote or a Nix store.

A policy is one task's entry of the pusher's configuration:
  refs   the ref patterns the task may update (an exact refs/heads/x, or a
         prefix ending in /*), each with its class, as the module worked it
         out from the task's settings:
           default   the default branch: fast-forwards, paths checked
           proposal  under the proposal prefix: may be created,
                     force-updated and deleted, paths checked
           deploy    a branch hosts apply: fast-forwards only to a commit
                     already on the default branch that this host built
           state     a branch no host applies: fast-forwards, paths free
         Every class but deploy keeps the flake.lock rule. A ref in none of
         them, or matching patterns of two, is refused: nothing says what
         it may take.
  paths  globs every changed path must match, for the default branch and
         proposals: * within a path segment, ** across segments, ? one
         character, anchored at the repository root
"""

from __future__ import annotations

import json
import re
import subprocess
from dataclasses import dataclass
from typing import Callable

ZERO = "0" * 40
SHA = re.compile(r"[0-9a-f]{40}")
# A top-level store path: no subpath, nothing that reads as an option.
STORE_PATH = re.compile(r"/nix/store/[0-9a-df-np-sv-z]{32}-[A-Za-z0-9+._?=-]+")
# What a bump may change in a lock node's locked and original attributes.
# Every other field says where the input comes from (type, owner, repo, url,
# path, host, dir and whatever else a fetcher records), and stays.
BUMP_FIELDS = frozenset(("rev", "narHash", "lastModified", "revCount", "ref"))


@dataclass(frozen=True)
class Update:
    ref: str
    old: str
    new: str
    toplevel: str | None = None
    delete: bool = False


def parse_update(data) -> tuple[Update | None, list[str]]:
    """An update from a request, or why it's malformed."""
    if not isinstance(data, dict):
        return None, ["an update isn't an object"]
    ref, old, new = data.get("ref"), data.get("old", ZERO), data.get("new", ZERO)
    toplevel, delete = data.get("toplevel"), data.get("delete", False)
    problems = []
    if not isinstance(ref, str) or not ref:
        problems.append("an update has no ref")
    for name, value in (("old", old), ("new", new)):
        if not isinstance(value, str) or not SHA.fullmatch(value):
            problems.append(f"{ref}: {name} isn't a full commit id")
    if toplevel is not None and not isinstance(toplevel, str):
        problems.append(f"{ref}: toplevel isn't a string")
    if not isinstance(delete, bool):
        problems.append(f"{ref}: delete isn't a boolean")
    elif delete and new != ZERO:
        problems.append(f"{ref}: a deletion has a new commit")
    elif not delete and new == ZERO:
        problems.append(f"{ref}: no new commit (set delete to delete it)")
    if problems:
        return None, problems
    return Update(ref, old, new, toplevel, delete), []


class Git:
    """Read-only questions about a local repository."""

    def __init__(self, path: str):
        self.path = path

    def run(self, *args: str) -> subprocess.CompletedProcess:
        return subprocess.run(["git", "-C", self.path, *args], capture_output=True, text=True)

    def has_commit(self, sha: str) -> bool:
        return self.run("cat-file", "-e", f"{sha}^{{commit}}").returncode == 0

    def is_ancestor(self, old: str, new: str) -> bool:
        """Whether old is new or one of its ancestors."""
        return self.run("merge-base", "--is-ancestor", old, new).returncode == 0

    def merge_base(self, a: str, b: str) -> str | None:
        out = self.run("merge-base", a, b)
        return out.stdout.strip() if out.returncode == 0 else None

    def changed(self, base: str, new: str) -> list[str]:
        """Every path that differs between two commits. Without rename
        detection, a renamed file counts at both its old and new path."""
        out = self.run("diff", "--name-only", "-z", "--no-renames", base, new)
        if out.returncode != 0:
            raise RuntimeError(f"git diff {base[:12]} {new[:12]}: {out.stderr.strip()}")
        return [p for p in out.stdout.split("\0") if p]

    def show(self, rev: str, path: str) -> str | None:
        out = self.run("show", f"{rev}:{path}")
        return out.stdout if out.returncode == 0 else None

    def valid_ref_name(self, ref: str) -> bool:
        return subprocess.run(["git", "check-ref-format", ref], capture_output=True).returncode == 0


def ref_matches(ref: str, pattern: str) -> bool:
    if pattern.endswith("/*"):
        return ref.startswith(pattern[:-1]) and len(ref) > len(pattern) - 1
    return ref == pattern


def glob_regex(pattern: str) -> re.Pattern:
    out, i = [], 0
    while i < len(pattern):
        if pattern.startswith("**/", i):
            out.append("(?:.*/)?")
            i += 3
        elif pattern.startswith("**", i):
            out.append(".*")
            i += 2
        elif pattern[i] == "*":
            out.append("[^/]*")
            i += 1
        elif pattern[i] == "?":
            out.append("[^/]")
            i += 1
        else:
            out.append(re.escape(pattern[i]))
            i += 1
    return re.compile("".join(out), re.DOTALL)


def path_matches(path: str, patterns: list[str]) -> bool:
    return any(glob_regex(p).fullmatch(path) for p in patterns)


CLASSES = ("default", "proposal", "deploy", "state")


def ref_classes(ref: str, policy: dict) -> list:
    """The classes of the task's refs patterns the ref matches."""
    return sorted({str(c) for p, c in policy["refs"].items() if ref_matches(ref, p)})


def ref_class(ref: str, policy: dict) -> str | None:
    """The ref's class, or None when it has no single known one."""
    classes = ref_classes(ref, policy)
    return classes[0] if len(classes) == 1 and classes[0] in CLASSES else None


def is_proposal(ref: str, policy: dict) -> bool:
    return ref_class(ref, policy) == "proposal"


def is_deploy(ref: str, policy: dict) -> bool:
    return ref_class(ref, policy) == "deploy"


# The rules, in the order check() applies them.


def rule_ref(git: Git, update: Update, policy: dict) -> list[str]:
    """1. The ref is a valid ref name, matches one of the task's refs, and
    has one class, which decides the rest of the rules. The module refuses a
    configuration that leaves a pattern in no class or in two; this refuses
    one that reached the pusher anyway."""
    if not update.ref.startswith("refs/heads/") or not git.valid_ref_name(update.ref):
        return [f"{update.ref} isn't a valid branch ref"]
    classes = ref_classes(update.ref, policy)
    if not classes:
        return [f"{update.ref} isn't one of the task's refs ({', '.join(policy['refs'])})"]
    if len(classes) > 1:
        return [f"{update.ref} is in more than one class ({' and '.join(classes)}), so no one set of rules applies"]
    if classes[0] not in CLASSES:
        return [f"{update.ref} is one of the task's refs but in no class ({', '.join(CLASSES)}), so no rules say what it may take"]
    return []


def rule_unmoved(update: Update, remote: dict[str, str]) -> list[str]:
    """2. Compare and swap: the remote's ref is still where the request saw it."""
    current = remote.get(update.ref, ZERO)
    if current != update.old:
        return [f"{update.ref} moved: the remote has {current[:12]}, the request expected {update.old[:12]}"]
    return []


def rule_history(git: Git, update: Update, policy: dict) -> list[str]:
    """3. Outside the proposal prefix a ref only fast-forwards: no creating,
    no deleting, no rewriting."""
    if is_proposal(update.ref, policy):
        return []
    if update.delete:
        return [f"{update.ref}: deleting is only allowed under the proposal prefix"]
    if update.old == ZERO:
        return [f"{update.ref}: creating is only allowed under the proposal prefix"]
    if not git.is_ancestor(update.old, update.new):
        return [f"{update.ref}: {update.new[:12]} doesn't descend from {update.old[:12]} (not a fast-forward)"]
    return []


def rule_deploy(git: Git, update: Update, policy: dict, default_tip: str | None, toplevel_valid: Callable[[str], bool]) -> list[str]:
    """4. A deploy branch moves only to a commit on the default branch, and
    only with the system this host built from it.

    The toplevel check guards against shipping a commit that doesn't build:
    a decider that ran its build names the system it got. It isn't a guard
    against a malicious decider, which can name any path valid on the host;
    the default branch rule is what bounds where a deploy branch can go."""
    if update.delete or not is_deploy(update.ref, policy):
        return []
    problems = []
    if default_tip is None:
        problems.append(f"{update.ref}: the remote has no default branch to deploy from")
    elif not git.is_ancestor(update.new, default_tip):
        problems.append(f"{update.ref}: {update.new[:12]} isn't on the default branch (at {default_tip[:12]})")
    if not update.toplevel:
        problems.append(f"{update.ref}: a deploy needs the toplevel this host built")
    elif not STORE_PATH.fullmatch(update.toplevel) or not toplevel_valid(update.toplevel):
        problems.append(f"{update.ref}: toplevel {update.toplevel} isn't a valid store path on this host")
    return problems


def base_of(git: Git, update: Update, policy: dict, default_tip: str | None) -> tuple[str | None, list[str]]:
    """What a change is measured from: the ref's old commit, or for a
    proposal its merge-base with the default branch, which is what a pull
    request from it shows. A proposal rebased onto a newer default branch
    is measured by its own changes, not by the default branch's since its
    last version."""
    if not is_proposal(update.ref, policy):
        return update.old, []
    if default_tip is None:
        return None, [f"{update.ref}: the remote has no default branch to measure the proposal against"]
    base = git.merge_base(update.new, default_tip)
    if base is None:
        return None, [f"{update.ref}: {update.new[:12]} shares no history with the default branch"]
    return base, []


def rule_paths(update: Update, policy: dict, changed: list[str]) -> list[str]:
    """5. Every changed path is one of the task's paths."""
    outside = [p for p in changed if not path_matches(p, policy["paths"])]
    if outside:
        shown = ", ".join(outside[:10]) + (f" and {len(outside) - 10} more" if len(outside) > 10 else "")
        return [f"{update.ref}: changes paths outside the task's paths: {shown}"]
    return []


def lock_problems(old_text: str | None, new_text: str | None, name: str = "flake.lock") -> list[str]:
    """6. A lock file keeps its nodes, each node's source and root's inputs:
    a bump moves existing inputs within their own source and can't point
    one elsewhere."""
    if old_text is None or new_text is None:
        return [f"{name} is {'added' if old_text is None else 'removed'}"]
    locks = []
    for side, text in (("old", old_text), ("new", new_text)):
        try:
            lock = json.loads(text)
        except ValueError:
            return [f"{name}: the {side} one isn't JSON"]
        nodes = lock.get("nodes") if isinstance(lock, dict) else None
        if not isinstance(nodes, dict) or not all(isinstance(n, dict) for n in nodes.values()):
            return [f"{name}: the {side} one has no nodes"]
        locks.append(lock)
    old, new = locks
    problems = []
    added = sorted(set(new["nodes"]) - set(old["nodes"]))
    removed = sorted(set(old["nodes"]) - set(new["nodes"]))
    if added:
        problems.append(f"{name}: adds nodes {', '.join(added)}")
    if removed:
        problems.append(f"{name}: removes nodes {', '.join(removed)}")
    for node in sorted(set(old["nodes"]) & set(new["nodes"])):
        for part in ("locked", "original"):
            a, b = old["nodes"][node].get(part) or {}, new["nodes"][node].get(part) or {}
            for field in sorted((set(a) | set(b)) - BUMP_FIELDS):
                if a.get(field) != b.get(field):
                    problems.append(f"{name}: {node}.{part}.{field} changes from {a.get(field)!r} to {b.get(field)!r}")
    if old.get("root", "root") != new.get("root", "root"):
        problems.append(f"{name}: the root node changes")
    else:
        root = old.get("root", "root")
        if (old["nodes"].get(root) or {}).get("inputs") != (new["nodes"].get(root) or {}).get("inputs"):
            problems.append(f"{name}: root's inputs change")
    return problems


def rule_locks(git: Git, base: str, new: str, changed: list[str]) -> list[str]:
    """6. Every flake.lock the change touches, at any depth."""
    problems = []
    for path in changed:
        if path == "flake.lock" or path.endswith("/flake.lock"):
            problems += lock_problems(git.show(base, path), git.show(new, path), path)
    return problems


def check(
    git: Git,
    policy: dict,
    default_branch: str,
    update: Update,
    remote: dict[str, str],
    toplevel_valid: Callable[[str], bool],
) -> list[str]:
    """Every reason to refuse one update; an empty list allows it.

    remote is the remote's refs (ref name to commit) as git ls-remote read
    them just before; git must have every commit they and the update name."""
    # The later rules mean nothing for a ref that isn't the task's, or for a
    # request made against a remote that has moved on since.
    problems = rule_ref(git, update, policy) or rule_unmoved(update, remote)
    if problems:
        return problems
    cls = ref_class(update.ref, policy)
    default_ref = f"refs/heads/{default_branch}"
    if cls == "default" and update.ref != default_ref:
        return [f"{update.ref} is classed as the default branch, which is {default_ref}"]
    if cls != "default" and update.ref == default_ref:
        return [f"{update.ref} is the default branch, but classed {cls}"]
    if not update.delete and not git.has_commit(update.new):
        return [f"{update.ref}: {update.new[:12]} is neither in the bundle nor on the remote"]
    problems = rule_history(git, update, policy)
    if update.delete or problems:
        return problems
    default_tip = remote.get(default_ref)
    if cls == "deploy":
        # Its commit is on the default branch already, where rules 5 and 6
        # (or a person) let it in.
        return rule_deploy(git, update, policy, default_tip, toplevel_valid)
    base, problems = base_of(git, update, policy, default_tip)
    if base is None:
        return problems
    changed = git.changed(base, update.new)
    # A state branch's content is the task's own: no host applies it.
    if cls in ("default", "proposal"):
        problems += rule_paths(update, policy, changed)
    return problems + rule_locks(git, base, update.new, changed)
