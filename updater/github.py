"""GitHub App installation tokens, minted per request and kept nowhere.

The App's JWT is signed with openssl from the key systemd hands the pusher
as a credential; the installation token is asked for one repository and the
permissions one operation needs, so a token that leaks reaches no further.
api() makes a REST call with one. Nothing here logs or returns a token
except to its caller.
"""

from __future__ import annotations

import base64
import json
import re
import subprocess
import time
import urllib.error
import urllib.parse
import urllib.request

READ = {"contents": "read", "metadata": "read", "actions": "read"}
WRITE = {"contents": "write"}
# Opening, updating and closing the pull request or issue that proposes a
# branch; an installation without pull requests proposes with an issue.
# GitHub opens a pull request only for a token that can read the branch it
# comes from, and answers others 422 "not all refs are readable".
PROPOSE = {"pull_requests": "write", "issues": "write", "contents": "read"}
ISSUES = {"issues": "write"}
# Finding a branch's open pull request or issue, which changes nothing.
FIND = {"pull_requests": "read", "issues": "read"}
FIND_ISSUES = {"issues": "read"}
# GitHub refuses a JWT that expires more than 10 minutes after it's issued;
# iat is backdated a minute for clock drift, so exp stays 9 minutes out.
BACKDATE = 60
LIFETIME = 9 * 60
TIMEOUT = 30
USER_AGENT = "nixos-modules-updater"


LEVELS = {"read": 1, "write": 2, "admin": 3}

# What on_ref asks GitHub about: an owner or repository name, a commit, and a
# ref with no part that's empty or starts with a dot (so no .. either).
NAME = re.compile(r"[A-Za-z0-9_][A-Za-z0-9_.-]*")
REV = re.compile(r"[0-9a-f]{40}")
REF = re.compile(r"refs/(heads|tags)(/[A-Za-z0-9_+-][A-Za-z0-9_.+-]*)+")


class APIError(RuntimeError):
    """GitHub answered, with an HTTP error status."""

    def __init__(self, message: str, status: int):
        super().__init__(message)
        self.status = status


def error_message(e: urllib.error.HTTPError) -> str:
    """GitHub's message, with what its errors say: a 422's message alone is
    "Validation Failed", and its errors say what failed."""
    with e:
        try:
            answer = json.load(e)
        except ValueError:
            return ""
    if not isinstance(answer, dict):
        return ""
    message = str(answer.get("message", ""))
    errors = answer.get("errors")
    reasons = []
    for err in errors if isinstance(errors, list) else []:
        if isinstance(err, dict):
            reasons.append(str(err.get("message") or " ".join(str(err[k]) for k in ("resource", "field", "code") if err.get(k))))
        elif isinstance(err, str):
            reasons.append(err)
    reasons = [r for r in reasons if r]
    return f"{message}: {'; '.join(reasons)}" if reasons else message


def wider(granted: dict, asked: dict) -> list[str]:
    """Permissions granted beyond what was asked. Every installation token
    can read metadata, so GitHub lists that one whether asked or not."""
    floor = {"metadata": "read"}
    return [k for k, v in granted.items() if LEVELS.get(v, 99) > LEVELS.get(asked.get(k, floor.get(k)), 0)]


def b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def app_jwt(app_id: int, key_file: str, now: float | None = None) -> str:
    """An RS256 JWT for the App, signed by `openssl dgst -sha256 -sign`."""
    now = int(time.time() if now is None else now)
    header = b64url(json.dumps({"alg": "RS256", "typ": "JWT"}, separators=(",", ":")).encode())
    claims = b64url(json.dumps({"iat": now - BACKDATE, "exp": now + LIFETIME, "iss": app_id}, separators=(",", ":")).encode())
    signing_input = f"{header}.{claims}".encode()
    proc = subprocess.run(["openssl", "dgst", "-sha256", "-sign", key_file], input=signing_input, capture_output=True)
    if proc.returncode != 0 or not proc.stdout:
        raise RuntimeError(f"openssl couldn't sign the App's JWT with {key_file}: {proc.stderr.decode(errors='replace').strip()[-500:]}")
    return f"{header}.{claims}.{b64url(proc.stdout)}"


def token_request(api_url: str, installation_id: int, slug: str, permissions: dict, jwt: str) -> urllib.request.Request:
    """POST /app/installations/<id>/access_tokens for one repository (by
    name, without its owner, as the API takes it) and the permissions."""
    body = json.dumps({"repositories": [slug.split("/", 1)[1]], "permissions": permissions}).encode()
    return urllib.request.Request(
        f"{api_url.rstrip('/')}/app/installations/{installation_id}/access_tokens",
        data=body,
        method="POST",
        headers={
            "Accept": "application/vnd.github+json",
            "Authorization": f"Bearer {jwt}",
            "Content-Type": "application/json",
            "User-Agent": USER_AGENT,
            "X-GitHub-Api-Version": "2022-11-28",
        },
    )


def mint(api_url: str, app_id: int, installation_id: int, key_file: str, slug: str, permissions: dict) -> dict:
    """An installation token for one repository: {"token", "expires_at"}.

    Raises with the API's status and message when GitHub refuses, and when
    the token it returns is wider than asked: a token for more repositories
    or permissions than this operation needs is not used."""
    req = token_request(api_url, installation_id, slug, permissions, app_jwt(app_id, key_file))
    try:
        with urllib.request.urlopen(req, timeout=TIMEOUT) as resp:
            answer = json.load(resp)
    except urllib.error.HTTPError as e:
        message = error_message(e)
        raise APIError(f"installation {installation_id} refused a token for {slug}: HTTP {e.code} {message}".rstrip(), e.code) from None
    except (urllib.error.URLError, OSError, ValueError) as e:
        raise RuntimeError(f"installation {installation_id}: no answer from {api_url}: {e}") from None
    if not isinstance(answer, dict) or not isinstance(answer.get("token"), str) or not answer["token"]:
        raise RuntimeError(f"installation {installation_id} answered without a token")
    granted = answer.get("permissions")
    if not isinstance(granted, dict) or wider(granted, permissions):
        raise RuntimeError(f"installation {installation_id} granted {granted}, not {permissions}")
    repos = answer.get("repositories")
    # GitHub's names are case-insensitive, and it answers with the owner's spelling.
    if repos is not None and [str(r.get("full_name")).lower() if isinstance(r, dict) else None for r in repos] != [slug.lower()]:
        raise RuntimeError(f"installation {installation_id}'s token isn't for {slug} alone")
    return {"token": answer["token"], "expires_at": answer.get("expires_at", "")}


def on_ref(api_url: str, token: str, owner: str, repo: str, ref: str | None, rev: str) -> bool:
    """Whether rev is on the repository's ref, a branch or tag (a ref
    without refs/ may be either, as in a flake's ref), or with none on its
    default branch: GitHub compares the ref with rev and finds rev is the
    ref's commit or behind it. A commit GitHub has only because a fork has
    it is on no ref of the repository, though GitHub serves it under the
    repository's name. False when the repository, ref or commit isn't
    there (404, or 422); raises when GitHub can't say."""

    def get(path: str):
        try:
            return api(api_url, token, "GET", f"/repos/{urllib.parse.quote(owner, safe='')}/{urllib.parse.quote(repo, safe='')}{path}")
        except APIError as e:
            if e.status in (404, 422):
                return None
            raise

    if not NAME.fullmatch(owner) or not NAME.fullmatch(repo) or not REV.fullmatch(rev):
        return False
    if ref is None:
        info = get("")
        if info is None:
            return False
        if not isinstance(info, dict) or not isinstance(info.get("default_branch"), str):
            raise RuntimeError(f"GitHub's answer about {owner}/{repo} has no default branch")
        refs = [f"refs/heads/{info['default_branch']}"]
    elif ref.startswith(("refs/heads/", "refs/tags/")):
        refs = [ref]
    else:
        refs = [] if ref.startswith("refs/") else [f"refs/heads/{ref}", f"refs/tags/{ref}"]
    for name in refs:
        if not REF.fullmatch(name):
            return False
        compared = get(f"/compare/{urllib.parse.quote(name, safe='/')}...{rev}?per_page=1")
        if compared is None:
            continue
        if not isinstance(compared, dict) or not isinstance(compared.get("status"), str):
            raise RuntimeError(f"GitHub's comparison of {owner}/{repo}'s {name} with {rev[:12]} has no status")
        return compared["status"] in ("identical", "behind")
    return False


def api(api_url: str, token: str, method: str, path: str, body: dict | None = None):
    """One REST call with an installation token, path from the API's root
    (/repos/...): the answer's JSON, or None for an empty one. Raises
    APIError with the status and GitHub's message when it isn't a success."""
    req = urllib.request.Request(
        f"{api_url.rstrip('/')}{path}",
        data=None if body is None else json.dumps(body).encode(),
        method=method,
        headers={
            "Accept": "application/vnd.github+json",
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/json",
            "User-Agent": USER_AGENT,
            "X-GitHub-Api-Version": "2022-11-28",
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=TIMEOUT) as resp:
            raw = resp.read()
    except urllib.error.HTTPError as e:
        message = error_message(e)
        raise APIError(f"{method} {path}: HTTP {e.code} {message}".rstrip(), e.code) from None
    except (urllib.error.URLError, OSError) as e:
        raise RuntimeError(f"{method} {path}: no answer from {api_url}: {e}") from None
    try:
        return json.loads(raw) if raw else None
    except ValueError:
        raise RuntimeError(f"{method} {path}: the answer isn't JSON") from None
