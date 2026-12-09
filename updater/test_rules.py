"""Tests for the pusher's rules, each with an update it refuses and one it
lets through, against a real temporary git repository. Run: python3 -m
unittest (in this directory).

The repository stands for the pusher's mirror: master and the remote's
other refs as `remote` says, every commit the tests make already in it.
"""

import json
import os
import shutil
import subprocess
import tempfile
import unittest

import rules
from rules import ZERO, Update

# As the module writes it: each of the task's refs patterns with its class.
POLICY = {
    "refs": {
        "refs/heads/master": "default",
        "refs/heads/update/*": "proposal",
        "refs/heads/deploy/*": "deploy",
        "refs/heads/state": "state",
    },
    "paths": ["flake.lock", "keys/*.keys", "hosts/**/host.json"],
}


TOPLEVEL = "/nix/store/" + "a" * 32 + "-nixos-system-host-26.11"


def classed(changes):
    """POLICY with patterns added or their classes changed (None: no class)."""
    return dict(POLICY, refs={**POLICY["refs"], **changes})


def lock(**nixpkgs_over):
    """A flake.lock with nixpkgs and one other input."""
    nixpkgs = {
        "locked": {"type": "github", "owner": "NixOS", "repo": "nixpkgs", "rev": "1" * 40, "narHash": "sha256-1", "lastModified": 1},
        "original": {"type": "github", "owner": "NixOS", "repo": "nixpkgs", "ref": "nixos-26.11"},
    }
    for part, fields in nixpkgs_over.items():
        nixpkgs[part] = {**nixpkgs[part], **fields}
    nodes = {
        "nixpkgs": nixpkgs,
        "srvos": {
            "inputs": {"nixpkgs": ["nixpkgs"]},
            "locked": {"type": "git", "url": "https://example.org/srvos.git", "rev": "2" * 40, "narHash": "sha256-2"},
            "original": {"type": "git", "url": "https://example.org/srvos.git"},
        },
        "root": {"inputs": {"nixpkgs": "nixpkgs", "srvos": "srvos"}},
    }
    return {"nodes": nodes, "root": "root", "version": 7}


def text(data):
    return json.dumps(data, indent=2) + "\n"


class Rules(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="updater-rules-")
        self.env = dict(os.environ)
        os.environ.update(GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1")
        for var in ("GIT_AUTHOR_NAME", "GIT_COMMITTER_NAME"):
            os.environ[var] = "Test"
        for var in ("GIT_AUTHOR_EMAIL", "GIT_COMMITTER_EMAIL"):
            os.environ[var] = "t@example.org"
        self.sh("git", "init", "-q", "-b", "master", ".")
        self.git = rules.Git(self.dir)
        self.c0 = self.commit({"flake.lock": text(lock()), "README": "fleet\n", "keys/a.keys": "ssh-ed25519 A\n"})
        # The default branch has moved on once; deploy/a is still at c0.
        self.c1 = self.commit({"keys/a.keys": "ssh-ed25519 B\n"})
        self.p0 = self.commit({"flake.lock": text(lock(locked={"rev": "3" * 40}))}, parent=self.c0)
        self.remote = {"refs/heads/master": self.c1, "refs/heads/deploy/a": self.c0, "refs/heads/update/nixpkgs": self.p0}
        self.valid = {TOPLEVEL}
        # What GitHub would say: these commits are on nixpkgs' nixos-26.11.
        self.on_upstream = {("NixOS", "nixpkgs", "nixos-26.11", c * 40) for c in "123456789"}
        self.asked = []

    def tearDown(self):
        os.environ.clear()
        os.environ.update(self.env)
        shutil.rmtree(self.dir)

    def sh(self, *cmd):
        return subprocess.run(cmd, cwd=self.dir, check=True, capture_output=True, text=True).stdout.strip()

    def commit(self, files, parent=None):
        if parent:
            self.sh("git", "checkout", "-q", "--detach", parent)
        for path, content in files.items():
            full = os.path.join(self.dir, path)
            if content is None:
                self.sh("git", "rm", "-q", path)
                continue
            os.makedirs(os.path.dirname(full), exist_ok=True)
            with open(full, "w") as f:
                f.write(content)
            self.sh("git", "add", path)
        self.sh("git", "commit", "-q", "--allow-empty", "-m", "change")
        return self.sh("git", "rev-parse", "HEAD")

    def upstream(self, owner, repo, ref, rev):
        self.asked.append((owner, repo, ref, rev))
        return (owner, repo, ref, rev) in self.on_upstream

    def check(self, update, policy=POLICY):
        return rules.check(self.git, policy, "master", update, self.remote, lambda p: p in self.valid, self.upstream)

    def refused(self, update, fragment, policy=POLICY):
        problems = self.check(update, policy)
        self.assertTrue(any(fragment in p for p in problems), f"wanted {fragment!r}, got {problems}")

    def allowed(self, update, policy=POLICY):
        self.assertEqual(self.check(update, policy), [])

    # 1. The ref is one of the task's.

    def test_ref_not_on_the_list(self):
        new = self.commit({"keys/b.keys": "ssh-ed25519 C\n"}, parent=self.c1)
        self.refused(Update("refs/heads/other", self.c1, new), "isn't one of the task's refs")
        self.refused(Update("refs/heads/update/../master", self.c1, new), "isn't a valid branch ref")
        self.refused(Update("refs/tags/master", self.c1, new), "isn't a valid branch ref")
        self.allowed(Update("refs/heads/master", self.c1, new))

    def test_ref_patterns(self):
        self.assertTrue(rules.ref_matches("refs/heads/update/a/b", "refs/heads/update/*"))
        self.assertFalse(rules.ref_matches("refs/heads/update", "refs/heads/update/*"))
        self.assertFalse(rules.ref_matches("refs/heads/update/", "refs/heads/update/*"))
        self.assertFalse(rules.ref_matches("refs/heads/masterx", "refs/heads/master"))

    # 2. Compare and swap.

    def test_ref_moved(self):
        new = self.commit({"keys/b.keys": "ssh-ed25519 C\n"}, parent=self.c1)
        self.refused(Update("refs/heads/master", self.c0, new), "moved: the remote has")
        self.allowed(Update("refs/heads/master", self.c1, new))

    def test_proposal_moved(self):
        """A proposal created since the decider looked is a moved ref too."""
        new = self.commit({"flake.lock": text(lock(locked={"rev": "4" * 40}))}, parent=self.c1)
        self.refused(Update("refs/heads/update/nixpkgs", ZERO, new), "moved: the remote has")
        self.allowed(Update("refs/heads/update/nixpkgs", self.p0, new))

    # 3. Outside the proposal prefix, only fast-forwards.

    def test_non_fast_forward(self):
        side = self.commit({"keys/b.keys": "ssh-ed25519 C\n"}, parent=self.c0)
        self.refused(Update("refs/heads/master", self.c1, side), "not a fast-forward")
        ahead = self.commit({"keys/b.keys": "ssh-ed25519 C\n"}, parent=self.c1)
        self.allowed(Update("refs/heads/master", self.c1, ahead))

    def test_create_outside_the_prefix(self):
        new = self.commit({"state.json": "{}\n"}, parent=self.c1)
        self.refused(Update("refs/heads/state", ZERO, new), "creating is only allowed under the proposal prefix")
        proposal = self.commit({"flake.lock": text(lock(locked={"rev": "4" * 40}))}, parent=self.c1)
        self.allowed(Update("refs/heads/update/other", ZERO, proposal))

    def test_delete_outside_the_prefix(self):
        self.refused(Update("refs/heads/master", self.c1, ZERO, delete=True), "deleting is only allowed under the proposal prefix")
        self.refused(Update("refs/heads/deploy/a", self.c0, ZERO, delete=True), "deleting is only allowed under the proposal prefix")
        self.allowed(Update("refs/heads/update/nixpkgs", self.p0, ZERO, delete=True))

    def test_force_update_under_the_prefix(self):
        """A proposal rebuilt on the newer default branch replaces the old one."""
        rebuilt = self.commit({"flake.lock": text(lock(locked={"rev": "4" * 40}))}, parent=self.c1)
        self.assertFalse(self.git.is_ancestor(self.p0, rebuilt))
        self.allowed(Update("refs/heads/update/nixpkgs", self.p0, rebuilt))
        as_state = classed({"refs/heads/update/*": "state"})
        self.refused(Update("refs/heads/update/nixpkgs", self.p0, rebuilt), "not a fast-forward", as_state)

    # 4. Deploy branches.

    def test_deploy_target_not_on_the_default_branch(self):
        side = self.commit({"keys/b.keys": "ssh-ed25519 C\n"}, parent=self.c0)
        self.refused(Update("refs/heads/deploy/a", self.c0, side, TOPLEVEL), "isn't on the default branch")
        self.allowed(Update("refs/heads/deploy/a", self.c0, self.c1, TOPLEVEL))

    def test_deploy_toplevel(self):
        self.refused(Update("refs/heads/deploy/a", self.c0, self.c1), "a deploy needs the toplevel")
        other = "/nix/store/" + "b" * 32 + "-nixos-system-host-26.11"
        self.refused(Update("refs/heads/deploy/a", self.c0, self.c1, other), "isn't a valid store path on this host")
        self.valid.add(TOPLEVEL + "/bin")
        self.refused(Update("refs/heads/deploy/a", self.c0, self.c1, TOPLEVEL + "/bin"), "isn't a valid store path on this host")
        self.refused(Update("refs/heads/deploy/a", self.c0, self.c1, "--help"), "isn't a valid store path on this host")
        self.allowed(Update("refs/heads/deploy/a", self.c0, self.c1, TOPLEVEL))

    def test_deploy_stays_on_its_tip(self):
        """A deploy branch at the default branch's tip may stay there; the
        tip itself is on the default branch."""
        self.remote["refs/heads/deploy/a"] = self.c1
        self.allowed(Update("refs/heads/deploy/a", self.c1, self.c1, TOPLEVEL))

    # 5. Paths.

    def test_path_outside_paths(self):
        new = self.commit({"README": "changed\n"}, parent=self.c1)
        self.refused(Update("refs/heads/master", self.c1, new), "changes paths outside the task's paths: README")
        new = self.commit({"keys/b.keys": "ssh-ed25519 C\n", "hosts/x/y/host.json": "{}\n"}, parent=self.c1)
        self.allowed(Update("refs/heads/master", self.c1, new))

    def test_rename_counts_both_paths(self):
        new = self.commit({"keys/a.keys": None, "a.keys": "ssh-ed25519 B\n"}, parent=self.c1)
        self.refused(Update("refs/heads/master", self.c1, new), "a.keys")

    def test_globs(self):
        self.assertTrue(rules.path_matches("keys/a.keys", ["keys/*.keys"]))
        self.assertFalse(rules.path_matches("keys/x/a.keys", ["keys/*.keys"]))
        self.assertTrue(rules.path_matches("hosts/host.json", ["hosts/**/host.json"]))
        self.assertTrue(rules.path_matches("hosts/a/b/host.json", ["hosts/**/host.json"]))
        self.assertFalse(rules.path_matches("sub/flake.lock", ["flake.lock"]))
        self.assertTrue(rules.path_matches("sub/flake.lock", ["**/flake.lock"]))
        self.assertFalse(rules.path_matches("flake.lockx", ["flake.lock"]))
        self.assertFalse(rules.path_matches("flakeXlock", ["flake.lock"]))

    def test_new_proposal_measured_from_its_merge_base(self):
        bad = self.commit({"README": "changed\n"}, parent=self.c1)
        self.refused(Update("refs/heads/update/readme", ZERO, bad), "changes paths outside the task's paths: README")
        good = self.commit({"flake.lock": text(lock(locked={"rev": "4" * 40}))}, parent=self.c1)
        self.allowed(Update("refs/heads/update/readme", ZERO, good))

    def test_rebuilt_proposal_measured_from_its_merge_base(self):
        """The default branch changed README since the proposal was made; the
        proposal rebuilt on it changes only flake.lock, which is what its
        pull request shows."""
        master = self.commit({"README": "changed by a person\n"}, parent=self.c1)
        self.remote["refs/heads/master"] = master
        rebuilt = self.commit({"flake.lock": text(lock(locked={"rev": "5" * 40}))}, parent=master)
        self.allowed(Update("refs/heads/update/nixpkgs", self.p0, rebuilt))
        sneaky = self.commit({"README": "changed by the task\n"}, parent=rebuilt)
        self.refused(Update("refs/heads/update/nixpkgs", self.p0, sneaky), "README")

    # Every commit an update adds, not only where it ends: a host may
    # deploy any commit on the default branch.

    def test_a_change_and_its_revert(self):
        """README changed and changed back, then a bump: the update as a
        whole changes only flake.lock, but its first commit is a system a
        deploy branch could move to."""
        bump = {"flake.lock": text(lock(locked={"rev": "4" * 40}))}
        changed = self.commit({"README": "changed\n"}, parent=self.c1)
        self.commit({"README": "fleet\n"})
        new = self.commit(bump)
        self.assertEqual(self.git.changed(self.c1, new), ["flake.lock"])
        reason = f"refs/heads/master: {changed[:12]} changes paths outside the task's paths: README"
        self.assertEqual(self.check(Update("refs/heads/master", self.c1, new)), [reason])
        # A proposal's commits reach the default branch with its merge.
        self.refused(Update("refs/heads/update/sneaky", ZERO, new), f"{changed[:12]} changes paths outside the task's paths: README")
        # The bump alone, on the default branch as it was, passes.
        self.allowed(Update("refs/heads/master", self.c1, self.commit(bump, parent=self.c1)))

    def test_a_lock_change_and_its_revert(self):
        elsewhere = self.commit({"flake.lock": text(lock(locked={"owner": "someone"}))}, parent=self.c1)
        reverted = self.commit({"flake.lock": text(lock())})
        through_a_fork = self.commit({"flake.lock": text(lock(locked={"rev": "f" * 40}))})
        new = self.commit({"flake.lock": text(lock(locked={"rev": "4" * 40}))})
        self.assertEqual(
            self.check(Update("refs/heads/master", self.c1, new)),
            [f"refs/heads/master: flake.lock in {elsewhere[:12]}: nixpkgs.locked.owner changes from 'NixOS' to 'someone'"],
        )
        self.remote["refs/heads/state"] = self.c1
        self.refused(Update("refs/heads/state", self.c1, new), f"flake.lock in {elsewhere[:12]}: nixpkgs.locked.owner changes")
        # From after the change and its revert, the fork's commit is the first.
        self.remote["refs/heads/master"] = reverted
        self.refused(Update("refs/heads/master", reverted, new), f"flake.lock in {through_a_fork[:12]}: nixpkgs moves to ffffffffffff")

    def merge(self, ours, theirs, files=None):
        """A merge commit of theirs into ours, with files changed in it."""
        self.sh("git", "checkout", "-q", "--detach", ours)
        self.sh("git", "merge", "-q", "--no-ff", "--no-commit", theirs)
        for path, content in (files or {}).items():
            with open(os.path.join(self.dir, path), "w") as f:
                f.write(content)
            self.sh("git", "add", path)
        self.sh("git", "commit", "-q", "--no-edit")
        return self.sh("git", "rev-parse", "HEAD")

    def test_proposal_that_merges_the_default_branch(self):
        """p0 merges the default branch, where a person changed README: each
        commit is measured from where it meets the default branch, so p0
        doesn't count as undoing the person's change. A change the merge
        makes of its own counts."""
        master = self.commit({"README": "changed by a person\n"}, parent=self.c1)
        self.remote["refs/heads/master"] = master
        merged = self.merge(self.p0, master)
        self.allowed(Update("refs/heads/update/nixpkgs", self.p0, merged))
        evil = self.merge(self.p0, master, {"README": "changed by the merge\n"})
        self.refused(Update("refs/heads/update/nixpkgs", self.p0, evil), f"{evil[:12]} changes paths outside the task's paths: README")

    def test_a_merge_into_the_default_branch_that_keeps_an_old_file(self):
        """A merge that takes an older side's README over the person's
        newer one changes README from where the update starts."""
        side = self.commit({"flake.lock": text(lock(locked={"rev": "4" * 40}))}, parent=self.c0)
        master = self.commit({"README": "fixed by a person\n"}, parent=self.c1)
        self.remote["refs/heads/master"] = master
        merged = self.merge(master, side, {"README": "fleet\n"})
        self.refused(Update("refs/heads/master", master, merged), f"{merged[:12]} changes paths outside the task's paths: README")
        self.allowed(Update("refs/heads/master", master, self.merge(master, side)))

    # State branches: on the list, unmoved, fast-forward only, flake.lock;
    # any paths.

    def test_state_ref_takes_any_paths(self):
        self.remote["refs/heads/state"] = self.c1
        new = self.commit({"state.json": "{}\n", "README": "changed\n", "keys/a.keys": None}, parent=self.c1)
        self.allowed(Update("refs/heads/state", self.c1, new))
        self.refused(Update("refs/heads/master", self.c1, new), "changes paths outside the task's paths: README, state.json")

    def test_state_ref_keeps_the_other_rules(self):
        self.remote["refs/heads/state"] = self.c1
        moved = self.commit({"flake.lock": text(lock(locked={"owner": "someone"}))}, parent=self.c1)
        self.refused(Update("refs/heads/state", self.c1, moved), f"flake.lock in {moved[:12]}: nixpkgs.locked.owner changes")
        side = self.commit({"state.json": "{}\n"}, parent=self.c0)
        self.refused(Update("refs/heads/state", self.c1, side), "not a fast-forward")
        self.refused(Update("refs/heads/state", self.c0, side), "moved: the remote has")
        self.refused(Update("refs/heads/state", self.c1, ZERO, delete=True), "deleting is only allowed under the proposal prefix")

    # A ref in no class, or in two, is refused whatever it holds.

    def test_unclassified_ref(self):
        new = self.commit({"keys/b.keys": "ssh-ed25519 C\n"}, parent=self.c1)
        self.refused(Update("refs/heads/master", self.c1, new), "is one of the task's refs but in no class", classed({"refs/heads/master": None}))
        self.refused(Update("refs/heads/master", self.c1, new), "is one of the task's refs but in no class", classed({"refs/heads/master": "testing"}))
        self.allowed(Update("refs/heads/master", self.c1, new))
        self.remote["refs/heads/deploy/a"] = self.c1
        self.refused(Update("refs/heads/deploy/a", self.c1, new, TOPLEVEL), "is one of the task's refs but in no class", classed({"refs/heads/deploy/*": None}))

    def test_ref_in_two_classes(self):
        self.remote["refs/heads/deploy/state"] = self.c1
        new = self.commit({"state.json": "{}\n"}, parent=self.c1)
        both = classed({"refs/heads/deploy/state": "state"})
        self.refused(Update("refs/heads/deploy/state", self.c1, new, TOPLEVEL), "is in more than one class (deploy and state)", both)

    def test_default_class_is_the_default_branch(self):
        self.remote["refs/heads/state"] = self.c1
        new = self.commit({"keys/b.keys": "ssh-ed25519 C\n"}, parent=self.c1)
        self.refused(Update("refs/heads/state", self.c1, new), "classed as the default branch", classed({"refs/heads/state": "default"}))
        self.refused(Update("refs/heads/master", self.c1, new), "is the default branch, but classed state", classed({"refs/heads/master": "state"}))

    # 6. flake.lock.

    def lock_change(self, data):
        return self.commit({"flake.lock": text(data)}, parent=self.c1)

    def test_lock_adds_a_node(self):
        data = lock()
        data["nodes"]["extra"] = {
            "locked": {"type": "github", "owner": "example", "repo": "extra"},
            "original": {"type": "github", "owner": "example", "repo": "extra"},
        }
        self.refused(Update("refs/heads/master", self.c1, self.lock_change(data)), "adds nodes extra")

    def test_lock_removes_a_node(self):
        data = lock()
        del data["nodes"]["srvos"]
        data["nodes"]["root"]["inputs"].pop("srvos")
        new = self.lock_change(data)
        problems = self.check(Update("refs/heads/master", self.c1, new))
        self.assertIn(f"refs/heads/master: flake.lock in {new[:12]}: removes nodes srvos", problems)
        self.assertIn(f"refs/heads/master: flake.lock in {new[:12]}: root's inputs change", problems)

    def test_lock_changes_owner(self):
        self.refused(Update("refs/heads/master", self.c1, self.lock_change(lock(locked={"owner": "someone"}))), "nixpkgs.locked.owner changes")
        self.refused(Update("refs/heads/master", self.c1, self.lock_change(lock(original={"owner": "someone"}))), "nixpkgs.original.owner changes")

    def test_lock_changes_url(self):
        data = lock()
        data["nodes"]["srvos"]["locked"]["url"] = "https://example.org/elsewhere.git"
        self.refused(Update("refs/heads/master", self.c1, self.lock_change(data)), "srvos.locked.url changes")

    def test_lock_changes_a_path_inputs_path(self):
        data = lock()
        data["nodes"]["local"] = {
            "locked": {"type": "path", "path": "/srv/a", "narHash": "sha256-3", "lastModified": 3},
            "original": {"type": "path", "path": "/srv/a"},
        }
        data["nodes"]["root"]["inputs"]["local"] = "local"
        base = self.lock_change(data)
        self.remote["refs/heads/master"] = base
        for part in ("locked", "original"):
            moved = json.loads(json.dumps(data))
            moved["nodes"]["local"][part]["path"] = "/srv/b"
            self.refused(Update("refs/heads/master", base, self.commit({"flake.lock": text(moved)}, parent=base)), f"local.{part}.path changes")

    def test_lock_adds_a_field_it_doesnt_know(self):
        """Any field but the ones a bump moves counts as the source."""
        self.refused(Update("refs/heads/master", self.c1, self.lock_change(lock(locked={"submodules": True}))), "nixpkgs.locked.submodules changes")

    def test_lock_changes_type(self):
        self.refused(Update("refs/heads/master", self.c1, self.lock_change(lock(locked={"type": "tarball"}))), "nixpkgs.locked.type changes")

    def test_lock_changes_root_inputs(self):
        data = lock()
        data["nodes"]["root"]["inputs"]["nixpkgs"] = "srvos"
        self.refused(Update("refs/heads/master", self.c1, self.lock_change(data)), "root's inputs change")

    def test_lock_moves_rev_and_narhash(self):
        self.on_upstream.add(("NixOS", "nixpkgs", "nixos-27.05", "9" * 40))
        data = lock(locked={"rev": "9" * 40, "narHash": "sha256-9", "lastModified": 9, "revCount": 9}, original={"ref": "nixos-27.05"})
        self.allowed(Update("refs/heads/master", self.c1, self.lock_change(data)))
        # Asked about the branch the lock now follows.
        self.assertEqual(self.asked, [("NixOS", "nixpkgs", "nixos-27.05", "9" * 40)])

    def test_lock_moves_to_a_commit_upstream_doesnt_have(self):
        """A fork's commit, which GitHub serves under nixpkgs' name too."""
        fork = self.lock_change(lock(locked={"rev": "f" * 40}))
        reason = f"refs/heads/master: flake.lock in {fork[:12]}: nixpkgs moves to ffffffffffff, which isn't on NixOS/nixpkgs's nixos-26.11"
        self.assertEqual(self.check(Update("refs/heads/master", self.c1, fork)), [reason])
        self.refused(Update("refs/heads/update/fork", ZERO, fork), "which isn't on NixOS/nixpkgs's nixos-26.11")
        self.remote["refs/heads/state"] = self.c1
        self.refused(Update("refs/heads/state", self.c1, fork), "which isn't on NixOS/nixpkgs's nixos-26.11")
        self.allowed(Update("refs/heads/master", self.c1, self.lock_change(lock(locked={"rev": "4" * 40}))))

    def test_lock_without_a_ref_follows_the_default_branch(self):
        data = lock(locked={"rev": "4" * 40})
        del data["nodes"]["nixpkgs"]["original"]["ref"]
        self.refused(Update("refs/heads/master", self.c1, self.lock_change(data)), "which isn't on NixOS/nixpkgs's default branch")
        self.assertEqual(self.asked, [("NixOS", "nixpkgs", None, "4" * 40)])

    def test_lock_moves_an_input_only_github_could_check(self):
        """A git input's rev moves: nothing says the commit is upstream's."""
        data = lock()
        data["nodes"]["srvos"]["locked"].update(rev="8" * 40, narHash="sha256-8")
        self.refused(Update("refs/heads/master", self.c1, self.lock_change(data)), "srvos moves, and only a github input's new commit can be checked")
        # A github input on another host: GitHub's own API can't say.
        hosted = self.lock_change(lock(locked={"host": "git.example.org"}))
        self.remote["refs/heads/master"] = hosted
        moved = self.commit({"flake.lock": text(lock(locked={"host": "git.example.org", "rev": "4" * 40}))}, parent=hosted)
        self.refused(Update("refs/heads/master", hosted, moved), "nixpkgs moves, and only a github input's new commit can be checked")
        self.assertEqual(self.asked, [])

    def test_lock_in_a_proposal(self):
        """Proposals get the same lock rule, and so does a lock below the root."""
        moved = self.commit({"flake.lock": text(lock(locked={"owner": "someone"}))}, parent=self.c1)
        self.refused(Update("refs/heads/update/x", ZERO, moved), "nixpkgs.locked.owner changes")
        policy = dict(POLICY, paths=POLICY["paths"] + ["sub/flake.lock"])
        sub = self.commit({"sub/flake.lock": text(lock())}, parent=self.c1)
        self.remote["refs/heads/master"] = sub
        moved = self.commit({"sub/flake.lock": text(lock(locked={"owner": "someone"}))}, parent=sub)
        self.refused(Update("refs/heads/master", sub, moved), f"sub/flake.lock in {moved[:12]}: nixpkgs.locked.owner changes", policy)

    def test_lock_unreadable(self):
        self.assertEqual(rules.lock_problems("{", text(lock()), self.upstream), ["flake.lock: the old one isn't JSON"])
        self.assertEqual(rules.lock_problems(None, text(lock()), self.upstream), ["flake.lock is added"])
        self.assertEqual(rules.lock_problems(text(lock()), None, self.upstream), ["flake.lock is removed"])

    # The hold.

    def test_hold(self):
        held = self.commit({".hold": "a person's hold\n"}, parent=self.c1)
        self.assertEqual(
            rules.rule_hold(self.git, "master", held, ".hold"),
            [f".hold is on master at {held[:12]}: nothing is pushed while it's there"],
        )
        self.assertEqual(rules.rule_hold(self.git, "master", self.c1, ".hold"), [])
        self.assertEqual(rules.rule_hold(self.git, "master", held, None), [])
        self.assertEqual(rules.rule_hold(self.git, "master", None, ".hold"), [])
        # Lifted: the tip no longer has it, though its history does.
        lifted = self.commit({".hold": None})
        self.assertEqual(rules.rule_hold(self.git, "master", lifted, ".hold"), [])

    # The rest.

    def test_new_commit_must_be_there(self):
        self.refused(Update("refs/heads/master", self.c1, "f" * 40), "is neither in the bundle nor on the remote")

    def test_parse_update(self):
        ok, problems = rules.parse_update({"ref": "refs/heads/master", "old": self.c0, "new": self.c1})
        self.assertEqual((ok, problems), (Update("refs/heads/master", self.c0, self.c1), []))
        for bad in (
            {"ref": "refs/heads/master", "old": "HEAD", "new": self.c1},
            {"ref": "refs/heads/master", "old": self.c0, "new": self.c1, "delete": True},
            {"ref": "refs/heads/master", "old": self.c0},
            {"ref": "refs/heads/master", "old": self.c0, "new": self.c1, "toplevel": 1},
            {"old": self.c0, "new": self.c1},
            [],
        ):
            update, problems = rules.parse_update(bad)
            self.assertIsNone(update, bad)
            self.assertTrue(problems, bad)


if __name__ == "__main__":
    unittest.main()
