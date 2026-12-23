"""Tests for the pusher as a whole: requests over a real Unix socket from the
real client (client.py) in a checkout, a bare repository as the remote,
and the fake GitHub for tokens. Run: python3 -m unittest (in this
directory).

Only the unit a caller runs in is made up: the tests run in no task's unit.
"""

import json
import os
import pwd
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

import fake_github
import pusher
from test_github import keypair

CLIENT = str(Path(__file__).resolve().parent / "client.py")
UNIT = "updater-a-bump.service"
TOPLEVEL = "/nix/store/" + "a" * 32 + "-nixos-system-host-26.11"


def lock(rev):
    """A flake.lock whose one input, nixpkgs' default branch, is at rev."""
    source = {"type": "github", "owner": "NixOS", "repo": "nixpkgs"}
    nodes = {"nixpkgs": {"locked": {**source, "rev": rev}, "original": source}, "root": {"inputs": {"nixpkgs": "nixpkgs"}}}
    return json.dumps({"nodes": nodes, "root": "root", "version": 7}) + "\n"


class Pusher(unittest.TestCase):
    def setUp(self):
        self.dir = Path(tempfile.mkdtemp(prefix="updater-pusher-"))
        self.env = dict(os.environ)
        os.environ.update(GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1")
        for var in ("GIT_AUTHOR_NAME", "GIT_COMMITTER_NAME"):
            os.environ[var] = "Test"
        for var in ("GIT_AUTHOR_EMAIL", "GIT_COMMITTER_EMAIL"):
            os.environ[var] = "t@example.org"
        (self.dir / "credentials").mkdir()
        (self.dir / "state").mkdir()
        key, pub = keypair(str(self.dir))
        shutil.copy(key, self.dir / "credentials" / "a-key")
        self.fake = fake_github.Fake(pub, 1234, 5678, git_root=str(self.dir / "github"))
        self.server = fake_github.serve(self.fake)

        # nixpkgs on the fake GitHub: five commits on its default branch, and
        # one only a fork has, which GitHub serves as a pull request's head.
        upstream = self.dir / "github" / "NixOS" / "nixpkgs.git"
        self.sh("git", "init", "-q", "--bare", "-b", "master", str(upstream))
        self.sh("git", "init", "-q", "-b", "master", "nixpkgs")
        self.up = []
        for i in range(5):
            self.sh("git", "commit", "-q", "--allow-empty", "-m", f"nixpkgs {i}", cwd=self.dir / "nixpkgs")
            self.up.append(self.sh("git", "rev-parse", "HEAD", cwd=self.dir / "nixpkgs"))
        self.sh("git", "push", "-q", str(upstream), "HEAD:refs/heads/master", cwd=self.dir / "nixpkgs")
        self.sh("git", "commit", "-q", "--allow-empty", "-m", "a fork's", cwd=self.dir / "nixpkgs")
        self.fork = self.sh("git", "rev-parse", "HEAD", cwd=self.dir / "nixpkgs")
        self.sh("git", "push", "-q", str(upstream), "HEAD:refs/pull/1/head", cwd=self.dir / "nixpkgs")

        self.remote = self.dir / "remote.git"
        self.sh("git", "init", "-q", "--bare", "-b", "master", str(self.remote))
        self.work = self.dir / "work"
        self.sh("git", "clone", "-q", str(self.remote), str(self.work))
        self.c0 = self.commit({"flake.lock": lock(self.up[1]), "README": "fleet\n"})
        self.sh("git", "push", "-q", "origin", "HEAD:refs/heads/master", "HEAD:refs/heads/deploy/a", cwd=self.work)
        self.sh("git", "fetch", "-q", "origin", cwd=self.work)

        self.config = {
            "apiUrl": f"http://127.0.0.1:{self.server.server_port}",
            "gitUrl": "https://github.example.org",
            "repositories": {
                "a": {
                    "slug": "example/fleet-a",
                    "appId": 1234,
                    "installationId": 5678,
                    "user": pwd.getpwuid(os.getuid()).pw_name,
                    "remote": str(self.remote),
                    "apply": True,
                    "defaultBranch": "master",
                    "holdFile": ".hold",
                    "tasks": {
                        "bump": {
                            "unit": UNIT,
                            "refs": {
                                "refs/heads/master": "default",
                                "refs/heads/update/*": "proposal",
                                "refs/heads/deploy/*": "deploy",
                                "refs/heads/rollout-state": "state",
                                "refs/heads/unclassified": None,
                            },
                            "paths": ["flake.lock"],
                        },
                        "other": {
                            "unit": "updater-a-other.service",
                            "refs": {"refs/heads/master": "default"},
                            "paths": ["**"],
                        },
                    },
                }
            },
        }
        self.pusher = pusher.Pusher(self.config, self.dir / "state", self.dir / "credentials", lambda p: p == TOPLEVEL)
        self.unit = UNIT
        # The journal: each record as pusher.log would print it.
        self.journal = []
        logging = mock.patch.object(pusher, "log", lambda **record: self.journal.append(json.dumps(record, sort_keys=True)))
        logging.start()
        self.addCleanup(logging.stop)
        self.real_peer_of = pusher.peer_of
        peer = mock.patch.object(pusher, "peer_of", lambda sock: pusher.Peer(self.real_peer_of(sock).uid, self.unit))
        peer.start()
        self.addCleanup(peer.stop)

        # The pusher's socket: each connection served in turn, as systemd
        # would start one pusher per connection.
        self.socket_path = str(self.dir / "pusher.sock")
        self.listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.listener.bind(self.socket_path)
        self.listener.listen()
        self.acceptor = threading.Thread(target=self.accept, daemon=True)
        self.acceptor.start()

    def accept(self):
        while True:
            try:
                conn, _ = self.listener.accept()
            except OSError:
                return
            with conn:
                self.pusher.serve(conn)

    def tearDown(self):
        # close() alone doesn't wake a thread blocked in accept(), which
        # could then take a later test's connection on the reused descriptor.
        self.listener.shutdown(socket.SHUT_RDWR)
        self.listener.close()
        self.acceptor.join(timeout=30)
        self.assertFalse(self.acceptor.is_alive(), "the accept thread didn't stop")
        self.server.shutdown()
        self.server.server_close()
        os.environ.clear()
        os.environ.update(self.env)
        shutil.rmtree(self.dir)

    # Helpers

    def sh(self, *cmd, cwd=None):
        return subprocess.run(cmd, cwd=cwd or self.dir, check=True, capture_output=True, text=True).stdout.strip()

    def commit(self, files, parent=None):
        if parent:
            self.sh("git", "checkout", "-q", "--detach", parent, cwd=self.work)
        for path, content in files.items():
            (self.work / path).write_text(content)
            self.sh("git", "add", path, cwd=self.work)
        self.sh("git", "commit", "-q", "-m", "change", cwd=self.work)
        return self.sh("git", "rev-parse", "HEAD", cwd=self.work)

    def remote_ref(self, ref):
        out = subprocess.run(["git", "-C", str(self.remote), "rev-parse", "--verify", "--quiet", ref], capture_output=True, text=True)
        return out.stdout.strip() or None

    def push(self, *args, task="bump"):
        """updater-push in the checkout: (exit status, answer)."""
        env = dict(
            os.environ, UPDATER_SOCKET=self.socket_path, UPDATER_TASK=task, UPDATER_DEFAULT_BRANCH="master", UPDATER_ANSWERS=str(self.dir / "answers.jsonl")
        )
        proc = subprocess.run([sys.executable, CLIENT, "push", *args], cwd=self.work, env=env, capture_output=True, text=True)
        return proc.returncode, json.loads(proc.stdout)

    def refusals(self):
        return json.loads((self.dir / "state" / "refusals.json").read_text())

    def token_requests(self):
        return [(r["repositories"], r["permissions"]) for r in self.fake.requests if r["op"] == "access_tokens"]

    # Tests

    def test_read_token(self):
        env = dict(os.environ, UPDATER_SOCKET=self.socket_path)
        proc = subprocess.run([sys.executable, CLIENT, "read-token"], env=env, capture_output=True, text=True)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        answer = json.loads(proc.stdout)
        self.assertEqual(answer["result"], "ok")
        self.assertEqual(self.fake.tokens[answer["token"]]["repositories"], ["example/fleet-a"])
        self.assertEqual(self.token_requests(), [(["fleet-a"], {"contents": "read", "metadata": "read", "actions": "read"})])
        self.assertEqual([json.loads(r)["installation_ok"] for r in self.journal], [True])
        self.assertNotIn(answer["token"], "".join(self.journal))

    def test_read_token_when_the_installation_refuses(self):
        self.fake.fail_with = 403
        env = dict(os.environ, UPDATER_SOCKET=self.socket_path)
        proc = subprocess.run([sys.executable, CLIENT, "read-token"], env=env, capture_output=True, text=True)
        self.assertEqual(proc.returncode, 1)
        self.assertEqual(json.loads(proc.stdout)["result"], "error")

    def test_push_fast_forward(self):
        new = self.commit({"flake.lock": lock(self.up[2])})
        status, answer = self.push("--ref", "refs/heads/master", "--new", "HEAD")
        self.assertEqual((status, answer["result"]), (0, "pushed"), answer)
        self.assertEqual(answer["updates"], [{"ref": "refs/heads/master", "old": self.c0, "new": new, "delete": False, "proposal": False}])
        self.assertEqual(self.remote_ref("refs/heads/master"), new)
        # A read token to check, a write token to push, both for this repository alone.
        self.assertEqual(
            self.token_requests(),
            [(["fleet-a"], {"contents": "read", "metadata": "read", "actions": "read"}), (["fleet-a"], {"contents": "write"})],
        )
        recorded = [json.loads(line) for line in (self.dir / "answers.jsonl").read_text().splitlines()]
        self.assertEqual([r["answer"]["result"] for r in recorded], ["pushed"])
        self.assertEqual(
            [json.loads(r) for r in self.journal],
            [{"repository": "a", "task": "bump", "ref": "refs/heads/master", "old": self.c0, "new": new, "result": "pushed", "reasons": []}],
        )
        for token in self.fake.tokens:
            self.assertNotIn(token, "".join(self.journal))

    def test_dry_run(self):
        """A dry run rehearses the push: the write token is minted, and the
        same push runs with --dry-run, which moves nothing."""
        self.config["repositories"]["a"]["apply"] = False
        new = self.commit({"flake.lock": lock(self.up[2])})
        status, answer = self.push("--ref", "refs/heads/master", "--new", new)
        self.assertEqual((status, answer["result"]), (0, "dry-run"), answer)
        self.assertEqual(answer["updates"], [{"ref": "refs/heads/master", "old": self.c0, "new": new, "delete": False, "proposal": False}])
        self.assertEqual(self.remote_ref("refs/heads/master"), self.c0)
        self.assertEqual(self.token_requests()[-1], (["fleet-a"], {"contents": "write"}))
        self.assertEqual([json.loads(r)["result"] for r in self.journal], ["dry-run"])
        # A proposal created and deleted in a dry run stays as it was.
        status, answer = self.push("--ref", "refs/heads/update/x", "--new", new)
        self.assertEqual((status, answer["result"]), (0, "dry-run"), answer)
        self.assertIsNone(self.remote_ref("refs/heads/update/x"))

    def test_dry_run_without_a_write_token(self):
        """An installation that can't write fails the dry run, before the
        repository applies."""
        self.config["repositories"]["a"]["apply"] = False
        self.fake.granted = {"contents": "read", "metadata": "read", "actions": "read"}
        new = self.commit({"flake.lock": lock(self.up[2])})
        status, answer = self.push("--ref", "refs/heads/master", "--new", new)
        self.assertEqual((status, answer["result"]), (1, "error"), answer)
        self.assertIn("HTTP 422", answer["reasons"][0])
        self.assertEqual(self.remote_ref("refs/heads/master"), self.c0)
        self.assertFalse((self.dir / "state" / "refusals.json").exists())

    def test_refused_and_counted(self):
        new = self.commit({"README": "changed\n"})
        status, answer = self.push("--ref", "refs/heads/master", "--new", "HEAD")
        self.assertEqual((status, answer["result"]), (1, "refused"), answer)
        self.assertEqual(answer["reasons"], [f"refs/heads/master: {new[:12]} changes paths outside the task's paths: README"])
        self.assertEqual(
            [json.loads(r) for r in self.journal],
            [{"repository": "a", "task": "bump", "ref": "refs/heads/master", "old": self.c0, "new": new, "result": "refused", "reasons": answer["reasons"]}],
        )
        self.assertEqual(self.remote_ref("refs/heads/master"), self.c0)
        self.assertEqual(self.refusals(), {"a": {"bump": 1}})
        self.assertNotIn({"contents": "write"}, [p for _, p in self.token_requests()])

    def as_a_person(self, files):
        """A commit on master pushed straight to the remote, as a person would."""
        new = self.commit(files, parent=self.remote_ref("refs/heads/master"))
        self.sh("git", "push", "-q", "origin", "HEAD:refs/heads/master", cwd=self.work)
        self.sh("git", "fetch", "-q", "origin", cwd=self.work)
        return new

    def test_hold(self):
        """While .hold is on master nothing is pushed, from a run that read
        the repository before it landed too; counted, with no write token."""
        held = self.as_a_person({".hold": "a person's hold\n"})
        new = self.commit({"flake.lock": lock(self.up[2])})
        hold = f".hold is on master at {held[:12]}: nothing is pushed while it's there"
        for ref in ("refs/heads/master", "refs/heads/update/x"):
            status, answer = self.push("--ref", ref, "--new", new)
            self.assertEqual((status, answer["result"], answer["reasons"]), (1, "refused", [hold]), answer)
        self.assertEqual((self.remote_ref("refs/heads/master"), self.remote_ref("refs/heads/update/x")), (held, None))
        self.assertEqual(self.refusals(), {"a": {"bump": 2}})
        self.assertNotIn({"contents": "write"}, [p for _, p in self.token_requests()])
        # A dry run holds too.
        self.config["repositories"]["a"]["apply"] = False
        self.assertEqual(self.push("--ref", "refs/heads/update/x", "--new", new)[1]["reasons"], [hold])
        self.config["repositories"]["a"]["apply"] = True
        # Lifted, the same push goes.
        self.sh("git", "rm", "-q", ".hold", cwd=self.work)
        self.sh("git", "commit", "-q", "-m", "lift", cwd=self.work)
        self.sh("git", "push", "-q", "origin", "HEAD:refs/heads/master", cwd=self.work)
        self.assertEqual(self.push("--ref", "refs/heads/update/x", "--new", new)[1]["result"], "pushed")

    def test_input_moved_to_a_forks_commit(self):
        """GitHub serves the fork's commit under nixpkgs' name, but it isn't
        on nixpkgs' branch: refused and counted, with no write token."""
        new = self.commit({"flake.lock": lock(self.fork)})
        status, answer = self.push("--ref", "refs/heads/master", "--new", new)
        self.assertEqual((status, answer["result"]), (1, "refused"), answer)
        self.assertEqual(
            answer["reasons"],
            [f"refs/heads/master: flake.lock in {new[:12]}: nixpkgs moves to {self.fork[:12]}, which isn't on NixOS/nixpkgs's default branch"],
        )
        self.assertEqual(self.remote_ref("refs/heads/master"), self.c0)
        self.assertEqual(self.refusals(), {"a": {"bump": 1}})
        self.assertNotIn({"contents": "write"}, [p for _, p in self.token_requests()])
        # The default branch's commit, asked about with the read token.
        new = self.commit({"flake.lock": lock(self.up[4])}, parent=self.c0)
        self.assertEqual(self.push("--ref", "refs/heads/master", "--new", new)[1]["result"], "pushed")
        asked = [(r["op"], r["repository"], r["status"]) for r in self.fake.requests if r["op"] in ("GET repository", "compare")]
        self.assertEqual(asked, [("GET repository", "NixOS/nixpkgs", 200), ("compare", "NixOS/nixpkgs", 200)] * 2)

    def test_input_moved_when_github_cant_say(self):
        """GitHub failing to compare is an error, not a pass and not a
        refusal: nothing is pushed, and the next run asks again."""
        self.fake.reads_fail_with = 502
        new = self.commit({"flake.lock": lock(self.up[2])})
        status, answer = self.push("--ref", "refs/heads/master", "--new", new)
        self.assertEqual((status, answer["result"]), (1, "error"), answer)
        self.assertIn("HTTP 502", answer["reasons"][0])
        self.assertEqual(self.remote_ref("refs/heads/master"), self.c0)
        self.assertFalse((self.dir / "state" / "refusals.json").exists())

    def test_ref_moved_under_the_request(self):
        new = self.commit({"flake.lock": lock(self.up[2])})
        status, answer = self.push("--ref", "refs/heads/master", "--new", new, "--old", "1" * 40)
        self.assertEqual(answer["result"], "refused", answer)
        self.assertIn("moved", answer["reasons"][0])
        # Logged, but a lost race isn't counted: refusals alarm at once.
        self.assertEqual([json.loads(r)["result"] for r in self.journal], ["refused"])
        self.assertFalse((self.dir / "state" / "refusals.json").exists())

    def test_proposal_created_force_updated_and_deleted(self):
        first = self.commit({"flake.lock": lock(self.up[3])})
        self.assertEqual(self.push("--ref", "refs/heads/update/x", "--new", first)[1]["result"], "pushed")
        self.assertEqual(self.remote_ref("refs/heads/update/x"), first)
        self.sh("git", "fetch", "-q", "origin", cwd=self.work)
        second = self.commit({"flake.lock": lock(self.up[4])}, parent=self.c0)
        status, answer = self.push("--ref", "refs/heads/update/x", "--new", second)
        self.assertEqual((status, answer["result"]), (0, "pushed"), answer)
        self.assertEqual(answer["updates"][0]["proposal"], True)
        self.assertEqual(self.remote_ref("refs/heads/update/x"), second)
        self.sh("git", "fetch", "-q", "origin", cwd=self.work)
        self.assertEqual(self.push("--ref", "refs/heads/update/x", "--delete")[1]["result"], "pushed")
        self.assertIsNone(self.remote_ref("refs/heads/update/x"))

    def test_deploy(self):
        new = self.commit({"flake.lock": lock(self.up[2])})
        self.assertEqual(self.push("--ref", "refs/heads/master", "--new", new)[1]["result"], "pushed")
        status, answer = self.push("--ref", "refs/heads/deploy/a", "--new", new)
        self.assertEqual(answer["result"], "refused")
        self.assertIn("refs/heads/deploy/a: a deploy needs the toplevel this host built", answer["reasons"])
        status, answer = self.push("--ref", "refs/heads/deploy/a", "--new", new, "--toplevel", TOPLEVEL)
        self.assertEqual((status, answer["result"]), (0, "pushed"), answer)
        self.assertEqual(self.remote_ref("refs/heads/deploy/a"), new)

    def test_state_ref(self):
        self.sh("git", "push", "-q", "origin", f"{self.c0}:refs/heads/rollout-state", cwd=self.work)
        self.sh("git", "fetch", "-q", "origin", cwd=self.work)
        new = self.commit({"README": "state\n"})
        status, answer = self.push("--ref", "refs/heads/rollout-state", "--new", new)
        self.assertEqual((status, answer["result"]), (0, "pushed"), answer)
        self.assertEqual(self.remote_ref("refs/heads/rollout-state"), new)

    def test_a_ref_pushed_twice_in_one_run(self):
        # As the promoter writes rollout-state: the second push's old is
        # where the first left the ref, with no fetch between them.
        self.sh("git", "push", "-q", "origin", f"{self.c0}:refs/heads/rollout-state", cwd=self.work)
        first = self.commit({"README": "one\n"})
        self.assertEqual(self.push("--ref", "refs/heads/rollout-state", "--old", self.c0, "--new", first)[1]["result"], "pushed")
        second = self.commit({"README": "two\n"})
        status, answer = self.push("--ref", "refs/heads/rollout-state", "--old", first, "--new", second)
        self.assertEqual((status, answer["result"]), (0, "pushed"), answer)
        self.assertEqual(self.remote_ref("refs/heads/rollout-state"), second)
        # The first push's old is stale now.
        status, answer = self.push("--ref", "refs/heads/rollout-state", "--old", first, "--new", self.commit({"README": "three\n"}))
        self.assertEqual(answer["result"], "refused", answer)
        self.assertIn(f"refs/heads/rollout-state moved: the remote has {second[:12]}, the request expected {first[:12]}", answer["reasons"])

    def test_unclassified_ref(self):
        """A ref the configuration leaves in no class is refused before
        anything is fetched or minted."""
        self.sh("git", "push", "-q", "origin", f"{self.c0}:refs/heads/unclassified", cwd=self.work)
        self.sh("git", "fetch", "-q", "origin", cwd=self.work)
        new = self.commit({"flake.lock": lock(self.up[2])})
        status, answer = self.push("--ref", "refs/heads/unclassified", "--new", new)
        self.assertEqual((status, answer["result"]), (1, "refused"), answer)
        self.assertIn("in no class", answer["reasons"][0])
        self.assertEqual(self.remote_ref("refs/heads/unclassified"), self.c0)
        self.assertEqual(self.token_requests(), [])
        self.assertEqual(self.refusals(), {"a": {"bump": 1}})

    def test_another_tasks_rules_are_not_for_borrowing(self):
        """bump runs in its own unit; its request naming `other`, whose paths
        allow anything, is refused, and counted against `other`."""
        self.commit({"README": "changed\n"})
        status, answer = self.push("--ref", "refs/heads/master", "--new", "HEAD", task="other")
        self.assertEqual(answer["result"], "refused", answer)
        self.assertIn("comes from updater-a-other.service, not from updater-a-bump.service", answer["reasons"][0])
        self.assertEqual(self.refusals(), {"a": {"other": 1}})
        self.unit = None
        status, answer = self.push("--ref", "refs/heads/master", "--new", "HEAD")
        self.assertIn("not from outside a service", answer["reasons"][0])

    def test_unknown_task_counts_without_its_name(self):
        status, answer = self.push("--ref", "refs/heads/master", "--new", "HEAD", task="nope")
        self.assertEqual(answer, {"result": "refused", "reasons": ["a has no task 'nope'"]})
        self.assertEqual(self.refusals(), {"a": {"": 1}})

    def test_unknown_user(self):
        self.config["repositories"]["a"]["user"] = "updater-someone-else"
        env = dict(os.environ, UPDATER_SOCKET=self.socket_path)
        proc = subprocess.run([sys.executable, CLIENT, "read-token"], env=env, capture_output=True, text=True)
        answer = json.loads(proc.stdout)
        self.assertEqual(answer["result"], "refused")
        self.assertIn(f"uid {os.getuid()} isn't an updater repository's user", answer["reasons"])
        self.assertEqual(self.refusals(), {"": {"": 1}})
        self.assertEqual(self.token_requests(), [])

    def test_malformed_requests(self):
        master = {"ref": "refs/heads/master", "old": self.c0, "new": self.c0}
        for line, reason in (
            (b"not json\n", "the request isn't JSON"),
            (b'{"op": "push"', "the request ended before its newline"),
            (b'{"op": "delete-everything"}\n', "the request isn't a read-token, push or propose"),
            (b'{"op": "push", "task": "bump", "updates": []}\n', "the request has no updates"),
            (b'{"op": "push", "task": "bump", "updates": [{"ref": "refs/heads/master", "new": "HEAD"}]}\n', "refs/heads/master: new isn't a full commit id"),
            (json.dumps({"op": "push", "task": "bump", "bundle": "%%%", "updates": [master]}).encode() + b"\n", "the bundle isn't base64"),
        ):
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
                s.connect(self.socket_path)
                s.sendall(line)
                s.shutdown(socket.SHUT_WR)
                answer = json.loads(s.makefile("rb").readline())
            self.assertEqual(answer["result"], "refused", line)
            self.assertIn(reason, answer["reasons"], line)

    def test_bad_bundle(self):
        new = self.commit({"flake.lock": lock(self.up[2])})
        request = {"op": "push", "task": "bump", "updates": [{"ref": "refs/heads/master", "old": self.c0, "new": new}], "bundle": "aGVsbG8="}
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
            s.connect(self.socket_path)
            s.sendall(json.dumps(request).encode() + b"\n")
            answer = json.loads(s.makefile("rb").readline())
        self.assertEqual(answer["result"], "refused")
        self.assertIn("the bundle doesn't apply", answer["reasons"][0])

    # Proposals

    def propose(self, *args, task="bump", title="flake.lock: nixpkgs 1..2", body="The change.\n", issue_body=None):
        """updater-propose in the checkout: (exit status, answer)."""
        env = dict(
            os.environ, UPDATER_SOCKET=self.socket_path, UPDATER_TASK=task, UPDATER_DEFAULT_BRANCH="master", UPDATER_ANSWERS=str(self.dir / "answers.jsonl")
        )
        if "--close" not in args and "--find" not in args:
            (self.dir / "body.md").write_text(body)
            args += ("--title", title, "--body-file", str(self.dir / "body.md"))
            if issue_body is not None:
                (self.dir / "issue.md").write_text(issue_body)
                args += ("--issue-body-file", str(self.dir / "issue.md"))
        proc = subprocess.run([sys.executable, CLIENT, "propose", *args], cwd=self.work, env=env, capture_output=True, text=True)
        return proc.returncode, json.loads(proc.stdout)

    def items(self):
        return self.fake.items.get("example/fleet-a", [])

    def test_propose_opens_then_updates_a_pull_request(self):
        status, answer = self.propose("--head", "refs/heads/update/nixpkgs-0123456789ab")
        self.assertEqual((status, answer["result"]), (0, "ok"), answer)
        self.assertEqual(answer, {"result": "ok", "head": "refs/heads/update/nixpkgs-0123456789ab", "action": "opened", "kind": "pull request", "number": 1})
        [pull] = self.items()
        self.assertEqual(
            (pull["head"], pull["base"], pull["title"], pull["body"], pull["state"]),
            ("update/nixpkgs-0123456789ab", "master", "flake.lock: nixpkgs 1..2", "The change.\n", "open"),
        )
        status, answer = self.propose("--head", "refs/heads/update/nixpkgs-0123456789ab", title="flake.lock: nixpkgs 1..3", body="Newer.\n")
        self.assertEqual((answer["action"], answer["number"]), ("edited", 1), answer)
        self.assertEqual([(i["title"], i["body"]) for i in self.items()], [("flake.lock: nixpkgs 1..3", "Newer.\n")])
        # A token for pull requests and issues, for this repository alone.
        self.assertEqual(self.token_requests(), [(["fleet-a"], {"pull_requests": "write", "issues": "write", "contents": "read"})] * 2)
        self.assertEqual(
            [json.loads(r) for r in self.journal],
            [
                {
                    "op": "propose",
                    "repository": "a",
                    "task": "bump",
                    "head": "refs/heads/update/nixpkgs-0123456789ab",
                    "action": action,
                    "kind": "pull request",
                    "number": 1,
                    "result": "ok",
                    "reasons": [],
                }
                for action in ("opened", "edited")
            ],
        )
        recorded = [json.loads(line) for line in (self.dir / "answers.jsonl").read_text().splitlines()]
        self.assertEqual([(r["request"]["action"], r["answer"]["result"]) for r in recorded], [("open", "ok"), ("open", "ok")])
        for token in self.fake.tokens:
            self.assertNotIn(token, "".join(self.journal))

    def test_propose_closes(self):
        head = "refs/heads/update/nixpkgs-0123456789ab"
        self.propose("--head", head)
        status, answer = self.propose("--close", "--head", head, "--comment", "Superseded by update/nixpkgs-fedcba987654.")
        self.assertEqual((status, answer["action"], answer["kind"], answer["number"]), (0, "closed", "pull request", 1), answer)
        self.assertEqual(self.items()[0]["state"], "closed")
        self.assertEqual(self.fake.comments[("example/fleet-a", 1)], ["Superseded by update/nixpkgs-fedcba987654."])
        # Nothing open: nothing to do, and no failure.
        status, answer = self.propose("--close", "--head", head, "--comment", "Again.")
        self.assertEqual((status, answer["result"], answer["action"]), (0, "ok", "none"), answer)

    def test_propose_finds_a_pull_request_a_person_declined_behind_a_newer_one(self):
        head = "refs/heads/update/nixpkgs-0123456789ab"
        self.propose("--head", head)
        # Closed by the App itself, as superseded: nobody declined it.
        self.propose("--close", "--head", head, "--comment", "Superseded.")
        self.propose("--head", head)
        _, answer = self.propose("--find", "--head", head)
        self.assertEqual((answer["number"], answer.get("declined")), (2, None), answer)
        # Closed by a person, and opened again by the job.
        self.items()[1].update(state="closed", closed_by={"login": "alice", "type": "User"})
        self.propose("--head", head)
        _, answer = self.propose("--find", "--head", head)
        self.assertEqual((answer["number"], answer["declined"]), (3, 2), answer)
        # Merged isn't declined.
        self.items()[1]["merged_at"] = "2026-12-01T00:00:00Z"
        _, answer = self.propose("--find", "--head", head)
        self.assertNotIn("declined", answer)

    def test_propose_finds_the_open_pull_request_and_changes_nothing(self):
        """find answers with the branch's open pull request, and with none
        before one is opened and once a person closed it, leaving the
        branch; with a token that only reads them."""
        head = "refs/heads/update/nixpkgs-0123456789ab"
        status, answer = self.propose("--find", "--head", head)
        self.assertEqual((status, answer), (0, {"result": "ok", "head": head, "action": "none"}))
        self.propose("--head", head)
        status, answer = self.propose("--find", "--head", head)
        self.assertEqual((status, answer), (0, {"result": "ok", "head": head, "action": "found", "kind": "pull request", "number": 1}))
        self.items()[0]["state"] = "closed"
        status, answer = self.propose("--find", "--head", head)
        self.assertEqual((status, answer["action"], answer["declined"]), (0, "none", 1), answer)
        self.assertEqual([(i["state"], i["title"]) for i in self.items()], [("closed", "flake.lock: nixpkgs 1..2")])
        # Only the open is among what the run did, so updater-run tells it
        # from a run that only looked.
        recorded = [json.loads(line) for line in (self.dir / "answers.jsonl").read_text().splitlines()]
        self.assertEqual([r["request"]["action"] for r in recorded], ["open"])
        read, write = {"pull_requests": "read", "issues": "read"}, {"pull_requests": "write", "issues": "write", "contents": "read"}
        self.assertEqual([p for _, p in self.token_requests()], [read, write, read, read])
        self.assertEqual([json.loads(r)["action"] for r in self.journal], ["none", "opened", "found", "none"])

    def test_propose_finds_an_issue_where_pull_requests_cant_be_read(self):
        self.fake.granted = {"issues": "write"}
        head = "refs/heads/update/nixpkgs-0123456789ab"
        self.propose("--head", head, issue_body="The change.\n")
        status, answer = self.propose("--find", "--head", head)
        self.assertEqual((status, answer["action"], answer["kind"], answer["number"]), (0, "found", "issue", 1), answer)
        self.assertEqual([p for _, p in self.token_requests()][-2:], [{"pull_requests": "read", "issues": "read"}, {"issues": "read"}])

    def test_propose_find_looks_with_the_apply_off(self):
        """Finding changes nothing, so a dry run's answer is GitHub's."""
        head = "refs/heads/update/x"
        self.propose("--head", head)
        self.config["repositories"]["a"]["apply"] = False
        status, answer = self.propose("--find", "--head", head)
        self.assertEqual((status, answer["result"], answer["action"]), (0, "ok", "found"), answer)

    def test_propose_find_takes_no_text(self):
        env = dict(os.environ, UPDATER_SOCKET=self.socket_path, UPDATER_TASK="bump", UPDATER_DEFAULT_BRANCH="master")
        for extra in (["--close"], ["--comment", "x"], ["--title", "t"]):
            proc = subprocess.run(
                [sys.executable, CLIENT, "propose", "--find", "--head", "refs/heads/update/x", *extra], cwd=self.work, env=env, capture_output=True, text=True
            )
            self.assertEqual(proc.returncode, 2, (extra, proc.stderr))
        self.assertEqual(self.journal, [])

    def test_propose_with_an_issue_where_pull_requests_cant_be_opened(self):
        """An installation without pull requests: a token for issues alone,
        and an issue with lib.sh's marker, updated and then closed."""
        self.fake.granted = {"issues": "write"}
        head = "refs/heads/update/nixpkgs-0123456789ab"
        status, answer = self.propose("--head", head, issue_body="The change, and how to land it.\n")
        self.assertEqual((status, answer["action"], answer["kind"]), (0, "opened", "issue"), answer)
        [issue] = self.items()
        self.assertEqual(issue["body"], "<!-- proposal: update/nixpkgs-0123456789ab -> master -->\nThe change, and how to land it.\n")
        self.assertEqual([p for _, p in self.token_requests()], [{"pull_requests": "write", "issues": "write", "contents": "read"}, {"issues": "write"}])
        # lib.sh's own text starts with the marker already: not twice.
        body = "<!-- proposal: update/nixpkgs-0123456789ab -> master -->\nNewer.\n"
        status, answer = self.propose("--head", head, issue_body=body)
        self.assertEqual((answer["action"], answer["number"]), ("edited", 1), answer)
        self.assertEqual(self.items()[0]["body"], body)
        status, answer = self.propose("--close", "--head", head, "--comment", "Landed.")
        self.assertEqual((answer["action"], answer["kind"]), ("closed", "issue"), answer)
        self.assertEqual(self.items()[0]["state"], "closed")

    def test_propose_with_an_issue_when_github_refuses_the_pull_request(self):
        self.fake.no_new_pulls = True
        status, answer = self.propose("--head", "refs/heads/update/x")
        self.assertEqual((status, answer["action"], answer["kind"]), (0, "opened", "issue"), answer)
        self.assertEqual(self.items()[0]["body"], "<!-- proposal: update/x -> master -->\nThe change.\n")

    def test_propose_leaves_a_persons_issue_alone(self):
        """An issue a person opened that quotes the marker isn't the bot's."""
        self.fake.granted = {"issues": "write"}
        mark = "<!-- proposal: update/x -> master -->"
        self.fake.items["example/fleet-a"] = [{"number": 1, "state": "open", "title": "hm", "body": mark, "user": {"login": "someone", "type": "User"}}]
        status, answer = self.propose("--head", "refs/heads/update/x")
        self.assertEqual((answer["action"], answer["number"]), ("opened", 2), answer)
        self.assertEqual(self.items()[0]["body"], mark)

    def test_propose_refused_and_counted(self):
        good = {
            "op": "propose",
            "task": "bump",
            "action": "open",
            "head": "refs/heads/update/x",
            "base": "master",
            "title": "t",
            "body": "b",
            "issue_body": "b",
        }
        for change, reason in (
            ({"head": "refs/heads/master"}, "refs/heads/master isn't one of the task's proposals (refs/heads/update/*)"),
            ({"head": "refs/heads/update/../x"}, "'refs/heads/update/../x' isn't a valid branch ref"),
            ({"head": "update/x"}, "'update/x' isn't a valid branch ref"),
            ({"base": "release"}, "a proposal's base is the default branch, master, not 'release'"),
            ({"title": "two\nlines"}, "a proposal's title is one line of 1 to 256 characters"),
            ({"body": None}, "a proposal's body is text of up to 65536 characters"),
            ({"labels": ["x"]}, "a proposal to open takes no labels"),
            ({"action": "merge"}, "a proposal's action is open, close or find"),
            ({"action": "close"}, "a proposal to close takes no body, issue_body, title"),
            ({"action": "find"}, "a proposal to find takes no body, issue_body, title"),
            (
                {"action": "find", "title": None, "body": None, "issue_body": None, "head": "refs/heads/master"},
                "refs/heads/master isn't one of the task's proposals (refs/heads/update/*)",
            ),
            ({"task": "other"}, "refs/heads/update/x isn't one of the task's proposals (it has none)"),
        ):
            request = {**good, **change}
            if change.get("task") == "other":
                self.unit = "updater-a-other.service"
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
                s.connect(self.socket_path)
                s.sendall(json.dumps({k: v for k, v in request.items() if v is not None}).encode() + b"\n")
                answer = json.loads(s.makefile("rb").readline())
            self.unit = UNIT
            self.assertEqual(answer["result"], "refused", change)
            self.assertIn(reason, answer["reasons"], change)
        self.assertEqual(self.refusals(), {"a": {"bump": 11, "other": 1}})
        records = [json.loads(r) for r in self.journal]
        self.assertEqual({(r["op"], r["result"]) for r in records}, {("propose", "refused")})
        self.assertEqual(self.token_requests(), [])
        self.assertEqual(self.items(), [])

    def test_propose_from_another_tasks_unit_is_refused(self):
        status, answer = self.propose("--head", "refs/heads/update/x", task="other")
        self.assertEqual((status, answer["result"]), (1, "refused"), answer)
        self.assertIn("a proposal for other comes from updater-a-other.service, not from updater-a-bump.service", answer["reasons"])
        self.assertEqual(self.refusals(), {"a": {"other": 1}})
        status, answer = self.propose("--head", "refs/heads/update/x", task="nope")
        self.assertEqual(answer["reasons"], ["a has no task 'nope'"])
        self.assertEqual(self.refusals(), {"a": {"other": 1, "": 1}})
        self.assertEqual(self.token_requests(), [])

    def test_propose_dry_run(self):
        """A dry run mints the token it would act with, and does nothing
        with it."""
        self.config["repositories"]["a"]["apply"] = False
        status, answer = self.propose("--head", "refs/heads/update/x")
        self.assertEqual((status, answer), (0, {"result": "dry-run", "action": "open", "head": "refs/heads/update/x"}))
        status, answer = self.propose("--close", "--head", "refs/heads/update/x", "--comment", "Superseded.")
        self.assertEqual((status, answer["result"]), (0, "dry-run"))
        self.assertEqual(self.token_requests(), [(["fleet-a"], {"pull_requests": "write", "issues": "write", "contents": "read"})] * 2)
        self.assertEqual(self.items(), [])
        self.assertEqual([json.loads(r)["result"] for r in self.journal], ["dry-run", "dry-run"])
        # One that can't get it fails.
        self.fake.fail_with = 403
        status, answer = self.propose("--head", "refs/heads/update/x")
        self.assertEqual((status, answer["result"]), (1, "error"), answer)

    def test_propose_when_github_fails(self):
        self.fake.fail_with = 500
        status, answer = self.propose("--head", "refs/heads/update/x")
        self.assertEqual((status, answer["result"]), (1, "error"), answer)
        self.assertIn("HTTP 500", answer["reasons"][0])
        self.assertEqual(json.loads(self.journal[-1])["result"], "error")

    def test_peer_credentials(self):
        a, b = socket.socketpair()
        with a, b:
            peer = self.real_peer_of(b)
            try:
                os.close(b.getsockopt(socket.SOL_SOCKET, pusher.SO_PEERPIDFD))
                pinned = True
            except OSError:
                pinned = False
        self.assertEqual(peer.uid, os.getuid())
        if pinned:
            self.assertEqual(peer.unit, pusher.unit_of(os.getpid()))
        else:
            # An older kernel: no unit, so no push passes.
            self.assertEqual((peer.unit, peer.unknown), (None, "a process the kernel can't pin (SO_PEERPIDFD needs Linux 6.5)"))


if __name__ == "__main__":
    unittest.main()
