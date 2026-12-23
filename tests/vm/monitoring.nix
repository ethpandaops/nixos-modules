# The monitoring module on two booted servers, in one run.
#
# server: node-exporter answers on its interface with the textfile metrics
# and nixhost_info. smartd and nixhost-smart on QEMU's emulated drives: two
# NVMe drives, one of them accepted, and a SATA disk; the VM stands in for
# bare metal (both units skip VMs), its virtio root disk for a device without
# SMART, and QEMU's smart_critical_warning for a failing drive. The vulnix
# scan's report becomes nixhost_vulnix_* metrics; a run that can't reach NVD
# is tried again, waiting longer each time, and no other failure is; a scan
# without a report keeps the last one, says so and fails the unit (vulnix is
# a stub: the VM has no NVD and no derivers). Kernel tampering metrics on a
# hardened server with audit=1 and the module lock: every protection the
# configuration turns on reads as in force; a load the lock refuses is
# counted; a command-line protection the running kernel lacks is tampering,
# or pending when the booted system never had it; a firewall whose rules a
# failed reload took out is reported; deleting an audit rule or turning
# auditing off is reported; systemd's BPF loads are known and another
# program's aren't; an executable known only as a known loader's child is
# known only then. All of it without log shipping: the audit rules and
# auditd are the kernel metrics' own, and a rule key gone is reported as its
# source missing.
#
# logbox: the journal reaches the OTLP endpoint with the configured basic
# auth: an ordinary entry, an audit record for a sudoers change, a command a
# logged-in user runs as root and a BPF program load; container output
# doesn't, and the target default keeps its journal position where the one
# endpoint before targets did. Module loads after boot count by when they
# started. A second log target and a second metric target, each down until
# late, hold up neither the first's shipping nor its own: each gets what it
# missed once it's up. A log target's fluent-bit, stopped with its endpoint
# down and a backlog to requeue, handles the SIGTERM but never systemd's
# SIGCONT, and stops before the timeout.
# The programs a person who logged in over SSH starts are recorded with
# their login uid: after sudo -i, in a bash without its rc files, run with
# execveat, as root or not, and after root tries to change the login uid,
# which the kernel refuses. A program systemd-run starts for them isn't, as
# it has no login uid; systemd-run is. A PATH lookup that misses isn't
# recorded, another failed run is, and an excluded executable isn't, though
# what it runs is, and run as root it is.
# The host's metrics reach the remote write endpoint with its labels and
# basic auth. fluent-bit's and vmagent's counters reach node-exporter.
#
# node-exporter answering on its interface only, not the public one, is the
# digitalocean test's.
{
  self,
  lib,
  pkgs,
  ...
}:
let
  keys = import "${pkgs.path}/nixos/tests/ssh-keys.nix" pkgs;
  drive = id: "-blockdev driver=null-co,node-name=${id},size=1073741824,read-zeroes=on";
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
  # Records each call's arguments. Asks NVD for its feeds first, as vulnix
  # does on every run while NVD answers "not modified": NVD times out on a
  # call when the next line of nvd says timeout, and answers otherwise. Then
  # prints the report, or fails without one when the test asks it to.
  stub = pkgs.writeShellScriptBin "vulnix" ''
    echo "$@" >> "$CACHE_DIRECTORY/calls"
    echo "$@" > "$CACHE_DIRECTORY/args"
    nvd=$CACHE_DIRECTORY/nvd
    answer=$(head -n 1 "$nvd" 2>/dev/null || true)
    if [ -s "$nvd" ]; then
      tail -n +2 "$nvd" > "$nvd.rest"
      mv "$nvd.rest" "$nvd"
    fi
    if [ "$answer" = timeout ]; then
      echo "Traceback (most recent call last):" >&2
      echo "requests.exceptions.ReadTimeout: HTTPSConnectionPool(host='nvd.nist.gov', port=443): Read timed out. (read timeout=10)" >&2
      exit 1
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
  # Loads a two-instruction socket filter (r0 = 0; exit) with
  # bpf(BPF_PROG_LOAD), under a command name the test looks for.
  bpfLoad = pkgs.writeText "bpf-load.py" ''
    import ctypes, struct

    libc = ctypes.CDLL(None, use_errno=True)
    libc.prctl(15, b"bpf-marker", 0, 0, 0)  # PR_SET_NAME
    insns = ctypes.create_string_buffer(struct.pack("<BBhiBBhi", 0xB7, 0, 0, 0, 0x95, 0, 0, 0))
    license = ctypes.create_string_buffer(b"GPL")
    attr = ctypes.create_string_buffer(
        struct.pack("<IIQQ", 1, 2, ctypes.addressof(insns), ctypes.addressof(license)), 128
    )
    if libc.syscall(321, 5, attr, 128) < 0:  # bpf(BPF_PROG_LOAD) on x86_64
        raise OSError(ctypes.get_errno(), "bpf")
  '';
  # Another store program with systemd's name.
  namesake = pkgs.runCommand "namesake" { } ''
    install -D ${pkgs.python3}/bin/${pkgs.python3.executable} $out/bin/systemd
  '';
  # Loads like bpf-load.py, waits for /run/bpf-go, then runs its arguments as a child.
  bpfParent = pkgs.writeText "bpf-parent.py" ''
    import os, runpy, subprocess, sys, time

    runpy.run_path("${bpfLoad}")
    while not os.path.exists("/run/bpf-go"):
        time.sleep(0.1)
    subprocess.run(sys.argv[1:], check=True)
  '';
  # Listens on the port its first argument names and appends each request's
  # path, Authorization header and (decompressed) protobuf body to the file
  # its second names: OTLP logs (gzip) and remote write (vmagent's zstd).
  # The strings the test looks for appear verbatim in the protobuf.
  sink = pkgs.writeText "sink.py" ''
    import compression.zstd, gzip, http.server, sys

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_POST(self):
            body = self.rfile.read(int(self.headers["Content-Length"]))
            encoding = self.headers.get("Content-Encoding")
            if encoding == "gzip":
                body = gzip.decompress(body)
            elif encoding == "zstd":
                body = compression.zstd.decompress(body)
            with open(sys.argv[2], "ab") as log:
                log.write(f"{self.path} {self.headers.get('Authorization')}\n".encode() + body + b"\n")
            self.send_response(200)
            self.send_header("Content-Length", "0")
            self.end_headers()

    http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
  '';
  # A sink on <port>, writing <file>; started at boot unless the test starts it.
  sinkService = port: file: atBoot: {
    wantedBy = lib.optional atBoot "multi-user.target";
    serviceConfig.ExecStart = "${pkgs.python3.interpreter} ${sink} ${toString port} ${file}";
  };
in
{
  name = "monitoring";

  nodes.server = {
    imports = [
      self.nixosModules.base
      self.nixosModules.monitoring
      ./notify-sink.nix
    ];
    networking.hostName = "monbox";
    ethpandaops.host.environment = "test";
    ethpandaops.monitoring = {
      interface = "eth1";
      tailscale.enable = false;
      smart.acceptedSerials = [ "NVMEACCEPTED" ];
      # A loader outside the Nix store, as in a container's image, and a tool
      # known only when that loader runs it.
      kernel.bpf = {
        knownExecutables = [ "/run/known-loader/${pkgs.python3.executable}" ];
        knownChildExecutables."/run/child-loader/bpf-child" = [
          "/run/known-loader/${pkgs.python3.executable}"
        ];
      };
      vulnix = {
        enable = true;
        package = stub;
        updateRetrySeconds = 1;
        whitelist = ''
          ["zlib-1.3"]
          cve = ["CVE-2026-0005"]
        '';
        triage = {
          ${dropped} = lib.mkForce null;
          "example-1.0" = {
            cve = [ "CVE-2026-0006" ];
            justification = "vulnerable_code_not_present";
            comment = "A made-up reason.";
            until = "2099-12-31";
          };
        };
      };
    };
    security.lockKernelModules = true;
    ethpandaops.notify.admins = [
      {
        type = "webhook";
        url = "http://127.0.0.1:8000/";
      }
    ];
    systemd.services.smartd.unitConfig.ConditionVirtualization = lib.mkForce "vm";
    systemd.services.nixhost-smart.unitConfig.ConditionVirtualization = lib.mkForce "vm";
    virtualisation.qemu.options = [
      (drive "accepted")
      "-device nvme,id=accepted,serial=NVMEACCEPTED,drive=accepted"
      (drive "failing")
      "-device nvme,id=failing,serial=NVMEFAILING,drive=failing"
      (drive "sata")
      "-device ahci,id=ahci"
      "-device ide-hd,drive=sata,bus=ahci.0,serial=SATADISK,model=TestDisk"
    ];
  };

  nodes.logbox = {
    imports = [
      self.nixosModules.base
      self.nixosModules.monitoring
      self.nixosModules.users
    ];
    networking.hostName = "logbox";
    # A person who logs in over SSH. Not 1001, which other subtests write
    # as a login uid by hand.
    ethpandaops.users.alice = {
      uid = 1042;
      sudo = true;
      keys = [ keys.snakeOilPublicKey ];
    };
    environment.etc."test-password".text = "s3cret";
    environment.etc."test-password-spare".text = "sp4re";
    ethpandaops.monitoring.tailscale.enable = false;
    ethpandaops.host = {
      fleet = "logfleet";
      environment = "staging";
    };
    ethpandaops.monitoring = {
      logs = {
        enable = true;
        userCommands.excludeExecutables = [ "${pkgs.findutils}/bin/xargs" ];
        targets.default = {
          endpoint = "http://127.0.0.1:4318";
          user = "nixhost-test";
          allowInsecureHttp = true;
          passwordFile = "/etc/test-password";
        };
        # Down until the test starts its sink.
        targets.spare = {
          endpoint = "http://127.0.0.1:4319";
          user = "nixhost-spare";
          allowInsecureHttp = true;
          passwordFile = "/etc/test-password-spare";
        };
      };
      metrics.targets = {
        main = {
          url = "http://127.0.0.1:4320/api/v1/write";
          user = "nixhost-test";
          allowInsecureHttp = true;
          passwordFile = "/etc/test-password";
        };
        # Down until the test starts its sink.
        spare.url = "http://127.0.0.1:4321/api/v1/write";
      };
    };
    systemd.services = {
      otlp-sink = sinkService 4318 "/var/lib/otlp-sink.log" true // {
        before = [ "fluent-bit.service" ];
      };
      otlp-sink-spare = sinkService 4319 "/var/lib/otlp-sink-spare.log" false;
      metrics-sink = sinkService 4320 "/var/lib/metrics-sink.log" true;
      metrics-sink-spare = sinkService 4321 "/var/lib/metrics-sink-spare.log" false;
    };
    environment.systemPackages = [ pkgs.curl ];
  };

  testScript =
    { nodes, ... }:
    ''
      import base64
      import json
      import re
      import shlex

      def value(text, series):
          m = re.search("^" + re.escape(series) + r" (\S+)$", text, re.M)
          assert m, f"{series} missing from:\n{text}"
          return float(m.group(1))

      # The kernel metrics (server).
      def metrics():
          server.succeed("systemctl start nixhost-kernel.service")
          return server.succeed("cat /var/lib/node-exporter/nixhost_kernel.prom")

      protections = [
          "modules_disabled", "kexec_load_disabled", "cmdline:nohibernate", "firewall", "cmdline:audit=1", "audit_enabled",
          "audit_rule:modules", "audit_rule:bpf", "journald_audit",
      ]

      # SMART (server).
      def smart_metrics():
          server.succeed("systemctl start nixhost-smart.service")
          return server.succeed("cat /var/lib/node-exporter/smart.prom")

      def smart_value(text, name, serial):
          m = re.search(rf'^{name}{{device="[^"]+",type="[^"]+",serial="{serial}",model="[^"]*"}} (\S+)$', text, re.M)
          assert m, f"no {name} for {serial} in:\n{text}"
          return m.group(1)

      def notices():
          log = server.succeed("cat /var/lib/notify-sink.log || true")
          return [json.loads(line.split(" ", 1)[1])["attachments"][0] for line in log.splitlines()]

      def smart_severity(notice):
          return next(f["value"] for f in notice["fields"] if f["title"] == "Severity")

      # vulnix (server).
      def scan(fails=False):
          server.succeed("rm -f /var/cache/nixhost-vulnix/calls")
          (server.fail if fails else server.succeed)("systemctl start nixhost-vulnix.service")
          return server.succeed("cat /var/lib/node-exporter/nixhost_vulnix.prom /var/lib/node-exporter/nixhost_vulnix_run.prom")

      def calls():
          return server.succeed("cat /var/cache/nixhost-vulnix/calls").splitlines()

      # NVD's answers to the next vulnix runs, in order.
      def nvd(*answers):
          server.succeed(f"printf '%s\\n' {' '.join(answers)} > /var/cache/nixhost-vulnix/nvd")

      # journald may take the unit's last lines in after it has ended.
      def logged(text):
          server.wait_until_succeeds(f"journalctl -u nixhost-vulnix -o cat | grep -qF -- \"{text}\"")

      # Log shipping (logbox).
      auth = "Basic " + base64.b64encode(b"nixhost-test:s3cret").decode()

      def shipped(text, sink="otlp-sink"):
          status, _ = logbox.execute(f"grep -q -a -F -- '{text}' /var/lib/{sink}.log")
          return status == 0

      def wait_shipped(text, sink="otlp-sink", timeout=60):
          retry(lambda _: shipped(text, sink), timeout_seconds=timeout)

      start_all()
      server.wait_for_unit("multi-user.target")
      server.wait_for_unit("audit-rules-nixos.service")
      server.wait_until_succeeds("[ $(cat /proc/sys/kernel/modules_disabled) = 1 ]")
      server.succeed("systemctl stop nixhost-kernel.timer")
      server.wait_for_unit("notify-sink.service")
      server.wait_for_unit("smartd.service")
      server.succeed("systemctl stop nixhost-smart.timer")
      server.succeed("systemctl is-active nixhost-vulnix.timer")
      logbox.wait_for_unit("fluent-bit.service")
      logbox.wait_for_unit("fluent-bit-spare.service")
      logbox.wait_for_unit("auditd.service")
      logbox.wait_for_unit("audit-rules-nixos.service")

      with subtest("node-exporter serves the textfile metrics and nixhost_info on its interface"):
          server.wait_for_open_port(9100, "${nodes.server.networking.primaryIPAddress}")
          server.wait_for_unit("nixhost-info.service")
          server.succeed("mkdir -p /var/lib/node-exporter && echo 'nixhost_test 1' > /var/lib/node-exporter/test.prom")
          logbox.wait_until_succeeds("curl -sf --max-time 5 -o /tmp/metrics http://${nodes.server.networking.primaryIPAddress}:9100/metrics")
          logbox.succeed("grep -qx 'nixhost_test 1' /tmp/metrics")
          # The fleet defaults to the host name.
          logbox.succeed("grep -qxF 'nixhost_info{configured_environment=\"test\",configured_fleet=\"monbox\",configured_nixhost=\"monbox\"} 1' /tmp/metrics")
          server.succeed("rm /var/lib/node-exporter/test.prom")

      with subtest("every drive smartd watches has metrics, the virtio disk none"):
          m = smart_metrics()
          print(m)
          assert len(re.findall("^nixhost_smart_read_ok", m, re.M)) == 3, m
          for serial in ["NVMEACCEPTED", "NVMEFAILING", "SATADISK"]:
              assert smart_value(m, "nixhost_smart_read_ok", serial) == "1"
              assert smart_value(m, "nixhost_smart_healthy", serial) == "1"
              smart_value(m, "nixhost_smart_temperature_celsius", serial)
              smart_value(m, "nixhost_smart_power_on_seconds_total", serial)
          assert smart_value(m, "nixhost_smart_accepted", "NVMEACCEPTED") == "1"
          assert smart_value(m, "nixhost_smart_accepted", "NVMEFAILING") == "0"
          assert smart_value(m, "nixhost_smart_nvme_critical_warning", "NVMEFAILING") == "0"
          assert smart_value(m, "nixhost_smart_ata_reallocated_sectors", "SATADISK") == "0"
          assert notices() == [], notices()

      with subtest("a failing drive is a critical notice, an accepted one info"):
          for dev in ["accepted", "failing"]:
              server.send_monitor_command(f"qom-set /machine/peripheral/{dev} smart_critical_warning 4")
          server.succeed("systemctl kill -s USR1 smartd.service")
          server.wait_until_succeeds("test $(grep -c 'Drive problem: Health' /var/lib/notify-sink.log) -eq 2", timeout=120)
          sent = {n["text"].split("S/N:")[1].split(",")[0]: n for n in notices()}
          assert smart_severity(sent["NVMEFAILING"]) == "critical", sent
          assert smart_severity(sent["NVMEACCEPTED"]) == "info", sent
          assert sent["NVMEACCEPTED"]["title"] == "Drive problem: Health (an accepted drive)", sent
          m = smart_metrics()
          for serial in ["NVMEACCEPTED", "NVMEFAILING"]:
              assert smart_value(m, "nixhost_smart_healthy", serial) == "0"
              assert smart_value(m, "nixhost_smart_nvme_critical_warning", serial) == "4"

      with subtest("a restart doesn't repeat the notices"):
          server.succeed("systemctl restart smartd.service")
          pid = server.succeed("systemctl show -P MainPID smartd.service").strip()
          # smartd saves its state once its first check, and any notice that
          # check sends, is done.
          server.wait_until_succeeds(f"journalctl _PID={pid} -o cat | grep -q 'state written to .*NVMEFAILING'", timeout=120)
          server.succeed(f"test $(journalctl _PID={pid} -o cat | grep -c 'Critical Warning (0x04)') -eq 2")
          assert len(notices()) == 2, notices()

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

      with subtest("NVD timing out, answering, then timing out again: the run that timed out is tried again, and the scan reports"):
          # A scan that relied on NVD's first answer to cover its next
          # request would fail on the second timeout.
          nvd("timeout", "answer", "timeout")
          out = scan()
          assert len(calls()) == 2, calls()
          assert all(c.split()[-1] == current for c in calls()), calls()
          assert value(out, "nixhost_vulnix_last_run_ok") == 1, out
          logged("try 1 of 5: vulnix couldn't reach NVD (requests.exceptions.ReadTimeout: HTTPSConnectionPool(host='nvd.nist.gov', port=443): Read timed out. (read timeout=10)); trying again in 1 s")
          server.succeed("rm /var/cache/nixhost-vulnix/nvd")

      with subtest("NVD timing out 5 times, each wait twice the last: nothing is scanned, the last report stays, and the unit fails"):
          success = value(scan(), "nixhost_vulnix_last_success_timestamp_seconds")
          nvd(*["timeout"] * 5)
          out = scan(fails=True)
          assert len(calls()) == 5, calls()
          assert value(out, "nixhost_vulnix_last_run_ok") == 0, out
          assert value(out, "nixhost_vulnix_last_success_timestamp_seconds") == success, out
          assert value(out, "nixhost_vulnix_vulnerable_packages") == 3, out
          server.succeed("systemctl is-failed --quiet nixhost-vulnix.service")
          logged("trying again in 8 s")
          logged("vulnix couldn't reach NVD in 5 tries, so nothing was scanned")

      with subtest("a scan that makes no report otherwise fails the unit at once, and the next good one clears it"):
          server.succeed("touch /var/cache/nixhost-vulnix/fail")
          out = scan(fails=True)
          assert len(calls()) == 1, calls()
          assert value(out, "nixhost_vulnix_last_run_ok") == 0, out
          server.succeed("systemctl is-failed --quiet nixhost-vulnix.service")
          server.succeed("rm /var/cache/nixhost-vulnix/fail")
          out = scan()
          assert value(out, "nixhost_vulnix_last_run_ok") == 1, out
          server.fail("systemctl is-failed --quiet nixhost-vulnix.service")

      with subtest("log shipping and the kernel metrics load every audit rule, each once"):
          # The kernel refuses a duplicate, and auditctl -R stops there: fewer
          # rules loaded than the file the unit loads is what one looks like.
          rules = logbox.succeed("auditctl -l").splitlines()
          file = logbox.succeed(
              "grep -o '/nix/store/[^ ]*/audit.rules' /etc/systemd/system/audit-rules-nixos.service | head -n1"
          ).strip()
          want = int(logbox.succeed(f"grep -c -E '^-(a|w) ' {file}"))
          assert len(rules) == want, (want, rules)
          # Syscall rules end in key=<key>, file watches in -k <key>.
          keys = {re.split(r"key=|-k ", r)[-1] for r in rules}
          assert {"modules", "bpf", "root-exec", "user-exec", "sudoers", "identity", "ssh"} <= keys, rules

      with subtest("journal entries reach the endpoint with basic auth"):
          logbox.succeed("logger -t logtest -p user.err marker-ordinary-entry")
          wait_shipped("marker-ordinary-entry")
          assert shipped(f"/v1/logs {auth}"), "no request with the configured basic auth"
          # The target default keeps its place in the journal where the one
          # endpoint before targets kept it.
          logbox.succeed("test -s /var/lib/fluent-bit/journal.db")
          for text in ["host.name", "logbox", "ethpandaops.fleet", "logfleet", "deployment.environment", "staging", "syslog.identifier", "logtest", "ERROR"]:
              assert shipped(text), text

      with subtest("a sudoers change is shipped as an audit record"):
          logbox.succeed("echo '# audit test' >> /etc/sudoers")
          wait_shipped('key="sudoers"')
          assert shipped("audit.type"), "no audit attributes"

      with subtest("a command a logged-in user runs as root is shipped"):
          # As after an SSH login (pam_loginuid) and sudo: login uid 1001, euid 0.
          logbox.succeed("sh -c 'echo 1001 > /proc/self/loginuid && exec /run/current-system/sw/bin/true marker-root-exec'")
          wait_shipped('key="root-exec"')
          assert shipped("marker-root-exec"), "the command's arguments are missing"
          # The audit.key attribute is the bare key, not the kernel's quoted
          # field: OTLP's KeyValue{"audit.key", AnyValue{string_value}}.
          sink = base64.b64decode(logbox.succeed("base64 -w0 /var/lib/otlp-sink.log"))
          assert re.search(rb"audit\.key\x12.\x0a.root-exec", sink, re.S), "audit.key isn't the bare key"
          # Services have no login uid, so their commands aren't recorded.
          logbox.succeed("systemd-run --wait --description=service-exec-test /run/current-system/sw/bin/true marker-service-exec")
          logbox.succeed("logger -t logtest marker-after-service")
          wait_shipped("marker-after-service")
          assert not shipped("marker-service-exec"), "a service's command was recorded"

      with subtest("a BPF program load is shipped with the process and login uid"):
          logbox.succeed("sh -c 'echo 1001 > /proc/self/loginuid && exec ${pkgs.python3.interpreter} ${bpfLoad}'")
          wait_shipped('comm="bpf-marker"')
          sink = base64.b64decode(logbox.succeed("base64 -w0 /var/lib/otlp-sink.log"))
          assert re.search(
              rb'syscall=321 [^\n]*auid=1001 [^\n]*comm="bpf-marker"[^\n]*key="bpf"', sink
          ), "no bpf record with the loader's login uid"

      with subtest("a module loaded after boot counts as one the module lock would refuse"):
          logbox.wait_for_unit("nixhost-module-lock-point.service")
          # An audit record with unprintable bytes, which journalctl writes as an
          # array, before the load doesn't stop the count at that entry.
          logbox.succeed("sh -c 'printf \"bad\\001name\" > /proc/self/comm && echo >> /etc/sudoers'")
          logbox.wait_until_succeeds("journalctl _TRANSPORT=audit -o json | jq -e -s 'any(.[]; ._COMM | type == \"array\")'", timeout=30)
          logbox.succeed("modprobe dummy")
          def late(_):
              logbox.succeed("systemctl start nixhost-kernel.service")
              return 'nixhost_kernel_module_late_loads_total{module="dummy"} 1' in logbox.succeed("cat /var/lib/node-exporter/nixhost_kernel.prom")
          retry(late, timeout_seconds=60)
          out = logbox.succeed("cat /var/lib/node-exporter/nixhost_kernel.prom")
          # Modules loaded at boot aren't late, nor are the drivers udev was
          # still loading when multi-user.target was reached.
          assert re.search(r"^nixhost_kernel_module_late_modules 1$", out, re.M), out

      with subtest("a module load counts by when it started, not when the journal got its record"):
          # As for a driver udev started loading at boot whose init returns
          # after the lock point: the load starts, the lock point moves past
          # it, and only then does the journal get the record.
          logbox.succeed(
              "systemctl kill --signal=SIGSTOP systemd-journald.service",
              "modprobe ifb",
              "sleep 1",
              "systemctl restart nixhost-module-lock-point.service",
              "sleep 2",
              "systemctl kill --signal=SIGCONT systemd-journald.service",
          )
          lock_point = int(logbox.succeed(
              'date -d "$(systemctl show -p ActiveEnterTimestamp --value --timestamp=us+utc nixhost-module-lock-point.service)" +%s%6N'
          ))
          lines = logbox.wait_until_succeeds(
              "journalctl _TRANSPORT=audit _AUDIT_TYPE_NAME=KERN_MODULE -o json | grep -F ifb", timeout=30
          )
          record = next(e for e in map(json.loads, lines.splitlines()) if e.get("_AUDIT_FIELD_NAME", "").strip('"') == "ifb")
          assert int(record["_SOURCE_REALTIME_TIMESTAMP"]) < lock_point < int(record["__REALTIME_TIMESTAMP"]) - 1000000, record
          logbox.succeed("systemctl start nixhost-kernel.service")
          out = logbox.succeed("cat /var/lib/node-exporter/nixhost_kernel.prom")
          assert 'module="ifb"' not in out, out
          assert 'nixhost_kernel_module_late_loads_total{module="dummy"} 1' in out, out

      with subtest("container output stays on the box"):
          logbox.succeed(
              "printf 'MESSAGE=marker-docker-output\\nCONTAINER_ID=abc\\n' | logger --journald",
              "logger -t logtest marker-after-docker",
          )
          wait_shipped("marker-after-docker")
          logbox.succeed("journalctl -o cat MESSAGE=marker-docker-output | grep -q marker-docker-output")
          assert not shipped("marker-docker-output"), "container output was shipped"

      with subtest("the programs a person starts carry their login uid, which a root shell can't change"):
          logbox.succeed(
              "install -m 600 ${keys.snakeOilPrivateKey} /root/key",
              "install -m 644 /dev/null /tmp/marker-noexec",
          )

          # Feeds a script to a command alice runs over SSH. Her login
          # (pam_loginuid) gives the session her uid as its login uid.
          def as_alice(command, script):
              logbox.succeed(
                  f"printf '%s\\n' {shlex.quote(script)} | ssh -i /root/key -o BatchMode=yes"
                  + f" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null alice@localhost {command}"
              )

          # Each audit event in the journal: its SYSCALL, EXECVE and PATH
          # records, by type.
          def events():
              found = {}
              records = "_AUDIT_TYPE_NAME=SYSCALL _AUDIT_TYPE_NAME=EXECVE _AUDIT_TYPE_NAME=PATH"
              for line in logbox.succeed(f"journalctl -o json _TRANSPORT=audit {records}").splitlines():
                  entry = json.loads(line)
                  found.setdefault(entry["_AUDIT_ID"], {}).setdefault(entry["_AUDIT_TYPE_NAME"], []).append(entry)
              return list(found.values())

          # The SYSCALL record of each program run whose arguments name marker.
          def runs(marker):
              return [e["SYSCALL"][0] for e in events() if any(marker in str(r["MESSAGE"]) for r in e.get("EXECVE", []))]

          def recorded(marker, uid, key, count=1):
              retry(lambda _: len(runs(marker)) >= count, timeout_seconds=30)
              found = runs(marker)
              assert len(found) == count, found
              for r in found:
                  assert (r["_AUDIT_LOGINUID"], r["_UID"], r["_AUDIT_FIELD_KEY"]) == ("1042", uid, f'"{key}"'), r
              return found

          # Runs true with fexecve, which calls execveat. Python puts the
          # marker together, so that only true's arguments hold it.
          def fexecve(marker):
              return (
                  "${pkgs.python3.interpreter} -c 'import os; os.execve(os.open(\"/run/current-system/sw/bin/true\", os.O_RDONLY),"
                  + f" [\"true\", \"marker-\" + \"{marker}\"], {{}})'"
              )

          logbox.succeed("auditctl -s | grep -qx 'loginuid_immutable 1 locked'")
          # In the root shell sudo -i starts, writing the login uid fails.
          # Had it worked, the next command would have none, and no record.
          as_alice("/run/wrappers/bin/sudo -i", "\n".join([
              "/run/current-system/sw/bin/true marker-after-sudo",
              "if echo 4294967295 > /proc/self/loginuid || echo 0 > /proc/self/loginuid; then exit 1; fi",
              "/run/current-system/sw/bin/true marker-after-change",
              # A program systemd starts has no login uid.
              "/run/current-system/sw/bin/systemd-run --wait --quiet /run/current-system/sw/bin/true marker-sysrun",
              fexecve("root-execveat"),
              "${pkgs.findutils}/bin/xargs -I marker-xargs-root /run/current-system/sw/bin/true < /dev/null",
          ]))
          recorded("marker-after-sudo", "0", "root-exec")
          recorded("marker-after-change", "0", "root-exec")
          # An excluded executable run as root is still root-exec's.
          recorded("marker-xargs-root", "0", "root-exec")
          # Records arrive in order, so those of the runs before xargs's
          # are in by now. systemd-run's own run is recorded, but not the
          # one it asked systemd for: a service has no login uid.
          [sysrun] = recorded("marker-sysrun", "0", "root-exec")
          assert sysrun["_EXE"].endswith("/bin/systemd-run"), sysrun
          [root_execveat] = recorded("marker-root-execveat", "0", "root-exec")
          assert root_execveat["_AUDIT_FIELD_SYSCALL"] == "322", root_execveat

          # A bash that reads no rc file, where a shell hook would never run.
          as_alice("/run/current-system/sw/bin/bash --norc --noprofile -i", "\n".join([
              "/run/current-system/sw/bin/true marker-norc",
              # env looks true up through PATH, as an editor's server does,
              # and misses in /marker-missing first.
              "/run/current-system/sw/bin/env PATH=/marker-missing:/run/current-system/sw/bin true marker-lookup",
              "/tmp/marker-noexec || true",
              "echo marker-xargs-child | ${pkgs.findutils}/bin/xargs -I marker-xargs-self /run/current-system/sw/bin/true marker-xargs-self",
              fexecve("execveat"),
          ]))
          recorded("marker-norc", "1042", "user-exec")
          [execveat] = recorded("marker-execveat", "1042", "user-exec")
          assert execveat["_AUDIT_FIELD_SYSCALL"] == "322", execveat
          # env's run and true's.
          recorded("marker-lookup", "1042", "user-exec", count=2)
          # What an excluded executable runs is recorded, but not the executable.
          recorded("marker-xargs-child", "1042", "user-exec")
          assert runs("marker-xargs-self") == [], runs("marker-xargs-self")
          # The miss isn't recorded; a run the kernel refuses otherwise is.
          syscalls = [e["SYSCALL"][0] for e in events() if "SYSCALL" in e]
          misses = [r for r in syscalls if r.get("_AUDIT_FIELD_KEY") == '"user-exec"' and r.get("_AUDIT_FIELD_EXIT") == "-2"]
          assert misses == [], misses
          [denied] = [
              e["SYSCALL"][0] for e in events()
              if any(r.get("_AUDIT_FIELD_NAME", "").strip('"') == "/tmp/marker-noexec" for r in e.get("PATH", []))
          ]
          assert (denied["_AUDIT_LOGINUID"], denied["_AUDIT_FIELD_KEY"], denied["_AUDIT_FIELD_EXIT"]) == ("1042", '"user-exec"', "-13"), denied

          wait_shipped('key="user-exec"')
          # sshd and alice's systemd user manager each set the login uid once.
          logbox.fail("journalctl -o cat | grep -F 'Error writing /proc/self/loginuid'")

      with subtest("a fluent-bit handles a stop's SIGTERM but not the SIGCONT, and stops before the timeout"):
          # As its stops hung: its endpoint down (spare's, since boot) and a
          # stop soon after a start, while it requeues the backlog on disk.
          # A SIGCONT during its way out after the SIGTERM deadlocked it.
          logbox.succeed("systemctl restart fluent-bit-spare.service")
          invocation = logbox.succeed("systemctl show -P InvocationID fluent-bit-spare.service").strip()
          logbox.wait_for_open_port(${toString nodes.logbox.ethpandaops.monitoring.logs.targets.spare.metricsPort}, "127.0.0.1")
          logbox.succeed("systemctl stop fluent-bit-spare.service")
          result = logbox.succeed("systemctl show -P Result fluent-bit-spare.service").strip()
          assert result == "success", f"the stop ended in {result}"
          journal = f"journalctl -o cat _SYSTEMD_INVOCATION_ID={invocation}"
          # Its last line, after any signal's.
          logbox.wait_until_succeeds(f"{journal} | grep -qF 'service has stopped'", timeout=30)
          out = logbox.succeed(journal)
          assert "caught signal (SIGTERM)" in out, out
          assert "caught signal (SIGCONT)" not in out, out
          logbox.systemctl("start fluent-bit-spare.service")

      # These two wait for retries, so they come after the module subtests:
      # drift's first ss, a minute after boot, loads the socket diag modules,
      # which would count as late loads there.
      with subtest("a log target that's down holds up none of the others, and gets what it missed once it's up"):
          # spare's endpoint has been down since boot; default had everything above.
          logbox.succeed("logger -t logtest marker-while-spare-down")
          wait_shipped("marker-while-spare-down")
          logbox.fail("test -e /var/lib/otlp-sink-spare.log")
          logbox.succeed("systemctl start otlp-sink-spare.service")
          # fluent-bit retries after 5 to 10 s, then twice as long each time.
          wait_shipped("marker-while-spare-down", "otlp-sink-spare", timeout=180)
          spare = "Basic " + base64.b64encode(b"nixhost-spare:sp4re").decode()
          assert shipped(f"/v1/logs {spare}", "otlp-sink-spare"), "no request with spare's own basic auth"
          assert not shipped(f"/v1/logs {spare}"), "spare's credentials went to default"

      with subtest("the host's metrics reach a remote write target with its labels, one that's down holding up none"):
          # vmagent scrapes every 30 s.
          wait_shipped("nixhost_info", "metrics-sink", timeout=120)
          assert shipped(f"/api/v1/write {auth}", "metrics-sink"), "no push with the configured basic auth"
          for text in ["nixhost", "logbox", "fleet", "logfleet", "environment", "staging", "job", "node"]:
              assert shipped(text, "metrics-sink"), text
          # spare's endpoint has been down since boot: its vmagent retries.
          logbox.succeed("systemctl start nixhost-remote-write-metrics.service")
          out = logbox.succeed("cat /var/lib/node-exporter/nixhost_remote_write.prom")
          retries = re.search(r'^vmagent_remotewrite_retries_count_total\{target="spare",[^}]*\} (\S+)$', out, re.M)
          assert retries and float(retries.group(1)) > 0, out
          logbox.fail("test -e /var/lib/metrics-sink-spare.log")
          logbox.succeed("systemctl start metrics-sink-spare.service")
          wait_shipped("nixhost_info", "metrics-sink-spare", timeout=120)
          # No credentials for spare: none sent.
          assert shipped("/api/v1/write None", "metrics-sink-spare"), "spare got credentials it wasn't given"

      with subtest("fluent-bit's and vmagent's counters reach node-exporter, by target"):
          logbox.succeed("systemctl start nixhost-logs-metrics.service nixhost-remote-write-metrics.service")
          out = logbox.succeed("cat /var/lib/node-exporter/nixhost_logs.prom /var/lib/node-exporter/nixhost_remote_write.prom")
          for target in ["default", "spare"]:
              assert f'nixhost_logs_up{{target="{target}"}} 1' in out, out
              assert f'fluentbit_output_proc_records_total{{target="{target}",name="opentelemetry.0"}}' in out, out
          for target in ["main", "spare"]:
              assert f'nixhost_remote_write_up{{target="{target}"}} 1' in out, out
              assert f'vmagent_remotewrite_pending_data_bytes{{target="{target}",' in out, out
          # One family, every target's series under it.
          assert out.count("# TYPE fluentbit_output_proc_records_total ") == 1, out
          logbox.systemctl("stop fluent-bit-spare.service vmagent-spare.service")
          logbox.succeed("systemctl start nixhost-logs-metrics.service nixhost-remote-write-metrics.service")
          # node-exporter takes both files.
          out = logbox.succeed("curl -sf --max-time 5 http://127.0.0.1:9100/metrics")
          for up, first in [("nixhost_logs_up", "default"), ("nixhost_remote_write_up", "main")]:
              assert f'{up}{{target="{first}"}} 1' in out, out
              assert f'{up}{{target="spare"}} 0' in out, out
          assert 'fluentbit_output_proc_records_total{name="opentelemetry.0",target="default"}' in out, out
          assert 'vmagent_remotewrite_requests_total{status_code="2XX",target="main"' in out, out

      with subtest("every protection the configuration turns on is in force"):
          out = metrics()
          for check in protections:
              assert value(out, f'nixhost_kernel_protection{{check="{check}"}}') == 1, (check, out)
          assert "nixhost_kernel_protection_pending{" not in out, out
          # monitoring.kernel raises the audit backlog from NixOS's 1024.
          server.succeed("grep -q 'audit_backlog_limit=8192' /proc/cmdline")
          server.succeed("auditctl -s | grep -qx 'backlog_limit 8192'")

      with subtest("the audit source is the kernel metrics' own, without log shipping"):
          server.fail("systemctl list-unit-files --no-legend 'fluent-bit*' | grep -q .")
          server.succeed("systemctl is-active --quiet auditd.service")
          # Each rule key once per architecture, and nothing else.
          rules = server.succeed("auditctl -l").splitlines()
          assert sorted(r.rsplit("key=", 1)[1] for r in rules) == ["bpf", "bpf", "modules", "modules"], rules
          # auditd drains the queue but keeps no file: the journal has the records.
          server.succeed("grep -qx 'write_logs = no' /etc/audit/auditd.conf")
          server.fail("test -s /var/log/audit/audit.log")

      with subtest("a load the lock refuses is counted by module and loader; the boot list's retries aren't"):
          def refused():
              return {
                  (m.group(1), m.group(2)): float(m.group(3))
                  for m in re.finditer(r'^nixhost_kernel_module_refused_loads_total\{module="([^"]*)",loader="([^"]*)"\} (\S+)$', metrics(), re.M)
              }

          before = refused()
          assert not any(loader.startswith("systemd-modules") for _, loader in before), before
          want = dict(before)
          for series in [("dummy", "modprobe"), ("ifb", "modprobe")]:
              want[series] = want.get(series, 0) + 1
          # The boot list loaded again, as a switch that changes it does: its
          # refusal is audited, but it's reboot-detect's to report.
          server.succeed(
              "mkdir -p /run/modules-load.d && echo macvlan > /run/modules-load.d/refused-test.conf",
              "systemctl restart systemd-modules-load.service || true",
          )
          server.wait_until_succeeds(
              "journalctl _TRANSPORT=audit _AUDIT_TYPE_NAME=SYSCALL -o json"
              + " | ${pkgs.jq}/bin/jq -e -s 'any(.[]; (._EXE // \"\" | tostring | endswith(\"/systemd-modules-load\")) and ._AUDIT_FIELD_SUCCESS == \"no\")'",
              timeout=30,
          )
          # A person's modprobe, and a module the kernel asks for itself: a link
          # type it has no code for makes its usermode helper modprobe ask for
          # the alias rtnl-link-ifb, which names ifb.
          server.fail("modprobe dummy")
          server.fail("ip link add refused0 type ifb")
          retry(lambda _: refused() == want, timeout_seconds=30)
          out = metrics()
          assert re.search(r'^nixhost_kernel_module_refused_load_last_timestamp_seconds\{module="ifb",loader="modprobe"\} \d+$', out, re.M), out
          # Each run counts only what is new.
          assert refused() == want, (refused(), want)

      with subtest("a firewall without its rules is reported"):
          # What NixOS leaves after a failed reload: the chains, but no jump to them.
          server.succeed("ip6tables -w -D INPUT -j nixos-fw")
          assert value(metrics(), 'nixhost_kernel_protection{check="firewall"}') == 0
          server.succeed("systemctl reload firewall")
          assert value(metrics(), 'nixhost_kernel_protection{check="firewall"}') == 1

      with subtest("a command-line protection the kernel lacks is tampering, or pending if the booted system never had it"):
          server.succeed(
              "sed 's/ audit=1 / /; s/^audit=1 //' /proc/cmdline > /run/fake-cmdline",
              "mount --bind /run/fake-cmdline /proc/cmdline",
          )
          out = metrics()
          assert value(out, 'nixhost_kernel_protection{check="cmdline:audit=1"}') == 0, out
          assert 'nixhost_kernel_protection_pending{check="cmdline:audit=1"}' not in out, out
          # A booted system without audit=1: the protection waits for a reboot.
          booted = server.succeed("readlink -f /run/booted-system").strip()
          server.succeed(
              "mkdir /run/fake-booted",
              f"for f in {booted}/*; do ln -s $f /run/fake-booted/; done",
              f"rm /run/fake-booted/kernel-params && sed 's/audit=1//' {booted}/kernel-params > /run/fake-booted/kernel-params",
              "ln -sfn /run/fake-booted /run/booted-system",
          )
          out = metrics()
          assert value(out, 'nixhost_kernel_protection_pending{check="cmdline:audit=1"}') == 1, out
          server.succeed("umount /proc/cmdline", f"ln -sfn {booted} /run/booted-system")
          out = metrics()
          assert value(out, 'nixhost_kernel_protection{check="cmdline:audit=1"}') == 1, out

      with subtest("systemd's BPF loads are known, another program's aren't"):
          # A unit with an IP filter makes systemd (PID 1) load BPF programs.
          server.succeed("systemd-run --wait -p IPAddressDeny=any true")
          server.succeed("${pkgs.python3.interpreter} ${bpfLoad}")
          def counted(_):
              out = metrics()
              return 'loader="${pkgs.python3.executable}",known="false"' in out and value(out, 'nixhost_bpf_loads_total{loader="systemd",known="true"}') > 0
          retry(counted, timeout_seconds=30)
          out = metrics()
          assert value(out, 'nixhost_bpf_loads_total{loader="${pkgs.python3.executable}",known="false"}') == 1, out
          assert re.search(r'^nixhost_bpf_last_unknown_load_timestamp_seconds\{exe="/nix/store/[^"]*/${pkgs.python3.executable}",comm="bpf-marker",auid="unset"\} \d+$', out, re.M), out
          # Each run counts only what is new.
          assert value(metrics(), 'nixhost_bpf_loads_total{loader="${pkgs.python3.executable}",known="false"}') == 1
          # The same program copied outside the store, to a path in knownExecutables.
          server.succeed(
              "install -D ${pkgs.python3}/bin/${pkgs.python3.executable} /run/known-loader/${pkgs.python3.executable}",
              "PYTHONHOME=${pkgs.python3} /run/known-loader/${pkgs.python3.executable} ${bpfLoad}",
          )
          retry(lambda _: 'loader="${pkgs.python3.executable}",known="true"' in metrics(), timeout_seconds=30)
          out = metrics()
          assert value(out, 'nixhost_bpf_loads_total{loader="${pkgs.python3.executable}",known="true"}') == 1, out
          assert value(out, 'nixhost_bpf_loads_total{loader="${pkgs.python3.executable}",known="false"}') == 1, out

      with subtest("a child executable is known only when its known parent runs it"):
          def loads(loader, known):
              m = re.search(rf'^nixhost_bpf_loads_total\{{loader="{loader}",known="{known}"\}} (\S+)$', metrics(), re.M)
              return float(m.group(1)) if m else 0

          env = "PYTHONHOME=${pkgs.python3}"
          child = "/run/child-loader/bpf-child ${bpfLoad}"
          server.succeed("install -D ${pkgs.python3}/bin/${pkgs.python3.executable} /run/child-loader/bpf-child")
          # Run by hand.
          server.succeed(f"{env} {child}")
          retry(lambda _: loads("bpf-child", "false") == 1, timeout_seconds=30)
          # Run by its known parent, whose own load an earlier run read.
          server.succeed(f"systemd-run --unit=bpf-parent -E {env} /run/known-loader/${pkgs.python3.executable} ${bpfParent} {child}")
          retry(lambda _: loads("${pkgs.python3.executable}", "true") == 2, timeout_seconds=30)
          server.succeed("touch /run/bpf-go")
          server.wait_until_fails("systemctl is-active --quiet bpf-parent")
          retry(lambda _: loads("bpf-child", "true") == 1, timeout_seconds=30)
          # Another executable run by the same parent.
          server.succeed(f"{env} /run/known-loader/${pkgs.python3.executable} ${bpfParent} ${pkgs.python3.interpreter} ${bpfLoad}")
          retry(lambda _: loads("${pkgs.python3.executable}", "false") == 2, timeout_seconds=30)
          out = metrics()
          assert value(out, 'nixhost_bpf_loads_total{loader="bpf-child",known="true"}') == 1, out
          assert value(out, 'nixhost_bpf_loads_total{loader="bpf-child",known="false"}') == 1, out
          assert value(out, 'nixhost_bpf_loads_total{loader="${pkgs.python3.executable}",known="true"}') == 3, out
          # Run by its known parent again, once with the parent's saved load
          # moved to another boot and once to 11 minutes before.
          for i, edit in enumerate(['$1 = "00000000000000000000000000000000"', "$3 -= 660"]):
              server.succeed("rm /run/bpf-go")
              server.succeed(f"systemd-run --unit=bpf-parent-{i} -E {env} /run/known-loader/${pkgs.python3.executable} ${bpfParent} {child}")
              retry(lambda _: loads("${pkgs.python3.executable}", "true") == 4 + i, timeout_seconds=30)
              pid = server.succeed(f"systemctl show -p MainPID --value bpf-parent-{i}").strip()
              server.succeed(
                  "cd /var/lib/nixhost-kernel && awk -F '\\037' -v OFS='\\037' -v pid=" + pid
                  + " '$2 == pid { " + edit + "; found = 1 } 1; END { exit !found }' bpf-parents > bpf-parents.new"
                  + " && mv bpf-parents.new bpf-parents"
              )
              server.succeed("touch /run/bpf-go")
              server.wait_until_fails(f"systemctl is-active --quiet bpf-parent-{i}")
              retry(lambda _: loads("bpf-child", "false") == 2 + i, timeout_seconds=30)
          assert value(metrics(), 'nixhost_bpf_loads_total{loader="bpf-child",known="true"}') == 1

      with subtest("root's user manager is a known loader, what it runs and its namesakes aren't"):
          session = "/run/child-loader/session-child"
          server.succeed(f"install -D ${pkgs.python3}/bin/${pkgs.python3.executable} {session}")
          known = loads("systemd", "true")
          server.succeed(
              "journalctl --sync",
              "journalctl -n 1 --show-cursor | sed -n 's/^-- cursor: //p' > /run/before-manager",
              "systemctl start user@0.service",
          )
          manager = server.succeed("systemctl show -p MainPID --value user@0.service").strip()
          server.succeed(
              f"XDG_RUNTIME_DIR=/run/user/0 systemd-run --user --wait -E {env} {session} ${bpfLoad}"
          )
          retry(lambda _: loads("session-child", "false") == 1, timeout_seconds=30)
          # The manager did load, or this shows nothing.
          server.succeed(
              f"journalctl --after-cursor=\"$(cat /run/before-manager)\" _TRANSPORT=audit _PID={manager} -o cat | grep -q 'key=\"bpf\"'"
          )
          assert loads("systemd", "true") > known
          assert loads("systemd", "false") == 0, metrics()
          # Logged in as root and started by PID 1 like the manager, but
          # another program of that name in the store.
          server.succeed(
              f"systemd-run --wait -p User=root -p PAMName=login -E {env} ${namesake}/bin/systemd ${bpfLoad}"
          )
          retry(lambda _: loads("systemd", "false") == 1, timeout_seconds=30)
          assert 'exe="${namesake}/bin/systemd",comm="bpf-marker",auid="0"}' in metrics()

      with subtest("deleting an audit rule or turning auditing off is reported"):
          # The rule check leaves the 2 minutes after a load or activation alone;
          # count from when the rules loaded, which varies with the boot.
          server.wait_until_succeeds(
              "[ $(( $(cut -d. -f1 /proc/uptime) - $(systemctl show -p ActiveEnterTimestampMonotonic --value audit-rules-nixos) / 1000000 )) -ge 125 ]",
              timeout=180,
          )
          server.succeed("touch -h -d '-10 min' /run/current-system")
          out = metrics()
          assert value(out, "nixhost_audit_rules_changed") == 0, out
          assert value(out, "nixhost_audit_rules") == 4, out
          server.succeed("auditctl -d always,exit -F arch=b64 -S bpf -F a0=5 -k bpf")
          out = metrics()
          assert value(out, "nixhost_audit_rules_changed") == 1, out
          assert re.search(r'^nixhost_audit_rules_changed_info\{rule="- -a always,exit -F arch=b64 -S bpf [^"]*key=bpf"\} 1$', out, re.M), out
          # Half of a key's rules gone is its source missing, not a quiet counter.
          assert value(out, 'nixhost_kernel_protection{check="audit_rule:bpf"}') == 0, out
          assert value(out, 'nixhost_kernel_protection{check="audit_rule:modules"}') == 1, out
          server.succeed("auditctl -d always,exit -F arch=b64 -S init_module,finit_module,delete_module -k modules")
          assert value(metrics(), 'nixhost_kernel_protection{check="audit_rule:modules"}') == 0
          server.succeed("auditctl -e 0")
          out = metrics()
          assert value(out, 'nixhost_kernel_protection{check="audit_enabled"}') == 0, out
          # Reloading the rules puts both back.
          server.succeed("systemctl restart audit-rules-nixos.service")
          out = metrics()
          assert value(out, 'nixhost_kernel_protection{check="audit_enabled"}') == 1, out
          for check in ["audit_rule:bpf", "audit_rule:modules", "journald_audit"]:
              assert value(out, f'nixhost_kernel_protection{{check="{check}"}}') == 1, (check, out)
          # So is journald no longer reading the kernel's audit records. Last,
          # as the socket can't be started again by hand.
          server.succeed("systemctl stop systemd-journald-audit.socket")
          assert value(metrics(), 'nixhost_kernel_protection{check="journald_audit"}') == 0
    '';
}
