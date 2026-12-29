"""Tests for promote.py, the part that reads git, the cluster and Nix: a real
git remote with SSH- and GPG-signed commits, and fake `nix`, `kubectl` and
`gh` on PATH that answer from JSON files. Run: python3 -m unittest (in this
directory).
"""

import argparse
import contextlib
import copy
import http.server
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import types
import unittest
from pathlib import Path
from unittest import mock

import promote

NIX = r"""import json, os, re, sys
fake = os.environ["FAKE"]
args = sys.argv[1:]
ref = next(a for a in args if "#" in a)
attr = ref.split("#", 1)[1]
m = re.search(r"\?rev=([0-9a-f]+)", ref)
rev = m.group(1) if m else "HEAD"
names = re.findall(r'"([^"]+)"', args[args.index("--apply") + 1]) if "--apply" in args else []
with open(f"{fake}/nix-calls", "a") as log:
    log.write(json.dumps({"attr": attr, "names": names}) + "\n")
if attr == "rolloutPlan":
    print(open(f"{fake}/plan.json").read())
    sys.exit(0)
fps = json.load(open(f"{fake}/fingerprints.json"))
if rev not in fps or any(n not in fps[rev] for n in names):
    print(f"error: attribute missing at {rev}", file=sys.stderr)
    sys.exit(1)
print(json.dumps({n: fps[rev][n] for n in names}))
"""

KUBECTL = r"""import json, os, sys
if os.path.exists(os.environ["FAKE"] + "/kubectl-down"):
    print("The connection to the server 198.51.100.7:6443 was refused - did you specify the right host or port?", file=sys.stderr)
    sys.exit(1)
if os.path.exists(os.environ["FAKE"] + "/kubectl-garbage"):
    print("<html>not the API</html>")
    sys.exit(0)
kind = sys.argv[sys.argv.index("get") + 1]
print(json.dumps({"items": json.load(open(os.environ["FAKE"] + "/cluster.json")).get(kind, [])}))
"""

GH = r"""import json, os, re, sys
if os.path.exists(os.environ["FAKE"] + "/gh-fails"):
    # As gh does: an HTTP error's response body on stdout, even with --jq.
    print('{"message":"Not Found","status":"404"}')
    print("gh: Not Found (HTTP 404)", file=sys.stderr)
    sys.exit(1)
query = " ".join(sys.argv)
m = re.search(r"head_sha=([0-9a-f]+)", query)
fake = os.environ["FAKE"]
if "status=success" in query:
    # passed.json lists the commits whose check run passed.
    print(1 if m and m.group(1) in json.load(open(fake + "/passed.json")) else 0)
    sys.exit(0)
if os.path.exists(fake + "/lost-lookup-fails"):
    print('{"message":"Server Error","status":"502"}')
    print("gh: Server Error (HTTP 502)", file=sys.stderr)
    sys.exit(1)
# A commit's newest check run (check-runs.json, by commit; none unless
# listed), and that run's jobs (jobs.json).
if "/jobs?" in query:
    jobs = json.load(open(fake + "/jobs.json"))
    # jobs-total: how many jobs the run has, when more than the page.
    total = int(open(fake + "/jobs-total").read()) if os.path.exists(fake + "/jobs-total") else len(jobs)
    print(json.dumps({"total_count": total, "jobs": jobs}))
else:
    runs = json.load(open(fake + "/check-runs.json")) if os.path.exists(fake + "/check-runs.json") else {}
    print(json.dumps({"workflow_runs": [runs[m.group(1)]] if m and m.group(1) in runs else []}))
"""

STAGING, PROD = ["s1"], ["p1", "p2"]


def step(name, status="completed", conclusion="success"):
    return {"name": name, "status": status, "conclusion": conclusion}


def check_run(attempt=1, conclusion="failure", status="completed"):
    return {"id": 77, "run_attempt": attempt, "status": status, "conclusion": conclusion, "html_url": "https://github.com/example/fleet/actions/runs/77"}


OLD_STATE = "0" * 40


def fp(**over):
    return {
        "toplevel": "t0",
        "kernel": "k0",
        "kernelVersion": "6.18.4",
        "initrd": "i",
        "systemd": "s",
        "kernelParams": [],
        "kernelModules": [],
        "inhibitors": {},
        "nixosRelease": "26.05",
        **over,
    }


def node(name, revision, rollbacks=0, readiness="ok", age=0, ready=True):
    ann = {
        "revision": revision,
        "boot-revision": revision,
        "reboot-required": "false",
        "reboot-held": "",
        "health": "ok",
        "readiness": readiness,
        "rollbacks": str(rollbacks),
        "boot-id": "boot-1",
        "kernel": "6.18.4",
        "trial": "none",
        "boot-check": "none",
        "reported-at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() - age)),
    }
    return {
        "metadata": {"name": name, "annotations": {"nixos.ethpandaops.io/" + k: v for k, v in ann.items()}, "labels": {}},
        "spec": {},
        "status": {"conditions": [{"type": "Ready", "status": str(ready)}], "nodeInfo": {"bootID": "boot-1", "kernelVersion": "6.18.4"}},
    }


class Fleet(unittest.TestCase):
    def setUp(self):
        self.dir = Path(tempfile.mkdtemp(prefix="promoter-test-"))
        self.fake = self.dir / "fake"
        bin_dir = self.dir / "bin"
        self.fake.mkdir()
        bin_dir.mkdir()
        for name, text in (("nix", NIX), ("kubectl", KUBECTL), ("gh", GH)):
            # This interpreter, not /usr/bin/env: the Nix build sandbox has none.
            (bin_dir / name).write_text(f"#!{sys.executable}\n{text}")
            (bin_dir / name).chmod(0o755)
        self.env = dict(os.environ)
        os.environ.update(
            {
                "PATH": f"{bin_dir}:{os.environ['PATH']}",
                "FAKE": str(self.fake),
                "GITHUB_REPOSITORY": "example/fleet",
                "GIT_CONFIG_GLOBAL": "/dev/null",
                "GIT_CONFIG_NOSYSTEM": "1",
            }
        )
        for var in ("ROLLOUT_DISCORD_WEBHOOK", "ROLLOUT_RUN_URL", "GITHUB_RUN_ID", "GITHUB_SERVER_URL"):
            os.environ.pop(var, None)
        for var in ("GIT_AUTHOR_NAME", "GIT_COMMITTER_NAME"):
            os.environ[var] = "Test"
        for var in ("GIT_AUTHOR_EMAIL", "GIT_COMMITTER_EMAIL"):
            os.environ[var] = "t@example.org"

        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(self.dir / "key")], check=True)
        pub = (self.dir / "key.pub").read_text().split()
        self.signers = f"t@example.org {pub[0]} {pub[1]}\n"
        self.remote = self.dir / "remote.git"
        self.work = self.dir / "work"
        self.sh("git", "init", "-q", "--bare", "-b", "master", str(self.remote), cwd=self.dir)
        self.sh("git", "init", "-q", "-b", "master", str(self.work), cwd=self.dir)
        for k, v in (("gpg.format", "ssh"), ("user.signingkey", str(self.dir / "key")), ("commit.gpgsign", "true")):
            self.git("config", k, v)
        self.git("remote", "add", "origin", str(self.remote))
        self.c0 = self.commit("start", {"flake.lock": self.lock("n0"), "README": "fleet\n"})
        self.c1 = self.commit("change", {"README": "fleet 1\n"})
        for h in STAGING + PROD:
            self.git("push", "-q", "origin", f"{self.c0}:refs/heads/deploy/{h}")
        self.git("push", "-q", "origin", "master")

        self.plan = self.make_plan()
        self.write("plan.json", self.plan)
        self.write("passed.json", [self.c0, self.c1])
        self.fps = {self.c0: {h: fp() for h in STAGING + PROD}, self.c1: {h: fp(toplevel="t1") for h in STAGING + PROD}}
        self.write("fingerprints.json", self.fps)
        self.set_cluster({h: self.c0 for h in STAGING + PROD})

    def tearDown(self):
        os.environ.clear()
        os.environ.update(self.env)
        shutil.rmtree(self.dir)

    # Helpers

    def sh(self, *cmd, cwd=None, check=True):
        return subprocess.run(cmd, cwd=cwd or self.work, check=check, text=True, capture_output=True).stdout.strip()

    def git(self, *args):
        return self.sh("git", *args)

    def write(self, name, data):
        (self.fake / name).write_text(json.dumps(data))

    def lock(self, nixpkgs_rev):
        return (
            json.dumps(
                {
                    "nodes": {
                        "nixpkgs": {"locked": {"rev": nixpkgs_rev}},
                        "nixos-modules": {"locked": {"rev": "m0"}},
                        "root": {"inputs": {"nixpkgs": "nixpkgs"}},
                    },
                    "version": 7,
                },
                indent=2,
            )
            + "\n"
        )

    def commit(self, message, files, sign=True, push=False):
        """sign: True signs with the SSH key, a GPG key's user ID with that key."""
        for name, text in files.items():
            path = self.work / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)
            self.git("add", name)
        gpg = ["-c", "gpg.format=openpgp", "-c", f"user.signingkey={sign}"] if isinstance(sign, str) else []
        self.git(*gpg, "commit", "-q", "-m", message, *([] if sign else ["--no-gpg-sign"]))
        if push:
            self.git("push", "-q", "origin", "master")
        return self.git("rev-parse", "HEAD")

    def make_plan(self):
        def host(env, n, canary=False):
            return {
                "env": env,
                "fleet": "fleet",
                "group": "g",
                "canary": canary,
                "lead": False,
                "node": f"n-{n}",
                "deployBranch": f"deploy/{n}",
                "readinessMinutes": 0,
                "trialMinutes": 0,
            }

        soak = {"switch": 5, "reboot": 20, "kernel-series": 60, "release": 60}
        return {
            "fleet": "fleet",
            "environmentOrder": ["staging", "production"],
            "environments": {
                "staging": {"waves": [{"name": "g", "hosts": STAGING}]},
                "production": {"waves": [{"name": "canary", "hosts": ["p1"]}, {"name": "g", "hosts": ["p2"]}]},
            },
            "hosts": {"s1": host("staging", "s1"), "p1": host("production", "p1", True), "p2": host("production", "p2")},
            "classes": [
                {"name": "switch"},
                {"name": "reboot", "fields": ["kernel", "initrd", "systemd", "kernelParams", "kernelModules", "inhibitors"]},
                {"name": "kernel-series", "series": ["kernelVersion"]},
                {"name": "release", "fields": ["nixosRelease"]},
            ],
            "groupCanaries": True,
            "soak": {"staging": soak, "production": soak},
            "canaryExtra": {"switch": 30, "reboot": 240, "kernel-series": 1440, "release": 1440},
            "promote": {"switch": 60, "reboot": 360, "kernel-series": 1440, "release": 1440},
            "urgent": {"soak": 10, "promote": 60},
            "budgets": {
                "deploy": 20,
                "lock": 125,
                "drain": 20,
                "boot": 20,
                "readyMargin": 5,
                "regression": 30,
                "watchGrace": 10,
                "waitNotice": 120,
                "repost": 240,
            },
            "windows": {},
            "alarms": [],
            "approveEvery": [],
            "sourceBranch": "master",
            "stateBranch": "rollout-state",
            "holdFile": "rollout/hold",
            "checkWorkflow": "check.yaml",
            "vulnixWhitelist": "vulnix-whitelist.toml",
            "allowedSigners": self.signers,
        }

    def set_cluster(self, running, **node_over):
        self.write("cluster.json", {"nodes": [node(f"n-{h}", rev, **node_over.get(h, {})) for h, rev in running.items()]})

    def promoter(self, env, apply=True, action="run", commit=None, eval_batch=10, max_steps=60, no_new_target=False, hold=""):
        args = argparse.Namespace(
            env=env,
            apply=apply,
            action=action,
            commit=commit,
            context=None,
            no_new_target=no_new_target,
            hold=hold,
            repo=str(self.work),
            remote="origin",
            plan="rolloutPlan",
            max_steps=max_steps,
            eval_batch=eval_batch,
        )
        return promote.Promoter(args)

    def run_env(self, env, **kw):
        """A run's exit code, and its log and errors."""
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            code = self.promoter(env, **kw).step()
        return code, out.getvalue()

    def nix_calls(self):
        """Each `nix eval` so far: the attribute, and the hosts it evaluated."""
        path = self.fake / "nix-calls"
        return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []

    def in_flight(self, state, minutes):
        """s1 moved to c1 three hours ago and was last seen in `state`, since
        `minutes` ago."""
        now = int(time.time())
        self.git("push", "-q", "origin", f"{self.c1}:refs/heads/deploy/s1")
        hs = {"target": self.c1, "class": "reboot", "intent": True, "advancedAt": now - 3 * 3600, "counts": 0, "bootId": "boot-1"}
        hs.update({"state": state, "stateSince": now - minutes * 60})
        self.put_state("staging", {"target": self.c1, "startedAt": now - 3 * 3600, "baseline": {}, "hosts": {"s1": hs}})
        return hs

    def remote_ref(self, ref):
        return self.sh("git", "--git-dir", str(self.remote), "rev-parse", "--verify", "--quiet", ref, check=False)

    def state(self, env):
        out = self.sh("git", "--git-dir", str(self.remote), "show", f"rollout-state:{env}.json", check=False)
        return json.loads(out) if out else {}

    def put_state(self, env, state):
        repo = promote.Repo(str(self.work), "origin")
        repo.fetch()
        repo.read_state("rollout-state", env)
        repo.write_state("rollout-state", env, state, "test")


class Promote(Fleet):
    def test_the_move_is_recorded_before_the_branch_is_pushed(self):
        hook = self.remote / "hooks" / "pre-receive"
        hook.write_text("#!/bin/sh\nwhile read old new ref; do case $ref in refs/heads/deploy/*) exit 1;; esac; done\n")
        hook.chmod(0o755)
        with self.assertRaises(RuntimeError):
            self.run_env("staging")
        self.assertEqual(self.state("staging")["hosts"]["s1"]["target"], self.c1)
        self.assertEqual(self.remote_ref("deploy/s1"), self.c0)
        hook.unlink()
        _, out = self.run_env("staging")
        self.assertIn("push s1", out)
        self.assertEqual(self.remote_ref("deploy/s1"), self.c1)

    def test_a_hold_on_the_head_of_master_stops_a_roll_of_an_older_commit(self):
        self.put_state("staging", {"staged": [{"commit": self.c1, "at": int(time.time()) - 86400, "class": "switch"}], "convergedTarget": self.c1})
        self.commit("hold", {"rollout/hold": "\n"}, push=True)
        _, out = self.run_env("production")
        self.assertIn("rollout/hold exists on master", out)
        self.assertEqual(self.remote_ref("deploy/p1"), self.c0)
        self.assertEqual(self.state("production")["target"], self.c1)

    def test_an_unsigned_commit_halts_at_once(self):
        c2 = self.commit("unsigned", {"README": "fleet 2\n"}, sign=False, push=True)
        self.write("passed.json", [self.c0, self.c1, c2])
        self.fps[c2] = {h: fp(toplevel="t2") for h in STAGING + PROD}
        self.write("fingerprints.json", self.fps)
        code, out = self.run_env("staging")
        self.assertEqual(code, 1)
        self.assertIn("not signed by an allowed key", out)
        self.assertEqual(self.remote_ref("deploy/s1"), self.c0)

    def gpg_keys(self):
        """GPG keys without a passphrase: other, signer and unlisted; returns
        each one's armored public key."""
        os.environ["GNUPGHOME"] = str(self.dir / "gnupg")
        (self.dir / "gnupg").mkdir(mode=0o700)
        self.addCleanup(subprocess.run, ["gpgconf", "--kill", "all"], env=dict(os.environ), capture_output=True)
        for name in ("other", "signer", "unlisted"):
            self.sh("gpg", "--batch", "--passphrase", "", "--quick-gen-key", f"{name} <{name}@example.org>", "ed25519", "sign", "never")
        return {name: self.sh("gpg", "--armor", "--export", f"{name}@example.org") for name in ("other", "signer", "unlisted")}

    def gpg_signed(self, key):
        """Halts or not on a commit the key signed, on top of the SSH-signed c1."""
        c2 = self.commit("gpg", {"README": "fleet 2\n"}, sign=f"{key}@example.org", push=True)
        self.write("passed.json", [self.c0, self.c1, c2])
        self.fps[c2] = {h: fp(toplevel="t2") for h in STAGING + PROD}
        self.write("fingerprints.json", self.fps)
        return c2, *self.run_env("staging")

    def test_a_commit_signed_by_a_listed_gpg_key_moves(self):
        # One armored block of two keys, the signer's second, as gpg exports them.
        self.gpg_keys()
        self.plan["gpgPublicKeys"] = [self.sh("gpg", "--armor", "--export", "other@example.org", "signer@example.org")]
        self.write("plan.json", self.plan)
        c2, code, out = self.gpg_signed("signer")
        self.assertEqual(code, 0, out)
        self.assertEqual(self.remote_ref("deploy/s1"), c2)

    def test_a_commit_signed_by_an_unlisted_gpg_key_halts(self):
        keys = self.gpg_keys()
        self.plan["gpgPublicKeys"] = [keys["other"], keys["signer"]]
        self.write("plan.json", self.plan)
        c2, code, out = self.gpg_signed("unlisted")
        self.assertEqual(code, 1)
        self.assertIn(f"not signed by an allowed key: {c2[:12]}", out)
        self.assertEqual(self.remote_ref("deploy/s1"), self.c0)

    def test_a_gpg_key_files_second_block_counts_for_nothing_as_with_comin(self):
        keys = self.gpg_keys()
        self.plan["gpgPublicKeys"] = [keys["other"] + "\n" + keys["signer"]]
        self.write("plan.json", self.plan)
        c2, code, out = self.gpg_signed("signer")
        self.assertEqual(code, 1)
        self.assertIn(f"not signed by an allowed key: {c2[:12]}", out)

    def test_a_gpg_key_file_that_doesnt_import_stops_the_run_before_anything_moves(self):
        keys = self.gpg_keys()
        self.plan["gpgPublicKeys"] = [keys["signer"], "not a key\n"]
        self.write("plan.json", self.plan)
        with self.assertRaisesRegex(RuntimeError, "the hosts' GPG key file 2 of 2 doesn't import"):
            self.gpg_signed("signer")
        self.assertEqual(self.remote_ref("deploy/s1"), self.c0)

    def test_a_gpg_key_file_whose_first_block_isnt_a_key_stops_the_run(self):
        """comin reads the first armored block alone, whatever it is: a key
        after a signature block counts for nothing, and the file stops the
        run as it stops comin."""
        keys = self.gpg_keys()
        signature = subprocess.run(
            ["gpg", "--batch", "--armor", "--local-user", "other@example.org", "--detach-sign"], input="x\n", text=True, capture_output=True, check=True
        ).stdout
        self.plan["gpgPublicKeys"] = [signature + "\n" + keys["signer"]]
        self.write("plan.json", self.plan)
        with self.assertRaisesRegex(RuntimeError, "the hosts' GPG key file 1 of 1 doesn't import"):
            self.gpg_signed("signer")
        self.assertEqual(self.remote_ref("deploy/s1"), self.c0)

    def test_with_only_gpg_keys_an_ssh_signed_commit_halts(self):
        keys = self.gpg_keys()
        self.plan["allowedSigners"] = None
        self.plan["gpgPublicKeys"] = [keys["signer"]]
        self.write("plan.json", self.plan)
        _, code, out = self.gpg_signed("signer")
        self.assertEqual(code, 1)
        # c1 alone: the GPG-signed commit on top is fine.
        self.assertIn(f"halt s1 not signed by an allowed key: {self.c1[:12]}\n", out)

    def test_a_check_lookup_that_fails_stops_the_run_before_anything_moves(self):
        self.write("passed.json", [self.c0])
        (self.fake / "gh-fails").write_text("")
        with self.assertRaisesRegex(RuntimeError, "HTTP 404"):
            self.run_env("staging")
        self.assertEqual(self.remote_ref("deploy/s1"), self.c0)
        self.assertEqual(self.state("staging"), {})

    def test_a_commit_whose_check_failed_isnt_rolled(self):
        self.commit("fails its check", {"README": "fleet 2\n"}, push=True)
        self.assertEqual(self.run_env("staging")[0], 0)
        self.assertEqual((self.state("staging")["target"], self.remote_ref("deploy/s1")), (self.c1, self.c1))

    def test_a_check_that_only_lost_its_runner_gets_a_notice_with_the_rerun_command_once_per_attempt(self):
        c2 = self.commit("lost its runner", {"README": "fleet 2\n"}, push=True)
        self.write("check-runs.json", {c2: check_run()})
        self.write(
            "jobs.json",
            [
                {"name": "checks", "conclusion": "success", "steps": [step("Set up job"), step("Build")]},
                # Lost mid-step, and lost before its first step.
                {"name": "eval", "conclusion": "failure", "steps": [step("Set up job"), step("Evaluate", "in_progress", None), step("Post", "pending", None)]},
                {"name": "plan", "conclusion": "failure", "steps": []},
            ],
        )
        code, out = self.run_env("staging")
        self.assertEqual(code, 0, out)
        self.assertIn(
            f"{c2[:12]}'s check lost its runner: lost its runner\nThe runner of eval, plan stopped answering, and no step failed: "
            "GitHub lost the runner, or the job ran its own runner out of memory.",
            out,
        )
        self.assertIn("`gh run rerun 77 --failed -R example/fleet`", out)
        self.assertNotIn("again", out)
        # Nothing newer rolls, and the wait is counted as before.
        self.assertEqual(self.state("staging")["target"], self.c1)
        self.assertEqual(self.state("staging")["unchecked"]["commit"], c2)
        self.assertEqual(self.state("staging")["lostRunner"], "77/1")
        code, out = self.run_env("staging")
        self.assertEqual(code, 0, out)
        self.assertNotIn("lost its runner", out)
        # A re-run whose runner was lost again: a notice for it, which asks
        # for the job's memory to be checked first.
        self.write("check-runs.json", {c2: check_run(attempt=2)})
        code, out = self.run_env("staging")
        self.assertIn(f"{c2[:12]}'s check lost its runner again: lost its runner\nOn attempt 2, the runner of eval, plan stopped answering again", out)
        self.assertIn("Check the job's memory before another re-run", out)
        self.assertIn("`gh run rerun 77 --failed -R example/fleet`", out)
        self.assertEqual(self.state("staging")["lostRunner"], "77/2")

    def test_a_check_that_failed_on_its_merits_ran_out_of_time_or_is_still_going_gets_no_lost_runner_notice(self):
        c2 = self.commit("fails its check", {"README": "fleet 2\n"}, push=True)
        lost = {"name": "eval", "conclusion": "failure", "steps": [step("Set up job"), step("Evaluate", "in_progress", None)]}
        for run, jobs in (
            # A failed step.
            (check_run(), [{"name": "eval", "conclusion": "failure", "steps": [step("Set up job"), step("Evaluate", conclusion="failure"), step("Post")]}]),
            # One job lost, another failed on its own.
            (check_run(), [lost, {"name": "checks", "conclusion": "failure", "steps": [step("Set up job"), step("Build", conclusion="failure")]}]),
            # One job lost, another out of time, as GitHub reports either.
            (check_run(), [lost, {"name": "checks", "conclusion": "cancelled", "steps": [step("Set up job"), step("Build", conclusion="cancelled")]}]),
            (check_run(), [{"name": "checks", "conclusion": "timed_out", "steps": [step("Set up job"), step("Build", conclusion="cancelled")]}, lost]),
            # One job lost, another cancelled before it started, or mid-step.
            (check_run(), [lost, {"name": "checks", "conclusion": "cancelled", "steps": []}]),
            (check_run(), [lost, {"name": "checks", "conclusion": "cancelled", "steps": [step("Set up job"), step("Build", "in_progress", None)]}]),
            # Out of time: cancelled, every step completed.
            (
                check_run(),
                [
                    {
                        "name": "eval",
                        "conclusion": "cancelled",
                        "steps": [step("Set up job"), step("Evaluate", conclusion="cancelled"), step("Post", conclusion="skipped")],
                    }
                ],
            ),
            # Still running, or passed after all.
            (check_run(status="in_progress", conclusion=None), [lost]),
            # More jobs than the page holds: a failed step may be on the next.
            (check_run(), [lost] * 2),
            (check_run(conclusion="success"), [lost]),
        ):
            self.write("check-runs.json", {c2: run})
            self.write("jobs.json", jobs)
            (self.fake / "jobs-total").write_text("101" if jobs == [lost] * 2 else str(len(jobs)))
            code, out = self.run_env("staging")
            self.assertEqual(code, 0, out)
            self.assertNotIn("lost its runner", out, jobs)
            self.assertEqual(self.state("staging")["unchecked"]["commit"], c2)
            self.assertNotIn("lostRunner", self.state("staging"))

    def test_a_lost_runner_lookup_that_fails_is_logged_and_changes_nothing_else(self):
        c2 = self.commit("lost its runner", {"README": "fleet 2\n"}, push=True)
        (self.fake / "lost-lookup-fails").write_text("")
        code, out = self.run_env("staging")
        self.assertEqual(code, 0, out)
        self.assertIn(f"couldn't tell whether {c2[:12]}'s check lost its runner", out)
        self.assertEqual((self.state("staging")["target"], self.state("staging")["unchecked"]["commit"]), (self.c1, c2))

    def test_without_allowed_signers_an_unsigned_commit_moves(self):
        # A fleet with no allowedSignersFile: write access is the trust line.
        self.plan["allowedSigners"] = None
        self.write("plan.json", self.plan)
        c2 = self.commit("unsigned", {"README": "fleet 2\n"}, sign=False, push=True)
        self.write("passed.json", [self.c0, self.c1, c2])
        self.fps[c2] = {h: fp(toplevel="t2") for h in STAGING + PROD}
        self.write("fingerprints.json", self.fps)
        code, out = self.run_env("staging")
        self.assertEqual(code, 0, out)
        self.assertEqual(self.remote_ref("deploy/s1"), c2)

    def test_the_class_comes_from_what_the_host_runs_not_its_branch(self):
        # s1's branch is at c1, but a trial revert left it running c0.
        self.git("push", "-q", "origin", f"{self.c1}:refs/heads/deploy/s1")
        self.put_state("staging", {"target": self.c1, "convergedTarget": self.c1, "staged": []})
        c2 = self.commit("next", {"README": "fleet 2\n"}, push=True)
        self.write("passed.json", [self.c0, self.c1, c2])
        self.fps[self.c1] = {h: fp(toplevel="t1", kernel="k1") for h in STAGING + PROD}
        self.fps[c2] = {h: fp(toplevel="t2", kernel="k1") for h in STAGING + PROD}
        self.write("fingerprints.json", self.fps)
        _, out = self.run_env("staging", apply=False)
        self.assertIn("staging: advance s1 reboot", out)

    def test_a_report_made_while_the_run_classified_isnt_dated_in_the_future(self):
        # The run started 10 minutes before it classified s1 and read the
        # Nodes again; s1 reported in between, with no alarm.
        self.plan["alarms"] = ["smart"]
        self.write("plan.json", self.plan)
        cluster = json.loads((self.fake / "cluster.json").read_text())
        for n in cluster["nodes"]:
            n["metadata"]["annotations"]["nixos.ethpandaops.io/alarms"] = ""
        self.write("cluster.json", cluster)
        p = self.promoter("staging", apply=False)
        p.now -= 600
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            p.step()
        self.assertNotIn("in the future", out.getvalue())
        self.assertIn("staging: advance s1 switch", out.getvalue())

    def moved_by_hand(self, hosts):
        """c2, a commit past c1 whose check passed, on the hosts' branches as
        a person pushed it, and running on them, as their reports from 5
        minutes ago say."""
        c2 = self.commit("by hand", {"README": "fleet 2\n"}, push=True)
        self.write("passed.json", [self.c0, self.c1, c2])
        self.fps[c2] = {h: fp(toplevel="t2", kernel="k2") for h in STAGING + PROD}
        self.write("fingerprints.json", self.fps)
        for h in hosts:
            self.git("push", "-q", "origin", f"{c2}:refs/heads/deploy/{h}")
        self.set_cluster({h: c2 if h in hosts else self.c0 for h in STAGING + PROD}, **{h: {"age": 300} for h in STAGING + PROD})
        return c2

    def test_a_first_run_on_branches_a_person_pushed_past_the_target_moves_nothing_and_converges(self):
        # Production was rolled by hand to c2, past c1, the newest commit staging staged.
        c2 = self.moved_by_hand(PROD)
        self.put_state("staging", {"staged": [{"commit": self.c1, "at": int(time.time()) - 86400, "class": "switch"}], "convergedTarget": self.c1})
        code, out = self.run_env("production")
        self.assertEqual(code, 0, out)
        self.assertIn(f"p1 was moved outside the promoter to {c2[:12]}, past the target {self.c1[:12]} (reboot): already settled", out)
        self.assertEqual((self.remote_ref("deploy/p1"), self.remote_ref("deploy/p2")), (c2, c2))
        state = self.state("production")
        self.assertEqual((state["convergedTarget"], state.get("halted")), (self.c1, None))
        self.assertEqual({h: (hs["branch"], hs["outside"]) for h, hs in state["hosts"].items()}, {"p1": (c2, True), "p2": (c2, True)})

    def test_a_branch_a_person_pushed_past_a_recorded_move_is_adopted_not_pushed_again(self):
        self.run_env("staging")
        self.assertEqual(self.remote_ref("deploy/s1"), self.c1)
        c2 = self.moved_by_hand(["s1"])
        code, out = self.run_env("staging")
        self.assertEqual(code, 0, out)
        self.assertEqual(self.remote_ref("deploy/s1"), c2)
        state = self.state("staging")
        self.assertEqual((state["hosts"]["s1"]["branch"], state["convergedTarget"]), (c2, self.c1))

    def test_a_host_a_person_moved_to_the_target_is_waited_for_then_staged_with_its_class(self):
        # Staging's roll from c0 to c1 began; a person pushed s1 to c1 before
        # the promoter moved it, and s1 still runs c0.
        self.put_state("staging", {"target": self.c1, "convergedTarget": self.c0, "startedAt": int(time.time()), "baseline": {}, "hosts": {}})
        self.git("push", "-q", "origin", f"{self.c1}:refs/heads/deploy/s1")
        code, out = self.run_env("staging")
        self.assertEqual(code, 0, out)
        self.assertIn(f"staging: wait s1 deploy: runs {self.c0[:12]}", out)
        self.assertEqual(self.state("staging")["convergedTarget"], self.c0)
        # Once it runs c1 it settles, and c1 is staged as the switch it was
        # from c0, which production takes without an approval.
        self.set_cluster({"s1": self.c1, "p1": self.c0, "p2": self.c0})
        code, out = self.run_env("staging")
        self.assertEqual(code, 0, out)
        state = self.state("staging")
        entry = state["staged"][-1]
        self.assertEqual((state["convergedTarget"], entry["commit"], entry["class"], entry.get("needsApproval")), (self.c1, self.c1, "switch", None))

    def test_a_later_host_whose_branch_already_has_the_target_doesnt_count_toward_its_class(self):
        # Production was moved by hand to c2, a reboot past c1.
        self.moved_by_hand(PROD)
        entry = self.converge()["staged"][-1]
        self.assertEqual((entry["class"], entry.get("needsApproval")), ("switch", None))

    def test_a_commit_that_does_not_evaluate_halts(self):
        del self.fps[self.c1]["s1"]
        self.write("fingerprints.json", self.fps)
        code, out = self.run_env("staging")
        self.assertEqual(code, 1)
        self.assertIn("doesn't evaluate", out)

    def test_production_takes_nothing_staging_halted_on_or_abandoned(self):
        staged = {"staged": [{"commit": self.c1, "at": int(time.time()) - 86400, "class": "switch"}], "convergedTarget": self.c1, "target": self.c1}
        for failed in ({"halted": {"host": "s1", "reason": "readiness failed"}}, {"abandoned": [self.c1]}):
            with self.subTest(failed=failed):
                self.put_state("staging", {**staged, **failed})
                code, out = self.run_env("production")
                self.assertEqual(code, 0, out)
                self.assertIn("production: nothing to roll, as the environment before", out)
        self.put_state("staging", staged)
        code, out = self.run_env("production")
        self.assertIn(f"moved p1 to {self.c1[:12]}", out)

    def test_with_no_new_target_a_later_environment_only_finishes_its_roll(self):
        at = int(time.time()) - 86400
        self.put_state("staging", {"staged": [{"commit": self.c1, "at": at, "class": "switch"}], "convergedTarget": self.c1, "target": self.c1})
        code, out = self.run_env("production", no_new_target=True)
        self.assertEqual(code, 0, out)
        self.assertIn("production: nothing to roll", out)
        # A roll that has moved no host yet, such as one waiting for its window, doesn't start.
        self.put_state("production", {"target": self.c1, "hosts": {}})
        code, out = self.run_env("production", no_new_target=True)
        self.assertIn("production: wait  the run of the environment before failed", out)
        self.git("push", "-q", "origin", f"{self.c1}:refs/heads/deploy/p1")
        self.set_cluster({"s1": self.c1, "p1": self.c1, "p2": self.c0})
        settled = {"target": self.c1, "class": "switch", "advancedAt": at, "settledAt": at, "counts": 0}
        self.put_state("production", {"target": self.c1, "baseline": {}, "hosts": {"p1": settled}})
        code, out = self.run_env("production", no_new_target=True)
        self.assertIn(f"moved p2 to {self.c1[:12]}", out)

    def test_a_run_told_to_hold_moves_no_host_and_the_next_one_goes_on(self):
        code, out = self.run_env("staging", hold="the other cluster is restarting")
        self.assertEqual(code, 0, out)
        self.assertIn("staging: wait  the other cluster is restarting", out)
        self.assertEqual((self.remote_ref("deploy/s1"), self.state("staging")["target"]), (self.c0, self.c1))
        code, out = self.run_env("staging")
        self.assertIn(f"moved s1 to {self.c1[:12]}", out)
        # A host in flight is watched all the same.
        self.in_flight("deploy", 30)
        code, out = self.run_env("staging", hold="the other cluster is restarting")
        self.assertEqual(code, 1, out)
        self.assertIn("halt s1 past its deploy budget", out)

    def test_production_looks_at_staging_again_before_each_host(self):
        at = int(time.time()) - 86400
        self.git("push", "-q", "origin", f"{self.c1}:refs/heads/deploy/p1")
        self.set_cluster({"s1": self.c1, "p1": self.c1, "p2": self.c0})
        settled = {"target": self.c1, "class": "switch", "advancedAt": at, "settledAt": at, "counts": 0}
        staged = {"staged": [{"commit": self.c1, "at": at, "class": "switch"}], "convergedTarget": self.c1, "target": self.c1}
        for hosts in ({}, {"p1": settled}):
            for failed in ({"halted": {"host": "s1", "reason": "readiness failed"}}, {"abandoned": [self.c1]}, {"superseded": [self.c1]}):
                with self.subTest(hosts=list(hosts), failed=list(failed)):
                    self.put_state("staging", {**staged, **failed})
                    self.put_state("production", {"target": self.c1, "baseline": {}, "hosts": hosts})
                    code, out = self.run_env("production")
                    self.assertEqual(code, 0, out)
                    self.assertIn("the environment before", out)
                    self.assertNotIn("moved p", out)
        self.put_state("staging", staged)
        code, out = self.run_env("production")
        self.assertIn(f"moved p2 to {self.c1[:12]}", out)

    def test_production_leaves_a_commit_staging_gave_up_on_for_the_one_that_fixed_it(self):
        at = int(time.time()) - 86400
        c2 = self.commit("the fix", {"README": "fleet 2\n"}, push=True)
        self.write("passed.json", [self.c0, self.c1, c2])
        self.fps[c2] = {h: fp(toplevel="t2") for h in ["s1", *PROD]}
        self.write("fingerprints.json", self.fps)
        entries = [{"commit": c, "at": at, "class": "switch"} for c in (self.c1, c2)]
        self.put_state("staging", {"staged": entries, "convergedTarget": c2, "target": c2, "abandoned": [self.c1]})
        self.put_state("production", {"target": self.c1, "baseline": {}, "hosts": {}})
        code, out = self.run_env("production")
        self.assertIn(f"moved p1 to {c2[:12]}", out)

    def test_a_host_that_is_sick_on_a_commit_staging_gave_up_on_gets_the_fix_first(self):
        at = int(time.time()) - 86400
        c2 = self.commit("the fix", {"README": "fleet 2\n"}, push=True)
        self.write("passed.json", [self.c0, self.c1, c2])
        self.fps[c2] = {h: fp(toplevel="t2", kernel="k2") for h in ["s1", *PROD]}
        self.write("fingerprints.json", self.fps)
        entries = [{"commit": c, "at": at, "class": "reboot"} for c in (self.c1, c2)]
        self.git("push", "-q", "origin", f"{self.c1}:refs/heads/deploy/p2")
        settled = {"target": self.c1, "class": "reboot", "advancedAt": at, "settledAt": at, "counts": 0}
        for sick in ({"ready": False}, {"readiness": "failed"}):
            with self.subTest(sick=sick):
                self.git("push", "-q", "--force", "origin", f"{self.c1}:refs/heads/deploy/p2")
                self.set_cluster({"s1": c2, "p1": self.c0, "p2": self.c1}, p2=sick)
                self.put_state("staging", {"staged": entries, "convergedTarget": c2, "target": c2, "abandoned": [self.c1]})
                self.put_state("production", {"target": self.c1, "baseline": {}, "hosts": {"p2": settled}})
                code, out = self.run_env("production")
                self.assertEqual(code, 0, out)
                self.assertIn(f"moved p2 to {c2[:12]}", out)
                self.assertNotIn("moved p1", out)

    def test_a_roll_in_progress_keeps_its_target(self):
        self.put_state("staging", {"target": self.c1, "hosts": {}})
        c2 = self.commit("next", {"README": "fleet 2\n"}, push=True)
        self.write("passed.json", [self.c0, self.c1, c2])
        p = self.promoter("staging", apply=False)
        self.assertEqual(p.choose_target(), self.c1)

    def test_a_batch_moves_in_one_run_and_each_host_in_it_keeps_its_own_state(self):
        # One wave of three, switches two at a time; p1, its first host,
        # settled on c1 an hour ago.
        now = int(time.time())
        self.plan["batch"] = {"switch": 2}
        self.plan["environments"]["production"]["waves"] = [{"name": "g", "hosts": ["p1", "p2", "p3"]}]
        self.plan["hosts"]["p3"] = {**self.plan["hosts"]["p2"], "node": "n-p3", "deployBranch": "deploy/p3"}
        self.write("plan.json", self.plan)
        for c in (self.c0, self.c1):
            self.fps[c]["p3"] = self.fps[c]["p2"]
        self.write("fingerprints.json", self.fps)
        self.git("push", "-q", "origin", f"{self.c0}:refs/heads/deploy/p3", f"{self.c1}:refs/heads/deploy/p1")
        self.set_cluster({"s1": self.c0, "p1": self.c1, "p2": self.c0, "p3": self.c0})
        self.put_state("staging", {"staged": [{"commit": self.c1, "at": now - 86400, "class": "switch"}], "convergedTarget": self.c1})
        p1 = {"target": self.c1, "class": "switch", "advancedAt": now - 7200, "settledAt": now - 3600, "counts": 0, "bootId": "boot-1"}
        self.put_state("production", {"target": self.c1, "startedAt": now - 7200, "baseline": {}, "hosts": {"p1": p1}})
        code, out = self.run_env("production")
        self.assertEqual(code, 0, out)
        self.assertEqual([self.remote_ref(f"deploy/{h}") for h in ("p2", "p3")], [self.c1, self.c1])
        # The next run: p3 runs c1 and waits on its readiness, p2 hasn't switched.
        self.set_cluster({"s1": self.c0, "p1": self.c1, "p2": self.c0, "p3": self.c1}, p3={"readiness": "pending"})
        code, out = self.run_env("production")
        self.assertEqual(code, 0, out)
        hosts = self.state("production")["hosts"]
        self.assertEqual([hosts[h]["state"] for h in ("p2", "p3")], ["deploy", "ready"])

    def test_max_steps_counts_the_skips_not_the_needs_before_them(self):
        # Neither production host's system changes at c1: two steps skip both.
        self.fps[self.c1] = {h: fp() for h in STAGING + PROD}
        self.write("fingerprints.json", self.fps)
        self.put_state("staging", {"staged": [{"commit": self.c1, "at": int(time.time()) - 86400, "class": "none"}], "convergedTarget": self.c1})
        code, out = self.run_env("production", max_steps=2)
        self.assertEqual(code, 0, out)
        self.assertEqual([self.remote_ref(f"deploy/{h}") for h in PROD], [self.c1, self.c1])

    def test_resume_rebaselines_the_halted_host(self):
        self.put_state(
            "production",
            {"target": self.c1, "halted": {"reason": "rolled back", "host": "p1"}, "hosts": {"p1": {"target": self.c1, "counts": 0, "advancedAt": 1}}},
        )
        self.set_cluster({"s1": self.c0, "p1": self.c0, "p2": self.c0}, p1={"rollbacks": 1})
        self.run_env("production", action="resume")
        state = self.state("production")
        self.assertNotIn("halted", state)
        self.assertEqual(state["hosts"]["p1"]["counts"], 1)

    def gate(self, phase, node, target=None):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = promote.gate(argparse.Namespace(phase=phase, node=node, context=None, target=target))
        return code, out.getvalue()

    def test_gate_reports_a_node_back_on_its_commit_or_why_not(self):
        self.assertEqual(self.gate("post", "n-p1", self.c0), (0, "n-p1: post gates pass\n"))
        code, out = self.gate("post", "n-p1", self.c1)
        self.assertEqual(code, 1)
        self.assertIn(f"runs {self.c0[:12]}", out)
        self.assertEqual(self.gate("pre", "n-p1"), (0, "n-p1: pre gates pass\n"))
        self.assertEqual(self.gate("pre", "n-missing"), (1, "no Node n-missing\n"))

    def test_gate_post_waits_for_the_pods_and_workloads_on_the_node(self):
        on_node = {"ownerReferences": [{"kind": "StatefulSet", "name": "beacon"}]}

        def cluster(ready, unschedulable=False):
            n = node("n-p1", self.c0)
            n["spec"]["unschedulable"] = unschedulable
            beacon = {"metadata": {"name": "beacon-0", "namespace": "eth", **on_node}, "spec": {"nodeName": "n-p1"}}
            beacon["status"] = {"phase": "Running", "conditions": [{"type": "Ready", "status": "True" if ready else "False"}]}
            job = {"metadata": {"name": "done", "namespace": "eth"}, "spec": {"nodeName": "n-p1"}, "status": {"phase": "Succeeded"}}
            sts = {"metadata": {"name": "beacon", "namespace": "eth"}, "spec": {"replicas": 1}, "status": {"readyReplicas": 1 if ready else 0}}
            self.write("cluster.json", {"nodes": [n], "pods": [beacon, job], "statefulsets": [sts]})

        cluster(ready=False, unschedulable=True)
        self.assertEqual(self.gate("post", "n-p1", self.c0), (1, "cordoned\n"))
        cluster(ready=False)
        self.assertEqual(self.gate("post", "n-p1", self.c0), (1, "workloads not back: eth/StatefulSet/beacon\npods not Ready: eth/beacon-0\n"))
        cluster(ready=True)
        self.assertEqual(self.gate("post", "n-p1", self.c0), (0, "n-p1: post gates pass\n"))

    def test_abandon_drops_the_target(self):
        self.put_state("staging", {"target": self.c1, "halted": {"reason": "x", "host": "s1"}, "hosts": {}})
        self.run_env("staging", action="abandon")
        self.assertEqual(self.state("staging")["abandoned"], [self.c1])
        _, out = self.run_env("staging", apply=False)
        self.assertIn("nothing to roll", out)

    def test_a_testing_branch_deleted_on_the_remote_no_longer_halts_a_run_in_the_same_checkout(self):
        remote = ["git", "--git-dir", str(self.remote), "update-ref"]
        self.sh(*remote, "refs/heads/testing-s1", self.c1)
        code, out = self.run_env("staging", apply=False)
        self.assertEqual(code, 1, out)
        self.assertIn("comin testing branches exist: testing-s1", out)
        # Deleted on the remote, not by a push from this checkout, which
        # would drop its remote-tracking branch too.
        self.sh(*remote, "-d", "refs/heads/testing-s1")
        code, out = self.run_env("staging", apply=False)
        self.assertEqual(code, 0, out)
        self.assertNotIn("testing branches", out)

    def other_run(self, env, state):
        """Another run, in its own clone, writes the environment's state."""
        other = self.dir / f"other-{env}"
        self.sh("git", "clone", "-q", str(self.remote), str(other), cwd=self.dir)
        theirs = promote.Repo(str(other), "origin")
        theirs.fetch()
        theirs.read_state("rollout-state", env)
        theirs.write_state("rollout-state", env, state, f"{env}: test")

    def test_a_state_push_another_environment_beat_is_retried_on_top_of_it(self):
        self.put_state("production", {"target": OLD_STATE})
        repo = promote.Repo(str(self.work), "origin")
        repo.fetch()
        repo.read_state("rollout-state", "staging")
        # Another environment's run pushes after this one fetched.
        self.other_run("production", {"target": self.c0})
        repo.write_state("rollout-state", "staging", {"target": self.c1}, "staging: test")
        self.assertEqual(self.state("staging"), {"target": self.c1})
        self.assertEqual(self.state("production"), {"target": self.c0})

    def test_a_state_write_stops_when_another_run_of_its_environment_wrote_since_it_read(self):
        self.put_state("staging", {"target": OLD_STATE})
        repo = promote.Repo(str(self.work), "origin")
        repo.fetch()
        repo.read_state("rollout-state", "staging")
        # A person's run of the same environment, by hand, writes after this one read.
        self.other_run("staging", {"target": self.c0, "halted": {"reason": "x"}})
        # What counts is what this run read, even once it fetched the other's write.
        repo.fetch()
        with self.assertRaisesRegex(RuntimeError, "staging.json on rollout-state changed since this run read it"):
            repo.write_state("rollout-state", "staging", {"target": self.c1}, "staging: test")
        self.assertEqual(self.state("staging"), {"target": self.c0, "halted": {"reason": "x"}})
        # Its own write is what it expects to find next.
        repo = promote.Repo(str(self.work), "origin")
        repo.fetch()
        repo.read_state("rollout-state", "staging")
        repo.write_state("rollout-state", "staging", {"target": self.c1}, "staging: test")
        repo.write_state("rollout-state", "staging", {"target": self.c1, "hosts": {}}, "staging: test")
        self.assertEqual(self.state("staging"), {"target": self.c1, "hosts": {}})

    def test_a_run_stops_without_pushing_when_another_run_of_its_environment_wrote_its_state(self):
        p = self.promoter("staging")
        halted = {"target": self.c1, "hosts": {}, "halted": {"reason": "x", "host": "s1", "at": 1, "postedAt": int(time.time())}}
        self.other_run("staging", halted)
        with contextlib.redirect_stdout(io.StringIO()), self.assertRaisesRegex(RuntimeError, "another run of staging wrote it"):
            p.step()
        self.assertEqual(self.state("staging"), halted)
        self.assertEqual(self.remote_ref("deploy/s1"), self.c0)

    def converge(self, plan=None, target=None, before=None, cls="switch"):
        target = target or self.c1
        if plan:
            self.write("plan.json", plan)
        p = self.promoter("staging")
        p.state = {"target": target, "hosts": {"s1": {"target": target, "class": cls, "settledAt": 1}}, **({"convergedTarget": before} if before else {})}
        with contextlib.redirect_stdout(io.StringIO()):
            p.converge(target, types.SimpleNamespace(urgent=False))
        return p.state

    def test_a_later_host_the_target_does_not_evaluate_for_stages_as_the_worst_class(self):
        del self.fps[self.c1]["p1"]
        self.write("fingerprints.json", self.fps)
        entry = self.converge()["staged"][-1]
        self.assertEqual((entry["commit"], entry["class"], entry.get("needsApproval")), (self.c1, "release", True))

    def test_only_a_change_staging_never_tried_needs_an_approval(self):
        # Production is still on c0, staging converged on c1 and now on c2,
        # which changes something on every host. Each case: what else c1 and c2
        # change, by host, whether staging is known to have converged on c1,
        # and whether c2 waits for a person.
        kernel, params = {"kernel": "k1"}, {"kernelParams": ["quiet"]}
        everyone = ["s1", *PROD]
        cases = {
            "a kernel staging took with c1": ({h: kernel for h in everyone}, {}, True, None),
            "the same, when staging's roll of c1 isn't on record": ({h: kernel for h in everyone}, {}, False, None),
            "a kernel only production gets, with c1 not on record": ({h: kernel for h in PROD}, {}, False, True),
            "production's own kernel parameters, after a kernel both took": ({h: kernel for h in everyone}, {h: params for h in PROD}, True, True),
            "a kernel for everyone in c2": ({}, {h: kernel for h in everyone}, True, None),
        }
        for n, (name, (first, second, recorded, needs)) in enumerate(cases.items()):
            with self.subTest(name):
                c2 = self.commit(f"next {n}", {"README": f"fleet 2 {n}\n"}, push=True)
                self.fps[self.c1] = {h: fp(toplevel="t1", **first.get(h, {})) for h in everyone}
                self.fps[c2] = {h: fp(toplevel="t2", **first.get(h, {}), **second.get(h, {})) for h in everyone}
                self.write("fingerprints.json", self.fps)
                mine = "reboot" if "s1" in second else "switch"
                entry = self.converge(target=c2, before=self.c1 if recorded else None, cls=mine)["staged"][-1]
                self.assertEqual((entry["commit"], entry["class"], entry.get("needsApproval")), (c2, "reboot", needs))

    def test_a_staging_host_that_did_not_evaluate_before_shows_nothing_was_tried(self):
        c2 = self.commit("next", {"README": "fleet 2\n"}, push=True)
        self.fps[c2] = {h: fp(toplevel="t2", kernel="k1" if h in PROD else "k0") for h in ["s1", *PROD]}
        del self.fps[self.c0]["s1"]
        self.write("fingerprints.json", self.fps)
        self.assertTrue(self.converge(target=c2)["staged"][-1].get("needsApproval"))

    def test_every_environment_but_the_last_stages_for_the_next(self):
        plan = copy.deepcopy(self.plan)
        plan["environmentOrder"] = ["staging", "production", "later"]
        plan["environments"]["later"] = {"waves": []}
        self.write("plan.json", plan)
        p = self.promoter("production")
        p.state = {"target": self.c1, "hosts": {h: {"target": self.c1, "class": "switch"} for h in PROD}}
        with contextlib.redirect_stdout(io.StringIO()):
            p.converge(self.c1, types.SimpleNamespace(urgent=False))
        self.assertEqual(p.state["staged"][-1]["commit"], self.c1)
        plan["environmentOrder"] = ["staging", "production"]
        self.write("plan.json", plan)
        p = self.promoter("production")
        p.state = {"target": self.c1, "hosts": {}}
        with contextlib.redirect_stdout(io.StringIO()):
            p.converge(self.c1, types.SimpleNamespace(urgent=False))
        self.assertNotIn("staged", p.state)

    def test_hosts_in_the_plan_without_any_deploy_branch_fail_the_run(self):
        # The wrong remote, the branches deleted, or a token that can't read them.
        self.git("push", "-q", "origin", ":refs/heads/deploy/s1")
        code, out = self.run_env("staging")
        self.assertEqual(code, 1, out)
        self.assertIn("::error::fleet staging: None of staging's installed hosts in the plan has its deploy branch on origin (deploy/s1)", out)
        self.assertEqual(self.state("staging"), {})

    def test_hosts_not_installed_yet_without_a_deploy_branch_move_nothing(self):
        # A lib.mkFleet environment whose hosts all wait to be installed runs
        # on the fleet's schedule once another environment has one.
        self.git("push", "-q", "origin", ":refs/heads/deploy/s1")
        self.plan["hosts"]["s1"]["installed"] = False
        self.write("plan.json", self.plan)
        code, out = self.run_env("staging")
        self.assertEqual(code, 0, out)
        self.assertNotIn("::error::", out)
        self.assertIn("none of staging's hosts is installed yet", out)
        self.assertEqual(self.remote_ref("deploy/s1"), "")
        # Quiet: no roll begun, no target saved for hosts that will be
        # installed at a newer commit than any target chosen now.
        self.assertNotIn("Rolling", out)
        self.assertEqual(self.state("staging"), {})

    def test_an_installed_host_without_its_deploy_branch_fails_the_run(self):
        # lib.mkFleet's fleet install pushes the branch first, so an installed
        # host without one lost it; converging without it would stage a
        # commit it never ran, though its sibling still has its branch.
        self.git("push", "-q", "origin", ":refs/heads/deploy/p2")
        self.plan["hosts"]["p2"]["installed"] = True
        self.write("plan.json", self.plan)
        code, out = self.run_env("production")
        self.assertEqual(code, 1, out)
        self.assertIn("::error::fleet production: P2 is installed but origin has no deploy/p2", out)
        self.assertEqual(self.state("production"), {})

    def test_a_host_the_plan_cant_tell_is_installed_may_lack_its_deploy_branch(self):
        # Outside lib.mkFleet a host without its branch isn't migrated yet,
        # while its sibling's branch shows the remote is the right one.
        self.git("push", "-q", "origin", ":refs/heads/deploy/p2")
        code, out = self.run_env("production")
        self.assertEqual(code, 0, out)
        self.assertNotIn("::error::", out)

    def test_an_environment_the_plan_lists_no_host_for_moves_nothing(self):
        self.plan["environments"]["staging"]["waves"] = []
        del self.plan["hosts"]["s1"]
        self.write("plan.json", self.plan)
        code, out = self.run_env("staging")
        self.assertEqual(code, 0, out)
        self.assertNotIn("::error::", out)
        self.assertEqual(self.remote_ref("deploy/s1"), self.c0)
        # No target chosen, announced or saved: hosts added later would find
        # it older than their branches.
        self.assertIn("staging: the plan lists no host for staging, so nothing rolls", out)
        self.assertNotIn("Rolling", out)
        self.assertEqual(self.state("staging"), {})

    def test_an_unreachable_cluster_api_is_a_wait_on_the_host_in_flight(self):
        # 30 minutes into kured's lock, whose budget is 125, and past the
        # deploy budget (20) since it moved.
        hs = self.in_flight("lock", 30)
        (self.fake / "kubectl-down").write_text("")
        code, out = self.run_env("staging")
        self.assertEqual(code, 0, out)
        self.assertIn("staging: wait s1 lock: the cluster API doesn't answer", out)
        self.assertIn("The connection to the server 198.51.100.7:6443 was refused", out)
        state = self.state("staging")
        self.assertNotIn("halted", state)
        self.assertEqual((state["hosts"]["s1"]["state"], state["hosts"]["s1"]["stateSince"]), ("lock", hs["stateSince"]))

    def test_an_unreachable_cluster_api_halts_the_host_in_flight_past_its_budget(self):
        # 30 minutes into a drain, whose budget is 20.
        self.in_flight("drain", 30)
        (self.fake / "kubectl-down").write_text("")
        code, out = self.run_env("staging")
        self.assertEqual(code, 1, out)
        halted = self.state("staging")["halted"]
        self.assertEqual((halted["host"], halted["state"]), ("s1", "drain"))
        self.assertEqual(halted["reason"], "past its drain budget: the cluster API doesn't answer")

    def test_an_unreachable_cluster_api_with_no_host_in_flight_fails_and_moves_nothing(self):
        (self.fake / "kubectl-down").write_text("")
        code, out = self.run_env("staging")
        self.assertEqual(code, 1, out)
        self.assertIn("::error::fleet staging: The cluster API doesn't answer and no host is in flight, so nothing moves", out)
        self.assertEqual((self.state("staging"), self.remote_ref("deploy/s1")), ({}, self.c0))
        # Nor with a target whose hosts all settled.
        self.git("push", "-q", "origin", f"{self.c1}:refs/heads/deploy/s1")
        settled = {"target": self.c1, "hosts": {"s1": {"target": self.c1, "advancedAt": 1, "settledAt": 2, "class": "switch"}}}
        self.put_state("staging", settled)
        code, out = self.run_env("staging")
        self.assertEqual(code, 1, out)
        self.assertIn("::error::fleet staging: The cluster API doesn't answer and no host is in flight", out)
        self.assertEqual(self.state("staging"), settled)
        # resume rebaselines on the cluster, so it stops as before.
        with self.assertRaises(promote.Unreachable):
            self.run_env("staging", action="resume")

    def test_an_answer_that_does_not_parse_is_an_error_not_a_wait(self):
        self.in_flight("lock", 30)
        (self.fake / "kubectl-garbage").write_text("")
        with self.assertRaises(ValueError):
            self.run_env("staging")

    def test_fingerprints_are_evaluated_a_batch_of_hosts_at_a_time(self):
        fps = promote.Fingerprints(promote.Repo(str(self.work), "origin"), 2)
        self.assertEqual(fps.get(self.c1, ["s1", "p1", "p2"]), self.fps[self.c1])
        self.assertEqual([c["names"] for c in self.nix_calls()], [["s1", "p1"], ["p2"]])
        self.assertEqual(fps.get(self.c1, ["p2", "s1"]), {h: self.fps[self.c1][h] for h in ("p2", "s1")})
        self.assertEqual(len(self.nix_calls()), 2)

    def test_with_approve_every_a_later_environment_takes_only_an_approved_commit(self):
        self.plan["approveEvery"] = ["production"]
        self.write("plan.json", self.plan)
        self.put_state("staging", {"staged": [{"commit": self.c1, "at": int(time.time()) - 86400, "class": "switch"}], "convergedTarget": self.c1})
        code, out = self.run_env("production")
        self.assertEqual(code, 0, out)
        self.assertIn("production: nothing to roll", out)
        self.assertEqual(self.remote_ref("deploy/p1"), self.c0)
        self.run_env("production", action="approve", commit=self.c1[:12])
        code, out = self.run_env("production")
        self.assertEqual(code, 0, out)
        self.assertEqual(self.remote_ref("deploy/p1"), self.c1)


class Notify(Fleet):
    """A notice goes to a plain Discord webhook as a Discord embed; a URL
    of another form stops the run before it does anything, and a notice the
    webhook refuses fails the run, once its state is saved."""

    def setUp(self):
        super().setUp()
        self.posts = []
        posts = self.posts

        class Webhook(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                posts.append((self.path, json.loads(self.rfile.read(int(self.headers["Content-Length"])))))
                # Like Discord: its Cloudflare refuses urllib's own User-Agent,
                # and a webhook that was deleted answers 404.
                if self.headers["User-Agent"].startswith("Python-urllib"):
                    code, reply = 403, b"error code: 1010"
                elif "gone" in self.path:
                    code, reply = 404, b'{"message": "Unknown Webhook", "code": 10015}'
                else:
                    code, reply = 204, b""
                self.send_response(code)
                self.end_headers()
                self.wfile.write(reply)

            def log_message(self, *args):
                pass

        self.server = http.server.HTTPServer(("127.0.0.1", 0), Webhook)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        promote.NOTIFY_FAILED.clear()

    def url(self, path):
        return f"http://127.0.0.1:{self.server.server_port}{path}"

    def main(self, env, *extra, apply=True):
        argv = ["host-promote", "--env", env, "--repo", str(self.work), *(["--apply"] if apply else []), *extra]
        out, err = io.StringIO(), io.StringIO()
        with mock.patch.object(sys, "argv", argv), contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = promote.main()
        self.log = out.getvalue()
        return code, err.getvalue()

    def fields(self, body):
        return {f["name"]: f["value"] for f in body["embeds"][0]["fields"]}

    def test_a_roll_posts_its_start_and_its_end_and_logs_each_host(self):
        os.environ.update({"ROLLOUT_DISCORD_WEBHOOK": self.url("/api/webhooks/1/tok"), "GITHUB_RUN_ID": "7"})
        commit = f"[{self.c1[:12]}](https://github.com/example/fleet/commit/{self.c1})"
        run = "[GitHub Actions](https://github.com/example/fleet/actions/runs/7)"

        code, err = self.main("staging")
        self.assertEqual(code, 0, err)
        self.assertEqual(len(self.posts), 1, self.posts)
        path, body = self.posts[0]
        self.assertEqual((body["username"], body["allowed_mentions"]), ("fleet promoter", {"parse": []}))
        embed = body["embeds"][0]
        self.assertEqual((embed["title"], embed["description"], embed["color"]), (f"Rolling {self.c1[:12]} to staging", "change", promote.COLORS["info"]))
        self.assertEqual(
            self.fields(body),
            {"Target": commit, "Why": "new target", "Hosts": "1", "Fleet": "fleet", "Environment": "staging", "Severity": "info", "Run": run},
        )
        self.assertIn(f"fleet staging: moved s1 to {self.c1[:12]} (switch), from {self.c0[:12]}", self.log)

        self.set_cluster({"s1": self.c1, "p1": self.c0, "p2": self.c0})
        code, err = self.main("staging")
        self.assertEqual(code, 0, err)
        self.assertEqual(len(self.posts), 2, self.posts)
        body = self.posts[1][1]
        self.assertEqual(body["embeds"][0]["title"], f"staging converged on {self.c1[:12]}")
        self.assertEqual(body["embeds"][0]["color"], promote.COLORS["ok"])
        f = self.fields(body)
        self.assertEqual((f["Target"], f["Hosts"], f["Class"]), (commit, "1 moved, 0 unchanged", "switch"))
        self.assertRegex(f["Took"], r"^\d+ min$")
        self.assertIn(f"fleet staging: s1 settled on {self.c1[:12]}", self.log)

    def test_a_host_that_rolled_back_posts_a_halt(self):
        os.environ["ROLLOUT_DISCORD_WEBHOOK"] = self.url("/api/webhooks/1/tok")
        self.main("staging")
        self.set_cluster({"s1": self.c0, "p1": self.c0, "p2": self.c0}, s1={"rollbacks": 1})
        code, _ = self.main("staging")
        self.assertEqual(code, 1)
        embed = self.posts[-1][1]["embeds"][0]
        self.assertEqual((embed["title"], embed["color"]), ("staging halted: s1 rolled back", promote.COLORS["critical"]))
        self.assertIn("`resume`", embed["description"])
        self.assertEqual(self.fields(self.posts[-1][1])["Host"], "s1")

    def test_a_plain_url_with_a_query_gets_the_embed(self):
        os.environ["ROLLOUT_DISCORD_WEBHOOK"] = self.url("/api/webhooks/1/tok?thread_id=2")
        code, err = self.main("staging")
        self.assertEqual(code, 0, err)
        path, body = self.posts[-1]
        self.assertEqual(path, "/api/webhooks/1/tok?thread_id=2")
        self.assertEqual(body["embeds"][0]["title"], f"Rolling {self.c1[:12]} to staging")

    def test_a_url_of_another_form_stops_the_run_before_it_does_anything(self):
        for path in ("/api/webhooks/1/tok/slack", "/api/webhooks/1/tok/github", "/services/T/B/x", ""):
            with self.subTest(path=path):
                os.environ["ROLLOUT_DISCORD_WEBHOOK"] = self.url(path)
                code, err = self.main("staging")
                self.assertEqual(code, 1)
                self.assertIn("isn't a plain Discord webhook URL", err)
                self.assertNotIn(str(self.server.server_port), err)
                self.assertEqual(self.posts, [])
                self.assertEqual(self.state("staging"), {})
                self.assertEqual(self.remote_ref("deploy/s1"), self.c0)
        os.environ["ROLLOUT_DISCORD_WEBHOOK"] = "REPLACE"
        self.assertEqual(self.main("staging")[0], 1)

    def test_no_webhook_stops_a_run_that_applies_before_it_does_anything(self):
        code, err = self.main("staging")
        self.assertEqual(code, 1)
        self.assertIn("No discord-webhook", err)
        self.assertEqual(self.posts, [])
        self.assertEqual(self.state("staging"), {})
        self.assertEqual(self.remote_ref("deploy/s1"), self.c0)
        os.environ["ROLLOUT_DISCORD_WEBHOOK"] = ""
        self.assertEqual(self.main("staging")[0], 1)

    def test_a_dry_run_needs_no_webhook(self):
        argv = ["host-promote", "--env", "staging", "--repo", str(self.work)]
        out, err = io.StringIO(), io.StringIO()
        with mock.patch.object(sys, "argv", argv), contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = promote.main()
        self.assertEqual(code, 0, err.getvalue())
        self.assertIn("(dry run)", out.getvalue())
        self.assertEqual(self.remote_ref("deploy/s1"), self.c0)

    def test_a_refused_notice_fails_the_run_after_the_move_is_saved(self):
        os.environ["ROLLOUT_DISCORD_WEBHOOK"] = self.url("/api/webhooks/1/gone")
        code, err = self.main("staging")
        self.assertEqual(code, 1)
        self.assertIn("::error::", err)
        self.assertIn("HTTP 404", err)
        self.assertNotIn("gone", err)
        self.assertEqual(self.state("staging")["hosts"]["s1"]["target"], self.c1)
        self.assertEqual(self.remote_ref("deploy/s1"), self.c1)

    def test_an_apply_run_without_a_webhook_refuses_to_start(self):
        for extra in ([], ["--action", "resume"], ["--action", "abandon"], ["--action", "approve", "--commit", self.c1]):
            with self.subTest(extra=extra):
                code, err = self.main("production", *extra)
                self.assertEqual(code, 1)
                self.assertIn("::error::No discord-webhook", err)
                # Before it read anything: not even the plan.
                self.assertEqual(self.nix_calls(), [])
                self.assertEqual(self.state("production"), {})
        # A dry run, and the gate, need none.
        code, err = self.main("staging", apply=False)
        self.assertEqual(code, 0, err)
        self.assertIn(f"(dry run) fleet staging: moved s1 to {self.c1[:12]}", self.log)
        self.assertEqual(self.remote_ref("deploy/s1"), self.c0)
        with mock.patch.object(sys, "argv", ["host-promote", "gate", "pre", "--node", "n-p1"]), contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(promote.main(), 0)

    def test_an_unreachable_cluster_api_halts_and_posts_past_the_budget_of_the_host_in_flight(self):
        os.environ["ROLLOUT_DISCORD_WEBHOOK"] = self.url("/api/webhooks/1/tok")
        self.in_flight("drain", 30)
        (self.fake / "kubectl-down").write_text("")
        code, err = self.main("staging")
        self.assertEqual(code, 1, err)
        embed = self.posts[-1][1]["embeds"][0]
        self.assertEqual((embed["title"], embed["color"]), ("staging halted: s1 needs a person", promote.COLORS["critical"]))
        self.assertIn("Past its drain budget: the cluster API doesn't answer.", embed["description"])

    def test_a_halt_posts_again_once_the_repost_interval_passed(self):
        os.environ["ROLLOUT_DISCORD_WEBHOOK"] = self.url("/api/webhooks/1/tok")
        self.main("staging")
        self.set_cluster({"s1": self.c0, "p1": self.c0, "p2": self.c0}, s1={"rollbacks": 1})
        self.assertEqual(self.main("staging")[0], 1)
        halted = self.state("staging")["halted"]
        self.assertEqual(halted["postedAt"], halted["at"])
        posts = len(self.posts)
        # Within the interval (240 minutes): no post.
        self.assertEqual(self.main("staging")[0], 1)
        self.assertEqual(len(self.posts), posts)
        # Past it: posted again, and recorded.
        state = self.state("staging")
        state["halted"]["at"] -= 300 * 60
        state["halted"]["postedAt"] -= 241 * 60
        self.put_state("staging", state)
        self.assertEqual(self.main("staging")[0], 1)
        self.assertEqual(len(self.posts), posts + 1)
        embed = self.posts[-1][1]["embeds"][0]
        self.assertEqual((embed["title"], embed["color"]), ("staging still halted: s1 rolled back", promote.COLORS["critical"]))
        self.assertTrue(embed["description"].startswith("Halted for 5 h. It rolled back"), embed["description"])
        self.assertIn("`resume`", embed["description"])
        self.assertGreaterEqual(self.state("staging")["halted"]["postedAt"], state["halted"]["postedAt"] + 241 * 60)
        # And not on the next run.
        self.main("staging")
        self.assertEqual(len(self.posts), posts + 1)

    def test_a_long_wait_posts_again_once_the_repost_interval_passed(self):
        os.environ["ROLLOUT_DISCORD_WEBHOOK"] = self.url("/api/webhooks/1/tok")
        self.commit("hold", {"rollout/hold": "\n"}, push=True)
        now = int(time.time())
        wait = {"key": ": rollout/hold exists on master", "since": now - 6 * 3600, "notified": True, "notifiedAt": now - 3600}
        self.put_state("staging", {"target": self.c1, "hosts": {}, "wait": wait})
        code, err = self.main("staging")
        self.assertEqual((code, self.posts), (0, []), err)
        wait["notifiedAt"] = now - 241 * 60
        self.put_state("staging", {"target": self.c1, "hosts": {}, "wait": wait})
        code, err = self.main("staging")
        self.assertEqual(code, 0, err)
        self.assertEqual([p[1]["embeds"][0]["title"] for p in self.posts], ["staging waiting for 6 h"])
        self.assertGreaterEqual(self.state("staging")["wait"]["notifiedAt"], now)

    def test_eval_batch_bounds_the_hosts_a_nix_eval_evaluates(self):
        os.environ["ROLLOUT_DISCORD_WEBHOOK"] = self.url("/api/webhooks/1/tok")
        self.put_state("staging", {"staged": [{"commit": self.c1, "at": int(time.time()) - 86400, "class": "switch"}], "convergedTarget": self.c1})
        code, err = self.main("production", "--eval-batch", "1")
        self.assertEqual(code, 0, err)
        self.assertEqual(self.remote_ref("deploy/p1"), self.c1)
        names = [c["names"] for c in self.nix_calls() if c["attr"] == "nixosConfigurations"]
        self.assertEqual(sorted(names), [["p1"], ["p1"], ["p2"], ["p2"]])

    def test_a_run_url_from_the_caller_links_the_notices(self):
        os.environ.update(
            {"ROLLOUT_DISCORD_WEBHOOK": self.url("/api/webhooks/1/tok"), "GITHUB_RUN_ID": "7", "ROLLOUT_RUN_URL": "https://logs.example.org/runs/42"}
        )
        code, err = self.main("staging")
        self.assertEqual(code, 0, err)
        self.assertEqual(self.fields(self.posts[0][1])["Run"], "[log](https://logs.example.org/runs/42)")

    def test_with_approve_every_convergence_says_how_to_approve(self):
        os.environ["ROLLOUT_DISCORD_WEBHOOK"] = self.url("/api/webhooks/1/tok")
        self.plan["approveEvery"] = ["production"]
        self.write("plan.json", self.plan)
        self.main("staging")
        self.set_cluster({"s1": self.c1, "p1": self.c0, "p2": self.c0})
        code, err = self.main("staging")
        self.assertEqual(code, 0, err)
        embed = self.posts[-1][1]["embeds"][0]
        self.assertEqual((embed["title"], embed["color"]), (f"staging converged on {self.c1[:12]}; production needs approval", promote.COLORS["warning"]))
        self.assertIn(f"with action `approve` and commit `{self.c1[:12]}`", embed["description"])
        self.assertNotIn("needsApproval", self.state("staging")["staged"][-1])


class Urgency(Fleet):
    def urgent(self, start, end, restore=None):
        repo = promote.Repo(str(self.work), "origin")
        return promote.urgent_range(repo, self.plan, promote.Fingerprints(repo), "staging", start, end, restore or start)

    def test_a_nixpkgs_only_security_commit_is_urgent(self):
        c2 = self.commit("nixpkgs\n\nUrgency: security\nFixes: CVE-2026-0001", {"flake.lock": self.lock("n1")})
        self.assertEqual(self.urgent(self.c1, c2), "security")

    def test_a_nested_lock_that_takes_the_same_nixpkgs_leaves_it_urgent(self):
        c2 = self.commit("nested", {"sub/flake.lock": self.lock("n0")})
        c3 = self.commit("nixpkgs\n\nUrgency: security", {"flake.lock": self.lock("n1"), "sub/flake.lock": self.lock("n1")})
        self.assertEqual(self.urgent(c2, c3), "security")
        c4 = self.commit("nixpkgs\n\nUrgency: security", {"flake.lock": self.lock("n2"), "sub/flake.lock": self.lock("n9")})
        self.assertEqual(self.urgent(c3, c4), "")

    def test_a_security_trailer_on_anything_else_is_not(self):
        c2 = self.commit("nixpkgs\n\nUrgency: security", {"flake.lock": self.lock("n1"), "README": "sneaky\n"})
        self.assertEqual(self.urgent(self.c1, c2), "")

    def test_one_normal_commit_in_the_range_is_enough_to_lose_urgency(self):
        self.commit("feature", {"README": "x\n"})
        c3 = self.commit("nixpkgs\n\nUrgency: security", {"flake.lock": self.lock("n1")})
        self.assertEqual(self.urgent(self.c1, c3), "")

    def test_without_allowed_signers_an_unsigned_security_commit_is_urgent(self):
        self.plan["allowedSigners"] = None
        c2 = self.commit("nixpkgs\n\nUrgency: security", {"flake.lock": self.lock("n1")}, sign=False)
        self.assertEqual(self.urgent(self.c1, c2), "security")

    def test_an_unsigned_urgent_commit_is_not_urgent(self):
        c2 = self.commit("nixpkgs\n\nUrgency: security", {"flake.lock": self.lock("n1")}, sign=False)
        self.assertEqual(self.urgent(self.c1, c2), "")

    def test_a_revert_counts_only_when_it_restores_what_last_converged(self):
        # c1 converged; c2 is bad; c3 reverts it.
        c2 = self.commit("bad", {"README": "bad\n"})
        c3 = self.commit("revert\n\nUrgency: revert", {"README": "fleet 1\n"})
        self.fps[c2] = {h: fp(toplevel="t2") for h in STAGING + PROD}
        self.fps[c3] = {h: fp(toplevel="t1") for h in STAGING + PROD}
        self.write("fingerprints.json", self.fps)
        self.assertEqual(self.urgent(c2, c3, restore=self.c1), "revert")
        self.fps[c3] = {h: fp(toplevel="t9") for h in STAGING + PROD}
        self.write("fingerprints.json", self.fps)
        self.assertEqual(self.urgent(c2, c3, restore=self.c1), "")

    def test_a_revert_between_a_pause_and_its_resume_supersedes_the_bad_commit(self):
        # Staging converged on c1 and is rolling c2, which is bad: a person
        # pauses the roll, reverts c2, then resumes.
        now = int(time.time())
        c2 = self.commit("bad", {"README": "bad\n"})
        self.commit("pause", {"rollout/hold": "\n"})
        revert = self.commit("revert\n\nUrgency: revert", {"README": "fleet 1\n"})
        self.git("rm", "-q", "rollout/hold")
        self.git("commit", "-q", "-m", "resume")
        self.git("push", "-q", "origin", "master")
        resume = self.git("rev-parse", "HEAD")
        self.write("passed.json", self.git("rev-list", "master").split())
        self.fps.update({c2: {h: fp(toplevel="t2") for h in STAGING + PROD}, resume: self.fps[self.c1]})
        self.write("fingerprints.json", self.fps)
        self.git("push", "-q", "origin", f"{c2}:refs/heads/deploy/s1")
        self.set_cluster({"s1": c2, "p1": self.c0, "p2": self.c0})
        hs = {
            "target": c2,
            "class": "switch",
            "intent": True,
            "advancedAt": now - 600,
            "counts": 0,
            "bootId": "boot-1",
            "state": "deploy",
            "stateSince": now - 600,
        }
        self.put_state("staging", {"target": c2, "convergedTarget": self.c1, "startedAt": now - 600, "baseline": {}, "hosts": {"s1": hs}})
        code, out = self.run_env("staging")
        self.assertEqual(code, 0, out)
        state = self.state("staging")
        self.assertEqual((state["target"], state["lane"], self.remote_ref("deploy/s1")), (resume, ["s1"], resume))
        # The pause and the resume alone aren't urgent.
        self.assertEqual(self.urgent(revert, resume, restore=self.c1), "")


# The promoter as an updater task, its request reader, and its git pushes in
# GitHub Actions. More stubs: `updater-push` (the pusher's client: it checks
# the request as the pusher does where it matters here, compare-and-swap,
# no creating, a toplevel for a deploy branch, then pushes or answers
# dry-run), `updater-read-token`, a `gh` that also lists the request
# workflow's runs, `nix build`, and a git that logs its commands.

# Made up; never in the promoter's environment, so a process has it only if
# the promoter handed it over.
READ_TOKEN = "read-token-for-the-tests"

# Prepended to a stub: it must not see the read token.
NO_TOKEN = r"""import os, sys
if "GH_TOKEN" in os.environ:
    with open(os.environ["FAKE"] + "/problems", "a") as f:
        f.write(os.path.basename(sys.argv[0]) + " ran with GH_TOKEN\n")
"""

NIX_BUILD = r"""import json, os, re, sys
if sys.argv[1:2] == ["build"]:
    with open(os.environ["FAKE"] + "/nix-builds", "a") as log:
        log.write(json.dumps(sys.argv[1:]) + "\n")
    if os.path.exists(os.environ["FAKE"] + "/build-fails"):
        print("error: builder for the system failed", file=sys.stderr)
        sys.exit(1)
    m = re.fullmatch(r"git\+file://.+\?rev=([0-9a-f]{40})#nixosConfigurations\.([^.]+)\.config\.system\.build\.toplevel", sys.argv[-1])
    print(f"/nix/store/{'0' * 32}-nixos-system-{m.group(2)}-{m.group(1)[:12]}")
    sys.exit(0)
"""

UPDATER_PUSH = r"""import json, os, subprocess, sys
fake, args = os.environ["FAKE"], sys.argv[1:]
with open(fake + "/updater-push-calls", "a") as log:
    log.write(json.dumps({"args": args, "cwd": os.getcwd()}) + "\n")
opt = lambda name: args[args.index(name) + 1] if name in args else None
ref, old, new, toplevel = opt("--ref"), opt("--old"), opt("--new"), opt("--toplevel")
git, remote, zero = os.environ["REAL_GIT"], os.environ["FAKE_REMOTE"], "0" * 40
current = subprocess.run([git, "--git-dir", remote, "rev-parse", "--verify", "--quiet", ref], capture_output=True, text=True).stdout.strip() or zero
reasons = []
if opt("--task") != os.environ.get("UPDATER_TASK"):
    reasons.append(f"a push for {opt('--task')} comes from another task's unit")
if current != old:
    reasons.append(f"{ref} moved: the remote has {current[:12]}, the request expected {old[:12]}")
elif old == zero:
    reasons.append(f"{ref}: creating is only allowed under the proposal prefix")
if ref.startswith("refs/heads/deploy/") and not (toplevel or "").startswith("/nix/store/"):
    reasons.append(f"{ref}: a deploy needs the toplevel this host built")
refuse = fake + "/refuse"
if os.path.exists(refuse) and ref.startswith(open(refuse).read().strip()):
    reasons.append("refused by the test")
if reasons:
    print(json.dumps({"result": "refused", "reasons": reasons}))
    sys.exit(1)
update = {"ref": ref, "old": old, "new": new}
if os.environ.get("UPDATER_APPLY") != "1":
    print(json.dumps({"result": "dry-run", "updates": [update]}))
    sys.exit(0)
subprocess.run([git, "push", "-q", remote, f"{new}:{ref}"], check=True, capture_output=True)
print(json.dumps({"result": "pushed", "updates": [update]}))
"""

UPDATER_READ_TOKEN = f"""import json, os
with open(os.environ["FAKE"] + "/read-tokens", "a") as f:
    f.write("token\\n")
print(json.dumps({{"result": "ok", "token": "{READ_TOKEN}", "expires_at": "2099-01-01T00:00:00Z"}}))
"""

# gh: the check workflow's runs (passed.json), the request workflow's
# (runs.json, newest first as GitHub lists them) and the default branch.
# Each call is logged with the token it had.
GH_TASK = r"""import json, os, re, sys
fake, args = os.environ["FAKE"], sys.argv[1:]
with open(fake + "/gh-calls", "a") as log:
    log.write(json.dumps({"args": args, "token": os.environ.get("GH_TOKEN")}) + "\n")
if os.path.exists(fake + "/git-log-on"):
    with open(fake + "/calls", "a") as log:
        log.write("gh " + " ".join(args) + "\n")
path = args[1] if args[:1] == ["api"] and len(args) > 1 else ""
if "/actions/workflows/check.yaml/runs?" in path and "status=success" in path:
    m = re.search(r"head_sha=([0-9a-f]+)", path)
    print(1 if m and m.group(1) in json.load(open(fake + "/passed.json")) else 0)
elif "/actions/workflows/check.yaml/runs?" in path:
    # A commit's newest check run: none, unless check-runs.json lists it.
    m = re.search(r"head_sha=([0-9a-f]+)", path)
    runs = json.load(open(fake + "/check-runs.json")) if os.path.exists(fake + "/check-runs.json") else {}
    print(json.dumps({"workflow_runs": [runs[m.group(1)]] if m and m.group(1) in runs else []}))
elif re.search(r"/actions/runs/[0-9]+/attempts/[0-9]+/jobs\?", path):
    jobs = json.load(open(fake + "/jobs.json"))
    print(json.dumps({"total_count": len(jobs), "jobs": jobs}))
elif re.search(r"/actions/workflows/[^/]+/runs\?", path):
    runs = json.load(open(fake + "/runs.json")) if os.path.exists(fake + "/runs.json") else []
    page = int(re.search(r"[?&]page=([0-9]+)", path).group(1))
    print(json.dumps({"total_count": len(runs), "workflow_runs": runs if page == 1 else []}))
elif re.fullmatch(r"repos/[^/]+/[^/]+", path) and args[2:] == ["--jq", ".default_branch"]:
    print("master")
else:
    print("gh stub: no answer for " + " ".join(args), file=sys.stderr)
    sys.exit(1)
"""


class Stubbed(Fleet):
    def setUp(self):
        super().setUp()
        self.bin = self.dir / "bin"
        real_git = shutil.which("git")
        for name, text in (
            ("nix", NO_TOKEN + NIX_BUILD + NIX),
            ("kubectl", NO_TOKEN + KUBECTL),
            ("gh", GH_TASK),
            ("updater-push", NO_TOKEN + UPDATER_PUSH),
            ("updater-read-token", UPDATER_READ_TOKEN),
        ):
            (self.bin / name).write_text(f"#!{sys.executable}\n{text}")
            (self.bin / name).chmod(0o755)
        # Every git command, while $FAKE/git-log-on exists.
        (self.bin / "git").write_text(
            f'#!{shutil.which("sh")}\nif [ -e "$FAKE/git-log-on" ]; then printf "git %s\\n" "$*" >>"$FAKE/calls"; fi\nexec {real_git} "$@"\n'
        )
        (self.bin / "git").chmod(0o755)
        os.environ.update({"REAL_GIT": real_git, "FAKE_REMOTE": str(self.remote)})
        for var in ("UPDATER_TASK", "UPDATER_APPLY", "UPDATER_DEFAULT_BRANCH", "GH_REPO", "GH_TOKEN", "UPDATER_GIT_URL", "ROLLOUT_DISCORD_WEBHOOK_FILE"):
            os.environ.pop(var, None)
        promote.NOTIFY_FAILED.clear()
        self.runs = []

    def logged(self, fn, *args, **kw):
        """fn's result, its git and gh commands logged to $FAKE/calls."""
        (self.fake / "git-log-on").write_text("")
        try:
            return fn(*args, **kw)
        finally:
            (self.fake / "git-log-on").unlink()

    def remote_calls(self):
        """The logged git commands that reach a remote, without -C and -c,
        and every logged gh command, in order."""
        path = self.fake / "calls"
        calls = []
        for line in path.read_text().splitlines() if path.exists() else []:
            words = line.split(" ")
            if words[0] == "git":
                words = words[1:]
                while words[:1] in (["-C"], ["-c"]):
                    words = words[2:]
                if words[0] not in ("fetch", "push", "pull", "ls-remote", "clone", "remote"):
                    continue
                words = ["git"] + words
            calls.append(" ".join(words))
        return calls

    def jsonl(self, name):
        path = self.fake / name
        return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []

    def pushes(self):
        """updater-push's arguments, one list per call."""
        return [c["args"] for c in self.jsonl("updater-push-calls")]

    def problems(self):
        path = self.fake / "problems"
        return path.read_text() if path.exists() else ""

    def other_run(self, env, state):
        """Another run, in its own clone, writes the environment's state."""
        other = self.dir / f"other-{env}"
        shutil.rmtree(other, ignore_errors=True)
        self.sh("git", "clone", "-q", str(self.remote), str(other), cwd=self.dir)
        theirs = promote.Repo(str(other), "origin")
        theirs.fetch()
        theirs.read_state("rollout-state", env)
        theirs.write_state("rollout-state", env, state, f"{env}: test")

    def webhook(self):
        """A webhook that takes every post; its posts' bodies in self.posts."""
        self.posts = []
        posts = self.posts

        class Webhook(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                posts.append(json.loads(self.rfile.read(int(self.headers["Content-Length"]))))
                self.send_response(204)
                self.end_headers()

            def log_message(self, *args):
                pass

        server = http.server.HTTPServer(("127.0.0.1", 0), Webhook)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        return f"http://127.0.0.1:{server.server_port}/api/webhooks/1/tok"

    def titles(self):
        return [p["embeds"][0]["title"] for p in self.posts]

    def fields(self, post):
        return {f["name"]: f["value"] for f in post["embeds"][0]["fields"]}

    def dispatch(self, run_id, title, actor="alice", triggering=None, branch="master", event="workflow_dispatch", path=None, hours=1):
        """A run of the request workflow, as GitHub lists it."""
        created = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() - hours * 3600))
        self.runs.insert(
            0,
            {
                "id": run_id,
                "name": "request",
                "display_title": title,
                "event": event,
                "head_branch": branch,
                "path": path or ".github/workflows/request.yaml",
                "actor": {"login": actor},
                "triggering_actor": {"login": triggering or actor},
                "created_at": created,
                "html_url": f"https://github.com/example/fleet/actions/runs/{run_id}",
            },
        )
        self.write("runs.json", sorted(self.runs, key=lambda r: r["created_at"], reverse=True))

    def main(self, *argv):
        """host-promote with these arguments: its exit code, and its log
        and errors (self.log, self.err)."""
        out, err = io.StringIO(), io.StringIO()
        with mock.patch.object(sys, "argv", ["host-promote", *argv]), contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = promote.main()
        self.log, self.err = out.getvalue(), err.getvalue()
        return code


class Task(Stubbed):
    """The promoter as an updater task: it fetches nothing, gh reads with the
    pusher's token in gh's environment alone, and every write goes through
    updater-push, from what the run read."""

    def setUp(self):
        super().setUp()
        # The state branch, which the updater can't create.
        tree = subprocess.run(["git", "mktree"], input="", cwd=self.work, capture_output=True, text=True, check=True).stdout.strip()
        start = self.git("commit-tree", tree, "-m", "rollout-state")
        self.git("push", "-q", "origin", f"{start}:refs/heads/rollout-state")
        os.environ.pop("GITHUB_REPOSITORY")
        os.environ.update(
            {
                "UPDATER_TASK": "promote",
                "UPDATER_APPLY": "1",
                "UPDATER_DEFAULT_BRANCH": "master",
                "GH_REPO": "example/fleet-a",
                "UPDATER_GIT_URL": "https://github.com",
            }
        )
        promote.READ_TOKEN.clear()
        self.task = self.dir / "task"
        self.fetch()

    def fetch(self):
        """The checkout as updater-run leaves it: every branch fetched as
        origin/*, master's tip checked out, and an origin the task can't
        reach."""
        shutil.rmtree(self.task, ignore_errors=True)
        self.sh("git", "init", "-q", str(self.task), cwd=self.dir)
        self.sh("git", "remote", "add", "origin", str(self.dir / "no-credential.git"), cwd=self.task)
        self.sh("git", "fetch", "-q", str(self.remote), "+refs/heads/*:refs/remotes/origin/*", cwd=self.task)
        self.sh("git", "checkout", "-q", "--detach", "refs/remotes/origin/master", cwd=self.task)

    def tracking(self, branch):
        return self.sh("git", "rev-parse", "--verify", "--quiet", f"refs/remotes/origin/{branch}", cwd=self.task, check=False)

    def run_task(self, env, apply=True, action="run", commit=None):
        """A run in the task's checkout: its exit code; its log in self.out
        (also when it raises)."""
        args = argparse.Namespace(
            env=env,
            apply=apply,
            action=action,
            commit=commit,
            context=None,
            repo=str(self.task),
            remote="origin",
            plan="rolloutPlan",
            max_steps=60,
            no_new_target=False,
            hold="",
            eval_batch=10,
        )
        out = io.StringIO()
        try:
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
                return self.logged(lambda: promote.Promoter(args).step())
        finally:
            self.out = out.getvalue()

    def toplevel(self, host, rev):
        return f"/nix/store/{'0' * 32}-nixos-system-{host}-{rev[:12]}"

    def test_a_move_goes_through_the_pusher_from_what_the_run_read_without_a_fetch_or_push_of_its_own(self):
        start = self.remote_ref("rollout-state")
        self.assertEqual(self.run_task("staging"), 0, self.out)
        written = self.remote_ref("rollout-state")
        self.assertEqual(
            self.pushes(),
            [
                ["--task", "promote", "--ref", "refs/heads/rollout-state", "--old", start, "--new", written],
                ["--task", "promote", "--ref", "refs/heads/deploy/s1", "--old", self.c0, "--new", self.c1, "--toplevel", self.toplevel("s1", self.c1)],
            ],
        )
        # The state write is one commit on the parent it named.
        self.assertEqual(self.sh("git", "--git-dir", str(self.remote), "rev-parse", f"{written}^@"), start)
        self.assertEqual(self.state("staging")["hosts"]["s1"]["target"], self.c1)
        self.assertEqual(self.remote_ref("deploy/s1"), self.c1)
        # The system, built for that host at the target, in the checkout.
        self.assertEqual(
            self.jsonl("nix-builds"),
            [
                [
                    "build",
                    "--no-link",
                    "--print-out-paths",
                    f"git+file://{self.task.resolve()}?rev={self.c1}#nixosConfigurations.s1.config.system.build.toplevel",
                ]
            ],
        )
        self.assertEqual({c["cwd"] for c in self.jsonl("updater-push-calls")}, {str(self.task.resolve())})
        self.assertEqual([c for c in self.remote_calls() if c.startswith("git ")], [])
        # The checkout's branches moved as git push moves them.
        self.assertEqual((self.tracking("rollout-state"), self.tracking("deploy/s1")), (written, self.c1))

    def facts(self):
        text = (self.dir / "facts.json").read_text()
        return json.loads(text) if text else {}

    def test_a_blocked_host_and_the_hold_file_are_reported_since_they_began(self):
        os.environ["UPDATER_FACTS"] = str(self.dir / "facts.json")
        (self.dir / "facts.json").write_text("")
        # A roll that moves waits on nothing.
        self.assertEqual(self.run_task("staging"), 0, self.out)
        self.assertEqual(self.facts(), {"waiting_since": 0, "held_since": 0})

        # A reboot its readiness keeps from moving: deferred, then waited
        # for, from when that wait began, run after run.
        self.c2 = self.commit("next", {"README": "fleet 2\n"}, push=True)
        self.write("passed.json", [self.c0, self.c1, self.c2])
        self.fps[self.c2] = {h: fp(toplevel="t2", kernel="k2") for h in STAGING + PROD}
        self.write("fingerprints.json", self.fps)
        self.set_cluster({"s1": self.c1, "p1": self.c0, "p2": self.c0}, s1=dict(readiness="pending"))
        self.put_state("staging", {"target": self.c1, "convergedTarget": self.c1, "startedAt": int(time.time()), "baseline": {}, "hosts": {}})
        self.fetch()
        self.assertEqual(self.run_task("staging"), 0, self.out)
        since = self.state("staging")["hosts"]["s1"]["blockedSince"]
        self.assertIn("not ready", self.state("staging")["wait"]["key"])
        self.assertEqual(self.facts(), {"waiting_since": since, "held_since": 0})

        # Another blocker, a PodDisruptionBudget its drain would break, keeps
        # the time: the wait's notice key changes, the host's wait doesn't.
        time.sleep(1)
        cluster = json.loads((self.fake / "cluster.json").read_text())
        cluster["nodes"] = [node("n-s1", self.c1), node("n-p1", self.c0), node("n-p2", self.c0)]
        labels = {"app": "x"}
        owner = [{"kind": "StatefulSet", "name": "x"}]
        cluster["pods"] = [
            {
                "metadata": {"name": "x-0", "namespace": "a", "labels": labels, "ownerReferences": owner},
                "spec": {"nodeName": "n-s1"},
                "status": {"phase": "Running"},
            }
        ]
        cluster["poddisruptionbudgets"] = [
            {
                "metadata": {"name": "x", "namespace": "a", "generation": 1},
                "spec": {"selector": {"matchLabels": labels}},
                "status": {"observedGeneration": 1, "disruptionsAllowed": 0},
            }
        ]
        self.write("cluster.json", cluster)
        (self.dir / "facts.json").write_text("")
        self.fetch()
        self.assertEqual(self.run_task("staging"), 0, self.out)
        self.assertIn("a/x allows 0, node has 1", self.state("staging")["wait"]["key"])
        self.assertGreater(self.state("staging")["wait"]["since"], since)
        self.assertEqual(self.facts(), {"waiting_since": since, "held_since": 0})

        # The task's environments share the file: the earliest stays, and a
        # 0 never replaces a time.
        for other, want in ((since - 60, since - 60), (since + 60, since), (0, since)):
            (self.dir / "facts.json").write_text(json.dumps({"waiting_since": other}))
            self.fetch()
            self.run_task("staging")
            self.assertEqual(self.facts()["waiting_since"], want)
        (self.dir / "facts.json").write_text(json.dumps({"waiting_since": since - 60, "held_since": since - 60}))
        self.fetch()
        self.run_task("production")
        self.assertEqual(self.facts(), {"waiting_since": since - 60, "held_since": since - 60})

        # The hold file is reported on its own, from when it began.
        (self.dir / "facts.json").write_text("")
        self.set_cluster({"s1": self.c1, "p1": self.c0, "p2": self.c0})
        hold = self.commit("hold", {"rollout/hold": "\n"}, push=True)
        self.write("passed.json", [self.c0, self.c1, self.c2, hold])
        self.fetch()
        self.assertEqual(self.run_task("staging"), 0, self.out)
        self.assertIn("rollout/hold exists on master", self.out)
        self.assertEqual(self.facts(), {"waiting_since": 0, "held_since": self.state("staging")["wait"]["since"]})

    def test_source_commits_whose_check_hasnt_passed_are_reported_from_when_they_were_first_seen(self):
        os.environ["UPDATER_FACTS"] = str(self.dir / "facts.json")
        (self.dir / "facts.json").write_text("")
        # Committed a day ago and pushed now, as a fast-forward keeps it.
        os.environ["GIT_COMMITTER_DATE"] = f"{int(time.time()) - 86400} +0000"
        c2 = self.commit("fails its check", {"README": "fleet 2\n"}, push=True)
        del os.environ["GIT_COMMITTER_DATE"]
        c3 = self.commit("and so does this", {"README": "fleet 3\n"}, push=True)
        before = int(time.time())
        self.fetch()
        self.assertEqual(self.run_task("staging"), 0, self.out)
        self.assertEqual(self.state("staging")["target"], self.c1)
        seen = self.state("staging")["unchecked"]
        self.assertEqual(seen["commit"], c2)
        self.assertGreaterEqual(seen["since"], before)
        self.assertEqual(self.facts(), {"waiting_since": seen["since"], "held_since": 0})
        # Still waiting a run later: still from when it was first seen.
        time.sleep(1)
        (self.dir / "facts.json").write_text("")
        self.fetch()
        self.assertEqual(self.run_task("staging"), 0, self.out)
        self.assertEqual(self.facts(), {"waiting_since": seen["since"], "held_since": 0})
        # Once the newest passes, the roll takes it, and nothing waits.
        (self.dir / "facts.json").write_text("")
        self.write("passed.json", [self.c0, self.c1, c3])
        self.fps[c3] = {h: fp(toplevel="t3") for h in STAGING + PROD}
        self.write("fingerprints.json", self.fps)
        self.set_cluster({"s1": self.c1, "p1": self.c0, "p2": self.c0})
        self.put_state("staging", {**self.state("staging"), "convergedTarget": self.c1})
        self.fetch()
        self.assertEqual(self.run_task("staging"), 0, self.out)
        self.assertEqual(self.state("staging")["target"], c3)
        self.assertNotIn("unchecked", self.state("staging"))
        self.assertEqual(self.facts(), {"waiting_since": 0, "held_since": 0})

    def test_a_hold_lifted_and_set_again_is_reported_from_its_second_start(self):
        os.environ["UPDATER_FACTS"] = str(self.dir / "facts.json")
        # Converged on c1, then held, lifted and held again with nothing moving.
        self.run_task("staging")
        self.set_cluster({"s1": self.c1, "p1": self.c0, "p2": self.c0})
        self.fetch()
        self.run_task("staging")
        self.assertEqual(self.state("staging")["convergedTarget"], self.c1)

        def run(files):
            self.commit("hold", files, push=True)
            (self.dir / "facts.json").write_text("")
            self.fetch()
            self.assertEqual(self.run_task("staging"), 0, self.out)
            return self.facts()["held_since"]

        first = run({"rollout/hold": "\n"})
        self.assertGreater(first, 0)
        self.git("rm", "-q", "rollout/hold")
        self.assertEqual(run({}), 0)
        time.sleep(1)
        self.assertGreater(run({"rollout/hold": "\n"}), first)

    def test_a_facts_file_that_cant_be_written_fails_the_run_after_the_state_is_saved(self):
        os.environ["UPDATER_FACTS"] = str(self.dir)
        self.commit("hold", {"rollout/hold": "\n"}, push=True)
        self.fetch()
        with self.assertRaises(OSError):
            self.run_task("staging")
        self.assertIn("heldSince", self.state("staging"))

    def test_a_streak_longer_than_the_commits_read_keeps_when_it_was_first_seen(self):
        os.environ["UPDATER_FACTS"] = str(self.dir / "facts.json")
        self.commit("fails its check", {"README": "fleet 2\n"}, sign=False, push=True)
        self.fetch()
        self.run_task("staging")
        seen = self.state("staging")["unchecked"]
        # 30 more, none passing: the first falls out of the 30 newest read.
        for n in range(30):
            self.commit(f"and this {n}", {"README": f"fleet 3.{n}\n"}, sign=False)
        self.git("push", "-q", "origin", "master")
        time.sleep(1)
        self.fetch()
        self.run_task("staging")
        self.assertEqual(self.state("staging")["unchecked"], seen)

    def test_a_commit_waiting_for_approval_is_reported_from_the_end_of_its_promote_soak(self):
        os.environ["UPDATER_FACTS"] = str(self.dir / "facts.json")
        (self.dir / "facts.json").write_text("")
        at = int(time.time()) - 86400
        staged = {"staged": [{"commit": self.c1, "at": at, "class": "switch", "needsApproval": True}], "convergedTarget": self.c1}
        self.put_state("staging", staged)
        self.fetch()
        self.assertEqual(self.run_task("production"), 0, self.out)
        self.assertEqual(self.facts(), {"waiting_since": at + 60 * self.plan["promote"]["switch"], "held_since": 0})
        # Approved, it rolls, and nothing waits.
        (self.dir / "facts.json").write_text("")
        self.put_state("production", {"approved": [self.c1]})
        self.fetch()
        self.assertEqual(self.run_task("production"), 0, self.out)
        self.assertEqual(self.state("production")["target"], self.c1)
        self.assertEqual(self.facts(), {"waiting_since": 0, "held_since": 0})

    def test_the_next_environment_writes_on_what_the_one_before_wrote(self):
        self.run_task("staging")
        written = self.remote_ref("rollout-state")
        # No fetch in between: the next environment of the same task.
        self.assertEqual(self.run_task("production", action="approve", commit=self.c1), 0, self.out)
        self.assertEqual(self.pushes()[-1][:6], ["--task", "promote", "--ref", "refs/heads/rollout-state", "--old", written])
        self.assertEqual(self.state("production")["approved"], [self.c1])
        self.assertEqual(self.state("staging")["hosts"]["s1"]["target"], self.c1)

    def test_a_refused_state_write_stops_the_run_with_the_deploy_branch_unmoved(self):
        # A run outside the task, by hand, writes another environment's
        # state after the task's fetch: in GitHub Actions the write is
        # rebuilt on top of it, but the task can't fetch to rebuild.
        self.other_run("production", {"target": self.c0})
        theirs = self.remote_ref("rollout-state")
        with self.assertRaisesRegex(RuntimeError, r"rollout-state moved: .* this run stops without pushing anything"):
            self.run_task("staging")
        self.assertEqual([c[3] for c in self.pushes()], ["refs/heads/rollout-state"])
        self.assertEqual((self.remote_ref("deploy/s1"), self.remote_ref("rollout-state")), (self.c0, theirs))
        self.assertEqual(self.state("staging"), {})
        self.assertEqual([c for c in self.remote_calls() if c.startswith("git ")], [])
        # The next run's fresh fetch sees it, and moves.
        self.fetch()
        self.assertEqual(self.run_task("staging"), 0, self.out)
        self.assertEqual((self.remote_ref("deploy/s1"), self.state("production")), (self.c1, {"target": self.c0}))

    def test_a_refused_or_failed_deploy_push_fails_the_run_after_the_move_is_recorded(self):
        (self.fake / "build-fails").write_text("")
        with self.assertRaisesRegex(RuntimeError, "nix build"):
            self.run_task("staging")
        self.assertEqual([c[3] for c in self.pushes()], ["refs/heads/rollout-state"])
        self.assertEqual((self.state("staging")["hosts"]["s1"]["target"], self.remote_ref("deploy/s1")), (self.c1, self.c0))
        (self.fake / "build-fails").unlink()
        (self.fake / "refuse").write_text("refs/heads/deploy/")
        with self.assertRaisesRegex(RuntimeError, r"didn't move refs/heads/deploy/s1 \(refused\): refused by the test"):
            self.run_task("staging")
        self.assertEqual((self.remote_ref("deploy/s1"), self.tracking("deploy/s1")), (self.c0, self.c0))
        (self.fake / "refuse").unlink()
        self.assertEqual(self.run_task("staging"), 0, self.out)
        self.assertIn("staging: push s1", self.out)
        self.assertEqual(self.remote_ref("deploy/s1"), self.c1)

    def test_dry_run_answers_succeed_and_move_nothing(self):
        os.environ.update({"UPDATER_APPLY": "0", "ROLLOUT_DISCORD_WEBHOOK": self.webhook()})
        start = self.remote_ref("rollout-state")
        self.assertEqual(self.run_task("staging"), 0, self.out)
        self.assertEqual([c[3] for c in self.pushes()], ["refs/heads/rollout-state", "refs/heads/deploy/s1"])
        self.assertIn("refs/heads/deploy/s1: a dry run, as the updater doesn't apply this repository", self.out)
        self.assertEqual((self.remote_ref("rollout-state"), self.remote_ref("deploy/s1")), (start, self.c0))
        self.assertEqual((self.tracking("rollout-state"), self.tracking("deploy/s1")), (start, self.c0))
        # Nothing moved, so nothing is news: the notices are only printed.
        self.assertIn(f"(dry run, as the updater doesn't apply this repository) Rolling {self.c1[:12]} to staging", self.out)
        self.assertEqual((self.posts, promote.NOTIFY_FAILED), ([], []))
        # And the next run, which reads the same, does the same.
        self.assertEqual(self.run_task("staging"), 0, self.out)
        self.assertEqual(len(self.pushes()), 4)

    def test_a_dry_run_task_needs_no_webhook(self):
        """The task always passes --apply, and with the repository's apply
        off nothing is posted, so no webhook is no reason to fail; applying
        still needs one."""
        os.environ["UPDATER_APPLY"] = "0"
        os.environ.pop("ROLLOUT_DISCORD_WEBHOOK", None)
        self.assertEqual(self.main("--env", "staging", "--repo", str(self.task), "--apply"), 0, self.err)
        self.assertIn("refs/heads/deploy/s1: a dry run, as the updater doesn't apply this repository", self.log)
        self.assertEqual(self.remote_ref("deploy/s1"), self.c0)
        os.environ["UPDATER_APPLY"] = "1"
        self.assertEqual(self.main("--env", "staging", "--repo", str(self.task), "--apply"), 1)
        self.assertIn("::error::No discord-webhook", self.err)
        self.assertEqual(self.remote_ref("deploy/s1"), self.c0)

    def test_the_read_token_reaches_gh_alone(self):
        # A newer commit whose check hasn't passed: two lookups of a passed
        # run, and one of its newest run, for a lost runner; one token.
        c2 = self.commit("next", {"README": "fleet 2\n"}, push=True)
        self.fetch()
        self.assertEqual(self.run_task("staging"), 0, self.out)
        self.assertEqual(self.remote_ref("deploy/s1"), self.c1)
        calls = self.jsonl("gh-calls")
        self.assertEqual(len(calls), 3)
        self.assertEqual(calls[2]["args"][1], f"repos/example/fleet-a/actions/workflows/check.yaml/runs?head_sha={c2}&per_page=1")
        self.assertEqual({c["token"] for c in calls}, {READ_TOKEN})
        # GH_REPO, as GITHUB_REPOSITORY isn't set, and no `gh repo view`.
        self.assertEqual({c["args"][1].split("/actions/")[0] for c in calls}, {"repos/example/fleet-a"})
        self.assertEqual(self.problems(), "")
        self.assertNotIn("GH_TOKEN", os.environ)
        self.assertNotIn(READ_TOKEN, self.out)
        self.assertEqual((self.fake / "read-tokens").read_text(), "token\n")

    def test_notices_say_to_ask_with_the_request_workflow(self):
        self.plan["approveEvery"] = ["production"]
        self.write("plan.json", self.plan)
        self.run_task("staging")
        self.set_cluster({"s1": self.c1, "p1": self.c0, "p2": self.c0})
        self.assertEqual(self.run_task("staging"), 0, self.out)
        self.assertIn(f"once a person asks for `production approve {self.c1}` with the request workflow", self.out)
        self.in_flight("deploy", 30)
        self.fetch()
        self.set_cluster({"s1": self.c0, "p1": self.c0, "p2": self.c0}, s1={"rollbacks": 1})
        self.assertEqual(self.run_task("staging"), 1, self.out)
        self.assertIn(f"Fix it, then ask for `staging resume` with the request workflow, or `staging abandon` to drop {self.c1[:12]}.", self.out)
        self.assertNotIn("promote workflow", self.out)

    def test_the_reader_reads_with_the_token_and_writes_through_the_pusher(self):
        os.environ["ROLLOUT_DISCORD_WEBHOOK"] = self.webhook()
        self.put_state("production", {"target": self.c1, "halted": {"reason": "x", "host": "p1"}, "hosts": {}})
        self.dispatch(7001, "production resume")
        self.fetch()
        start = self.remote_ref("rollout-state")
        code = self.logged(self.main, "requests", "--requesters", str(self.requesters()), "--repo", str(self.task), "--apply")
        self.assertEqual(code, 0, self.err)
        self.assertNotIn("halted", self.state("production"))
        self.assertEqual(self.state("production")["requests"], [7001])
        self.assertEqual(self.pushes(), [["--task", "promote", "--ref", "refs/heads/rollout-state", "--old", start, "--new", self.remote_ref("rollout-state")]])
        calls = self.jsonl("gh-calls")
        self.assertEqual({c["token"] for c in calls}, {READ_TOKEN})
        # UPDATER_DEFAULT_BRANCH is the default branch: no lookup.
        self.assertEqual([c["args"][1].split("?")[0] for c in calls], ["repos/example/fleet-a/actions/workflows/request.yaml/runs"])
        self.assertEqual([c for c in self.remote_calls() if c.startswith("git ")], [])
        self.assertEqual(self.problems(), "")
        self.assertEqual(self.titles(), [f"production resumed on {self.c1[:12]}"])

    def requesters(self):
        path = self.fake / "requesters"
        path.write_text("alice\n")
        return path


class Requests(Stubbed):
    """host-promote requests, here with a plain gh token: each request a
    listed person dispatched acts once, and every other gets one notice."""

    def setUp(self):
        super().setUp()
        os.environ["ROLLOUT_DISCORD_WEBHOOK"] = self.webhook()
        (self.fake / "requesters").write_text("# who may ask\nalice\nBob  # on call\n\n")

    def requests(self, *extra, apply=True, repo=None):
        argv = ["requests", "--requesters", str(self.fake / "requesters"), "--repo", str(repo or self.work), *(["--apply"] if apply else []), *extra]
        return self.main(*argv)

    def refusals(self):
        return [
            (self.fields(p)["Asked by"], self.fields(p)["Request"], p["embeds"][0]["description"]) for p in self.posts if "refused" in p["embeds"][0]["title"]
        ]

    def test_a_listed_persons_approve_acts_once(self):
        self.plan["approveEvery"] = ["production"]
        self.write("plan.json", self.plan)
        self.put_state("staging", {"staged": [{"commit": self.c1, "at": int(time.time()) - 86400, "class": "switch"}], "convergedTarget": self.c1})
        self.dispatch(101, f"production approve {self.c1}")
        self.assertEqual(self.requests(), 0, self.err)
        self.assertEqual((self.state("production")["approved"], self.state("production")["requests"]), ([self.c1], [101]))
        self.assertEqual(self.titles(), [f"{self.c1[:12]} approved for production"])
        self.assertEqual(self.fields(self.posts[0])["Asked by"], "[alice](https://github.com/example/fleet/actions/runs/101)")
        # Again, and from a fresh checkout: done already.
        self.assertEqual(self.requests(), 0, self.err)
        fresh = self.dir / "fresh"
        self.sh("git", "clone", "-q", str(self.remote), str(fresh), cwd=self.dir)
        self.assertEqual(self.requests(repo=fresh), 0, self.err)
        self.assertEqual((len(self.posts), self.state("production")["approved"]), (1, [self.c1]))
        # Its roll keeps the record, so the reader still doesn't act again.
        self.assertEqual(self.run_env("production")[0], 0)
        self.assertEqual(self.remote_ref("deploy/p1"), self.c1)
        self.assertEqual(self.requests(), 0, self.err)
        self.assertEqual(self.state("production")["approved"], [self.c1])
        self.assertEqual([t for t in self.titles() if "approved" in t], [f"{self.c1[:12]} approved for production"])

    def test_resume_and_abandon_act_in_the_order_they_were_asked(self):
        self.put_state("production", {"target": self.c1, "halted": {"reason": "x", "host": "p1"}, "hosts": {}})
        self.dispatch(201, "production resume", actor="bob", hours=2)
        self.dispatch(202, "production abandon", hours=1)
        self.dispatch(203, "staging resume", hours=0.5)
        self.assertEqual(self.requests(), 0, self.err)
        state = self.state("production")
        self.assertEqual((state.get("halted"), state["abandoned"], state["requests"]), (None, [self.c1], [201, 202]))
        self.assertEqual(self.titles()[:2], [f"production resumed on {self.c1[:12]}", f"production abandoned {self.c1[:12]}"])
        self.assertEqual(self.fields(self.posts[0])["Asked by"], "[bob](https://github.com/example/fleet/actions/runs/201)")
        # staging isn't halted: refused, once.
        self.assertEqual(
            self.refusals(), [("[alice](https://github.com/example/fleet/actions/runs/203)", "`staging resume`", "Resume on staging: not halted.")]
        )
        self.assertEqual(self.state("_requests"), {"refused": [203]})
        self.requests()
        self.assertEqual(len(self.posts), 3)

    def test_with_the_cluster_api_down_approve_and_abandon_act_and_resume_is_refused(self):
        # Only resume reads the cluster. Its refusal doesn't stop the pass:
        # the requests after it still act.
        self.put_state("production", {"target": self.c1, "halted": {"reason": "x", "host": "p1"}, "hosts": {}})
        (self.fake / "kubectl-down").write_text("")
        self.dispatch(501, "production resume", hours=2)
        self.dispatch(502, f"production approve {self.c1}", hours=1)
        self.dispatch(503, "production abandon", hours=0.5)
        self.assertEqual(self.requests(), 0, self.err)
        state = self.state("production")
        self.assertEqual((state["approved"], state["abandoned"], state["requests"]), ([self.c1], [self.c1], [502, 503]))
        self.assertNotIn("halted", state)
        got = self.refusals()
        self.assertEqual([r[1] for r in got], ["`production resume`"])
        self.assertIn("Resume on production: the cluster API doesn't answer", got[0][2])
        self.assertEqual(self.state("_requests"), {"refused": [501]})

    def test_someone_not_listed_is_refused_with_one_notice(self):
        self.put_state("production", {"target": self.c1, "halted": {"reason": "x", "host": "p1"}, "hosts": {}})
        self.dispatch(301, "production resume", actor="mallory", hours=2)
        # Listed, but run again by someone who isn't.
        self.dispatch(302, "production resume", actor="alice", triggering="mallory")
        self.assertEqual(self.requests(), 0, self.err)
        self.assertIn("halted", self.state("production"))
        self.assertEqual(
            self.refusals(),
            [
                ("[mallory](https://github.com/example/fleet/actions/runs/301)", "`production resume`", "The requesters file doesn't list mallory."),
                (
                    "[alice, run by mallory](https://github.com/example/fleet/actions/runs/302)",
                    "`production resume`",
                    "The requesters file doesn't list mallory.",
                ),
            ],
        )
        self.assertEqual(self.state("_requests"), {"refused": [301, 302]})
        self.requests()
        self.assertEqual(len(self.posts), 2)
        self.assertIn("halted", self.state("production"))

    def test_a_request_that_is_not_one_is_refused(self):
        self.put_state("production", {"target": self.c1, "halted": {"reason": "x", "host": "p1"}, "hosts": {}})
        cases = {
            "production approve": "The run-name `production approve` isn't `<environment> resume`",
            f"production approve {self.c1[:12]}": f"Approve takes a commit's full 40-character id, not `{self.c1[:12]}`",
            f"production approve {self.c1.upper()}": "Approve takes a commit's full 40-character id",
            f"production approve {'f' * 40}": f"The repository has no commit {'f' * 40}",
            f"staging approve {self.c1}": "Approve is for an environment after the first, and staging is the first",
            "qa resume": "The plan has no environment `qa` (it has staging, production)",
            "production resume now": "isn't `<environment> resume`",
            "production  resume": "isn't `<environment> resume`",
            "production resume ": "isn't `<environment> resume`",
            "Production resume": "The plan has no environment `Production`",
            "production restart": "isn't `<environment> resume`",
        }
        for i, title in enumerate(cases):
            self.dispatch(400 + i, title, hours=1 - i / 100)
        self.assertEqual(self.requests(), 0, self.err)
        got = self.refusals()
        self.assertEqual([r[1] for r in got], [promote.code(t, 200) for t in cases])
        for (_, _, why), want in zip(got, cases.values()):
            self.assertIn(want, why)
        self.assertIn("halted", self.state("production"))
        self.assertNotIn("approved", self.state("production"))
        self.assertEqual(self.state("_requests")["refused"], list(range(400, 400 + len(cases))))

    def test_runs_that_are_not_requests_are_ignored_and_old_ones_too(self):
        self.put_state("production", {"target": self.c1, "halted": {"reason": "x", "host": "p1"}, "hosts": {}})
        self.dispatch(501, "production resume", branch="feature")
        self.dispatch(502, "production resume", event="push")
        self.dispatch(503, "production resume", path=".github/workflows/other.yaml")
        self.dispatch(504, "production resume", path=".github/workflows/request.yaml@feature")
        self.dispatch(505, "production resume", path="dynamic/request.yaml")
        self.dispatch(506, "mallory was here", actor="mallory", branch="feature")
        self.dispatch(507, "production resume", hours=25)
        start = self.remote_ref("rollout-state")
        self.assertEqual(self.requests(), 0, self.err)
        self.assertEqual((self.posts, self.remote_ref("rollout-state")), ([], start))
        self.assertNotIn("request", self.log)
        # A wider window takes the one from 25 hours ago.
        self.assertEqual(self.requests("--max-age-hours", "26"), 0, self.err)
        self.assertEqual(self.state("production")["requests"], [507])

    def test_a_dry_run_says_what_it_would_do_and_changes_nothing(self):
        self.put_state("production", {"target": self.c1, "halted": {"reason": "x", "host": "p1"}, "hosts": {}})
        self.dispatch(601, "production resume", hours=2)
        self.dispatch(602, "production resume", actor="mallory")
        start = self.remote_ref("rollout-state")
        self.assertEqual(self.requests(apply=False), 0, self.err)
        self.assertEqual((self.posts, self.remote_ref("rollout-state")), ([], start))
        self.assertIn(f"(dry run) production resumed on {self.c1[:12]}", self.log)
        self.assertIn("(dry run) state: resume", self.log)
        self.assertIn("(dry run) Request refused: production resume: The requesters file doesn't list mallory.", self.log)
        self.assertIn("(dry run) state: refuse 602", self.log)
        # Nothing was recorded, so applying does it all.
        self.assertEqual(self.requests(), 0, self.err)
        self.assertEqual(len(self.posts), 2)
        self.assertEqual(self.state("production")["requests"], [601])

    def test_with_apply_it_needs_a_webhook_and_a_requesters_file(self):
        os.environ.pop("ROLLOUT_DISCORD_WEBHOOK")
        self.dispatch(701, "production resume")
        self.assertEqual(self.requests(), 1)
        self.assertIn("::error::No discord-webhook", self.err)
        self.assertEqual(self.jsonl("gh-calls"), [])
        with self.assertRaisesRegex(SystemExit, "isn't a GitHub login"):
            (self.fake / "requesters").write_text("alice bob\n")
            self.requests(apply=False)


class WebhookFile(Stubbed):
    """The notices' webhook from ROLLOUT_DISCORD_WEBHOOK_FILE, as an updater
    task's credential arrives, when ROLLOUT_DISCORD_WEBHOOK isn't set."""

    def test_the_webhook_comes_from_the_file_when_the_variable_is_unset(self):
        url = self.webhook()
        secret = self.fake / "webhook"
        secret.write_text(url + "\n")
        os.environ["ROLLOUT_DISCORD_WEBHOOK_FILE"] = str(secret)
        self.assertEqual(self.main("--env", "staging", "--repo", str(self.work), "--apply"), 0, self.err)
        self.assertEqual(self.titles(), [f"Rolling {self.c1[:12]} to staging"])
        self.assertNotIn(url, self.log + self.err)
        # The variable, when it's set, wins.
        os.environ["ROLLOUT_DISCORD_WEBHOOK"] = url.replace("/tok", "/other")
        secret.write_text("not a url\n")
        self.set_cluster({"s1": self.c1, "p1": self.c0, "p2": self.c0})
        self.assertEqual(self.main("--env", "staging", "--repo", str(self.work), "--apply"), 0, self.err)
        self.assertEqual(len(self.posts), 2)

    def test_an_empty_or_unreadable_file_refuses_to_start(self):
        secret = self.fake / "webhook"
        secret.write_text("")
        os.environ["ROLLOUT_DISCORD_WEBHOOK_FILE"] = str(secret)
        self.assertEqual(self.main("--env", "staging", "--repo", str(self.work), "--apply"), 1)
        self.assertIn("::error::No discord-webhook (the fleet's CI_WEBHOOK, or ROLLOUT_DISCORD_WEBHOOK_FILE)", self.err)
        secret.unlink()
        self.assertEqual(self.main("--env", "staging", "--repo", str(self.work)), 1)
        self.assertIn("::error::ROLLOUT_DISCORD_WEBHOOK_FILE can't be read", self.err)
        self.assertEqual((self.nix_calls(), self.remote_ref("deploy/s1")), ([], self.c0))


class Actions(Stubbed):
    def test_in_github_actions_the_promoter_pushes_the_state_then_the_deploy_branch_itself(self):
        self.assertEqual(self.logged(self.run_env, "staging")[0], 0)
        pushed = [c.split()[-1].split(":", 1)[1] for c in self.remote_calls() if c.startswith("git push ")]
        self.assertEqual(pushed, ["refs/heads/rollout-state", "refs/heads/deploy/s1"])
        self.assertEqual((self.state("staging")["hosts"]["s1"]["target"], self.remote_ref("deploy/s1")), (self.c1, self.c1))
        self.assertEqual(self.pushes(), [])


if __name__ == "__main__":
    unittest.main()
