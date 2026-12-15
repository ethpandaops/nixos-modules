# The Node reporter's alarms (modules/rollout/node-alarms.sh) over made-up
# textfile metrics, /proc files and stubbed systemctl, df and
# systemd-detect-virt, with every source on. smart.prom comes from smart.jq,
# so a drive smartctl can't read is checked end to end. No VM.
{ pkgs }:
let
  settings = pkgs.writeText "alarms.json" (
    builtins.toJSON {
      sources = {
        drift = {
          file = "nixhost_drift";
          kinds = [ "drift" ];
          maxAge = 1500;
        };
        ssh = {
          file = "nixhost_ssh";
          kinds = [ "ssh-unknown-key" ];
          maxAge = 300;
        };
        kernel = {
          file = "nixhost_kernel";
          kinds = [
            "kernel"
            "bpf-unknown-loader"
            "audit-lost"
          ];
          maxAge = 300;
        };
        smart = {
          file = "smart";
          kinds = [ "smart" ];
          maxAge = 3000;
          bareMetal = true;
        };
        logs = {
          file = "nixhost_logs";
          kinds = [ "logs-not-shipping" ];
          maxAge = 300;
        };
        remoteWrite = {
          file = "nixhost_remote_write";
          kinds = [ "remote-write-not-shipping" ];
          maxAge = 300;
        };
        banlist = {
          file = "nixhost_banlist";
          kinds = [ "banlist-not-ready" ];
          maxAge = 300;
        };
      };
      auditd = true;
    }
  );
in
pkgs.runCommand "node-alarms"
  {
    nativeBuildInputs = with pkgs; [
      coreutils
      gawk
      gnugrep
      jq
    ];
  }
  ''
    set -euo pipefail
    mkdir bin
    cat >bin/systemd-detect-virt <<'EOF'
    #!${pkgs.runtimeShell}
    [ "''${VIRT:-none}" != none ]
    EOF
    cat >bin/systemctl <<'EOF'
    #!${pkgs.runtimeShell}
    case "$1" in
      is-active) [ "''${AUDITD:-active}" = active ] ;;
      list-units) [ -z "''${UNITS_FAIL:-}" ] && cat "$TMPDIR/units" ;;
    esac
    EOF
    cat >bin/df <<'EOF'
    #!${pkgs.runtimeShell}
    [ -z "''${DF_FAIL:-}" ] && cat "$TMPDIR/df"
    EOF
    chmod +x bin/*
    export PATH=$PWD/bin:$PATH

    METRICS_DIR=$TMPDIR/metrics
    ALARMS=${settings}
    MDSTAT=$TMPDIR/mdstat
    PROC_UPTIME=$TMPDIR/uptime
    PROC_STAT=$TMPDIR/stat
    AUDIT_LOST=$TMPDIR/audit-lost
    boot_id=boot-1
    source ${../modules/rollout/node-alarms.sh}

    now=$(date +%s)

    # host <uptime>: a clean host, booted <uptime> seconds before now, every
    # file just written.
    host() {
      rm -rf "$METRICS_DIR" "$MDSTAT" "$AUDIT_LOST"
      mkdir -p "$METRICS_DIR"
      echo "$1.25 100.00" >"$PROC_UPTIME"
      printf 'cpu 1 2 3\nbtime %s\n' "$((now - $1))" >"$PROC_STAT"
      printf 'nixhost_drift_unexpected_users 0\nnixhost_drift_last_run_timestamp_seconds %s\n' "$now" >"$METRICS_DIR/nixhost_drift.prom"
      echo "nixhost_ssh_logins_last_run_timestamp_seconds $now" >"$METRICS_DIR/nixhost_ssh.prom"
      printf 'nixhost_kernel_protection{check="lockdown"} 1\nnixhost_audit_rules_changed 0\nnixhost_audit_lost 0\n' >"$METRICS_DIR/nixhost_kernel.prom"
      echo '{"smartctl":{},"serial_number":"OK1","smart_status":{"passed":true}}' |
        jq -r --arg d sda --arg t sat --arg s "" --argjson accepted '[]' -f ${../modules/monitoring/smart.jq} >"$METRICS_DIR/smart.prom"
      printf 'nixhost_logs_up{target="main"} 1\nnixhost_logs_up{target="backup"} 1\n' >"$METRICS_DIR/nixhost_logs.prom"
      printf 'nixhost_remote_write_up{target="main"} 1\nnixhost_remote_write_up{target="spare"} 1\n' >"$METRICS_DIR/nixhost_remote_write.prom"
      echo "nixhost_banlist_ready 1" >"$METRICS_DIR/nixhost_banlist.prom"
      printf 'Personalities : [raid1]\nmd0 : active raid1 nvme0n1p2[0] nvme1n1p2[1]\n      1046528 blocks [2/2] [UU]\n' >"$MDSTAT"
      printf 'Use%% Mounted on\n 41%% /\n 41%% /\n  9%% /boot\n' >"$TMPDIR/df"
      : >"$TMPDIR/units"
      touch -d "@$now" "$METRICS_DIR"/*.prom
      unset VIRT AUDITD UNITS_FAIL DF_FAIL
    }

    failed=0
    # expect <name> <now> <alarm>...: alarms at <now> are exactly these.
    expect() {
      local name=$1 at=$2 got want
      shift 2
      got=$(alarms "$at" | sort)
      want=$(printf '%s\n' "$@" | sed '/^$/d' | sort)
      if [ "$got" != "$want" ]; then
        printf 'FAIL %s\n  want: %s\n  got:  %s\n' "$name" "$(echo $want)" "$(echo $got)"
        failed=1
      fi
    }

    host 7200
    expect "a clean host has none" "$now"

    host 7200
    cat >"$METRICS_DIR/nixhost_drift.prom" <<EOF
    nixhost_drift_unexpected_users 2
    nixhost_drift_uid0_users 0
    nixhost_drift_a_new_check 1
    nixhost_drift_etc_modified_files_info{path="/etc/x"} 1
    nixhost_drift_last_run_timestamp_seconds $now
    EOF
    echo "nixhost_ssh_last_unknown_login_timestamp_seconds{user=\"root\",method=\"publickey\"} $((now - 60))" >>"$METRICS_DIR/nixhost_ssh.prom"
    cat >"$METRICS_DIR/nixhost_kernel.prom" <<EOF
    nixhost_kernel_protection{check="lockdown"} 0
    nixhost_kernel_protection{check="modules_locked"} 0
    nixhost_kernel_protection_pending{check="modules_locked"} 1
    nixhost_kernel_protection{check="kptr_restrict"} 1
    nixhost_audit_rules_changed 1
    nixhost_bpf_last_unknown_load_timestamp_seconds{exe="/tmp/x"} $((now - 100))
    EOF
    {
      # Unreadable and accepted by the serial sysfs has; unreadable and not
      # accepted; failing and accepted; failing.
      echo '{}' | jq -r --arg d nvme0 --arg t nvme --arg s ACCEPTED1 --argjson accepted '["ACCEPTED1","ACCEPTED2"]' -f ${../modules/monitoring/smart.jq}
      echo '{}' | jq -r --arg d nvme1 --arg t nvme --arg s OTHER --argjson accepted '["ACCEPTED1","ACCEPTED2"]' -f ${../modules/monitoring/smart.jq}
      echo '{"smartctl":{},"serial_number":"ACCEPTED2","smart_status":{"passed":false}}' |
        jq -r --arg d sdc --arg t sat --arg s "" --argjson accepted '["ACCEPTED1","ACCEPTED2"]' -f ${../modules/monitoring/smart.jq}
      echo '{"smartctl":{},"serial_number":"BAD","smart_status":{"passed":false}}' |
        jq -r --arg d sdd --arg t sat --arg s "" --argjson accepted '["ACCEPTED1","ACCEPTED2"]' -f ${../modules/monitoring/smart.jq}
    } >"$METRICS_DIR/smart.prom"
    printf 'nixhost_logs_up{target="main"} 1\nnixhost_logs_up{target="backup"} 0\n' >"$METRICS_DIR/nixhost_logs.prom"
    printf 'nixhost_remote_write_up{target="main"} 0\nnixhost_remote_write_up{target="spare"} 1\n' >"$METRICS_DIR/nixhost_remote_write.prom"
    echo "nixhost_banlist_ready 0" >"$METRICS_DIR/nixhost_banlist.prom"
    printf 'md0 : active raid1 a[0]\n      1 blocks [2/1] [U_]\nmd1 : active raid1 b[0] c[1]\n      1 blocks [2/2] [UU]\n' >"$MDSTAT"
    printf 'Use%% Mounted on\n 98%% /\n 98%% /\n 97%% /srv/my disk\n  -  /proc\n' >"$TMPDIR/df"
    echo "foo.service loaded failed failed Foo" >"$TMPDIR/units"
    touch -d "@$now" "$METRICS_DIR"/*.prom
    export AUDITD=inactive
    expect "every kind" "$now" drift:unexpected_users drift:a_new_check ssh-unknown-key \
      kernel:lockdown kernel:audit_rules bpf-unknown-loader kernel:auditd smart:nvme1 smart:sdd \
      raid-degraded:md0 "disk-full:/" "disk-full:/srv/my disk" failed-unit:foo.service \
      logs-not-shipping:backup remote-write-not-shipping:main banlist-not-ready
    expect "30 min on: logins and BPF loads gone, files stale" "$((now + 1800))" \
      drift:{unexpected_users,a_new_check} kernel:{lockdown,audit_rules,auditd,stale} \
      bpf-unknown-loader:stale audit-lost:stale smart:{nvme1,sdd} raid-degraded:md0 \
      "disk-full:/" "disk-full:/srv/my disk" failed-unit:foo.service drift:stale \
      ssh-unknown-key:stale logs-not-shipping:{backup,stale} remote-write-not-shipping:{main,stale} \
      banlist-not-ready{,:stale}

    # Booted 10 minutes ago: smart's file is from before the boot, drift's
    # is past its age, kernel's is missing.
    host 600
    touch -d "@$((now - 1600))" "$METRICS_DIR/nixhost_drift.prom"
    touch -d "@$((now - 610))" "$METRICS_DIR/smart.prom"
    rm "$METRICS_DIR/nixhost_kernel.prom"
    expect "missing, stale and before this boot" "$now" drift:stale smart:stale kernel:stale \
      bpf-unknown-loader:stale audit-lost:stale
    export VIRT=kvm
    expect "smart counts on bare metal only" "$now" drift:stale kernel:stale \
      bpf-unknown-loader:stale audit-lost:stale

    host 7200
    touch -d "@$((now - 360))" "$METRICS_DIR/nixhost_remote_write.prom"
    expect "metrics: a writer that stopped, every target up when it did, is stale" "$now" \
      remote-write-not-shipping:stale

    host 7200
    echo "nixhost_logs_up 1" >"$METRICS_DIR/nixhost_logs.prom"
    expect "logs: a file from before targets that says up" "$now"
    : >"$METRICS_DIR/nixhost_logs.prom"
    : >"$METRICS_DIR/nixhost_remote_write.prom"
    expect "logs, metrics: a file that says nothing" "$now" logs-not-shipping remote-write-not-shipping

    host 7200
    rm "$MDSTAT"
    export DF_FAIL=1 UNITS_FAIL=1
    expect "a check that fails is an alarm, no mdstat isn't" "$now" disk-full:check-failed failed-unit:check-failed

    # Lost audit records: the first read in a boot (maybe the last boot's
    # file) and rises in its first 30 minutes are the baseline; a later rise
    # counts for 30 minutes.
    lost() {
      echo "$1.00 1.00" >"$PROC_UPTIME"
      printf 'nixhost_kernel_protection{check="lockdown"} 1\nnixhost_audit_lost %s\n' "$2" >"$METRICS_DIR/nixhost_kernel.prom"
      touch -d "@$3" "$METRICS_DIR"/*.prom
    }
    host 60
    echo "boot-0 0 0" >"$AUDIT_LOST"
    lost 60 37 "$now"
    expect "audit-lost: the last boot's count" "$now"
    lost 1700 40 "$now"
    expect "audit-lost: a rise in the first 30 min" "$now"
    lost 1900 40 "$now"
    expect "audit-lost: no rise" "$now"
    lost 1960 41 "$now"
    expect "audit-lost: a rise later" "$now" audit-lost
    lost 3700 41 "$((now + 1740))"
    expect "audit-lost: 29 min on" "$((now + 1740))" audit-lost
    lost 3800 41 "$((now + 1860))"
    expect "audit-lost: 31 min on" "$((now + 1860))"

    [ "$failed" = 0 ]
    touch $out
  ''
