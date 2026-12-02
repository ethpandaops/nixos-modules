"""A stand-in for GitHub, for the updater's tests.

It answers POST /app/installations/<id>/access_tokens only for a JWT that
verifies against the App's public key, is unexpired, and names the App, and
mints a token for exactly the repositories and permissions asked. With a git
root it also serves git's smart HTTP for the bare repositories there
(<root>/<owner>/<name>.git), and takes only such a token: one for that
repository, with contents write for a push. Every request it answers is a
JSON line in the log, without tokens.

  fake_github.py --port P --public-key PEM --app-id N --installation-id N [--git-root DIR] [--log FILE]
"""

from __future__ import annotations

import argparse
import base64
import http.server
import json
import os
import re
import secrets
import subprocess
import tempfile
import threading
import time


def b64url_decode(part: str) -> bytes:
    return base64.urlsafe_b64decode(part + "=" * (-len(part) % 4))


def verify_jwt(jwt: str, public_key: str, app_id: int, now: float | None = None) -> str | None:
    """Why a JWT isn't the App's, or None when it is."""
    now = time.time() if now is None else now
    parts = jwt.split(".")
    if len(parts) != 3:
        return "not a JWT"
    try:
        header, claims = (json.loads(b64url_decode(p)) for p in parts[:2])
        signature = b64url_decode(parts[2])
    except ValueError:
        return "not a JWT"
    if header.get("alg") != "RS256":
        return f"alg {header.get('alg')}"
    with tempfile.NamedTemporaryFile() as sig:
        sig.write(signature)
        sig.flush()
        proc = subprocess.run(
            ["openssl", "dgst", "-sha256", "-verify", public_key, "-signature", sig.name],
            input=f"{parts[0]}.{parts[1]}".encode(),
            capture_output=True,
        )
    if proc.returncode != 0:
        return "bad signature"
    if claims.get("iss") != app_id:
        return f"iss {claims.get('iss')}"
    iat, exp = claims.get("iat"), claims.get("exp")
    if not isinstance(iat, int) or not isinstance(exp, int):
        return "no iat or exp"
    if iat > now + 60 or exp <= now or exp - iat > 600:
        return "outside its lifetime"
    return None


class Fake:
    def __init__(self, public_key: str, app_id: int, installation_id: int, git_root: str | None = None, log: str | None = None, owner: str = "example"):
        self.public_key, self.app_id, self.installation_id = public_key, app_id, installation_id
        self.git_root, self.log_path, self.owner = git_root, log, owner
        self.tokens: dict[str, dict] = {}
        self.requests: list[dict] = []
        self.lock = threading.Lock()
        # A test can make the installation refuse: an HTTP status to answer.
        self.fail_with: int | None = None
        # Or answer with more than was asked.
        self.widen: dict | None = None

    def record(self, **entry) -> None:
        with self.lock:
            self.requests.append(entry)
            if self.log_path:
                with open(self.log_path, "a") as f:
                    f.write(json.dumps(entry, sort_keys=True) + "\n")

    def mint(self, installation: int, authorization: str, body: dict) -> tuple[int, dict]:
        if not authorization.startswith("Bearer "):
            return 401, {"message": "A JSON web token could not be decoded"}
        why = verify_jwt(authorization[7:], self.public_key, self.app_id)
        if why:
            return 401, {"message": f"JWT: {why}"}
        if installation != self.installation_id:
            return 404, {"message": "Not Found"}
        if self.fail_with:
            return self.fail_with, {"message": "refused by the test"}
        repos, permissions = body.get("repositories"), body.get("permissions")
        if not isinstance(repos, list) or not isinstance(permissions, dict):
            return 422, {"message": "repositories and permissions, please"}
        token = "ghs_" + secrets.token_hex(16)
        full = [f"{self.owner}/{r}" for r in repos]
        self.tokens[token] = {"repositories": full, "permissions": permissions, "expires": time.time() + 3600}
        granted = {**permissions, "metadata": "read", **(self.widen or {})}
        expires = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() + 3600))
        return 201, {"token": token, "expires_at": expires, "permissions": granted, "repositories": [{"full_name": f} for f in full]}

    def git_access(self, repository: str, service: str, authorization: str) -> int | None:
        """None if the token may use the service on the repository, or the
        HTTP status refusing it."""
        if not authorization.startswith("Basic "):
            return 401
        try:
            user, _, token = base64.b64decode(authorization[6:]).decode().partition(":")
        except ValueError:
            return 401
        grant = self.tokens.get(token)
        if user != "x-access-token" or not grant or grant["expires"] < time.time():
            return 401
        if repository not in grant["repositories"]:
            return 403
        need = ("write",) if service == "git-receive-pack" else ("read", "write")
        if grant["permissions"].get("contents") not in need:
            return 403
        return None


class Handler(http.server.BaseHTTPRequestHandler):
    fake: Fake

    def log_message(self, format, *args):
        pass

    def reply(self, status: int, data: dict) -> None:
        body = json.dumps(data).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        if status == 401:
            self.send_header("WWW-Authenticate", 'Basic realm="GitHub"')
        self.end_headers()
        self.wfile.write(body)

    def body(self) -> bytes:
        if self.headers.get("Transfer-Encoding", "").lower() == "chunked":
            out = b""
            while True:
                size = int(self.rfile.readline().split(b";")[0].strip(), 16)
                if size == 0:
                    self.rfile.readline()
                    return out
                out += self.rfile.read(size)
                self.rfile.readline()
        return self.rfile.read(int(self.headers.get("Content-Length") or 0))

    def do_POST(self):
        m = re.fullmatch(r"/app/installations/(\d+)/access_tokens", self.path)
        if m:
            try:
                data = json.loads(self.body() or b"{}")
            except ValueError:
                data = {}
            status, answer = self.fake.mint(int(m.group(1)), self.headers.get("Authorization", ""), data)
            self.fake.record(
                op="access_tokens",
                installation=int(m.group(1)),
                status=status,
                repositories=data.get("repositories"),
                permissions=data.get("permissions"),
            )
            return self.reply(status, answer)
        self.git()

    def do_GET(self):
        self.git()

    def git(self):
        path, _, query = self.path.partition("?")
        m = re.fullmatch(r"/([^/]+/[^/]+?)\.git/(info/refs|git-upload-pack|git-receive-pack)", path)
        if not m or not self.fake.git_root:
            return self.reply(404, {"message": "Not Found"})
        repository = m.group(1)
        service = re.search(r"service=([a-z-]+)", query).group(1) if m.group(2) == "info/refs" and "service=" in query else m.group(2)
        if service not in ("git-upload-pack", "git-receive-pack"):
            return self.reply(403, {"message": "smart HTTP only"})
        refused = self.fake.git_access(repository, service, self.headers.get("Authorization", ""))
        self.fake.record(op=service, repository=repository, method=self.command, status=refused or 200)
        if refused:
            return self.reply(refused, {"message": "Permission denied" if refused == 403 else "Authentication failed"})
        body = self.body() if self.command == "POST" else b""
        env = {
            "PATH": os.environ["PATH"],
            "GIT_PROJECT_ROOT": self.fake.git_root,
            "GIT_HTTP_EXPORT_ALL": "1",
            "PATH_INFO": path,
            "QUERY_STRING": query,
            "REQUEST_METHOD": self.command,
            "CONTENT_TYPE": self.headers.get("Content-Type", ""),
            "CONTENT_LENGTH": str(len(body)),
            "REMOTE_USER": "x-access-token",
            "REMOTE_ADDR": self.client_address[0],
        }
        if self.headers.get("Content-Encoding"):
            env["HTTP_CONTENT_ENCODING"] = self.headers["Content-Encoding"]
        if self.headers.get("Git-Protocol"):
            env["GIT_PROTOCOL"] = self.headers["Git-Protocol"]
        out = subprocess.run(["git", "http-backend"], input=body, env=env, capture_output=True).stdout
        head, _, rest = out.partition(b"\r\n\r\n")
        if not _:
            head, _, rest = out.partition(b"\n\n")
        status, headers = 200, []
        for line in head.decode(errors="replace").splitlines():
            key, _, value = line.partition(":")
            if key.lower() == "status":
                status = int(value.split()[0])
            elif key:
                headers.append((key, value.strip()))
        self.send_response(status)
        for key, value in headers:
            self.send_header(key, value)
        self.send_header("Content-Length", str(len(rest)))
        self.end_headers()
        self.wfile.write(rest)


def serve(fake: Fake, port: int = 0, host: str = "127.0.0.1") -> http.server.ThreadingHTTPServer:
    """Start serving in a thread; the server's port is server.server_port."""
    handler = type("BoundHandler", (Handler,), {"fake": fake})
    server = http.server.ThreadingHTTPServer((host, port), handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, required=True)
    ap.add_argument("--public-key", required=True)
    ap.add_argument("--app-id", type=int, required=True)
    ap.add_argument("--installation-id", type=int, required=True)
    ap.add_argument("--owner", default="example")
    ap.add_argument("--git-root")
    ap.add_argument("--log")
    args = ap.parse_args()
    fake = Fake(args.public_key, args.app_id, args.installation_id, args.git_root, args.log, args.owner)
    handler = type("BoundHandler", (Handler,), {"fake": fake})
    http.server.ThreadingHTTPServer(("127.0.0.1", args.port), handler).serve_forever()


if __name__ == "__main__":
    main()
