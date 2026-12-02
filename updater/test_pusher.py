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
    """A flake.lock whose one input is at rev."""
    source = {"type": "github", "owner": "NixOS", "repo": "nixpkgs"}
    nodes = {"nixpkgs": {"locked": {**source, "rev": rev * 40}, "original": source}, "root": {"inputs": {"nixpkgs": "nixpkgs"}}}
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
        self.fake = fake_github.Fake(pub, 1234, 5678)
        self.server = fake_github.serve(self.fake)

        self.remote = self.dir / "remote.git"
        self.sh("git", "init", "-q", "--bare", "-b", "master", str(self.remote))
        self.work = self.dir / "work"
        self.sh("git", "clone", "-q", str(self.remote), str(self.work))
        self.c0 = self.commit({"flake.lock": lock("1"), "README": "fleet\n"})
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

        # The pusher's socket: each connection served in turn, as systemd
        # would start one pusher per connection.
        self.socket_path = str(self.dir / "pusher.sock")
        self.listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.listener.bind(self.socket_path)
        self.listener.listen()
        threading.Thread(target=self.accept, daemon=True).start()

    def accept(self):
        real = pusher.peer_of

        def peer_of(sock):
            return pusher.Peer(real(sock).uid, self.unit)

        while True:
            try:
                conn, _ = self.listener.accept()
            except OSError:
                return
            with conn, mock.patch.object(pusher, "peer_of", peer_of):
                self.pusher.serve(conn)

    def tearDown(self):
        self.listener.close()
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
        new = self.commit({"flake.lock": lock("2")})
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
        self.config["repositories"]["a"]["apply"] = False
        new = self.commit({"flake.lock": lock("2")})
        status, answer = self.push("--ref", "refs/heads/master", "--new", new)
        self.assertEqual((status, answer["result"]), (0, "dry-run"), answer)
        self.assertEqual(self.remote_ref("refs/heads/master"), self.c0)
        self.assertNotIn({"contents": "write"}, [p for _, p in self.token_requests()])

    def test_refused_and_counted(self):
        new = self.commit({"README": "changed\n"})
        status, answer = self.push("--ref", "refs/heads/master", "--new", "HEAD")
        self.assertEqual((status, answer["result"]), (1, "refused"), answer)
        self.assertEqual(answer["reasons"], ["refs/heads/master: changes paths outside the task's paths: README"])
        self.assertEqual(
            [json.loads(r) for r in self.journal],
            [{"repository": "a", "task": "bump", "ref": "refs/heads/master", "old": self.c0, "new": new, "result": "refused", "reasons": answer["reasons"]}],
        )
        self.assertEqual(self.remote_ref("refs/heads/master"), self.c0)
        self.assertEqual(self.refusals(), {"a": {"bump": 1}})
        self.assertNotIn({"contents": "write"}, [p for _, p in self.token_requests()])

    def test_ref_moved_under_the_request(self):
        new = self.commit({"flake.lock": lock("2")})
        status, answer = self.push("--ref", "refs/heads/master", "--new", new, "--old", "1" * 40)
        self.assertEqual(answer["result"], "refused", answer)
        self.assertIn("moved", answer["reasons"][0])
        # Logged, but a lost race isn't counted: refusals alarm at once.
        self.assertEqual([json.loads(r)["result"] for r in self.journal], ["refused"])
        self.assertFalse((self.dir / "state" / "refusals.json").exists())

    def test_proposal_created_force_updated_and_deleted(self):
        first = self.commit({"flake.lock": lock("3")})
        self.assertEqual(self.push("--ref", "refs/heads/update/x", "--new", first)[1]["result"], "pushed")
        self.assertEqual(self.remote_ref("refs/heads/update/x"), first)
        self.sh("git", "fetch", "-q", "origin", cwd=self.work)
        second = self.commit({"flake.lock": lock("4")}, parent=self.c0)
        status, answer = self.push("--ref", "refs/heads/update/x", "--new", second)
        self.assertEqual((status, answer["result"]), (0, "pushed"), answer)
        self.assertEqual(answer["updates"][0]["proposal"], True)
        self.assertEqual(self.remote_ref("refs/heads/update/x"), second)
        self.sh("git", "fetch", "-q", "origin", cwd=self.work)
        self.assertEqual(self.push("--ref", "refs/heads/update/x", "--delete")[1]["result"], "pushed")
        self.assertIsNone(self.remote_ref("refs/heads/update/x"))

    def test_deploy(self):
        new = self.commit({"flake.lock": lock("2")})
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

    def test_unclassified_ref(self):
        """A ref the configuration leaves in no class is refused before
        anything is fetched or minted."""
        self.sh("git", "push", "-q", "origin", f"{self.c0}:refs/heads/unclassified", cwd=self.work)
        self.sh("git", "fetch", "-q", "origin", cwd=self.work)
        new = self.commit({"flake.lock": lock("2")})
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
            (b'{"op": "delete-everything"}\n', "the request isn't a read-token or push"),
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
        new = self.commit({"flake.lock": lock("2")})
        request = {"op": "push", "task": "bump", "updates": [{"ref": "refs/heads/master", "old": self.c0, "new": new}], "bundle": "aGVsbG8="}
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
            s.connect(self.socket_path)
            s.sendall(json.dumps(request).encode() + b"\n")
            answer = json.loads(s.makefile("rb").readline())
        self.assertEqual(answer["result"], "refused")
        self.assertIn("the bundle doesn't apply", answer["reasons"][0])

    def test_peer_credentials(self):
        a, b = socket.socketpair()
        with a, b:
            peer = pusher.peer_of(b)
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
