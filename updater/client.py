#!/usr/bin/env python3
"""The deciders' side of the pusher's socket.

  updater-push --ref R --new REV [--old SHA] [--toplevel STOREPATH] [--delete] [--task T]

asks the pusher to move one ref of the task's repository, from the task's
checkout: R a full ref name (refs/heads/...), REV the commit it should
point at, SHA where the request expects the remote's ref to be now (by
default where the checkout's last fetch saw it, all zeros if it had no such
branch), STOREPATH the system this host built from REV, for a deploy
branch. The objects the remote lacks go along as a git bundle. It prints
the pusher's answer and exits 0 when it pushed or would have (dry-run), 1
when it refused or failed. Each answer is also appended to $UPDATER_ANSWERS,
from which updater-run tells a task that pushed from one that didn't.

  updater-propose --head R --title T --body-file F [--issue-body-file F]
                  [--base B] [--task T]
  updater-propose --close --head R --comment C [--base B] [--task T]
  updater-propose --find --head R [--base B] [--task T]

asks the pusher to open the pull request that proposes R (a branch under
the task's proposal prefix) into B (by default $UPDATER_DEFAULT_BRANCH,
the only base it takes), or update the open one, or where pull requests
can't be opened the issue that proposes it (its text from
--issue-body-file, by default the body); or with --close, to close R's
open pull request or issue with the comment; or with --find, to say which
pull request or issue is open for R, if any (action "found" with its kind
and number, or "none"), and which pull request from R a person closed
unmerged ("declined"), changing nothing, with the apply off too. It
prints the answer and exits 0 when it was done or would have been
(dry-run), 1 when it was refused or failed; the answer goes to
$UPDATER_ANSWERS too, but for --find's, which changes nothing.

  client.py read-token

prints the pusher's answer to a read-token request, for updater-run and,
as updater-read-token, a task's own reads; the token in it is kept out of
argv and files.
"""

from __future__ import annotations

import argparse
import base64
import json
import os
import socket
import subprocess
import sys
import tempfile

ZERO = "0" * 40
SOCKET = os.environ.get("UPDATER_SOCKET", "/run/updater/pusher.sock")
# The pusher refuses a bigger bundle; checking here says so before sending it.
MAX_BUNDLE = 32 * 1024 * 1024
MAX_ANSWER = 1024 * 1024
# A push fetches, checks and pushes; the pusher's own limit is longer.
TIMEOUT = 900


def ask(request: dict) -> dict:
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        s.settimeout(TIMEOUT)
        s.connect(SOCKET)
        s.sendall(json.dumps(request).encode() + b"\n")
        line = s.makefile("rb").readline(MAX_ANSWER)
    if not line.endswith(b"\n"):
        raise RuntimeError("the pusher closed the connection without an answer")
    answer = json.loads(line)
    if not isinstance(answer, dict) or not isinstance(answer.get("result"), str):
        raise RuntimeError("the pusher's answer has no result")
    return answer


def git(*args: str, check: bool = True) -> str:
    proc = subprocess.run(["git", *args], capture_output=True, text=True)
    if check and proc.returncode != 0:
        raise RuntimeError(f"git {' '.join(args[:2])} failed: {proc.stderr.strip()}")
    return proc.stdout.strip() if proc.returncode == 0 else ""


def has(sha: str) -> bool:
    return subprocess.run(["git", "cat-file", "-e", f"{sha}^{{commit}}"], capture_output=True).returncode == 0


def commit(rev: str) -> str:
    sha = git("rev-parse", "--verify", "--quiet", f"{rev}^{{commit}}", check=False)
    if not sha:
        raise RuntimeError(f"{rev} isn't a commit in this checkout")
    return sha


def bundle(new: str, exclude: list[str]) -> str | None:
    """A bundle of new's objects that aren't in the excluded commits, which
    the pusher has (the remote's ref as the request expects it, and the
    default branch as the run fetched it); None when there's nothing to send."""
    if not git("rev-list", "-n1", new, *[f"^{c}" for c in exclude]):
        return None
    # A bundle names a ref, not a bare commit.
    ref = f"refs/updater/push-{os.getpid()}"
    git("update-ref", ref, new)
    try:
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "push.bundle")
            git("bundle", "create", "--quiet", path, ref, *[f"^{c}" for c in exclude])
            size = os.path.getsize(path)
            if size > MAX_BUNDLE:
                raise RuntimeError(f"the bundle is {size} bytes, over the pusher's {MAX_BUNDLE}")
            with open(path, "rb") as f:
                return base64.b64encode(f.read()).decode()
    finally:
        git("update-ref", "-d", ref, check=False)


def push(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(prog="updater-push", description="Ask the updater's pusher to move one ref.")
    ap.add_argument("--task", default=os.environ.get("UPDATER_TASK"), help="default: $UPDATER_TASK")
    ap.add_argument("--ref", required=True, help="the full ref name, refs/heads/...")
    ap.add_argument("--new", help="the commit the ref should point at")
    ap.add_argument("--old", help="where the remote's ref is now; default: as the checkout last fetched it")
    ap.add_argument("--toplevel", help="for a deploy branch: the system this host built from --new")
    ap.add_argument("--delete", action="store_true", help="delete the ref (proposals only)")
    args = ap.parse_args(argv)
    if not args.task:
        ap.error("--task is needed outside a task's run")
    if args.delete == bool(args.new):
        ap.error("give --new, or --delete")
    if not args.ref.startswith("refs/heads/"):
        ap.error("--ref is a full branch ref, refs/heads/...")
    update = {"ref": args.ref, "delete": args.delete}
    try:
        tracking = f"refs/remotes/origin/{args.ref.removeprefix('refs/heads/')}"
        update["old"] = args.old or git("rev-parse", "--verify", "--quiet", tracking, check=False) or ZERO
        update["new"] = ZERO if args.delete else commit(args.new)
        if args.toplevel:
            update["toplevel"] = args.toplevel
        request = {"op": "push", "task": args.task, "updates": [update]}
        if not args.delete:
            default = os.environ.get("UPDATER_DEFAULT_BRANCH")
            tip = git("rev-parse", "--verify", "--quiet", f"refs/remotes/origin/{default}", check=False) if default else ""
            packed = bundle(update["new"], [c for c in (update["old"], tip) if c and c != ZERO and has(c)])
            if packed:
                request["bundle"] = packed
        answer = ask(request)
    except (OSError, RuntimeError, ValueError) as e:
        answer = {"result": "error", "reasons": [f"updater-push: {e}"]}
    print(json.dumps(answer))
    # A push that failed before the pusher answered counts too: the task
    # asked for one.
    record(update, answer)
    return 0 if answer["result"] in ("pushed", "dry-run") else 1


def record(request: dict, answer: dict) -> None:
    """Append the answer to $UPDATER_ANSWERS, from which updater-run tells
    what a run did."""
    path = os.environ.get("UPDATER_ANSWERS")
    if path:
        with open(path, "a") as f:
            f.write(json.dumps({"request": request, "answer": answer}) + "\n")


def propose(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(prog="updater-propose", description="Ask the updater's pusher to open, update or close a proposal's pull request.")
    ap.add_argument("--task", default=os.environ.get("UPDATER_TASK"), help="default: $UPDATER_TASK")
    ap.add_argument("--head", required=True, help="the proposal's branch, refs/heads/<proposal prefix>...")
    ap.add_argument("--base", default=os.environ.get("UPDATER_DEFAULT_BRANCH"), help="default: $UPDATER_DEFAULT_BRANCH")
    ap.add_argument("--title", help="the pull request's or issue's title")
    ap.add_argument("--body-file", help="the pull request's body")
    ap.add_argument("--issue-body-file", help="the issue's body, where pull requests can't be opened; default: the body")
    ap.add_argument("--close", action="store_true", help="close the open pull request or issue instead")
    ap.add_argument("--comment", help="for --close: why")
    ap.add_argument("--find", action="store_true", help="say which pull request or issue is open for it, if any, and change nothing")
    args = ap.parse_args(argv)
    if not args.task:
        ap.error("--task is needed outside a task's run")
    if not args.base:
        ap.error("--base is needed outside a task's run")
    if args.find:
        if args.close or args.comment or args.title or args.body_file or args.issue_body_file:
            ap.error("--find takes no --close, comment, title or body")
        request = {"op": "propose", "task": args.task, "action": "find", "head": args.head, "base": args.base}
    elif args.close:
        if not args.comment or args.title or args.body_file or args.issue_body_file:
            ap.error("--close takes a --comment, and no title or body")
        request = {"op": "propose", "task": args.task, "action": "close", "head": args.head, "base": args.base, "comment": args.comment}
    else:
        if not args.title or not args.body_file or args.comment:
            ap.error("give --title and --body-file, or --close and --comment")
        request = {"op": "propose", "task": args.task, "action": "open", "head": args.head, "base": args.base, "title": args.title}
    try:
        if request["action"] == "open":
            with open(args.body_file, encoding="utf-8") as f:
                request["body"] = f.read()
            with open(args.issue_body_file or args.body_file, encoding="utf-8") as f:
                request["issue_body"] = f.read()
        answer = ask(request)
    except (OSError, RuntimeError, ValueError) as e:
        answer = {"result": "error", "reasons": [f"updater-propose: {e}"]}
    print(json.dumps(answer))
    # A find changes nothing, so it isn't among what the run did: a run that
    # only looked is idle, not proposed.
    if request["action"] != "find":
        record({"op": "propose", "action": request["action"], "head": args.head}, answer)
    return 0 if answer["result"] in ("ok", "dry-run") else 1


def main() -> int:
    if sys.argv[1:2] == ["read-token"]:
        try:
            answer = ask({"op": "read-token"})
        except (OSError, RuntimeError, ValueError) as e:
            answer = {"result": "error", "reasons": [f"no answer from the pusher: {e}"]}
        print(json.dumps(answer))
        return 0 if answer["result"] == "ok" else 1
    if sys.argv[1:2] == ["push"]:
        return push(sys.argv[2:])
    if sys.argv[1:2] == ["propose"]:
        return propose(sys.argv[2:])
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
