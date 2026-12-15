"""fleet doctor [--live] [--only <sections>]: is the fleet wired up end to
end? Read-only checks of the repository, its secrets, GitHub and Discord,
the fleet's own external checks (fleet.nix externalChecks) and, with
--live, the installed hosts, as one gate: each check says what it verified
and what it saw, and one that can't read what it checks (no key to decrypt
with, no admin on GitHub, an external system or a host that doesn't
answer) FAILS. Nothing here writes anywhere but logs/.

  fleet doctor                    repo, secrets, github, external
  fleet doctor --live             and the installed hosts over SSH: each
                                  runs its branch's tip, and a host whose
                                  deploy key is a file on it (fleet.nix
                                  deployKey) holds GitHub's "comin <config>"
  fleet doctor --only repo,github only those sections: a pass is PARTIAL and
                                  exits 3, never 0

Every run first checks that the checkout has origin's master tip: one
behind it would run the checks its own flake.lock pins against an older
fleet.nix, and fails with `git pull` as the fix.

Exit: 0 every check of a full run passed; 1 a check failed or couldn't
read; 3 a partial run passed. --live needs SSH to the hosts as
FLEET_SSH_USER (your GitHub login, in lower case, by default) with sudo.
"""

import datetime
import json
import os
import re
import shlex
import subprocess
import sys
import tempfile

ALL_SECTIONS = ["repo", "secrets", "github", "external"]
SSH_OPTS = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=15", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=4"]


def die(message):
    print(message, file=sys.stderr)
    sys.exit(1)


def run(*args, stdin=subprocess.DEVNULL, input=None, env=None):
    """The command's exit status and its stdout and stderr together, as
    a check's output takes them."""
    p = subprocess.run(
        args,
        stdin=None if input is not None else stdin,
        input=input,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        env=env,
    )
    return p.returncode, p.stdout


def run_out(*args, input=None, env=None):
    """The command's exit status and its stdout alone; stderr goes to the
    check's output."""
    p = subprocess.run(
        args,
        stdin=subprocess.DEVNULL if input is None else None,
        input=input,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        env=env,
    )
    return p.returncode, p.stdout, p.stderr


def now():
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def jq_true(value):
    """What jq -e counts as true: anything but null and false."""
    return value is not None and value is not False


class Gate:
    """The gate runner fleet/gate.sh is for the shell commands: each check
    prints a line for a person and appends a JSON line for scripts to
    logs/<subject>.<gate>.jsonl. A check returns 0 pass (with at least one
    line of what it saw), 1 a problem, 2 couldn't read what it checks.
    Lines starting "fix: " become the result's fix and "note: " its notes.
    The gate passes only when it ran at least one check and every check
    passed."""

    def __init__(self, gate, subject):
        self.gate = gate
        self.subject = subject
        self.results = f"logs/{subject}.{gate}.jsonl"
        self.checks = []
        self.failed = []
        os.makedirs("logs", exist_ok=True)
        open(self.results, "w").close()

    def check(self, check_id, verified, fn, *args):
        lines = []
        try:
            status = fn(lines, *args)
        except Exception as e:
            lines.append(f"couldn't check: {e}")
            status = 2
        out = "\n".join(line.rstrip("\n") for line in lines).strip("\n")
        self.checks.append(check_id)
        evidence = [line for line in out.split("\n") if line.strip() and not line.startswith(("fix: ", "note: "))]
        unread = False
        if status == 0 and evidence:
            word = "PASS"
        else:
            word = "FAIL"
            self.failed.append(check_id)
            if status == 0:
                out = "passed without evidence: the check returned 0 and said nothing it saw" + (f"\n{out}" if out else "")
            elif status != 1:
                unread = True
                if status != 2:
                    out = f"exited {status}" + (f"\n{out}" if out else "")
        if word == "PASS":
            print(f"{word:<5} {check_id}  {verified}")
        else:
            print(f"{word:<5} {self.subject} {check_id}  {verified}" + ("  (couldn't read it)" if unread else ""))
        for line in out.split("\n") if out else []:
            print(f"      {line}")
        sys.stdout.flush()
        all_lines = [line for line in out.split("\n") if line]
        record = {
            "gate": self.gate,
            "subject": self.subject,
            "check": check_id,
            "verified": verified,
            "status": word.lower(),
            "unread": unread,
            "overridden": False,
            "detail": [line for line in all_lines if not line.startswith(("fix: ", "note: "))],
            "notes": [line[len("note: ") :] for line in all_lines if line.startswith("note: ")],
            "fix": " ".join(line[len("fix: ") :] for line in all_lines if line.startswith("fix: ")),
            "at": now(),
        }
        with open(self.results, "a") as f:
            f.write(json.dumps(record, separators=(",", ":"), ensure_ascii=False) + "\n")

    def end(self):
        status = "pass"
        if self.failed:
            status = "fail"
        if not self.checks:
            status = "empty"
        summary = {
            "gate": self.gate,
            "subject": self.subject,
            "summary": True,
            "status": status,
            "checks": len(self.checks),
            "failed": self.failed,
            "overridden": [],
            "at": now(),
        }
        with open(self.results, "a") as f:
            f.write(json.dumps(summary, separators=(",", ":")) + "\n")
        print()
        if status == "pass":
            line = f"RESULT {self.gate} {self.subject}: PASS, {len(self.checks)} checks"
        elif status == "empty":
            line = f"RESULT {self.gate} {self.subject}: FAIL, no check ran"
        else:
            line = f"RESULT {self.gate} {self.subject}: FAIL, {len(self.failed)} of {len(self.checks)} checks failed: {' '.join(self.failed)}"
        print(f"{line} ({self.results})")
        record_dir = os.environ.get("FLEET_RECORD_DIR", "")
        if record_dir and os.path.isdir(record_dir):
            with open(self.results) as src, open(os.path.join(record_dir, os.path.basename(self.results)), "w") as dst:
                dst.write(src.read())
        return status == "pass"


class Doctor:
    def __init__(self):
        self.fleet_root()
        self.fleet_load()
        self.repo = self.fleet.get("repository")
        if not jq_true(self.repo):
            die("fleet.nix has no repository")
        self.writer = (self.fleet.get("ci") or {}).get("writer")
        if not jq_true(self.writer):
            die("couldn't read fleet.nix ci.writer")
        self.name = self.fleet.get("name")
        if not jq_true(self.name):
            die("couldn't read fleet.nix name")
        self.installed = sorted(cfg for cfg, host in self.inventory.items() if jq_true(host.get("installed")))
        self.envs = [e["name"] for e in self.fleet.get("environments", []) if jq_true(e.get("enable"))]

    # ------------------------------------------------------------ setup

    def fleet_root(self):
        status, top, _ = run_out("git", "rev-parse", "--show-toplevel")
        if status != 0:
            die("run this inside a fleet repository: a git checkout with fleet.nix at its root")
        top = top.strip()
        os.chdir(top)
        if not os.path.isfile("fleet.nix"):
            die(f"{top} has no fleet.nix: run this inside a fleet repository")

    def fleet_load(self):
        """fleet.nix's view and the inventory, from FLEET_FLEET and
        FLEET_INVENTORY when they're set, as the tests set them, or
        evaluated once into files the commands this runs read too."""
        for var, attr in (("FLEET_FLEET", ".#fleet"), ("FLEET_INVENTORY", ".#inventory")):
            if not os.environ.get(var):
                status, out, err = run_out("nix", "eval", "--json", attr)
                sys.stderr.write(err)
                if status != 0:
                    die(f"nix eval {attr} failed: the fleet doesn't evaluate")
                fd, path = tempfile.mkstemp()
                with os.fdopen(fd, "w") as f:
                    f.write(out)
                os.environ[var] = path
        with open(os.environ["FLEET_FLEET"]) as f:
            self.fleet = json.load(f)
        with open(os.environ["FLEET_INVENTORY"]) as f:
            self.inventory = json.load(f)

    def host(self, cfg):
        if cfg not in self.inventory:
            raise LookupError(f"no host {cfg} in this fleet (nix eval .#inventory)")
        return self.inventory[cfg]

    @staticmethod
    def host_dir(host):
        return f"clusters/{host['env']}/hosts/{host['name']}"

    def gh_json(self, lines, *args):
        """The response, only when gh exits 0 and the response parses as
        JSON. On an HTTP error gh still prints the error body to stdout, so
        its output is never evidence on its own."""
        status, out, err = run_out("gh", "api", *args)
        if err:
            lines.append(err.rstrip("\n"))
        if status != 0:
            lines.append(f"gh api {args[0]} failed: {out[:300]}")
            return None
        try:
            return json.loads(out)
        except ValueError:
            lines.append(f"gh api {args[0]} didn't return JSON: {out[:300]}")
            return None

    @staticmethod
    def ssh_to(*args, timeout=None):
        """ssh with SSH_OPTS and a deadline, FLEET_SSH_TIMEOUT seconds (600).
        It stays in the terminal's process group: a command moved out of it
        is stopped by the kernel the moment it touches the terminal."""
        secs = str(timeout or os.environ.get("FLEET_SSH_TIMEOUT") or 600)
        status, out, err = run_out("timeout", "--foreground", "-k", "10", secs, "ssh", *SSH_OPTS, *args)
        if status in (124, 137):
            err += f"[timeout ssh] {secs}s: gave up on ssh {args[-1]}\n"
            status = 124
        return status, out, err

    def ssh_user(self):
        if os.environ.get("FLEET_SSH_USER"):
            return os.environ["FLEET_SSH_USER"]
        status, out, _ = run_out("gh", "api", "user", "--jq", ".login | ascii_downcase")
        if status == 0 and out.strip():
            return out.strip()
        return os.environ.get("USER", "").lower()

    @staticmethod
    def encrypted(path):
        """Whether a sops file is encrypted (it has sops metadata)."""
        if not os.path.isfile(path):
            return False
        with open(path) as f:
            return any(line.startswith("sops:") for line in f)

    @staticmethod
    def decrypted(path, key):
        """The value, for a comparison in this process; never printed."""
        status, out, _ = run_out("sops", "decrypt", "--extract", f'["{key}"]', path)
        return out if status == 0 else None

    # ------------------------------------------------------------ before every section

    def checkout_current(self, lines):
        """The checkout has master's tip, so this run's checks and the
        fleet.nix they read are master's. Commits of its own on top (a branch
        that's about to be a pull request) are said, not refused;
        uncommitted changes aren't looked at."""
        status, out = run("git", "fetch", "-q", "origin", "+refs/heads/master:refs/remotes/origin/master")
        if status != 0:
            lines.append(out)
            lines.append("couldn't fetch origin's master, so whether this checkout is current is unknown")
            return 2
        try:
            tip = subprocess.check_output(["git", "rev-parse", "--short=12", "origin/master"], text=True).strip()
            behind = int(subprocess.check_output(["git", "rev-list", "--count", "HEAD..origin/master"], text=True))
            ahead = int(subprocess.check_output(["git", "rev-list", "--count", "origin/master..HEAD"], text=True))
            head = subprocess.check_output(["git", "rev-parse", "--short=12", "HEAD"], text=True).strip()
        except (subprocess.CalledProcessError, ValueError):
            return 2
        if behind != 0:
            lines.append(
                f"the checkout lacks {behind} of master's commits (HEAD {head}, master's tip {tip}): this run's checks and fleet.nix are older than master's"
            )
            _, branch, _ = run_out("git", "symbolic-ref", "-q", "--short", "HEAD")
            if ahead != 0:
                lines.append("fix: git pull --rebase origin master, then run it again")
            elif branch.strip() == "master":
                lines.append("fix: git pull --ff-only, then run it again")
            else:
                lines.append("fix: git switch master && git pull --ff-only, then run it again")
            return 1
        if ahead == 0:
            lines.append(f"at master's tip {tip}")
        else:
            lines.append(f"master's tip {tip}, with {ahead} commit{'' if ahead == 1 else 's'} of its own on top")
            lines.append("note: those aren't on master, so no host runs them yet")
        return 0

    def some_installed(self, lines):
        if not self.installed:
            lines.append("no host is installed (host.json): the doctor checks a running fleet")
            lines.append("note: until a host is installed, `fleet install`'s gate is the one that applies")
            return 1
        lines.append(f"{len(self.installed)} installed: {' '.join(self.installed)}")
        return 0

    # ------------------------------------------------------------ repo

    def evaluates(self, lines):
        status, out = run("fleet-eval-hosts")
        lines.append(out)
        if status != 0:
            lines.append("fix: fix what it says; nothing deploys while a host doesn't evaluate")
            return 1
        return 0

    def origin_is_fleet(self, lines):
        status, url, _ = run_out("git", "remote", "get-url", "origin")
        if status != 0:
            lines.append("no git remote origin")
            return 2
        url = url.strip()
        # owner/name of https://github.com/o/n, git@github.com:o/n or
        # ssh://git@github.com/o/n, each with or without .git; GitHub's names
        # are case-insensitive.
        m = re.search(r"github\.com[:/]([^/]+/[^/]+)/?$", url)
        got = m.group(1).removesuffix(".git") if m else ""
        if got and got.lower() == self.repo.lower():
            lines.append(f"origin is {self.repo}")
            return 0
        lines.append(f"origin is {url}, fleet.nix says {self.repo}")
        lines.append("fix: fleet.nix repository is what comin on every host pulls: make them agree")
        return 1

    def no_placeholders(self, lines):
        status, out = run("fleet-placeholders", "--strict")
        if status == 0:
            lines.append("none in fleet.nix or an installed host's files")
            return 0
        lines += [line for line in out.split("\n") if line.startswith(("STRICT", "  fleet.nix"))]
        lines.append("fix: fill them (fleet placeholders lists all); the pushing workflows refuse to run while one is left")
        return 1

    def built_check(self, lines, name):
        status, out = run("nix", "build", "--no-link", "-L", f".#checks.x86_64-linux.{name}")
        out_lines = out.split("\n")
        if status == 0:
            lines += [line for line in out_lines if line.startswith(f"{name}> ")][-5:]
            lines.append(f"nix build .#checks.x86_64-linux.{name} passed")
            return 0
        noise = ("warning", "copying", "building", "this derivation", "  /nix/store")
        lines += [line for line in out_lines if not line.startswith(noise)][-15:]
        return 1

    # ------------------------------------------------------------ secrets

    def admin_webhook(self, lines, env):
        path = f"clusters/{env}/secrets.yaml"
        want = ((self.fleet.get("webhooks") or {}).get("admin") or {}).get(env)
        if not jq_true(want):
            return 2
        if not self.encrypted(path):
            lines.append(f"{path} isn't encrypted")
            lines.append(f"fix: fleet secrets webhook {env}")
            return 1
        url = self.decrypted(path, "admin-webhook")
        if url is None:
            lines.append(f"couldn't decrypt admin-webhook from {path} (your PGP key, or the key is missing)")
            return 2
        if not re.fullmatch(r"https://(discord|discordapp)\.com/api/webhooks/[0-9]{15,22}/[A-Za-z0-9_-]{40,100}", url):
            lines.append("admin-webhook isn't a plain Discord webhook URL (a /slack suffix, another host, or a placeholder)")
            lines.append(f"fix: fleet secrets webhook {env}")
            return 1
        # A GET, which posts nothing; the URL goes to curl on stdin, never on
        # a command line.
        status, out, _ = run_out("curl", "-fsS", "--max-time", "20", "--config", "-", input=f'url = "{url}"\n')
        if status != 0:
            lines.append("Discord didn't return the webhook (deleted, mistyped, or no network)")
            return 2
        try:
            name = json.loads(out).get("name")
        except (ValueError, AttributeError):
            name = None
        if not isinstance(name, str) or not name:
            lines.append("Discord's answer has no webhook name")
            return 2
        if name != want:
            lines.append(f'Discord calls it "{name}"')
            lines.append(f'fix: rename it in Discord to "{want}"')
            return 1
        lines.append(f'Discord has it, named "{name}"')
        return 0

    @staticmethod
    def placeholder_values(path, keys):
        """Which of the keys the encrypted file holds a placeholder for: a
        value that's empty or blank, or that says REPLACE or PENDING
        anywhere. A key the file doesn't hold isn't listed. The file is
        decrypted once, with your key; only key names come out. None when it
        couldn't be decrypted: a value nobody could see isn't one that's
        ready."""
        status, out, _ = run_out("sops", "decrypt", "--output-type", "json", path)
        if status != 0:
            return None
        try:
            data = json.loads(out)
        except ValueError:
            return None
        found = []
        for key in keys:
            if key not in data:
                continue
            value = data[key]
            text = value if isinstance(value, str) else json.dumps(value)
            if value is None or not text.strip() or re.search("REPLACE|PENDING", text):
                found.append(key)
        return found

    def secrets_values(self, lines, path, fix, keys):
        """The keys the file must hold, each there and none a placeholder."""
        if not self.encrypted(path):
            lines.append(f"{path} isn't encrypted")
            lines.append(f"fix: {fix}")
            return 1
        missing = []
        for key in keys:
            status, _, _ = run_out("yq", "-e", f'has("{key}")', path)
            if status != 0:
                missing.append(key)
        found = self.placeholder_values(path, keys)
        if found is None:
            lines.append(f"couldn't decrypt {path} (your key, or the file)")
            return 2
        if missing or found:
            if missing:
                lines.append(f"{path} has no {' '.join(missing)}")
            if found:
                lines.append(f"{path}: {' '.join(found)} hold a placeholder (empty, REPLACE or PENDING)")
            lines.append(f"fix: {fix}")
            return 1
        lines.append(f"{path}: {len(keys)} keys, each a real value: {' '.join(keys)}")
        return 0

    def host_secrets(self, lines, cfg):
        host = self.host(cfg)
        keys = (host.get("secrets") or {}).get("host") or []
        if not keys:
            lines.append(f"{cfg} reads nothing from its own file")
            return 0
        return self.secrets_values(lines, f"{self.host_dir(host)}/secrets.yaml", f"fleet secrets host {cfg}", keys)

    def cluster_keys(self, env):
        """Every key the environment's installed hosts read from its file."""
        keys = set()
        for host in self.inventory.values():
            if host.get("env") == env and jq_true(host.get("installed")):
                keys.update((host.get("secrets") or {}).get("cluster") or [])
        return sorted(keys)

    def cluster_secrets(self, lines, env):
        return self.secrets_values(
            lines,
            f"clusters/{env}/secrets.yaml",
            f"fleet secrets set {env} <key> (fleet secrets webhook {env} for admin-webhook)",
            self.cluster_keys(env),
        )

    # ------------------------------------------------------------ github

    def repo_settings(self, lines):
        r = self.gh_json(lines, f"repos/{self.repo}")
        if r is None:
            return 2
        if r.get("private") is not True:
            lines.append(f"{self.repo} is public: every host's configuration and its people are readable by anyone")
            return 1
        if r.get("allow_forking") is not False:
            lines.append("forking is allowed: a fork's pull request runs anyone's code on the shared runners")
            lines.append("fix: Settings, General: turn off Allow forking")
            return 1
        lines.append("private, forking off")
        return 0

    def actions_secrets(self, lines):
        s = self.gh_json(lines, f"repos/{self.repo}/actions/secrets")
        if s is None:
            lines.append(f"fix: this needs admin on {self.repo}")
            return None
        return s

    def ci_webhook_secret(self, lines):
        s = self.actions_secrets(lines)
        if s is None:
            return 2
        names = [x.get("name") for x in s.get("secrets") or []]
        if "CI_WEBHOOK" not in names:
            lines.append("no CI_WEBHOOK secret: refresh-keys and the promoter's applying runs fail without it")
            lines.append("fix: fleet secrets ci-webhook")
            return 1
        if "KEYS_WEBHOOK" in names:
            lines.append("KEYS_WEBHOOK, CI_WEBHOOK's old name, is still set")
            lines.append("fix: delete KEYS_WEBHOOK once CI_WEBHOOK holds the same webhook")
            return 1
        lines.append("CI_WEBHOOK is set (its value can't be read back; fleet secrets ci-webhook checked it when set)")
        return 0

    def no_actions_secrets(self, lines):
        """For a fleet whose branches move from outside GitHub Actions
        (ci.writer "external"), the repository holds no Actions secret. No
        workflow there may read one, and one left there is readable by any
        workflow a writer pushes."""
        s = self.actions_secrets(lines)
        if s is None:
            return 2
        # A list, or it's no answer: an empty count from a missing list isn't none.
        if not isinstance(s.get("secrets"), list):
            lines.append("GitHub's answer has no list of secrets")
            return 2
        if s["secrets"]:
            names = ", ".join(x.get("name", "") for x in s["secrets"])
            lines.append(f"Actions secrets on {self.repo} ({len(s['secrets'])}): {names}")
            lines.append(f'fix: delete them (gh secret delete <name> -R {self.repo}): with fleet.nix ci.writer "external" no workflow may read one')
            return 1
        lines.append('no Actions secret: fleet.nix ci.writer is "external", and no workflow may read one')
        return 0

    def deploy_keys(self, lines):
        keys = self.gh_json(lines, f"repos/{self.repo}/keys")
        if keys is None:
            lines.append(f"fix: this needs admin on {self.repo}")
            return 2
        writable = [k.get("title", "") for k in keys if k.get("read_only") is not True]
        if writable:
            lines.append(f"deploy keys with write access: {', '.join(writable)}")
            lines.append("fix: a host's key is read-only; delete these")
            return 1
        titles = {k.get("title") for k in keys}
        missing = [cfg for cfg in self.installed if f"comin {cfg}" not in titles]
        if missing:
            lines.append(f'no read-only deploy key "comin <config>" for: {" ".join(missing)}')
            lines.append("fix: fleet secrets deploy-key <config> (or rename the key on GitHub to the convention)")
            return 1
        lines.append(f'{len(self.installed)} installed hosts each have a read-only key "comin <config>"; {len(keys)} keys in all, none writable')
        return 0

    def deploy_key_matches(self, lines, cfg):
        """GitHub's "comin <config>" is the key the host holds: the one in
        its secrets.yaml (deployKey sops), or, with deployKey file, the one
        on the host, read over SSH, so it's a --live check then."""
        host = self.host(cfg)
        keys = self.gh_json(lines, f"repos/{self.repo}/keys")
        if keys is None:
            lines.append(f"fix: this needs admin on {self.repo}")
            return 2
        private = None
        if host.get("deployKey") == "sops":
            where = "its secrets.yaml"
            private = self.decrypted(f"{self.host_dir(host)}/secrets.yaml", "comin-deploy-key")
            pub = ""
            if private is not None:
                _, pub, _ = run_out("ssh-keygen", "-y", "-f", "/dev/stdin", input=private)
        else:
            path = host.get("deployKeyFile")
            if not jq_true(path):
                return 2
            address = host.get("address")
            if not jq_true(address):
                lines.append(f"host.json has no address to read {path} from")
                return 2
            where = f"{path} on the host"
            _, pub, err = self.ssh_to(f"{self.ssh_user()}@{address}", f"sudo -n ssh-keygen -y -f {shlex.quote(path)}", timeout=60)
            if err:
                lines.append(err.rstrip("\n"))
        pub = " ".join(pub.split()[:2])
        if not pub:
            lines.append(f"couldn't derive the public key from {where}")
            return 2
        if not any(k.get("title") == f"comin {cfg}" and k.get("read_only") is True and (k.get("key") or "").startswith(pub) for k in keys):
            lines.append(f'GitHub has no read-only "comin {cfg}" with the key in {where}')
            if host.get("deployKey") == "sops":
                lines.append(f"fix: fleet secrets deploy-key {cfg} after deleting the stale one on GitHub")
            else:
                lines.append(
                    f'fix: on GitHub, delete the host\'s key under any other title and add its public key (ssh-keygen -y -f {path} on the host) as "comin {cfg}", read-only'
                )
            return 1
        lines.append(f'GitHub\'s read-only "comin {cfg}" is the key in {where}')
        return 0

    def deploy_branches(self, lines):
        status, out = run("git", "fetch", "-q", "origin", "+refs/heads/master:refs/remotes/origin/master")
        if status != 0:
            lines.append(out)
            lines.append("couldn't fetch master")
            return 2
        problems = []
        for cfg in self.installed:
            branch = self.host(cfg).get("deployBranch")
            if not jq_true(branch):
                return 2
            status, _ = run("git", "fetch", "-q", "origin", f"+refs/heads/{branch}:refs/remotes/origin/{branch}")
            if status != 0:
                problems.append(f"{cfg}: no branch {branch} on origin")
            elif run("git", "merge-base", "--is-ancestor", f"origin/{branch}", "origin/master")[0] != 0:
                problems.append(f"{cfg}: {branch} has commits master doesn't")
        if problems:
            lines += problems
            lines.append("fix: a host's branch is created at install (fleet install) and only fast-forwards from master")
            return 1
        lines.append(f"{len(self.installed)} deploy branches exist and are on master")
        return 0

    # ------------------------------------------------------------ external

    def no_external_checks(self, lines):
        """Stands in for fleet.nix's externalChecks when it lists none. A
        fleet whose hosts ship logs or metrics or join a tailnet relies on
        users and keys outside this repository, and with nothing checking
        them a host would install and then fail to report without a word, so
        that's unread, not a pass."""
        if self.fleet.get("logs") is not None or self.fleet.get("tailnet") is not None or self.fleet.get("metrics"):
            lines.append(
                "fleet.nix sends logs or metrics or joins a tailnet, and no externalChecks entry confirms the other side has each host's user and key: add one"
            )
            return 2
        lines.append("fleet.nix lists no external checks, and its hosts report nowhere outside it (logs and tailnet are null, metrics empty)")
        return 0

    def external(self, lines, spec):
        """One externalChecks entry, run with the inventory and the
        installed hosts. Its exit status is the gate's: 0 pass, 1 a problem,
        2 couldn't read."""
        status, out = run(*spec["command"], os.environ["FLEET_INVENTORY"], " ".join(self.installed))
        lines.append(out)
        return status

    # ------------------------------------------------------------ live

    def live_host(self, lines, cfg):
        host = self.host(cfg)
        address = host.get("address")
        if not jq_true(address):
            lines.append("host.json has no address")
            return 2
        user = self.ssh_user()
        status, out, err = self.ssh_to(
            f"{user}@{address}",
            "sudo -n cat /var/lib/nixhost-deploy/deployed.json; echo ---; sudo -n cat /run/nixhost/checks/status.json; echo ---; systemctl is-active comin",
            timeout=60,
        )
        if err:
            lines.append(err.rstrip("\n"))
        if status != 0:
            lines.append(f"couldn't read the host over SSH as {user}@{address}")
            return 2
        # deployed.json, ---, status.json, ---, comin's state.
        out_lines = out.rstrip("\n").split("\n")
        marks = [i for i, line in enumerate(out_lines) if line == "---"]
        first = out_lines[: marks[0]] if marks else out_lines
        second = out_lines[marks[0] + 1 : marks[1] if len(marks) > 1 else None] if marks else []
        try:
            deployed = json.loads("\n".join(first))["sha"]
            assert isinstance(deployed, str) and len(deployed) == 40
        except (ValueError, KeyError, TypeError, AssertionError):
            lines.append("deployed.json has no commit (.sha)")
            return 2
        branch = host.get("deployBranch")
        if run("git", "fetch", "-q", "origin", f"+refs/heads/{branch}:refs/remotes/origin/{branch}")[0] != 0:
            return 2
        _, tip, _ = run_out("git", "rev-parse", f"origin/{branch}")
        if tip.strip() != deployed:
            _, short, _ = run_out("git", "rev-parse", "--short", f"origin/{branch}")
            lines.append(f"it runs {deployed}, its branch {branch} is at {short.strip()}")
            lines.append("note: comin polls every minute; a gap that stays is a failed deploy (journalctl -u comin)")
            return 1
        try:
            healthy = json.loads("\n".join(second)).get("health") == "ok"
        except (ValueError, AttributeError):
            healthy = False
        if not healthy:
            lines.append("its health checks don't all pass, or status.json couldn't be read: sudo cat /run/nixhost/checks/status.json on the host")
            return 1
        if out_lines[-1] != "active":
            lines.append("comin isn't active")
            return 1
        lines.append(f"runs {branch}'s tip {deployed[:12]}, health checks pass, comin active")
        return 0

    # ------------------------------------------------------------ the run

    def main(self, sections, partial):
        def on(section):
            return section in sections

        gate = Gate("doctor", self.name)
        gate.check("current", "the checkout has master's tip, so these are master's checks", self.checkout_current)
        gate.check("installed", "the fleet has installed hosts to check", self.some_installed)
        if on("repo"):
            gate.check("origin", "the checkout's origin is fleet.nix's repository", self.origin_is_fleet)
            gate.check("evaluates", "every host's system evaluates", self.evaluates)
            gate.check("placeholders", "no REPLACE left where it blocks (fleet.nix, installed hosts)", self.no_placeholders)
            gate.check("sops-config", ".sops.yaml is what fleet.nix and host.json give", self.built_check, "sops-config")
            gate.check("secrets-files", "each secrets file's recipients and keys (without decrypting)", self.built_check, "secrets")
            gate.check("secrets-plaintext", "no real value in an unencrypted secrets.yaml", self.built_check, "secrets-plaintext")
            gate.check("workflows", "the generated workflows are fleet.nix's and in step with nixos-modules", self.built_check, "workflows")
            gate.check("agents", "AGENTS.md carries nixos-modules' block", self.built_check, "agents")
        if on("secrets"):
            for env in self.envs:
                # Environments with an installed host that reads the webhook from there.
                if "admin-webhook" in self.cluster_keys(env):
                    gate.check(
                        f"admin-webhook-{env}",
                        f"{env}'s admin webhook decrypts, is plain Discord, and Discord names it as the fleet's convention says",
                        self.admin_webhook,
                        env,
                    )
            for env in self.envs:
                # Environments whose installed hosts read something from their file.
                if self.cluster_keys(env):
                    gate.check(f"secrets-{env}", f"{env}'s own secrets decrypt to real values", self.cluster_secrets, env)
            for cfg in self.installed:
                gate.check(f"secrets-{cfg}", f"{cfg}'s own secrets decrypt to real values", self.host_secrets, cfg)
        if on("github"):
            gate.check("repo-settings", f"{self.repo} is private and can't be forked", self.repo_settings)
            if self.writer == "external":
                gate.check("actions-secrets", "the repository holds no Actions secret", self.no_actions_secrets)
            else:
                gate.check("ci-webhook", "the CI_WEBHOOK Actions secret is set", self.ci_webhook_secret)
            gate.check("deploy-keys", "each installed host has its read-only deploy key, and no key can write", self.deploy_keys)
            # A host whose key is a file on it is compared in --live, over SSH.
            for cfg in self.installed:
                if self.host(cfg).get("deployKey") == "sops":
                    gate.check(f"deploy-key-{cfg}", f"GitHub's deploy key is the one {cfg} holds", self.deploy_key_matches, cfg)
            gate.check("deploy-branches", "each installed host's deploy branch exists and is on master", self.deploy_branches)
        if on("external"):
            specs = self.fleet.get("externalChecks")
            if specs is None:
                specs = []
            if not isinstance(specs, list):
                die("couldn't read fleet.nix externalChecks")
            if not specs:
                gate.check("external", "the systems outside this repository the fleet relies on", self.no_external_checks)
            for spec in specs:
                gate.check(spec["name"], spec["description"], self.external, spec)
        if on("live"):
            if not self.installed:
                die("nothing to check: no installed hosts to check live. That's a failure, not a pass.")
            for cfg in self.installed:
                gate.check(f"live-{cfg}", f"{cfg} runs its deploy branch's tip and its health checks pass", self.live_host, cfg)
                if self.host(cfg).get("deployKey") == "file":
                    gate.check(f"deploy-key-{cfg}", f"GitHub's deploy key is the one {cfg} holds", self.deploy_key_matches, cfg)

        if not gate.end():
            sys.exit(1)
        missing = [s for s in ALL_SECTIONS if not on(s)]
        if partial and missing:
            print(f"PARTIAL PASS: these sections didn't run: {' '.join(missing)}. That isn't a doctor pass.")
            sys.exit(3)
        sys.exit(0)


def parse(argv):
    sections = list(ALL_SECTIONS)
    partial = False
    i = 0
    while i < len(argv):
        if argv[i] == "--live":
            sections.append("live")
            i += 1
        elif argv[i] == "--only":
            if i + 1 >= len(argv) or not argv[i + 1]:
                die("--only needs sections: repo,secrets,github,external,live")
            sections = argv[i + 1].split(",")
            partial = True
            i += 2
        else:
            print(__doc__.strip())
            sys.exit(2)
    for s in sections:
        if s not in ALL_SECTIONS + ["live"]:
            die(f"unknown section {s}")
    return sections, partial


if __name__ == "__main__":
    sections, partial = parse(sys.argv[1:])
    Doctor().main(sections, partial)
