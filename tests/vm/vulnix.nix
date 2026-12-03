# The vulnix scan's report becomes nixhost_vulnix_* metrics; an NVD update
# that times out is tried again; a scan without a report keeps the last
# report, says so and fails the unit. vulnix itself is a stub here: the VM has
# no NVD to download and no derivers for --closure to follow.
{
  self,
  pkgs,
  ...
}:
let
  report = pkgs.writeText "vulnix-report.json" (
    builtins.toJSON [
      {
        name = "openssl-3.0.1";
        affected_by = [
          "CVE-2026-0001"
          "CVE-2026-0002"
        ];
        cvssv3_basescore = {
          "CVE-2026-0001" = 9.8;
          "CVE-2026-0002" = 7.5;
        };
      }
      # The same package from a second derivation.
      {
        name = "openssl-3.0.1";
        affected_by = [ "CVE-2026-0001" ];
        cvssv3_basescore = {
          "CVE-2026-0001" = 9.8;
        };
      }
      {
        name = "bash-5.2";
        affected_by = [ "CVE-2026-0003" ];
        cvssv3_basescore = {
          "CVE-2026-0003" = 5.3;
        };
      }
      {
        name = "coreutils-9.5";
        affected_by = [ "CVE-2026-0004" ];
        cvssv3_basescore = { };
      }
    ]
  );
  # Records each call's arguments. Updates NVD's feeds first, as vulnix does
  # on every run: that times out as many times as nvd-failures says. Then,
  # given no derivations, reports nothing; otherwise prints the report, or
  # fails without one when the test asks it to.
  stub = pkgs.writeShellScriptBin "vulnix" ''
    echo "$@" >> "$CACHE_DIRECTORY/calls"
    echo "$@" > "$CACHE_DIRECTORY/args"
    failures=$(cat "$CACHE_DIRECTORY/nvd-failures" 2>/dev/null || echo 0)
    if [ "$failures" -gt 0 ]; then
      echo $((failures - 1)) > "$CACHE_DIRECTORY/nvd-failures"
      echo "requests.exceptions.ReadTimeout: HTTPSConnectionPool(host='nvd.nist.gov', port=443): Read timed out. (read timeout=10)" >&2
      exit 1
    fi
    if [[ " $* " == *" --from-file /dev/null "* ]]; then
      echo '[]'
      exit 0
    fi
    if [ -e "$CACHE_DIRECTORY/fail" ]; then
      echo "vulnix: the closure can't be read" >&2
      exit 2
    fi
    cat ${report}
    exit 2
  '';
  # A shipped triage entry the host drops and one it keeps, taken from the
  # shipped triage rather than named here: once a refresh of the triage
  # dropped or renamed a named one, the check that the host's drop works
  # would pass with nothing to drop.
  shipped =
    builtins.attrNames
      (import ../../modules/monitoring/vulnix-triage.nix { inherit (pkgs) lib; })
      .ethpandaops.monitoring.vulnix.triage;
  dropped = builtins.elemAt shipped 0;
  kept = builtins.elemAt shipped 1;
in
{
  name = "vulnix";

  nodes.server = {
    imports = [
      self.nixosModules.base
      self.nixosModules.monitoring
    ];
    ethpandaops.monitoring.tailscale.enable = false;
    ethpandaops.host.environment = "test";
    ethpandaops.monitoring.vulnix = {
      enable = true;
      package = stub;
      updateRetrySeconds = 1;
      whitelist = ''
        ["zlib-1.3"]
        cve = ["CVE-2026-0005"]
      '';
      triage = {
        ${dropped} = pkgs.lib.mkForce null;
        "example-1.0" = {
          cve = [ "CVE-2026-0006" ];
          justification = "vulnerable_code_not_present";
          comment = "A made-up reason.";
          until = "2099-12-31";
        };
      };
    };
  };

  testScript = ''
    import re

    def value(text, series):
        m = re.search("^" + re.escape(series) + r" (\S+)$", text, re.M)
        assert m, f"{series} missing from:\n{text}"
        return float(m.group(1))

    def scan(fails=False):
        server.succeed("rm -f /var/cache/nixhost-vulnix/calls")
        (server.fail if fails else server.succeed)("systemctl start nixhost-vulnix.service")
        return server.succeed("cat /var/lib/node-exporter/nixhost_vulnix.prom /var/lib/node-exporter/nixhost_vulnix_run.prom")

    def calls():
        return server.succeed("cat /var/cache/nixhost-vulnix/calls").splitlines()

    def updates():
        return [c for c in calls() if c.split()[-2:] == ["--from-file", "/dev/null"]]

    start_all()
    server.wait_for_unit("multi-user.target")
    server.succeed("systemctl is-active nixhost-vulnix.timer")

    with subtest("a report becomes metrics"):
        out = scan()
        assert value(out, "nixhost_vulnix_vulnerable_packages") == 3, out
        for severity, count in [("critical", 1), ("high", 1), ("medium", 1), ("low", 0), ("unknown", 1)]:
            assert value(out, f'nixhost_vulnix_cves{{severity="{severity}"}}') == count, (severity, out)
        assert value(out, 'nixhost_vulnix_package_cves{package="openssl-3.0.1",max_cvss="9.8"}') == 2, out
        assert 'nixhost_vulnix_cve_info{package="openssl-3.0.1",cve="CVE-2026-0001",cvss="9.8",severity="critical"} 1' in out, out
        assert 'nixhost_vulnix_cve_info{package="openssl-3.0.1",cve="CVE-2026-0002",cvss="7.5",severity="high"} 1' in out, out
        assert "CVE-2026-0003" not in out, "only critical and high CVEs are named"
        assert value(out, "nixhost_vulnix_last_run_ok") == 1, out

    with subtest("vulnix scans the running system's closure with the triage and the host's whitelist"):
        args = server.succeed("cat /var/cache/nixhost-vulnix/args").split()
        current = server.succeed("readlink -f /run/current-system").strip()
        assert args[-1] == current, args
        assert "--closure" in args and "--json" in args, args
        assert args[args.index("--cache-dir") + 1] == "/var/cache/nixhost-vulnix", args
        whitelists = [args[i + 1] for i, a in enumerate(args) if a == "--whitelist"]
        assert len(whitelists) == 2, args
        triage, whitelist = whitelists
        server.succeed(f"grep -qF '[\"example-1.0\"]' {triage}")
        server.succeed(f"grep -qF 'comment = \"vulnerable_code_not_present: A made-up reason.\"' {triage}")
        server.succeed(f"grep -qF '[\"${kept}\"]' {triage}")
        server.fail(f"grep -qF '[\"${dropped}\"]' {triage}")
        server.succeed(f"grep -q CVE-2026-0005 {whitelist}")

    with subtest("each triage entry's expiry is a metric"):
        out = server.succeed("cat /var/lib/node-exporter/nixhost_vulnix_run.prom")
        assert value(out, 'nixhost_vulnix_triage_until_timestamp_seconds{package="example-1.0"}') == 4102358400, out
        assert value(out, 'nixhost_vulnix_triage_until_timestamp_seconds{package="${kept}"}') > 0, out
        assert 'package="${dropped}"' not in out, out

    with subtest("NVD timing out twice: the third try updates, and the scan reports"):
        server.succeed("echo 2 > /var/cache/nixhost-vulnix/nvd-failures")
        out = scan()
        assert len(updates()) == 3 and len(calls()) == 4, calls()
        assert value(out, "nixhost_vulnix_last_run_ok") == 1, out
        # journald may take the unit's last lines in after it has ended.
        server.wait_until_succeeds("journalctl -u nixhost-vulnix -o cat | grep -q 'try 2 of 3 to update vulnix.s NVD cache failed: requests.exceptions.ReadTimeout'")

    with subtest("NVD timing out 3 times: nothing is scanned, the last report stays, and the unit fails"):
        success = value(scan(), "nixhost_vulnix_last_success_timestamp_seconds")
        server.succeed("echo 3 > /var/cache/nixhost-vulnix/nvd-failures")
        out = scan(fails=True)
        assert len(updates()) == 3 and len(calls()) == 3, calls()
        assert value(out, "nixhost_vulnix_last_run_ok") == 0, out
        assert value(out, "nixhost_vulnix_last_success_timestamp_seconds") == success, out
        assert value(out, "nixhost_vulnix_vulnerable_packages") == 3, out
        server.succeed("systemctl is-failed --quiet nixhost-vulnix.service")
        server.wait_until_succeeds("journalctl -u nixhost-vulnix -o cat | grep -q \"couldn't update vulnix's NVD cache in 3 tries\"")

    with subtest("a scan that makes no report fails the unit too, and the next good one clears it"):
        server.succeed("touch /var/cache/nixhost-vulnix/fail")
        out = scan(fails=True)
        assert value(out, "nixhost_vulnix_last_run_ok") == 0, out
        server.succeed("systemctl is-failed --quiet nixhost-vulnix.service")
        server.succeed("rm /var/cache/nixhost-vulnix/fail")
        out = scan()
        assert value(out, "nixhost_vulnix_last_run_ok") == 1, out
        server.fail("systemctl is-failed --quiet nixhost-vulnix.service")
  '';
}
