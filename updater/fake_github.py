"""A stand-in for GitHub, for the updater's tests.

It answers POST /app/installations/<id>/access_tokens only for a JWT that
verifies against the App's public key, is unexpired, and names the App, and
mints a token for exactly the repositories and permissions asked. With a git
root it also serves git's smart HTTP for the bare repositories there
(<root>/<owner>/<name>.git), and takes only such a token: one for that
repository, with contents write for a push. Any of its tokens may read any
of those repositories through GET /repos/<owner>/<name> (its default
branch) and /repos/<owner>/<name>/compare/<base>...<head>, as any token
may read a public repository on GitHub; a commit is found wherever the
repository has it, under refs/pull/ too, as GitHub finds a fork's commit
under the repository it forked. It keeps pull requests and
issues in memory (list, open, edit, close, comment, under
/repos/<owner>/<name>/), for a token with pull_requests or issues: read to
list, write to change. Every request it answers is a JSON line in the log,
without tokens.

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
import urllib.parse

LEVELS = {"read": 1, "write": 2, "admin": 3}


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
        # Or grant only these permissions, refusing a token that asks for
        # others with GitHub's 422.
        self.granted: dict | None = None
        # Or refuse to open pull requests (403), as for an App whose
        # installation lacks them.
        self.no_new_pulls = False
        # Or fail reads of a repository and its comparisons with an HTTP
        # status.
        self.reads_fail_with: int | None = None
        # Pull requests and issues by repository ("owner/name"), sharing
        # their numbers as GitHub's do; a pull request has "head" and "base".
        self.items: dict[str, list[dict]] = {}
        self.comments: dict[tuple[str, int], list[str]] = {}
        self.bot = {"login": "example-updater[bot]", "type": "Bot"}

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
        if self.granted is not None and any(LEVELS.get(v, 9) > LEVELS.get(self.granted.get(k), 0) for k, v in permissions.items()):
            return 422, {"message": "The permissions requested are not granted to this installation."}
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

    def api_access(self, repository: str, authorization: str, permission: tuple[str, ...], write: bool) -> int | None:
        """None if the bearer token may read (or write) the repository with
        one of the permissions, or the HTTP status refusing it."""
        grant = self.tokens.get(authorization.removeprefix("Bearer ")) if authorization.startswith("Bearer ") else None
        if not grant or grant["expires"] < time.time():
            return 401
        if repository not in grant["repositories"]:
            return 404
        need = ("write",) if write else ("read", "write")
        if not any(grant["permissions"].get(p) in need for p in permission):
            return 403
        return None

    def read(self, repository: str, basehead: str | None) -> tuple[int, dict]:
        """GET /repos/<repository>, or its /compare/<basehead>."""
        if self.reads_fail_with:
            return self.reads_fail_with, {"message": "failed by the test"}
        path = os.path.join(self.git_root or "", f"{repository}.git")
        if not self.git_root or not os.path.isdir(path):
            return 404, {"message": "Not Found"}

        def git(*args: str) -> subprocess.CompletedProcess:
            return subprocess.run(["git", "-C", path, *args], capture_output=True, text=True)

        if basehead is None:
            return 200, {"full_name": repository, "default_branch": git("symbolic-ref", "--short", "HEAD").stdout.strip()}
        base, sep, head = basehead.partition("...")
        base, head = (git("rev-parse", "--verify", "--quiet", f"{r}^{{commit}}").stdout.strip() for r in (base, head))
        if not sep or not base or not head:
            return 404, {"message": "Not Found"}
        if base == head:
            status = "identical"
        elif git("merge-base", "--is-ancestor", head, base).returncode == 0:
            status = "behind"
        elif git("merge-base", "--is-ancestor", base, head).returncode == 0:
            status = "ahead"
        else:
            status = "diverged"
        return 200, {"status": status}

    def rest(self, method: str, repository: str, path: str, query: dict, body: dict) -> tuple[int, object]:
        """The pull request and issue endpoints under /repos/<repository>."""
        items = self.items.setdefault(repository, [])
        pulls = [i for i in items if "head" in i]

        def view(item: dict) -> dict:
            out = {**item, "html_url": f"https://github.example.org/{repository}/{'pull' if 'head' in item else 'issues'}/{item['number']}"}
            if "head" in item:
                out["head"], out["base"] = {"ref": item["head"], "label": f"{self.owner}:{item['head']}"}, {"ref": item["base"]}
            return out

        def new(**fields) -> dict:
            item = {"number": len(items) + 1, "state": "open", "user": self.bot, **fields}
            items.append(item)
            return item

        def find(kind: list, number: str) -> dict | None:
            return next((i for i in kind if str(i["number"]) == number), None)

        if path == "pulls" and method == "GET":
            head = query.get("head", "")
            found = [p for p in pulls if p["state"] == query.get("state", "open") and f"{self.owner}:{p['head']}" == head and p["base"] == query.get("base")]
            return 200, [view(p) for p in found]
        if path == "pulls" and method == "POST":
            if self.no_new_pulls:
                return 403, {"message": "Resource not accessible by integration"}
            if any(p["state"] == "open" and p["head"] == body.get("head") for p in pulls):
                return 422, {"message": "A pull request already exists"}
            return 201, view(new(title=body["title"], body=body.get("body", ""), head=body["head"], base=body["base"]))
        if path == "issues" and method == "GET":
            # GitHub lists pull requests among issues, marked.
            page, size = int(query.get("page", 1)), int(query.get("per_page", 30))
            found = [i for i in items if i["state"] == query.get("state", "open")]
            listed = [{**view(i), "pull_request": {}} if "head" in i else view(i) for i in found]
            return 200, listed[(page - 1) * size : page * size]
        if path == "issues" and method == "POST":
            return 201, view(new(title=body["title"], body=body.get("body", "")))
        m = re.fullmatch(r"(pulls|issues)/(\d+)", path)
        if m and m.group(1) == "issues" and method == "GET":
            item = find(items, m.group(2))
            return (200, view(item)) if item else (404, {"message": "Not Found"})
        if m and method == "PATCH":
            item = find(pulls if m.group(1) == "pulls" else items, m.group(2))
            if item is None:
                return 404, {"message": "Not Found"}
            item.update({k: v for k, v in body.items() if k in ("title", "body", "state")})
            if body.get("state") == "closed":
                item["closed_by"] = self.bot
            return 200, view(item)
        m = re.fullmatch(r"issues/(\d+)/comments", path)
        if m and method == "POST":
            if find(items, m.group(1)) is None:
                return 404, {"message": "Not Found"}
            self.comments.setdefault((repository, int(m.group(1))), []).append(body["body"])
            return 201, {"body": body["body"]}
        return 404, {"message": "Not Found"}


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
        if self.path.startswith("/repos/"):
            return self.api()
        self.git()

    def do_GET(self):
        if self.path.startswith("/repos/"):
            return self.api()
        self.git()

    def do_PATCH(self):
        self.api()

    def api(self):
        """/repos/<owner>/<name> and its compare/, for any token; and
        /repos/<owner>/<name>/{pulls,issues}...: a pull request endpoint
        needs pull_requests, an issue endpoint issues, and a comment
        either, as on GitHub."""
        path, _, query = self.path.partition("?")
        m = re.fullmatch(r"/repos/([^/]+/[^/]+)(/compare/(.+))?", path)
        if m and self.command == "GET":
            grant = self.fake.tokens.get(self.headers.get("Authorization", "").removeprefix("Bearer "))
            if not grant or grant["expires"] < time.time():
                status, answer = 401, {"message": "Bad credentials"}
            else:
                status, answer = self.fake.read(m.group(1), urllib.parse.unquote(m.group(3)) if m.group(3) else None)
            self.fake.record(op="compare" if m.group(3) else "GET repository", repository=m.group(1), status=status)
            return self.reply(status, answer)
        m = re.fullmatch(r"/repos/([^/]+/[^/]+)/((pulls|issues)(/\d+(/comments)?)?)", path)
        if not m:
            return self.reply(404, {"message": "Not Found"})
        repository, rest = m.group(1), m.group(2)
        permission = ("issues", "pull_requests") if m.group(5) else ("pull_requests",) if m.group(3) == "pulls" else ("issues",)
        try:
            body = json.loads(self.body() or b"{}") if self.command != "GET" else {}
        except ValueError:
            return self.reply(400, {"message": "Problems parsing JSON"})
        refused = self.fake.api_access(repository, self.headers.get("Authorization", ""), permission, self.command != "GET")
        if refused:
            status, answer = refused, {"message": "Resource not accessible by integration" if refused == 403 else "Bad credentials"}
        elif self.command == "POST" and rest == "pulls" and self.fake.api_access(repository, self.headers.get("Authorization", ""), ("contents",), False):
            # GitHub opens a pull request only for a token that can read its branch.
            status, answer = (
                422,
                {"message": "Validation Failed", "errors": [{"resource": "PullRequest", "code": "custom", "message": "not all refs are readable"}]},
            )
        else:
            with self.fake.lock:
                status, answer = self.fake.rest(self.command, repository, rest, dict(urllib.parse.parse_qsl(query)), body)
        self.fake.record(op=f"{self.command} {rest}", repository=repository, status=status)
        self.reply(status, answer)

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
