# Kernel tampering metrics on a booted, hardened server with audit=1: every
# protection the configuration turns on reads as in force; a command-line
# protection the running kernel lacks is tampering, or pending when the
# booted system never had it; a firewall whose rules a failed reload took
# out is reported; deleting an audit rule or turning auditing off is
# reported; systemd's BPF loads are known and another program's aren't; an
# executable known only as a known loader's child is known only then. All of
# it without log shipping: the audit rules and auditd are the kernel
# metrics' own, and a rule key gone is reported as its source missing.
{ self, pkgs, ... }:
let
  # bpf(BPF_PROG_LOAD) of a two-instruction socket filter, as in the logs test.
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
  # Loads like bpf-load.py, waits for /run/bpf-go, then runs its arguments as a child.
  bpfParent = pkgs.writeText "bpf-parent.py" ''
    import os, runpy, subprocess, sys, time

    runpy.run_path("${bpfLoad}")
    while not os.path.exists("/run/bpf-go"):
        time.sleep(0.1)
    subprocess.run(sys.argv[1:], check=True)
  '';
in
{
  name = "kernel";

  nodes.server = {
    imports = [
      self.nixosModules.base
      self.nixosModules.monitoring
    ];
    ethpandaops.monitoring.tailscale.enable = false;
    ethpandaops.host.environment = "test";
    security.lockKernelModules = true;
    # A loader outside the Nix store, as in a container's image, and a tool
    # known only when that loader runs it.
    ethpandaops.monitoring.kernel.bpf = {
      knownExecutables = [ "/run/known-loader/${pkgs.python3.executable}" ];
      knownChildExecutables."/run/child-loader/bpf-child" = [
        "/run/known-loader/${pkgs.python3.executable}"
      ];
    };
  };

  testScript = ''
    import re

    def metrics():
        server.succeed("systemctl start nixhost-kernel.service")
        return server.succeed("cat /var/lib/node-exporter/nixhost_kernel.prom")

    def value(text, series):
        m = re.search("^" + re.escape(series) + r" (\S+)$", text, re.M)
        assert m, f"{series} missing from:\n{text}"
        return float(m.group(1))

    protections = [
        "modules_disabled", "kexec_load_disabled", "cmdline:nohibernate", "firewall", "cmdline:audit=1", "audit_enabled",
        "audit_rule:modules", "audit_rule:bpf", "journald_audit",
    ]

    server.wait_for_unit("multi-user.target")
    server.wait_for_unit("audit-rules-nixos.service")
    server.wait_until_succeeds("[ $(cat /proc/sys/kernel/modules_disabled) = 1 ]")
    server.succeed("systemctl stop nixhost-kernel.timer")

    with subtest("every protection the configuration turns on is in force"):
        out = metrics()
        for check in protections:
            assert value(out, f'nixhost_kernel_protection{{check="{check}"}}') == 1, (check, out)
        assert "nixhost_kernel_protection_pending{" not in out, out
        # monitoring.kernel raises the audit backlog from NixOS's 1024.
        server.succeed("grep -q 'audit_backlog_limit=8192' /proc/cmdline")
        server.succeed("auditctl -s | grep -qx 'backlog_limit 8192'")

    with subtest("the audit source is the kernel metrics' own, without log shipping"):
        server.fail("systemctl cat fluent-bit.service")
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
