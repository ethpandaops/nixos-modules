# The updater end to end, on one machine with two repositories and a fake
# GitHub (updater/fake_github.py) on 127.0.0.1:8080: the App token endpoint,
# which verifies the JWT against the App's public key, and git's smart HTTP
# over bare repositories in /srv/git, which takes only a token minted for
# that repository, with contents write for a push. So every fetch and push
# here goes through the same token checks as on GitHub.
#
# The fake also has nixpkgs (/srv/git/NixOS/nixpkgs.git), which the
# fleets' flake.lock follows: its nixos-26.11 branch, and a commit only a
# fork has, as a pull request's head, which GitHub serves under nixpkgs'
# name all the same.
#
# Repository a applies; b is a dry run. Shown: a task run from its timer
# (b's tick, a dry run that rehearses its push with a write token, which
# the fake's receive-pack answers, and sends nothing) and from systemctl
# start (a's bump, which moves master through the pusher; a's deploy, which
# builds a system through the Nix daemon and moves a deploy branch with
# it); a hold file holds, and the pusher refuses a push from a run that
# started before it landed; a push outside the task's paths, an input moved
# to the fork's commit, and a change its own revert hides are refused and
# counted; a's
# user can read neither b nor the key, can't push with its own token, and
# can't borrow another task's rules; a task reads its own credential from
# <name>_FILE, but no credential's file, nor b's credential while b's task
# runs; a user outside group updater can't connect, and one in it that's no
# repository's is refused; the metrics carry only repository and task
# labels, and a failed run keeps the last success; the facts a task reports
# become metrics, a malformed one is left out, and a held or failed run
# keeps the last.
{
  self,
  pkgs,
  lib,
  ...
}:
let
  client = "${pkgs.python3.interpreter} ${../../updater/client.py}";
  git = "git -c user.name=Test -c user.email=test@example.org";
  identity = {
    GIT_AUTHOR_NAME = "updater";
    GIT_AUTHOR_EMAIL = "updater@example.org";
    GIT_COMMITTER_NAME = "updater";
    GIT_COMMITTER_EMAIL = "updater@example.org";
  };

  script =
    name: text:
    lib.getExe (
      pkgs.writeShellApplication {
        inherit name text;
        runtimeInputs = with pkgs; [
          coreutils
          git
          gnugrep
          jq
        ];
      }
    );

  # move <file>: commits nixpkgs in flake.lock at the commit
  # /run/updater-test/<file> names.
  move = ''
    move() {
      local rev
      rev=$(cat "/run/updater-test/$1")
      jq --arg rev "$rev" '.nodes.nixpkgs.locked.rev = $rev' flake.lock >flake.lock.new
      mv flake.lock.new flake.lock
      git commit -qam "flake.lock: move nixpkgs"
    }
  '';

  # Moves nixpkgs and asks to push master; fails instead while
  # /run/updater-test/fail exists.
  bump = script "test-bump" ''
    if [ -e /run/updater-test/fail ]; then
      echo "failing, as the test asks" >&2
      exit 1
    fi
    ${move}
    move rev
    updater-push --ref refs/heads/master --new HEAD
  '';

  # Moves nixpkgs to the fork's commit.
  fork = script "test-fork" ''
    ${move}
    move fork-rev
    updater-push --ref refs/heads/master --new HEAD
  '';

  # A change outside the task's paths, its revert, and a bump: together
  # they change only flake.lock.
  smuggle = script "test-smuggle" ''
    echo "changed by a task" >README
    git commit -qam "README: outside the task's paths"
    git revert --no-edit HEAD >/dev/null
    ${move}
    move rev
    updater-push --ref refs/heads/master --new HEAD
  '';

  # Reads the repository, then waits for /run/updater-test/go before it
  # proposes a bump: a run that started before a hold landed.
  late = script "test-late" ''
    touch "$STATE_DIRECTORY/late/started"
    while [ ! -e /run/updater-test/go ]; do sleep 1; done
    ${move}
    move rev
    updater-push --ref refs/heads/update/late --new HEAD
  '';

  # A change outside the task's paths.
  sneak = script "test-sneak" ''
    echo "changed by a task" >README
    git commit -qam "README: outside the task's paths"
    updater-push --ref refs/heads/master --new HEAD
  '';

  # Reports /run/updater-test/facts.json as its facts, when it's there, and
  # fails while /run/updater-test/facts-fail exists; it pushes nothing.
  facts = script "test-facts" ''
    if [ -e /run/updater-test/facts.json ]; then cp /run/updater-test/facts.json "$UPDATER_FACTS"; fi
    if [ -e /run/updater-test/facts-fail ]; then
      echo "failing, as the test asks" >&2
      exit 1
    fi
  '';

  # A "system" built through the daemon from the checkout's commit, as a
  # real deploy task builds the host's toplevel.
  system = pkgs.writeText "system.nix" ''
    { rev }:
    derivation {
      name = "updater-test-system";
      system = builtins.currentSystem;
      builder = "''${builtins.storePath "${pkgs.bash}"}/bin/bash";
      args = [ "-c" "echo $rev > $out" ];
      inherit rev;
    }
  '';
  deploy = script "test-deploy" ''
    toplevel=$(nix --extra-experimental-features nix-command build --no-link --print-out-paths \
      --file ${system} --argstr rev "$(git rev-parse HEAD)")
    updater-push --ref refs/heads/deploy/a --new HEAD --toplevel "$toplevel"
  '';

  # What a's user can reach from inside its task's sandbox, one line each.
  probe = script "test-probe" ''
    out=$STATE_DIRECTORY/probe/probe.txt
    : >"$out"
    try() {
      local what=$1
      shift
      if "$@" >/dev/null 2>&1; then echo "$what: yes" >>"$out"; else echo "$what: no" >>"$out"; fi
    }
    try "read the key" cat /var/lib/test-app-key/app.pem
    token=$(${client} read-token | jq -r .token)
    basic=$(printf 'x-access-token:%s' "$token" | base64 -w0)
    with_token() {
      GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.extraHeader \
        GIT_CONFIG_VALUE_0="Authorization: Basic $basic" "$@"
    }
    try "read a with its token" with_token git ls-remote http://127.0.0.1:8080/example/fleet-a.git
    try "read b with its token" with_token git ls-remote http://127.0.0.1:8080/example/fleet-b.git
    git commit -q --allow-empty -m "straight to master"
    try "push with its token" with_token git push -q http://127.0.0.1:8080/example/fleet-a.git HEAD:refs/heads/master
    try "push as bump" updater-push --task bump --ref refs/heads/master --new HEAD
    try "push as b's tick" updater-push --task tick --ref refs/heads/master --new HEAD
    try "read its credential" grep -qx a-secret "$SECRET_FILE"
    try "find it in its credentials directory" test "$SECRET_FILE" = "$CREDENTIALS_DIRECTORY/SECRET"
    try "read its credential's file" cat /var/lib/test-secrets/a
    try "read b's credential's file" cat /var/lib/test-secrets/b
    try "read b's credential" cat /run/credentials/updater-b-hold.service/SECRET
  '';

  # b's task with a credential, running until the test releases it; it
  # says whether it read its own.
  hold = script "test-hold" ''
    if grep -qx b-secret "$SECRET_FILE"; then echo yes; else echo no; fi >"$STATE_DIRECTORY/hold/read-own"
    while [ ! -e /run/updater-test/release ]; do sleep 1; done
  '';

  repository = slug: {
    inherit slug;
    appId = 1234;
    installationId = 5678;
    keyFile = "/var/lib/test-app-key/app.pem";
  };
  task = command: {
    command = [ command ];
    # Never: these run when the test starts them.
    schedule = "2099-01-01";
    refs = [ "refs/heads/master" ];
    paths = [ "flake.lock" ];
    environment = identity;
  };
in
{
  name = "updater";

  nodes.machine = {
    imports = [
      self.nixosModules.base
      self.nixosModules.updater
    ];
    virtualisation.memorySize = 1536;

    ethpandaops.updater = {
      enable = true;
      apiUrl = "http://127.0.0.1:8080";
      gitUrl = "http://127.0.0.1:8080";
      repositories.a = repository "example/fleet-a" // {
        apply = true;
        holdFile = ".hold";
        tasks = {
          bump = task bump;
          sneak = task sneak;
          fork = task fork;
          smuggle = task smuggle;
          facts = task facts;
          late = task late // {
            refs = [ "refs/heads/update/*" ];
            proposalPrefix = "refs/heads/update/";
          };
          probe = task probe // {
            credentials.SECRET = "/var/lib/test-secrets/a";
          };
          deploy = task deploy // {
            refs = [ "refs/heads/deploy/*" ];
            deployRefs = [ "refs/heads/deploy/*" ];
          };
        };
      };
      repositories.b = repository "example/fleet-b" // {
        tasks.tick = task bump // {
          schedule = "*:*:00";
        };
        tasks.hold = task hold // {
          credentials.SECRET = "/var/lib/test-secrets/b";
        };
      };
    };

    # The App's key, made at boot (a key in the store is refused), and the
    # tasks' credentials, which anyone may read: InaccessiblePaths, not
    # their modes, keeps them out of the tasks.
    systemd.services.test-app-key = {
      wantedBy = [ "multi-user.target" ];
      before = [ "fake-github.service" ];
      path = [ pkgs.openssl ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        mkdir -p /var/lib/test-app-key
        openssl genpkey -quiet -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out /var/lib/test-app-key/app.pem
        chmod 0400 /var/lib/test-app-key/app.pem
        openssl pkey -in /var/lib/test-app-key/app.pem -pubout -out /var/lib/test-app-key/app.pub
        mkdir -p /var/lib/test-secrets
        echo a-secret >/var/lib/test-secrets/a
        echo b-secret >/var/lib/test-secrets/b
        chmod 0644 /var/lib/test-secrets/a /var/lib/test-secrets/b
      '';
    };
    systemd.services.fake-github = {
      wantedBy = [ "multi-user.target" ];
      requires = [ "test-app-key.service" ];
      after = [ "test-app-key.service" ];
      path = [
        pkgs.git
        pkgs.openssl
      ];
      serviceConfig.ExecStart = lib.concatStringsSep " " [
        pkgs.python3.interpreter
        "${../../updater/fake_github.py}"
        "--port 8080"
        "--public-key /var/lib/test-app-key/app.pub"
        "--app-id 1234"
        "--installation-id 5678"
        "--git-root /srv/git"
        "--log /var/log/fake-github.jsonl"
      ];
    };
    systemd.tmpfiles.rules = [
      "d /srv/git/example 0755 root root -"
      "d /srv/git/NixOS 0755 root root -"
      "d /run/updater-test 0755 root root -"
    ];

    users.users.mallory.isNormalUser = true;
    # In the socket's group, but no repository's user.
    users.users.eve = {
      isNormalUser = true;
      extraGroups = [ "updater" ];
    };
    environment.systemPackages = [
      pkgs.git
      pkgs.jq
    ];
  };

  testScript = ''
    import json
    import re
    import shlex

    def value(text, series):
        m = re.search("^" + re.escape(series) + r" (\S+)$", text, re.M)
        assert m, f"{series} missing from:\n{text}"
        return float(m.group(1))

    def tip(repo, ref="refs/heads/master"):
        return machine.succeed(f"git -C /srv/git/example/{repo}.git rev-parse {ref}").strip()

    def outcome(repo, task):
        return json.loads(machine.succeed(f"cat /var/lib/updater-{repo}/{task}/outcome.json"))

    def metrics(name):
        return machine.succeed(f"cat /var/lib/node-exporter/{name}.prom")

    def refusals(repository, task, want):
        """Wait for the pusher's count: its instance writes it once the
        caller has its answer and the connection is closed."""
        series = f'updater_pusher_refusals_total{{repository="{repository}",task="{task}"}}'
        machine.wait_until_succeeds(f"grep -qxF '{series} {want}' /var/lib/node-exporter/updater-pusher.prom", timeout=60)

    def run(repo, task, ok=True):
        (machine.succeed if ok else machine.fail)(f"systemctl start updater-{repo}-{task}.service")
        return outcome(repo, task)

    def as_root_on(repo, files, message):
        """A commit on master made straight in the remote, as a person would."""
        w = f"/tmp/work-{repo}"
        machine.succeed(f"rm -rf {w} && git clone -q /srv/git/example/{repo}.git {w}")
        for path, content in files.items():
            if content is None:
                machine.succeed(f"git -C {w} rm -q {path}")
            else:
                machine.succeed(f"echo {content!r} > {w}/{path} && git -C {w} add {path}")
        machine.succeed(f"${git} -C {w} commit -qm {message!r} && git -C {w} push -q origin HEAD:master")

    def nixpkgs(push="refs/heads/nixos-26.11", file="rev", message="next"):
        """A commit on nixpkgs, pushed to the ref, and named in
        /run/updater-test/<file> for the tasks to move flake.lock to."""
        machine.succeed(
            f"${git} -C /tmp/nixpkgs commit -q --allow-empty -m {message!r}",
            f"git -C /tmp/nixpkgs push -q /srv/git/NixOS/nixpkgs.git HEAD:{push}",
        )
        rev = machine.succeed("git -C /tmp/nixpkgs rev-parse HEAD").strip()
        machine.succeed(f"echo {rev} > /run/updater-test/{file}")
        return rev

    lock = json.dumps({
        "nodes": {
            "nixpkgs": {
                "locked": {"type": "github", "owner": "NixOS", "repo": "nixpkgs", "rev": "1" * 40},
                "original": {"type": "github", "owner": "NixOS", "repo": "nixpkgs", "ref": "nixos-26.11"},
            },
            "root": {"inputs": {"nixpkgs": "nixpkgs"}},
        },
        "root": "root",
        "version": 7,
    })

    start_all()
    machine.wait_for_unit("multi-user.target")
    machine.wait_for_open_port(8080)
    machine.wait_for_unit("updater-pusher.socket")

    with subtest("the remotes"):
        # nixpkgs first: b's tick moves flake.lock to its commit once fleet-b
        # is there.
        machine.succeed(
            "git init -q --bare -b master /srv/git/NixOS/nixpkgs.git",
            "git init -q -b master /tmp/nixpkgs",
            "${git} -C /tmp/nixpkgs commit -q --allow-empty -m start",
            "git -C /tmp/nixpkgs push -q /srv/git/NixOS/nixpkgs.git HEAD:refs/heads/master",
        )
        # A fork's commit, then nixos-26.11 goes on without it. (Its own
        # message: an empty commit on the same parent in the same second
        # would otherwise be the same commit.)
        fork_rev = nixpkgs(push="refs/pull/1/head", file="fork-rev", message="a fork's")
        machine.succeed("git -C /tmp/nixpkgs reset -q --hard HEAD~1")
        assert nixpkgs() != fork_rev
        for repo in ("fleet-a", "fleet-b"):
            w = f"/tmp/init-{repo}"
            machine.succeed(
                f"git init -q --bare -b master /srv/git/example/{repo}.git",
                f"git init -q -b master {w}",
                f"echo '{lock}' > {w}/flake.lock && echo fleet > {w}/README",
                f"git -C {w} add . && ${git} -C {w} commit -qm start",
                f"git -C {w} push -q /srv/git/example/{repo}.git HEAD:refs/heads/master HEAD:refs/heads/deploy/a",
            )
        start_b = tip("fleet-b")

    with subtest("a task runs from its timer; with apply off it pushes nothing"):
        # tick fires every minute; a run before the remotes existed failed.
        machine.wait_until_succeeds("jq -e '.outcome == \"dry-run\"' /var/lib/updater-b/tick/outcome.json", timeout=300)
        machine.succeed("systemctl stop updater-b-tick.timer")
        machine.wait_until_succeeds("[ $(systemctl show -p ActiveState --value updater-b-tick.service) != activating ]")
        o = outcome("b", "tick")
        assert o["apply"] is False and o["installation_ok"] is True, o
        assert [a["answer"]["result"] for a in o["answers"]] == ["dry-run"], o
        assert tip("fleet-b") == start_b, "a dry run pushed"
        # It rehearsed the push: a write token for b, which receive-pack
        # took, and no pack sent.
        asked = [json.loads(line) for line in machine.succeed("cat /var/log/fake-github.jsonl").splitlines()]
        assert any(r["op"] == "access_tokens" and r["repositories"] == ["fleet-b"] and r["permissions"] == {"contents": "write"} and r["status"] == 201 for r in asked), asked
        receive = {(r["method"], r["status"]) for r in asked if r["op"] == "git-receive-pack" and r["repository"] == "example/fleet-b"}
        assert receive == {("GET", 200)}, receive
        # And asked GitHub whether nixpkgs' nixos-26.11 has the commit.
        assert any(r["op"] == "compare" and r["repository"] == "NixOS/nixpkgs" and r["status"] == 200 for r in asked), asked
        out = metrics("updater-b-tick")
        assert value(out, 'updater_outcome{repository="b",task="tick",outcome="dry-run"}') == 1, out
        assert value(out, 'updater_apply{repository="b",task="tick"}') == 0, out
        # Its timer fires every minute.
        assert value(out, 'updater_interval_seconds{repository="b",task="tick"}') == 60, out

    with subtest("a task pushes through the pusher"):
        nixpkgs()
        before = tip("fleet-a")
        o = run("a", "bump")
        assert o["outcome"] == "moved", o
        assert o["read"] == before, o
        after = tip("fleet-a")
        assert after != before and o["answers"][0]["answer"]["updates"][0]["new"] == after, o
        machine.succeed(f"git -C /srv/git/example/fleet-a.git merge-base --is-ancestor {before} {after}")
        journal = machine.succeed("journalctl -o cat -u 'updater-pusher@*'")
        records = [json.loads(line) for line in journal.splitlines() if line.startswith("{")]
        assert {"repository": "a", "task": "bump", "ref": "refs/heads/master", "old": before, "new": after, "result": "pushed", "reasons": []} in records, records
        out = metrics("updater-a-bump")
        assert value(out, 'updater_outcome{repository="a",task="bump",outcome="moved"}') == 1, out
        assert value(out, 'updater_installation_ok{repository="a",task="bump"}') == 1, out
        assert value(out, 'updater_apply{repository="a",task="bump"}') == 1, out
        assert value(out, 'updater_last_success_timestamp_seconds{repository="a",task="bump"}') > 0, out
        # Its schedule fires once, so there's no interval to wait on.
        assert "updater_interval_seconds" not in out, out

    with subtest("a deploy branch moves to a system built through the daemon"):
        o = run("a", "deploy")
        assert o["outcome"] == "moved", o
        assert tip("fleet-a", "refs/heads/deploy/a") == tip("fleet-a"), o
        toplevel = o["answers"][0]["request"]["toplevel"]
        machine.succeed(f"grep -qx {tip('fleet-a')} {toplevel}")

    with subtest("a push outside the task's paths is refused and counted"):
        before = tip("fleet-a")
        o = run("a", "sneak", ok=False)
        assert o["outcome"] == "refused", o
        assert "changes paths outside the task's paths: README" in o["answers"][0]["answer"]["reasons"][0], o
        assert tip("fleet-a") == before
        refusals("a", "sneak", 1)
        refusals("b", "tick", 0)
        assert value(metrics("updater-a-sneak"), 'updater_outcome{repository="a",task="sneak",outcome="refused"}') == 1

    with subtest("an input moved to a fork's commit is refused and counted"):
        before = tip("fleet-a")
        o = run("a", "fork", ok=False)
        assert o["outcome"] == "refused", o
        [reason] = o["answers"][0]["answer"]["reasons"]
        assert f"nixpkgs moves to {fork_rev[:12]}, which isn't on NixOS/nixpkgs's nixos-26.11" in reason, reason
        assert tip("fleet-a") == before
        refusals("a", "fork", 1)

    with subtest("a change its own revert hides is refused at the change"):
        before = tip("fleet-a")
        nixpkgs()
        o = run("a", "smuggle", ok=False)
        assert o["outcome"] == "refused", o
        checkout = "git -c safe.directory='*' -C /var/lib/updater-a/smuggle/checkout"
        # As a whole, the push changes flake.lock alone.
        assert machine.succeed(f"{checkout} diff --name-only {before} HEAD").split() == ["flake.lock"]
        changed = machine.succeed(f"{checkout} rev-parse HEAD~2").strip()
        reasons = o["answers"][0]["answer"]["reasons"]
        assert reasons == [f"refs/heads/master: {changed[:12]} changes paths outside the task's paths: README"], reasons
        assert tip("fleet-a") == before
        refusals("a", "smuggle", 1)

    with subtest("a's user reaches neither b nor the key, nor writes past the pusher"):
        machine.fail("runuser -u updater-a -- cat /var/lib/test-app-key/app.pem")
        before = tip("fleet-a")

        def probe():
            run("a", "probe", ok=False)
            return dict(line.split(": ") for line in machine.succeed("cat /var/lib/updater-a/probe/probe.txt").splitlines())

        found = probe()
        assert found == {
            "read the key": "no",
            "read a with its token": "yes",
            "read b with its token": "no",
            "push with its token": "no",
            "push as bump": "no",
            "push as b's tick": "no",
            "read its credential": "yes",
            "find it in its credentials directory": "yes",
            "read its credential's file": "no",
            "read b's credential's file": "no",
            "read b's credential": "no",
        }, found
        assert tip("fleet-a") == before
        reasons = [a["answer"]["reasons"][0] for a in outcome("a", "probe")["answers"]]
        assert reasons == [
            "a push for bump comes from updater-a-bump.service, not from updater-a-probe.service",
            "a has no task 'tick'",
        ], reasons
        # Every token the installation gave was for one repository.
        tokens = [json.loads(line) for line in machine.succeed("cat /var/log/fake-github.jsonl").splitlines()]
        tokens = [t for t in tokens if t["op"] == "access_tokens"]
        assert tokens and all(len(t["repositories"]) == 1 for t in tokens), tokens
        assert {json.dumps(t["permissions"], sort_keys=True) for t in tokens} == {
            '{"actions": "read", "contents": "read", "metadata": "read"}',
            '{"contents": "write"}',
        }, tokens
        # Even a key whose file anyone may read stays out of the deciders' units.
        machine.succeed("chmod 0644 /var/lib/test-app-key/app.pem")
        assert probe()["read the key"] == "no"
        machine.succeed("runuser -u updater-a -- cat /var/lib/test-app-key/app.pem")
        machine.succeed("chmod 0400 /var/lib/test-app-key/app.pem")

    with subtest("a task reads its own credential, and not another repository's while that one runs"):
        machine.succeed("systemctl start --no-block updater-b-hold.service")
        machine.wait_until_succeeds("test -s /var/lib/updater-b/hold/read-own", timeout=120)
        assert machine.succeed("cat /var/lib/updater-b/hold/read-own").strip() == "yes"
        # It's there, for root, while b's task runs.
        machine.succeed("grep -qx b-secret /run/credentials/updater-b-hold.service/SECRET")
        found = probe()
        assert {k: v for k, v in found.items() if "credential" in k} == {
            "read its credential": "yes",
            "find it in its credentials directory": "yes",
            "read its credential's file": "no",
            "read b's credential's file": "no",
            "read b's credential": "no",
        }, found
        machine.succeed("touch /run/updater-test/release")
        machine.wait_until_succeeds("[ $(systemctl show -p ActiveState --value updater-b-hold.service) = inactive ]", timeout=60)
        assert outcome("b", "hold")["outcome"] == "idle", outcome("b", "hold")
        # The value is in no unit's environment, only its file's path.
        machine.fail("systemctl show -p Environment updater-a-probe.service updater-b-hold.service | grep -e a-secret -e b-secret")

    with subtest("only group updater connects, and only a repository's user is answered"):
        out = machine.fail("runuser -u mallory -- ${client} read-token")
        assert "Permission denied" in out, out
        out = json.loads(machine.fail("runuser -u eve -- ${client} read-token"))
        assert out["result"] == "refused" and "isn't an updater repository's user" in out["reasons"][0], out
        refusals("", "", 1)

    with subtest("a hold file holds, at the pusher too"):
        nixpkgs()
        machine.succeed("systemctl start --no-block updater-a-late.service")
        machine.wait_until_succeeds("test -e /var/lib/updater-a/late/started", timeout=120)
        as_root_on("fleet-a", {".hold": "holding"}, "hold")
        held_at = tip("fleet-a")
        o = run("a", "bump")
        assert o["outcome"] == "held" and o["hold"] is True and o["pushes"] == 0, o
        assert tip("fleet-a") == held_at
        out = metrics("updater-a-bump")
        assert value(out, 'updater_hold{repository="a",task="bump"}') == 1, out
        assert value(out, 'updater_outcome{repository="a",task="bump",outcome="held"}') == 1, out
        # late read the repository before the hold landed, so updater-run
        # let it run; the pusher refuses its push.
        machine.succeed("touch /run/updater-test/go")
        machine.wait_until_succeeds("test -e /var/lib/updater-a/late/outcome.json", timeout=120)
        o = outcome("a", "late")
        assert o["outcome"] == "refused" and o["hold"] is False, o
        reasons = o["answers"][0]["answer"]["reasons"]
        assert reasons == [f".hold is on master at {held_at[:12]}: nothing is pushed while it's there"], reasons
        machine.fail("git -C /srv/git/example/fleet-a.git rev-parse --verify --quiet refs/heads/update/late")
        refusals("a", "late", 1)
        as_root_on("fleet-a", {".hold": None}, "unhold")
        assert run("a", "bump")["outcome"] == "moved"

    with subtest("a failed run keeps the last success"):
        out = metrics("updater-a-bump")
        success = value(out, 'updater_last_success_timestamp_seconds{repository="a",task="bump"}')
        last_run = value(out, 'updater_last_run_timestamp_seconds{repository="a",task="bump"}')
        machine.succeed("touch /run/updater-test/fail && sleep 1")
        assert run("a", "bump", ok=False)["outcome"] == "error"
        out = metrics("updater-a-bump")
        assert value(out, 'updater_last_success_timestamp_seconds{repository="a",task="bump"}') == success, out
        assert value(out, 'updater_last_run_timestamp_seconds{repository="a",task="bump"}') > last_run, out
        assert value(out, 'updater_outcome{repository="a",task="bump",outcome="error"}') == 1, out
        assert value(out, 'updater_hold{repository="a",task="bump"}') == 0, out
        machine.succeed("rm /run/updater-test/fail")

    with subtest("a task's facts become metrics; a malformed one is left out, and a held or failed run keeps the last"):
        waiting_series = 'updater_waiting_since_timestamp_seconds{repository="a",task="facts"}'
        upstream_series = 'updater_upstream_check_ok{repository="a",task="facts"}'
        held_series = 'updater_held_since_timestamp_seconds{repository="a",task="facts"}'

        def report(text):
            """The facts the task's next runs report: JSON text, or None for none."""
            if text is None:
                machine.succeed("rm -f /run/updater-test/facts.json")
            else:
                machine.succeed(f"printf '%s' {shlex.quote(text)} > /run/updater-test/facts.json")

        def facts_run(want):
            o = run("a", "facts", ok=want != "error")
            assert o["outcome"] == want, o
            return o, metrics("updater-a-facts")

        now = int(machine.succeed("date +%s"))
        waiting = now - 3 * 86400
        held = now - 86400
        report(json.dumps({"waiting_since": waiting, "held_since": held, "upstream_check_ok": False}))
        o, out = facts_run("idle")
        assert o["facts"] == {"waiting_since": waiting, "held_since": held, "upstream_check_ok": False}, o
        assert value(out, waiting_series) == waiting, out
        assert value(out, held_series) == held, out
        assert value(out, upstream_series) == 0, out

        # A failed run that reported nothing keeps them, and so does a held
        # one, which runs nothing.
        report(None)
        machine.succeed("touch /run/updater-test/facts-fail")
        o, out = facts_run("error")
        assert o["facts"] == {}, o
        assert value(out, waiting_series) == waiting, out
        assert value(out, held_series) == held, out
        assert value(out, upstream_series) == 0, out
        machine.succeed("rm /run/updater-test/facts-fail")
        as_root_on("fleet-a", {".hold": "holding"}, "hold")
        o, out = facts_run("held")
        assert value(out, waiting_series) == waiting, out
        assert value(out, held_series) == held, out
        assert value(out, upstream_series) == 0, out
        as_root_on("fleet-a", {".hold": None}, "unhold")

        # A run that succeeds reporting nothing has nothing: the file the
        # first run wrote was emptied.
        o, out = facts_run("idle")
        assert o["facts"] == {}, o
        assert "updater_waiting_since_timestamp_seconds" not in out and "updater_upstream_check_ok" not in out, out
        assert "updater_held_since_timestamp_seconds" not in out, out

        # Malformed facts are left out, and the run succeeds all the same.
        for text in (
            json.dumps({"waiting_since": str(waiting), "upstream_check_ok": 1}),
            json.dumps({"waiting_since": now - 500 * 86400}),
            json.dumps({"waiting_since": now + 86400}),
            json.dumps({"waiting_since": waiting + 0.5}),
            json.dumps({"held_since": now + 86400}),
            "not JSON",
            json.dumps([{"waiting_since": waiting}]),
        ):
            report(text)
            o, out = facts_run("idle")
            assert "updater_waiting_since_timestamp_seconds" not in out and "updater_upstream_check_ok" not in out, (text, out)
            assert "updater_held_since_timestamp_seconds" not in out, (text, out)
        machine.succeed("journalctl -o cat -u updater-a-facts.service | grep -q \"facts.json isn't one JSON object\"")

        # Nothing waiting is 0, and a passing check 1.
        report(json.dumps({"waiting_since": 0, "upstream_check_ok": True}))
        o, out = facts_run("idle")
        assert value(out, waiting_series) == 0, out
        assert value(out, upstream_series) == 1, out
        report(None)

    with subtest("metrics carry only repository and task labels"):
        for name in machine.succeed("ls /var/lib/node-exporter | grep '^updater'").split():
            out = machine.succeed(f"cat /var/lib/node-exporter/{name}")
            for line in out.splitlines():
                if line.startswith("#"):
                    continue
                labels = set(re.findall(r'([a-z_]+)="', line))
                assert labels <= {"repository", "task", "outcome"} and {"repository", "task"} <= labels, line

    with subtest("no token reaches the journal"):
        machine.fail("journalctl -o cat | grep -q ghs_")
  '';
}
