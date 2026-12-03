# comin fetches the deploy branch over SSH with the deploy key, through its
# own git client (go-git), which picks the SSH user differently from OpenSSH.
# The repo here is no flake, so comin stops after the fetch, which is where
# it checks the tip's signature against the allowed signers and GPG keys: a
# tip no listed key signed is reported by the lag check, as a metric and a
# notice.
{ self, pkgs, ... }:
let
  keys = import "${pkgs.path}/nixos/tests/ssh-keys.nix" pkgs;
  # The snake-oil ed25519 key signs; the entry is comin's shape, without the
  # key's comment.
  signerKey = builtins.concatStringsSep " " (
    pkgs.lib.take 2 (pkgs.lib.splitString " " keys.snakeOilEd25519PublicKey)
  );
  allowedSigners = pkgs.writeText "allowed_signers" ''
    signer namespaces="git" ${signerKey}
  '';
  # GPG keys made at build time, without a passphrase and dated in the past,
  # so no VM's clock is before them. The host lists other's and signer's, in
  # one armored block, signer's second; unlisted's it doesn't.
  gpgKeys =
    pkgs.runCommand "comin-ssh-gpg-keys"
      {
        nativeBuildInputs = [ pkgs.gnupg ];
        params =
          pkgs.lib.concatMapStrings
            (name: ''
              %no-protection
              Key-Type: eddsa
              Key-Curve: ed25519
              Key-Usage: sign
              Name-Real: ${name}
              Name-Email: ${name}@example.org
              Expire-Date: 0
              Creation-Date: 20200101T000000
              %commit
            '')
            [
              "other"
              "signer"
              "unlisted"
            ];
        passAsFile = [ "params" ];
      }
      ''
        export GNUPGHOME=$PWD/gnupg
        mkdir -m 700 "$GNUPGHOME"
        gpg --batch --gen-key "$paramsPath"
        mkdir $out
        gpg --armor --export other@example.org signer@example.org >$out/listed.asc
        gpg --armor --export-secret-keys signer@example.org unlisted@example.org >$out/secret.asc
        gpgconf --kill all
      '';
in
{
  name = "comin-ssh";

  nodes = {
    gitserver = {
      users.users.git = {
        isNormalUser = true;
        shell = "${pkgs.git}/bin/git-shell";
        openssh.authorizedKeys.keys = [ keys.snakeOilPublicKey ];
      };
      services.openssh.enable = true;
      environment.systemPackages = [
        pkgs.git
        pkgs.gnupg
      ];
    };
    machine = {
      imports = [
        self.nixosModules.base
        self.nixosModules.deploy
        self.nixosModules.monitoring
      ];
      ethpandaops.monitoring.tailscale.enable = false;
      environment.systemPackages = [ pkgs.jq ];
      ethpandaops.host.environment = "test";
      ethpandaops.deploy = {
        repository = "ssh://git@gitserver/srv/config.git";
        knownHostsFile = "/var/lib/test-known-hosts";
        pollInterval = 5;
        healthCheck.enable = false;
        allowedSignersFile = allowedSigners;
        gpgPublicKeyFiles = [ "${gpgKeys}/listed.asc" ];
      };
    };
  };

  testScript = ''
    import re
    import time

    start_all()
    gitserver.wait_for_unit("sshd.service")
    gitserver.succeed(
        "git init -q -b deploy /tmp/work",
        "git -C /tmp/work -c user.name=t -c user.email=t@example.org commit -q --allow-empty -m deployed",
        "git clone -q --bare /tmp/work /srv/config.git",
    )
    tip = gitserver.succeed("git -C /srv/config.git rev-parse deploy").strip()
    gitserver.succeed("chown -R git /srv/config.git")

    machine.wait_for_unit("multi-user.target")
    machine.succeed(
        "install -D -m 400 ${keys.snakeOilPrivateKey} /var/lib/comin/deploy_key",
        "ssh-keyscan -t ed25519 gitserver > /var/lib/test-known-hosts",
    )

    with subtest("comin fetches the deploy branch over SSH"):
        machine.wait_until_succeeds(f"test \"$(git -C /var/lib/comin/repository rev-parse refs/remotes/origin/deploy)\" = {tip}", timeout=120)
        machine.fail("journalctl -u comin | grep -q 'unable to authenticate'")

    with subtest("the lag check reads the same remote with OpenSSH"):
        machine.succeed("systemctl start nixhost-deploy-lag.service")
        machine.succeed("grep -qx 'nixhost_deploy_upstream_check_ok 1' /var/lib/node-exporter/nixhost_deploy.prom")

    with subtest("the drift check notices comin running with an older --config"):
        machine.succeed("systemctl start nixhost-drift.service")
        machine.succeed("grep -qx 'nixhost_comin_config_stale 0' /var/lib/node-exporter/nixhost_drift.prom")
        # What a manual switch leaves behind: a new unit that comin isn't restarted into.
        execstart = machine.succeed("systemctl show -p ExecStart --value comin.service")
        binary = execstart.split("argv[]=")[1].split()[0]
        machine.succeed(
            "mkdir -p /run/systemd/system/comin.service.d",
            f"printf '[Service]\\nExecStart=\\nExecStart={binary} run --config /nix/store/00000000000000000000000000000000-new-comin.yaml\\n' > /run/systemd/system/comin.service.d/newer.conf",
            "systemctl daemon-reload",
            "systemctl start nixhost-drift.service",
        )
        machine.succeed("grep -qx 'nixhost_comin_config_stale 1' /var/lib/node-exporter/nixhost_drift.prom")
        machine.succeed("grep -q '^nixhost_comin_config_stale_since_timestamp_seconds ' /var/lib/node-exporter/nixhost_drift.prom")
        # Restarting comin into the installed unit clears it.
        machine.succeed("rm -r /run/systemd/system/comin.service.d && systemctl daemon-reload && systemctl restart comin.service")
        machine.succeed("systemctl start nixhost-drift.service")
        machine.succeed("grep -qx 'nixhost_comin_config_stale 0' /var/lib/node-exporter/nixhost_drift.prom")

    def lag():
        machine.succeed("systemctl start nixhost-deploy-lag.service")
        return machine.succeed("cat /var/lib/node-exporter/nixhost_deploy.prom")

    def notices():
        # journald takes logger's lines in after logger exits; once it has a
        # mark logged now, it has every notice logged before.
        mark = f"journal-mark-{time.monotonic_ns()}"
        machine.succeed(f"logger -t nixhost-notify {mark}")
        machine.wait_until_succeeds(f"journalctl -t nixhost-notify -o cat --no-pager | grep -qx {mark}")
        out = machine.succeed("journalctl -t nixhost-notify -o cat --no-pager")
        return out.count("Deploy tip isn't signed")

    # comin's status shows this tip selected, signed or not.
    def selected(commit, signed):
        return (
            "comin status --json | jq -e '.fetcher.git_repository_status"
            f" | select(.selected_commit_id == \"{commit}\" and .selected_commit_signed == {signed})'"
        )

    # The remote gone, as when the network or the deploy key fails.
    def remote(up):
        if up:
            gitserver.succeed("mv /srv/away.git /srv/config.git")
        else:
            gitserver.succeed("mv /srv/config.git /srv/away.git")

    fetch_failed = (
        "comin status --json | jq -e '.fetcher.git_repository_status.remotes[]"
        " | select((.fetch_error_msg // \"\") != \"\")'"
    )

    ssh_signed = "-c gpg.format=ssh -c user.signingkey=/tmp/signer commit -S"

    def gpg_signed(key):
        return f"-c user.signingkey={key}@example.org commit -S"

    # Push a commit made with `sign` (by default SSH-signed when `signed`,
    # else unsigned), and wait for comin to select it, signed as `signed` says.
    def commit(signed, message, sign=None):
        sign = sign or (ssh_signed if signed else "commit")
        gitserver.succeed(
            "git clone -q /srv/config.git /tmp/push",
            f"git -C /tmp/push -c user.name=t -c user.email=t@example.org {sign} -q --allow-empty -m '{message}'",
            "git -C /tmp/push push -q origin deploy",
            "rm -rf /tmp/push",
            "chown -R git /srv/config.git",
        )
        new = gitserver.succeed("git -C /srv/config.git rev-parse deploy").strip()
        machine.wait_until_succeeds(selected(new, "true" if signed else "false"), timeout=120)
        return new

    # Root pushes to the git user's repository.
    gitserver.succeed(
        "install -m 600 ${keys.snakeOilEd25519PrivateKey} /tmp/signer",
        "gpg --batch --import ${gpgKeys}/secret.asc",
        "git config --global --add safe.directory /srv/config.git",
    )

    with subtest("an unsigned tip: comin keeps what it has, and the lag check says so once"):
        machine.wait_until_succeeds(selected(tip, "false"), timeout=60)
        prom = lag()
        assert "nixhost_deploy_signature_check_ok 1" in prom, prom
        assert "nixhost_deploy_tip_unsigned 1" in prom, prom
        assert re.search(r"^nixhost_deploy_tip_unsigned_since_timestamp_seconds [0-9]+$", prom, re.M), prom
        assert notices() == 1, notices()
        machine.succeed(
            "journalctl -t nixhost-notify -o cat --no-pager"
            f" | grep -q 'deploy is at {tip[:12]}.*which no key this host takes'"
        )
        lag()
        assert notices() == 1, "a second look at the same tip posted again"

    with subtest("a signed tip clears it"):
        signed = commit(True, "signed")
        prom = lag()
        assert "nixhost_deploy_tip_unsigned 0" in prom, prom
        assert "nixhost_deploy_tip_unsigned_since" not in prom, prom
        machine.fail("test -e /var/lib/nixhost-deploy/unsigned-tip")

    with subtest("a failed fetch isn't an unsigned tip: the check can't tell, and says so"):
        remote(False)
        # comin then checks no commit, and calls the signed one it chose last unsigned.
        machine.wait_until_succeeds(f"{fetch_failed} && {selected(signed, 'false')}", timeout=60)
        prom = lag()
        assert "nixhost_deploy_signature_check_ok 0" in prom, prom
        assert "nixhost_deploy_tip_unsigned" not in prom, prom
        assert notices() == 1, notices()
        machine.fail("test -e /var/lib/nixhost-deploy/unsigned-tip")
        remote(True)
        machine.wait_until_succeeds(selected(signed, "true"), timeout=60)

    with subtest("a new unsigned tip on top is told about again, naming what the host runs"):
        unsigned = commit(False, "unsigned on top")
        # What comin's post-deploy hook records once it has deployed a commit.
        machine.succeed(
            f"""printf '{{"sha":"%s","at":0,"system":"%s"}}' {signed} "$(readlink -f /run/current-system)" > /var/lib/nixhost-deploy/deployed.json"""
        )
        prom = lag()
        assert "nixhost_deploy_tip_unsigned 1" in prom, prom
        assert notices() == 2, notices()
        machine.succeed(
            "journalctl -t nixhost-notify -o cat --no-pager"
            f" | grep -q 'deploy is at {unsigned[:12]}.*keeps running {signed[:12]}\\. A listed signer'"
        )

    with subtest("comin restarted with the remote down chooses no commit: unknown, and the noted tip is kept"):
        noted = machine.succeed("cat /var/lib/nixhost-deploy/unsigned-tip")
        remote(False)
        machine.succeed("systemctl restart comin.service")
        machine.wait_until_succeeds(fetch_failed, timeout=60)
        machine.succeed("comin status --json | jq -e '(.fetcher.git_repository_status.selected_commit_id // \"\") == \"\"'")
        prom = lag()
        assert "nixhost_deploy_signature_check_ok 0" in prom, prom
        assert "nixhost_deploy_tip_unsigned" not in prom, prom
        assert machine.succeed("cat /var/lib/nixhost-deploy/unsigned-tip") == noted, "the noted tip changed"
        remote(True)
        machine.wait_until_succeeds(selected(unsigned, "false"), timeout=60)
        prom = lag()
        assert "nixhost_deploy_tip_unsigned 1" in prom, prom
        assert notices() == 2, "the same tip was told about again after comin restarted"

    with subtest("after a rollback the notice doesn't say the host runs the commit it last deployed"):
        # A health-check rollback switches to the last good system and leaves
        # deployed.json as it was.
        machine.succeed(
            f"""printf '{{"sha":"%s","at":0,"system":"%s"}}' {signed} /nix/store/00000000000000000000000000000000-rolled-back-from > /var/lib/nixhost-deploy/deployed.json"""
        )
        again = commit(False, "unsigned after a rollback")
        lag()
        assert notices() == 3, notices()
        out = machine.succeed("journalctl -t nixhost-notify -o cat --no-pager")
        last = [line for line in out.splitlines() if f"deploy is at {again[:12]}" in line]
        assert last, out
        assert f"keeps running its current system, which isn't that of {signed[:12]}, the commit it last deployed" in last[-1], last[-1]
        assert f"keeps running {signed[:12]}." not in last[-1], last[-1]

    with subtest("comin unreachable: the check says it couldn't tell, not that the tip is fine"):
        machine.succeed("systemctl stop comin.service")
        prom = lag()
        assert "nixhost_deploy_signature_check_ok 0" in prom, prom
        assert "nixhost_deploy_tip_unsigned" not in prom, prom
        machine.succeed("systemctl start comin.service")

    with subtest("a GPG key the host doesn't list signs nothing; one it lists clears the tip"):
        unlisted = commit(False, "signed by an unlisted GPG key", gpg_signed("unlisted"))
        prom = lag()
        assert "nixhost_deploy_tip_unsigned 1" in prom, prom
        assert notices() == 4, notices()
        machine.succeed(f"journalctl -t nixhost-notify -o cat --no-pager | grep -q 'deploy is at {unlisted[:12]}'")
        # The second key of the host's file.
        commit(True, "signed by a listed GPG key", gpg_signed("signer"))
        machine.succeed(
            "comin status --json | jq -e '.fetcher.git_repository_status.selected_commit_signed_by == \"signer <signer@example.org>\"'"
        )
        prom = lag()
        assert "nixhost_deploy_tip_unsigned 0" in prom, prom
        machine.fail("test -e /var/lib/nixhost-deploy/unsigned-tip")
  '';
}
