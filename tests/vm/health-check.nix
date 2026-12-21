# The post-deploy health check, with its real sshd, route, firewall, DNS and
# git checks: without trials the boot check runs after the boot, and a
# failing one tells the admins; a healthy deployment becomes the last good
# system; a deployment
# that breaks SSH is rolled back to it, which opens the rollback breaker; while
# it's open a failing deploy stays, until `nixhost-breaker reset`; a deploy
# across a rollback guard change isn't rolled back, and a passing deploy
# closes the breaker; when the checks fail on both, the deployed system
# stays; an outage outside the box that ends during the rollback doesn't
# undo the deploy, but a deploy that breaks DNS is rolled back. A system
# comin deploys with boot isn't checked before it runs; comin's next
# deployment waits for the last one's check and rollback; an outside check
# that also fails on the older system the second time doesn't roll back. A
# deployment while the boot check runs is checked after it, and the boot
# check records nothing once another system runs.
# The admins hear about each through Discord-style webhooks.
{ self, lib, ... }:
{
  name = "health-check";

  nodes.machine =
    { config, pkgs, ... }:
    {
      imports = [
        self.nixosModules.base
        self.nixosModules.deploy
        ./notify-sink.nix
      ];
      ethpandaops.deploy = {
        # A local repo stands in for GitHub; comin itself isn't run here.
        repository = "/var/lib/remote.git";
        sourceBranch = "master";
        sourceMode = "auto";
        deployKeyFile = null;
        healthCheck = {
          timeout = 15;
          # Fails while /run/fail-health exists, on every system.
          extraScript = "[ ! -e /run/fail-health ]";
        };
      };
      # The default dnsName, without internet access.
      networking.hosts."192.0.2.1" = [ "github.com" ];
      services.comin.enable = lib.mkForce false;
      # comin's config keeps the hook in the system closure on a server; without
      # comin, keep it here, or Nix's auto-GC on the small VM disk deletes it.
      environment.etc."test-post-deploy".source = config.services.comin.postDeploymentCommand;
      ethpandaops.notify.admins = [
        {
          type = "discord";
          url = "http://127.0.0.1:8000/api/webhooks/1/native";
        }
        {
          # Discord's Slack-compatible endpoint: refused, never posted to.
          type = "discord";
          url = "http://127.0.0.1:8000/api/webhooks/2/compat/slack";
        }
        {
          # Misconfigured on purpose: Discord rejects this body.
          type = "webhook";
          url = "http://127.0.0.1:8000/api/webhooks/3/wrong";
        }
      ];
      # The /slack target fails nixhost-notify-check, which the test runs by
      # hand. Its timer (2 minutes after boot, then every 10) would run it
      # during whichever switch-to-configuration was under way, and that
      # switch would end with a failed unit and exit 4.
      systemd.timers.nixhost-notify-check.wantedBy = lib.mkForce [ ];
      # Stands in for DNS or the git remote flapping: while /run/flap names a
      # system, it fails there, and anywhere else once it has passed before.
      ethpandaops.checks.upstream = {
        outside = true;
        script = ''
          if [ ! -e /run/flap ]; then
            exit 0
          elif [ "$(readlink -f /run/current-system)" = "$(cat /run/flap)" ] || [ -e /run/flap-passed ]; then
            echo "unreachable"
            exit 1
          fi
          touch /run/flap-passed
          echo "reachable"
        '';
      };
      # Holds a check back: fails while /run/hold exists, for up to 2 minutes.
      ethpandaops.checks.hold = {
        timeout = 120;
        script = "[ ! -e /run/hold ]";
      };
      # comin's deployer: one deployment after another, each set in comin's
      # profile (a link to the system, as nix-env --set leaves it) and
      # activated (with test; the VM's bootloader isn't used), then its
      # post-deployment command, which it waits for.
      environment.etc."test-comin".source = pkgs.writeShellScript "test-comin" ''
        while [ $# -gt 0 ]; do
          ln -sfn "$1" /nix/var/nix/profiles/system-profiles/comin
          "$1/bin/switch-to-configuration" test
          COMIN_STATUS=done COMIN_GIT_SHA="$2" COMIN_GIT_REF=origin/deploy ${config.services.comin.postDeploymentCommand}
          shift 2
        done
      '';
      ethpandaops.rollback.guard.k3s = "1.33";
      # A switch inhibitor such as the k3s module's: comin deploys a system
      # whose inhibitors differ with boot instead of switch.
      system.switch.inhibitors.k3s-version = "1.33.1";
      specialisation.k3s-patch.configuration.system.switch.inhibitors.k3s-version = lib.mkForce "1.33.2";
      specialisation.guarded.configuration.ethpandaops.rollback.guard.k3s = lib.mkForce "1.34";
      specialisation.broken.configuration.services.openssh.enable = lib.mkForce false;
      specialisation.other.configuration.environment.etc."health-check-test".text = "other";
      specialisation.nodns.configuration.networking.hosts."192.0.2.1" = lib.mkForce [ ];
      # Flake-built systems carry the nixpkgs commit date in their version
      # (the test framework forces "test", so override at a higher priority).
      system.nixos.versionSuffix = lib.mkOverride 10 ".20300101.0000000";
    };

  testScript =
    { nodes, ... }:
    ''
      import json

      post_deploy = "${nodes.machine.services.comin.postDeploymentCommand}"
      profile = "/nix/var/nix/profiles/system-profiles/comin"

      def deployed(status, sha, wait=True):
          # What comin runs after it switches to a deployment of the deploy
          # branch, through its own profile. It waits for the check, rollback
          # included; wait=False runs it in the background instead.
          machine.succeed(f"ln -sfn $(readlink -f /run/current-system) {profile}")
          if wait:
              machine.succeed(f"COMIN_STATUS={status} COMIN_GIT_SHA={sha} COMIN_GIT_REF=origin/deploy {post_deploy}")
          else:
              machine.succeed(f"systemd-run --no-block -E COMIN_STATUS={status} -E COMIN_GIT_SHA={sha} -E COMIN_GIT_REF=origin/deploy {post_deploy}")

      def last_good():
          return machine.succeed("readlink /var/lib/nixhost-deploy/last-good").strip()

      def metric(name):
          return machine.succeed(f"awk '$1 == \"{name}\" {{ print $2 }}' /var/lib/node-exporter/nixhost_healthcheck.prom").strip()

      def check_finished(result="success"):
          # Polled rather than `systemctl start`, whose bus connection drops
          # when a rollback re-executes systemd.
          machine.wait_until_succeeds("systemctl show -p ActiveState --value nixhost-health-check | grep -qxE 'inactive|failed'", timeout=120)
          assert machine.succeed("systemctl show -p Result --value nixhost-health-check").strip() == result

      def breaker():
          return json.loads(machine.succeed("cat /var/lib/nixhost-deploy/breaker.json"))

      def embeds(title):
          # The Discord embeds sent to the first webhook with this title.
          lines = [line.split(" ", 1) for line in machine.succeed("cat /var/lib/notify-sink.log").splitlines()]
          return [e for p, body in lines if p == "/api/webhooks/1/native" for e in json.loads(body)["embeds"] if e["title"] == title]

      machine.wait_for_unit("multi-user.target")
      machine.wait_for_unit("sshd.service")
      machine.wait_for_unit("notify-sink.service")

      with subtest("without trials, the boot check runs after the boot; failing, it tells the admins and records no last good system"):
          # The git remote doesn't exist until after this subtest.
          machine.wait_until_succeeds("systemctl show -p ActiveState --value nixhost-boot-check | grep -qx failed", timeout=120)
          assert machine.succeed("systemctl show -p Result --value nixhost-boot-check").strip() == "exit-code"
          machine.wait_until_succeeds("grep -q 'Health check failing after boot' /var/lib/notify-sink.log")
          [embed] = embeds("Health check failing after boot")
          booted = machine.succeed("readlink -f /run/booted-system").strip().split("/")[-1]
          assert embed["description"].startswith(f"nixhost-boot-check fails (git-remote) on {booted}. "), embed
          assert {"name": "Severity", "value": "warning", "inline": True} in embed["fields"], embed
          machine.succeed("grep -qx 'nixhost_healthcheck_ok 0' /var/lib/node-exporter/nixhost_healthcheck.prom")
          machine.fail("test -e /var/lib/nixhost-deploy/last-good")

      # Every minute nixhost-checks rewrites the status file; only the deploy runs here do.
      machine.succeed("systemctl stop nixhost-checks.timer nixhost-checks.service")
      machine.succeed(
          "mkdir -p /nix/var/nix/profiles/system-profiles",
          "git init -q -b deploy /tmp/work",
          "git -C /tmp/work -c user.name=t -c user.email=t@example.org commit -q --allow-empty -m init",
          "git clone -q --bare /tmp/work /var/lib/remote.git",
          # master, the source branch, has a commit deploy doesn't.
          "git -C /tmp/work checkout -q -b master",
          "git -C /tmp/work -c user.name=t -c user.email=t@example.org commit -q --allow-empty -m next",
          "git -C /tmp/work push -q /var/lib/remote.git master",
      )
      good = machine.succeed("readlink -f /run/current-system").strip()

      with subtest("a healthy deployment, with the real route and DNS checks, is recorded as the last good system"):
          machine.succeed("ip route show default | grep -q .")
          deployed("done", "1111111111111111")
          machine.wait_until_succeeds("test -L /var/lib/nixhost-deploy/last-good")
          check_finished()
          assert machine.succeed("readlink /var/lib/nixhost-deploy/last-good").strip() == good
          machine.succeed("test -L /nix/var/nix/gcroots/nixhost-last-good")
          machine.succeed("grep -qx 'nixhost_healthcheck_ok 1' /var/lib/node-exporter/nixhost_healthcheck.prom")
          status = json.loads(machine.succeed("cat /run/nixhost/checks/status.json"))
          assert status["phase"] == "deploy" and status["health"] == "ok" and status["system"] == good, status
          assert sorted(status["checks"]) == ["default-route", "dns", "extra", "firewall", "git-remote", "hold", "sshd", "upstream"], status
          assert status["checks"]["dns"]["outside"] and not status["checks"]["sshd"]["outside"], status

      with subtest("a deployment that breaks SSH is rolled back"):
          machine.succeed(f"{good}/specialisation/broken/bin/switch-to-configuration test")
          machine.succeed("test -z \"$(ss -Hltn 'sport = :22')\"")
          deployed("done", "2222222222222222")
          machine.wait_until_succeeds("grep -q 'checks pass again' /var/lib/notify-sink.log", timeout=180)
          check_finished()
          machine.wait_for_unit("sshd.service")
          machine.wait_for_open_port(22)
          assert machine.succeed("readlink -f /run/current-system").strip() == good
          machine.succeed("grep -qx 'nixhost_healthcheck_rollbacks_total 1' /var/lib/node-exporter/nixhost_healthcheck.prom")
          machine.succeed("grep -qx 'nixhost_healthcheck_ok 1' /var/lib/node-exporter/nixhost_healthcheck.prom")
          machine.succeed("grep -q 'sshd) after deploying 222222222222; rolling back' /var/lib/notify-sink.log")

      with subtest("Discord gets an embed under the host's name; a URL of another form is refused and fails the check unit; a rejection is logged with its reason"):
          sent = [line.split(" ", 1) for line in machine.succeed("cat /var/lib/notify-sink.log").splitlines()]
          def notice(path, title):
              bodies = [json.loads(body) for p, body in sent if p == path]
              return next(b for b in bodies if b["embeds"][0]["title"] == title)
          native = notice("/api/webhooks/1/native", "Health check failed: rolling back")
          assert native["username"] == "machine", native
          assert native["allowed_mentions"] == {"parse": []}, native
          embed = native["embeds"][0]
          assert embed["description"].startswith("Health check failed (sshd) after deploying 222222222222; rolling back to /nix/store/"), embed
          assert embed["color"] == 15770634, embed
          assert {"name": "Host", "value": "machine", "inline": True} in embed["fields"], embed
          assert {"name": "Severity", "value": "warning", "inline": True} in embed["fields"], embed
          assert not [p for p, _ in sent if p.endswith("/slack")], sent
          machine.succeed("journalctl -t nixhost-notify -p err | grep -q 'refused a discord target (url): not a plain Discord webhook URL'")
          machine.fail("journalctl -t nixhost-notify | grep -q 'compat/slack'")
          machine.fail("systemctl start nixhost-notify-check.service")
          machine.succeed("systemctl is-failed nixhost-notify-check.service")
          check = machine.succeed("journalctl -u nixhost-notify-check.service -o cat")
          assert "a discord target (url): not a plain Discord webhook URL" in check and "compat/slack" not in check, check
          machine.fail("journalctl -t nixhost-notify | grep -q 'delivery to a discord target failed'")
          machine.succeed("journalctl -t nixhost-notify | grep -q 'delivery to a webhook target failed: .*Cannot send an empty message'")

      with subtest("the kept rollback opened the rollback breaker"):
          b = breaker()
          assert b["open"] is True and b["reason"] == "rolled back 222222222222", b
          machine.succeed("grep -qx 'nixhost_rollback_breaker_open 1' /var/lib/node-exporter/nixhost_breaker.prom")
          machine.succeed("grep -qx 'nixhost_rollback_breaker_blocked_total 0' /var/lib/node-exporter/nixhost_breaker.prom")
          assert "The rollback breaker is open" in machine.succeed("nixhost-breaker status")

      with subtest("while it's open, a failing deploy isn't rolled back: it stays, and the admins hear"):
          broken = machine.succeed(f"readlink -f {good}/specialisation/broken").strip()
          machine.succeed(f"{broken}/bin/switch-to-configuration test")
          deployed("done", "7777777777777777")
          machine.wait_until_succeeds("grep -q 'after deploying 777777777777; not rolling back: the rollback breaker has been open since' /var/lib/notify-sink.log", timeout=120)
          check_finished("exit-code")
          assert machine.succeed("readlink -f /run/current-system").strip() == broken
          [embed] = embeds("Health check failed: not rolling back")
          assert {"name": "Severity", "value": "critical", "inline": True} in embed["fields"], embed
          assert "(rolled back 222222222222). Reset it with `sudo nixhost-breaker reset`" in embed["description"], embed
          machine.succeed("grep -qx 'nixhost_rollback_breaker_blocked_total 1' /var/lib/node-exporter/nixhost_breaker.prom")
          machine.succeed("grep -qx 'nixhost_healthcheck_ok 0' /var/lib/node-exporter/nixhost_healthcheck.prom")
          machine.succeed("grep -qx 'nixhost_healthcheck_rollbacks_total 1' /var/lib/node-exporter/nixhost_healthcheck.prom")
          assert json.loads(machine.succeed("cat /run/nixhost/checks/status.json"))["health"] == "failed"
          assert breaker()["open"] is True

      with subtest("nixhost-breaker reset closes it"):
          machine.succeed(f"{good}/bin/switch-to-configuration test")
          machine.wait_for_unit("sshd.service")
          machine.succeed("nixhost-breaker reset")
          b = breaker()
          assert b["open"] is False and b["reason"] == "reset by root", b
          machine.succeed("grep -qx 'nixhost_rollback_breaker_open 0' /var/lib/node-exporter/nixhost_breaker.prom")
          machine.wait_until_succeeds("grep -q 'root reset the rollback breaker' /var/lib/notify-sink.log")
          assert "The rollback breaker is closed" in machine.succeed("nixhost-breaker status")

      with subtest("a failing deploy across a rollback guard change isn't rolled back, and opens the breaker"):
          guarded = machine.succeed(f"readlink -f {good}/specialisation/guarded").strip()
          machine.succeed(f"{guarded}/bin/switch-to-configuration test", "touch /run/fail-health")
          assert json.loads(machine.succeed("cat /etc/nixhost/rollback-guard.json")) == {"k3s": "1.34"}
          deployed("done", "8888888888888888")
          machine.wait_until_succeeds("grep -q 'after deploying 888888888888; not rolling back, the deploy changed k3s, which an automatic rollback can.t cross. A person decides.' /var/lib/notify-sink.log", timeout=120)
          check_finished("exit-code")
          assert machine.succeed("readlink -f /run/current-system").strip() == guarded
          b = breaker()
          assert b["open"] is True and b["reason"] == "guard: k3s" and b["system"] == guarded, b
          machine.succeed("grep -qx 'nixhost_rollback_breaker_blocked_total 2' /var/lib/node-exporter/nixhost_breaker.prom")
          machine.succeed("grep -qx 'nixhost_healthcheck_rollbacks_total 1' /var/lib/node-exporter/nixhost_healthcheck.prom")
          machine.succeed("rm /run/fail-health")

      with subtest("a deploy that passes its health checks closes the breaker"):
          machine.succeed(f"{good}/bin/switch-to-configuration test")
          machine.wait_for_unit("sshd.service")
          deployed("done", "9999999999999999")
          machine.wait_until_succeeds("grep -q 'The rollback breaker closed: 999999999999 passed its health checks' /var/lib/notify-sink.log", timeout=120)
          check_finished()
          b = breaker()
          assert b["open"] is False and b["reason"] == "999999999999 passed its health checks", b
          machine.succeed("grep -qx 'nixhost_rollback_breaker_open 0' /var/lib/node-exporter/nixhost_breaker.prom")
          assert machine.succeed("readlink /var/lib/nixhost-deploy/last-good").strip() == good

      with subtest("when the checks also fail on the older system, the deployed system stays"):
          other = machine.succeed(f"readlink -f {good}/specialisation/other").strip()
          machine.succeed(f"{other}/bin/switch-to-configuration test", "touch /run/fail-health")
          deployed("done", "3333333333333333")
          machine.wait_until_succeeds("grep -q 'so the deploy isn' /var/lib/notify-sink.log", timeout=180)
          check_finished("exit-code")
          assert machine.succeed("readlink -f /run/current-system").strip() == other
          machine.succeed("grep -qx 'nixhost_healthcheck_rollbacks_total 1' /var/lib/node-exporter/nixhost_healthcheck.prom")
          machine.succeed("grep -qx 'nixhost_healthcheck_ok 0' /var/lib/node-exporter/nixhost_healthcheck.prom")
          machine.succeed("rm /run/fail-health")

      with subtest("an outage outside the box that ends during the rollback doesn't undo the deploy"):
          # The git remote is gone while the deployed system is checked and back for the older one.
          machine.succeed("mv /var/lib/remote.git /var/lib/remote.git.away")
          deployed("done", "4444444444444444", wait=False)
          machine.wait_until_succeeds("grep -q 'git-remote) after deploying 444444444444; rolling back' /var/lib/notify-sink.log", timeout=120)
          machine.succeed("mv /var/lib/remote.git.away /var/lib/remote.git")
          machine.wait_until_succeeds("grep -q 'passes on it again: something outside the box' /var/lib/notify-sink.log", timeout=180)
          check_finished()
          assert machine.succeed("readlink -f /run/current-system").strip() == other
          assert machine.succeed("readlink /var/lib/nixhost-deploy/last-good").strip() == other
          machine.succeed("grep -qx 'nixhost_healthcheck_rollbacks_total 1' /var/lib/node-exporter/nixhost_healthcheck.prom")

      with subtest("a deploy that breaks DNS is rolled back after a second try"):
          nodns = machine.succeed(f"readlink -f {good}/specialisation/nodns").strip()
          machine.succeed(f"{nodns}/bin/switch-to-configuration test")
          deployed("done", "5555555555555555")
          machine.wait_until_succeeds("grep -q 'dns) after deploying 555555555555; rolling back' /var/lib/notify-sink.log", timeout=120)
          machine.wait_until_succeeds("grep -qx 'nixhost_healthcheck_rollbacks_total 2' /var/lib/node-exporter/nixhost_healthcheck.prom", timeout=240)
          check_finished()
          assert machine.succeed("readlink -f /run/current-system").strip() == other
          machine.succeed(f"grep -q 'Rolled back to {other}; the checks pass again' /var/lib/notify-sink.log")

      with subtest("a firewall without its rules fails the check"):
          machine.succeed("iptables -w -D INPUT -j nixos-fw")
          deployed("done", "6666666666666666")
          machine.wait_until_succeeds("grep -q 'firewall) after deploying 666666666666' /var/lib/notify-sink.log", timeout=120)
          check_finished("exit-code")
          machine.succeed("systemctl reload firewall", "iptables -w -C INPUT -j nixos-fw")

      with subtest("boot mode only checks: it fails without rolling back, and passes"):
          current = machine.succeed("readlink -f /run/current-system").strip()
          notices = machine.succeed("wc -l < /var/lib/notify-sink.log").strip()
          machine.succeed("touch /run/fail-health")
          machine.fail("nixhost-health-check boot")
          assert machine.succeed("readlink -f /run/current-system").strip() == current
          assert machine.succeed("wc -l < /var/lib/notify-sink.log").strip() == notices
          machine.succeed("grep -qx 'nixhost_healthcheck_ok 0' /var/lib/node-exporter/nixhost_healthcheck.prom")
          machine.succeed("rm /run/fail-health", "nixhost-health-check boot")
          machine.succeed("grep -qx 'nixhost_healthcheck_ok 1' /var/lib/node-exporter/nixhost_healthcheck.prom")

      with subtest("a k3s update comin deploys with boot isn't checked before it runs: nothing is recorded, and the breaker stays open"):
          # Opened by the deploy that broke DNS, and kept open by the firewall's.
          assert breaker()["open"] is True
          running = machine.succeed("readlink -f /run/current-system").strip()
          before = last_good()
          last_run = metric("nixhost_healthcheck_last_run_timestamp_seconds")
          patch = machine.succeed(f"readlink -f {good}/specialisation/k3s-patch").strip()
          # Its switch inhibitor differs from the running system's, so comin
          # boots it: its profile, then the bootloader, which this VM doesn't boot from.
          machine.fail(f"{patch}/bin/switch-to-configuration test")
          machine.succeed(f"ln -sfn {patch} {profile}")
          machine.succeed(f"COMIN_STATUS=done COMIN_GIT_SHA=aaaaaaaaaaaaaaaa COMIN_GIT_REF=origin/deploy {post_deploy}")
          check_finished()
          machine.succeed(f"journalctl -o cat -u nixhost-health-check | grep -qxF '{patch} was deployed with boot and runs from the next boot, where nixhost-boot-check checks it: nothing to check on {running}'")
          assert machine.succeed("readlink -f /run/current-system").strip() == running
          assert json.loads(machine.succeed("cat /var/lib/nixhost-deploy/deployed.json"))["system"] == patch
          assert last_good() == before
          assert metric("nixhost_healthcheck_last_run_timestamp_seconds") == last_run
          b = breaker()
          assert b["open"] is True and b["reason"] == "rolled back 555555555555", b
          machine.fail("grep -q 'aaaaaaaaaaaa passed its health checks' /var/lib/notify-sink.log")

      with subtest("comin's next deployment waits for the last one's check and rollback, and gets a check of its own"):
          machine.succeed("nixhost-breaker reset")
          running = machine.succeed("readlink -f /run/current-system").strip()
          broken = machine.succeed(f"readlink -f {good}/specialisation/broken").strip()
          rollbacks = int(metric("nixhost_healthcheck_rollbacks_total"))
          # The second deployment, the running system again, comes right after the broken one.
          machine.succeed(f"/etc/test-comin {broken} bbbbbbbbbbbbbbbb {running} cccccccccccccccc")
          check_finished()
          assert machine.succeed("readlink -f /run/current-system").strip() == running
          assert last_good() == running
          assert int(metric("nixhost_healthcheck_rollbacks_total")) == rollbacks + 1
          assert breaker()["open"] is False
          lines = machine.succeed("cat /var/lib/notify-sink.log").splitlines()
          def last(text):
              return max(i for i, line in enumerate(lines) if text in line)
          # The broken one was checked and rolled back before the next was activated and checked.
          assert last("sshd) after deploying bbbbbbbbbbbb; rolling back") < last(f"Rolled back to {running}; the checks pass again") < last("The rollback breaker closed: cccccccccccc passed its health checks"), lines

      with subtest("an outside check that fails on the deployed system twice, and on the older one the second time, rolls nothing back"):
          older = last_good()
          rollbacks = int(metric("nixhost_healthcheck_rollbacks_total"))
          # It fails on the deployed system, passes on the older one, then fails everywhere.
          machine.succeed(f"echo {good} > /run/flap")
          machine.succeed(f"/etc/test-comin {good} dddddddddddddddd")
          check_finished("exit-code")
          journal = machine.succeed("journalctl -o cat -u nixhost-health-check")
          assert f"only checks that depend on the outside failed on {good}; trying it again" in journal, journal
          assert f"checks fail on {good} again: upstream; back to {older}" in journal, journal
          assert f"checks fail on {older} too: upstream; going back to {good}" in journal, journal
          assert machine.succeed("readlink -f /run/current-system").strip() == good
          assert last_good() == older
          assert int(metric("nixhost_healthcheck_rollbacks_total")) == rollbacks
          assert breaker()["open"] is False
          [*_, embed] = embeds("Health check failing, not the deploy")
          assert embed["description"].startswith("Health check fails on dddddddddddd (upstream) and on the previous system (upstream)"), embed
          machine.succeed("rm /run/flap /run/flap-passed")

      with subtest("comin deploys while the boot check runs: the deploy's check waits for it, and only the deploy's check records a last good system"):
          booted = machine.succeed("readlink -f /run/booted-system").strip()
          assert machine.succeed("readlink -f /run/current-system").strip() == booted == good
          other = machine.succeed(f"readlink -f {good}/specialisation/other").strip()
          # The boot check starts on the booted system and keeps retrying.
          machine.succeed("touch /run/hold", "rm /run/nixhost-boot-check.started", "systemctl start --no-block nixhost-boot-check")
          machine.wait_until_succeeds("journalctl -o cat -u nixhost-boot-check | grep -qE '^checks failing:.* hold[ ;]'", timeout=60)
          # comin switches to another system and runs its hook meanwhile.
          machine.succeed(f"{other}/bin/switch-to-configuration test")
          deployed("done", "eeeeeeeeeeeeeeee", wait=False)
          machine.wait_until_succeeds("systemctl list-jobs --no-legend nixhost-health-check.service | grep -q waiting", timeout=60)
          assert machine.succeed("systemctl show -p ActiveState --value nixhost-boot-check").strip() == "activating"
          machine.succeed("rm /run/hold")
          machine.wait_until_succeeds("systemctl show -p ActiveState --value nixhost-boot-check | grep -qxE 'inactive|failed'", timeout=60)
          assert machine.succeed("systemctl show -p Result --value nixhost-boot-check").strip() == "success"
          # The deploy's check starts once the boot check has ended (a waiting
          # job leaves the unit inactive, so check_finished alone won't do).
          ended = int(machine.succeed("systemctl show -p ExecMainExitTimestampMonotonic --value nixhost-boot-check"))
          machine.wait_until_succeeds(f"[ $(systemctl show -p ExecMainStartTimestampMonotonic --value nixhost-health-check) -ge {ended} ]", timeout=60)
          check_finished()
          boot_journal = machine.succeed("journalctl -o cat -u nixhost-boot-check")
          assert f"healthy, but {other} runs now, not {good}: recording nothing" in boot_journal, boot_journal
          assert "as the last good system" not in boot_journal, boot_journal
          status = json.loads(machine.succeed("cat /run/nixhost/checks/status.json"))
          assert status["phase"] == "deploy" and status["health"] == "ok" and status["system"] == other, status
          assert last_good() == other

      with subtest("the lag check sees the remote branch ahead of the deployed commit, and master ahead of deploy"):
          machine.succeed("systemctl start nixhost-deploy-lag.service")
          machine.succeed("grep -qx 'nixhost_deploy_upstream_check_ok 1' /var/lib/node-exporter/nixhost_deploy.prom")
          machine.succeed("grep -qx 'nixhost_deploy_upstream_ahead 1' /var/lib/node-exporter/nixhost_deploy.prom")
          machine.succeed("grep -qx 'nixhost_deploy_source_ahead 1' /var/lib/node-exporter/nixhost_deploy.prom")
          machine.succeed("grep -q '^nixhost_deploy_source_ahead_since_timestamp_seconds ' /var/lib/node-exporter/nixhost_deploy.prom")
          machine.succeed("""grep -qx 'nixhost_deploy_source_mode{mode="auto"} 1' /var/lib/node-exporter/nixhost_deploy.prom""")
          machine.succeed("git -C /tmp/work push -q /var/lib/remote.git master:deploy", "systemctl start nixhost-deploy-lag.service")
          machine.succeed("grep -qx 'nixhost_deploy_source_ahead 0' /var/lib/node-exporter/nixhost_deploy.prom")
          machine.fail("grep -q '^nixhost_deploy_source_ahead_since' /var/lib/node-exporter/nixhost_deploy.prom")
          machine.succeed("grep -qx 'nixhost_nixpkgs_last_modified_timestamp_seconds 1893456000' /var/lib/node-exporter/nixhost_deploy.prom")
    '';
}
