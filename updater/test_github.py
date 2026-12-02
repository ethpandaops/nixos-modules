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


if __name__ == "__main__":
    unittest.main()
