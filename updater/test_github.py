"""Tests for the pusher's GitHub tokens: the App JWT verifies against the
App's public key with the lifetime GitHub allows, and the token request
asks for one repository and exactly the permissions given. Run: python3 -m
unittest (in this directory)."""

import json
import os
import shutil
import subprocess
import tempfile
import time
import unittest

import fake_github
import github


def keypair(directory):
    key, pub = os.path.join(directory, "key.pem"), os.path.join(directory, "pub.pem")
    subprocess.run(["openssl", "genpkey", "-quiet", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048", "-out", key], check=True)
    subprocess.run(["openssl", "pkey", "-in", key, "-pubout", "-out", pub], check=True)
    return key, pub


class Tokens(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.dir = tempfile.mkdtemp(prefix="updater-github-")
        cls.key, cls.pub = keypair(cls.dir)
        os.mkdir(os.path.join(cls.dir, "other"))
        cls.other_key, _ = keypair(os.path.join(cls.dir, "other"))

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.dir)

    def setUp(self):
        self.fake = fake_github.Fake(self.pub, 1234, 5678)
        self.server = fake_github.serve(self.fake)
        self.api = f"http://127.0.0.1:{self.server.server_port}"

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()

    def test_jwt_verifies_with_the_public_key(self):
        now = int(time.time())
        jwt = github.app_jwt(1234, self.key, now)
        header, claims, _ = jwt.split(".")
        self.assertEqual(json.loads(fake_github.b64url_decode(header)), {"alg": "RS256", "typ": "JWT"})
        self.assertEqual(json.loads(fake_github.b64url_decode(claims)), {"iat": now - 60, "exp": now + 540, "iss": 1234})
        self.assertIsNone(fake_github.verify_jwt(jwt, self.pub, 1234))
        self.assertEqual(fake_github.verify_jwt(jwt, self.pub, 4321), "iss 1234")
        self.assertEqual(fake_github.verify_jwt(github.app_jwt(1234, self.other_key, now), self.pub, 1234), "bad signature")
        # A JWT from more than nine minutes ago has expired.
        self.assertEqual(fake_github.verify_jwt(github.app_jwt(1234, self.key, now - 541), self.pub, 1234), "outside its lifetime")

    def test_jwt_needs_the_key(self):
        with self.assertRaisesRegex(RuntimeError, "openssl couldn't sign"):
            github.app_jwt(1234, os.path.join(self.dir, "missing.pem"))

    def test_token_request(self):
        req = github.token_request("https://api.example.org/", 5678, "example/fleet-a", github.READ, "a.b.c")
        self.assertEqual(req.full_url, "https://api.example.org/app/installations/5678/access_tokens")
        self.assertEqual(req.get_method(), "POST")
        self.assertEqual(req.get_header("Authorization"), "Bearer a.b.c")
        self.assertEqual(
            json.loads(req.data),
            {"repositories": ["fleet-a"], "permissions": {"contents": "read", "metadata": "read", "actions": "read"}},
        )
        req = github.token_request("https://api.example.org", 5678, "example/fleet-a", github.WRITE, "a.b.c")
        self.assertEqual(json.loads(req.data), {"repositories": ["fleet-a"], "permissions": {"contents": "write"}})

    def test_mint(self):
        token = github.mint(self.api, 1234, 5678, self.key, "example/fleet-a", github.WRITE)
        self.assertTrue(token["token"].startswith("ghs_"))
        self.assertTrue(token["expires_at"])
        self.assertEqual(self.fake.tokens[token["token"]]["repositories"], ["example/fleet-a"])
        self.assertEqual(
            self.fake.requests,
            [{"op": "access_tokens", "installation": 5678, "status": 201, "repositories": ["fleet-a"], "permissions": {"contents": "write"}}],
        )

    def test_a_refusal_says_what_failed(self):
        # A 422's message alone is "Validation Failed"; its errors say why.
        token = github.mint(self.api, 1234, 5678, self.key, "example/fleet-a", {"pull_requests": "write", "issues": "write"})["token"]
        with self.assertRaises(github.APIError) as caught:
            github.api(self.api, token, "POST", "/repos/example/fleet-a/pulls", {"title": "t", "head": "update/x", "base": "master"})
        self.assertEqual(caught.exception.status, 422)
        self.assertEqual(str(caught.exception), "POST /repos/example/fleet-a/pulls: HTTP 422 Validation Failed: not all refs are readable")

    def test_mint_refused(self):
        with self.assertRaisesRegex(RuntimeError, "HTTP 404 Not Found"):
            github.mint(self.api, 1234, 9999, self.key, "example/fleet-a", github.READ)
        with self.assertRaisesRegex(RuntimeError, "HTTP 401 JWT: bad signature"):
            github.mint(self.api, 1234, 5678, self.other_key, "example/fleet-a", github.READ)
        self.fake.fail_with = 403
        with self.assertRaisesRegex(RuntimeError, "HTTP 403"):
            github.mint(self.api, 1234, 5678, self.key, "example/fleet-a", github.READ)

    def test_mint_refuses_a_wider_token(self):
        self.fake.widen = {"contents": "write"}
        with self.assertRaisesRegex(RuntimeError, "granted"):
            github.mint(self.api, 1234, 5678, self.key, "example/fleet-a", github.READ)
        self.fake.widen = {"administration": "write"}
        with self.assertRaisesRegex(RuntimeError, "granted"):
            github.mint(self.api, 1234, 5678, self.key, "example/fleet-a", github.WRITE)

    def test_mint_unreachable(self):
        with self.assertRaisesRegex(RuntimeError, "no answer"):
            github.mint("http://127.0.0.1:1", 1234, 5678, self.key, "example/fleet-a", github.READ)

    def test_wider(self):
        self.assertEqual(github.wider({"contents": "write", "metadata": "read"}, github.WRITE), [])
        self.assertEqual(github.wider({"contents": "read", "metadata": "read", "actions": "read"}, github.READ), [])
        self.assertEqual(github.wider({"contents": "write"}, github.READ), ["contents"])
        self.assertEqual(github.wider({"metadata": "write"}, github.WRITE), ["metadata"])
        self.assertEqual(github.wider({"issues": "read"}, github.WRITE), ["issues"])


class OnRef(unittest.TestCase):
    """on_ref against the fake's compare, over a repository with a default
    branch (main), a release branch behind it, a tag, and a commit only a
    pull request's head has."""

    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="updater-on-ref-")
        # No JWT is minted here: a token is put straight in the fake.
        self.fake = fake_github.Fake(os.devnull, 1234, 5678, git_root=os.path.join(self.dir, "github"))
        self.server = fake_github.serve(self.fake)
        self.api = f"http://127.0.0.1:{self.server.server_port}"
        self.fake.tokens["ghs_test"] = {"repositories": ["example/fleet-a"], "permissions": github.READ, "expires": time.time() + 3600}
        env = dict(os.environ, GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1", GIT_AUTHOR_NAME="Test", GIT_COMMITTER_NAME="Test")
        env.update(GIT_AUTHOR_EMAIL="t@example.org", GIT_COMMITTER_EMAIL="t@example.org")
        bare, work = os.path.join(self.dir, "github", "upstream", "pkgs.git"), os.path.join(self.dir, "work")

        def git(*args, cwd=work):
            return subprocess.run(["git", *args], cwd=cwd, env=env, check=True, capture_output=True, text=True).stdout.strip()

        os.makedirs(bare)
        git("init", "-q", "--bare", "-b", "main", bare, cwd=self.dir)
        git("init", "-q", "-b", "main", work, cwd=self.dir)
        self.c = []
        for i in range(3):
            git("commit", "-q", "--allow-empty", "-m", str(i))
            self.c.append(git("rev-parse", "HEAD"))
        git("tag", "-a", "-m", "v1", "v1", self.c[0])
        git("commit", "-q", "--allow-empty", "-m", "a fork's")
        self.fork = git("rev-parse", "HEAD")
        git("push", "-q", bare, f"{self.c[2]}:refs/heads/main", f"{self.c[1]}:refs/heads/release-1", "refs/tags/v1", f"{self.fork}:refs/pull/7/head")

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        shutil.rmtree(self.dir)

    def on(self, ref, rev, owner="upstream", repo="pkgs"):
        return github.on_ref(self.api, "ghs_test", owner, repo, ref, rev)

    def test_branch(self):
        self.assertTrue(self.on("release-1", self.c[1]))
        self.assertTrue(self.on("release-1", self.c[0]))
        self.assertTrue(self.on("refs/heads/release-1", self.c[0]))
        # On main, but ahead of the release branch.
        self.assertFalse(self.on("release-1", self.c[2]))

    def test_default_branch(self):
        self.assertTrue(self.on(None, self.c[2]))
        self.assertEqual([r["op"] for r in self.fake.requests], ["GET repository", "compare"])

    def test_tag(self):
        """No branch is called v1, so the tag is."""
        self.assertTrue(self.on("v1", self.c[0]))
        self.assertTrue(self.on("refs/tags/v1", self.c[0]))
        self.assertFalse(self.on("v1", self.c[1]))

    def test_a_forks_commit(self):
        """The fake, as GitHub, finds it under the repository's name, but on
        none of its branches."""
        self.assertFalse(self.on(None, self.fork))
        self.assertFalse(self.on("main", self.fork))
        self.assertFalse(self.on("refs/pull/7/head", self.fork))
        self.assertFalse(self.on("pull/7/head", self.fork))

    def test_what_isnt_there(self):
        self.assertFalse(self.on("nope", self.c[0]))
        self.assertFalse(self.on("main", "f" * 40))
        self.assertFalse(self.on(None, self.c[0], repo="missing"))
        self.assertFalse(self.on("main/../release-1", self.c[0]))
        self.assertFalse(self.on("main", self.c[0], owner=".."))
        self.assertFalse(self.on("main", "HEAD"))

    def test_github_cant_say(self):
        self.fake.reads_fail_with = 502
        with self.assertRaisesRegex(RuntimeError, "HTTP 502"):
            self.on("main", self.c[0])
        self.fake.reads_fail_with = None
        with self.assertRaisesRegex(RuntimeError, "HTTP 401"):
            github.on_ref(self.api, "ghs_expired", "upstream", "pkgs", "main", self.c[0])


if __name__ == "__main__":
    unittest.main()
