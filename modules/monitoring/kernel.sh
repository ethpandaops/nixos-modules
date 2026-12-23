# Kernel protections, the audit system and BPF program loads, as
# nixhost_kernel_*, nixhost_audit_* and nixhost_bpf_* textfile metrics.
# SETTINGS (written by kernel.nix) says which protections the configuration
# turns on and which programs may load BPF.
STATE=/var/lib/nixhost-kernel
now=$(date +%s)
current=$(readlink -f /run/current-system)
out=$(mktemp)
trap 'rm -f "$out"' EXIT
mkdir -p "$STATE"

# Protections the configuration turns on, 1 when in force. A kernel parameter
# that the booted system didn't have yet waits for a reboot
# (nixhost_kernel_protection_pending); one it had but the running kernel
# lacks was taken off the command line at boot.
cmdline=" $(cat /proc/cmdline) "
booted_params=" $(cat /run/booted-system/kernel-params 2>/dev/null || true) "
audit_status=""
audit_rules=""
if [ "$(jq -r .audit "$SETTINGS")" = true ]; then
  audit_status=$(auditctl -s 2>/dev/null || true)
  audit_rules=$(auditctl -l 2>/dev/null || true)
fi
{
  echo "# HELP nixhost_kernel_protection Whether a kernel or audit protection the configuration turns on is in force."
  echo "# TYPE nixhost_kernel_protection gauge"
  pending=()
  # Fields are separated by \x1f: IFS would merge empty tab-separated ones.
  while IFS=$'\x1f' read -r check kind arg want; do
    ok=0
    case "$kind" in
    sysctl) [ "$(cat "/proc/sys/$arg" 2>/dev/null)" != "$want" ] || ok=1 ;;
    cmdline)
      if [[ $cmdline == *" $arg "* ]]; then
        ok=1
      elif [[ $booted_params != *" $arg "* ]]; then
        pending+=("$check")
      fi
      ;;
    audit) [ "$(awk '$1 == "enabled" { print $2 }' <<<"$audit_status")" != "$want" ] || ok=1 ;;
    # The key's rules loaded, at least as many as the module's own:
    # auditctl -l ends each with key=<key>. Under a locked rule set, rules
    # that differ from the booted system's wait for a reboot.
    audit-rule)
      [ "$(grep -c -- " key=$arg\$" <<<"$audit_rules" || true)" -lt "$want" ] || ok=1
      if [ "$ok" = 0 ] && [ "$(jq -r .lock "$SETTINGS")" = true ] &&
        ! cmp -s {/run/booted-system,/run/current-system}/etc/systemd/system/audit-rules-nixos.service; then
        pending+=("$check")
      fi
      ;;
    unit) ! systemctl is-active --quiet "$arg" || ok=1 ;;
    firewall)
      ok=1
      if [ "$arg" = nftables ]; then
        nft list table inet nixos-fw >/dev/null 2>&1 || ok=0
      else
        for command in $arg; do
          "$command" -w -C INPUT -j nixos-fw 2>/dev/null || ok=0
        done
      fi
      ;;
    esac
    echo "nixhost_kernel_protection{check=\"$(label "$check")\"} $ok"
  done < <(jq -r '.checks[] | [.check, .kind, .arg, .want] | join("\u001f")' "$SETTINGS")
  echo "# HELP nixhost_kernel_protection_pending A protection that is off only until the next reboot (a kernel parameter the booted system didn't have)."
  echo "# TYPE nixhost_kernel_protection_pending gauge"
  for check in "${pending[@]}"; do
    echo "nixhost_kernel_protection_pending{check=\"$(label "$check")\"} 1"
  done
} >>"$out"

if [ "$(jq -r .audit "$SETTINGS")" = true ]; then
  # The kernel's audit counters: events lost (a full backlog or rate limit,
  # which can hide records) and waiting.
  {
    for field in lost backlog; do
      echo "# HELP nixhost_audit_$field The kernel audit system's $field count (auditctl -s)."
      echo "# TYPE nixhost_audit_$field gauge"
      echo "nixhost_audit_$field $(awk -v f="$field" '$1 == f { print $2 }' <<<"$audit_status" | grep -E '^[0-9]+$' || echo 0)"
    done
  } >>"$out"

  # The loaded audit rules against those loaded when audit-rules-nixos last
  # started: deleting or adding a rule (auditctl -d/-D/-a) is reported line by
  # line until the next activation reloads them. Runs in the 2 minutes after
  # a load or an activation leave the baseline alone.
  unit=audit-rules-nixos.service
  set_up=$(($(systemctl show -p ActiveEnterTimestampMonotonic --value "$unit") / 1000000))
  uptime=$(cut -d. -f1 /proc/uptime)
  activated=$(stat -c %Y /run/current-system)
  if [ "$(systemctl show -p ActiveState --value "$unit")" = active ] &&
    [ $((uptime - set_up)) -ge 120 ] && [ $((now - activated)) -ge 120 ]; then
    key="$current $(systemctl show -p InvocationID --value "$unit")"
    rules=$(auditctl -l 2>/dev/null | grep -v '^No rules$' || true)
    if [ "$(cat "$STATE/audit-rules-key" 2>/dev/null)" != "$key" ]; then
      printf '%s\n' "$rules" >"$STATE/audit-rules"
      printf '%s\n' "$key" >"$STATE/audit-rules-key"
    fi
    mapfile -t changed < <(printf '%s\n' "$rules" |
      diff --unchanged-line-format= --old-line-format='- %L' --new-line-format='+ %L' "$STATE/audit-rules" - || true)
    {
      echo "# HELP nixhost_audit_rules Audit rules loaded in the kernel."
      echo "# TYPE nixhost_audit_rules gauge"
      echo "nixhost_audit_rules $(printf '%s\n' "$rules" | awk NF | wc -l)"
      echo "# HELP nixhost_audit_rules_changed Audit rules added (+) or removed (-) since audit-rules-nixos loaded them."
      echo "# TYPE nixhost_audit_rules_changed gauge"
      echo "nixhost_audit_rules_changed ${#changed[@]}"
      echo "# HELP nixhost_audit_rules_changed_info One series per change, at most $MAX_SERIES."
      echo "# TYPE nixhost_audit_rules_changed_info gauge"
      n=0
      for rule in "${changed[@]}"; do
        n=$((n + 1))
        [ "$n" -le "$MAX_SERIES" ] || break
        echo "nixhost_audit_rules_changed_info{rule=\"$(label "$rule")\"} 1"
      done
    } >>"$out"
  fi

  # From the audit records in the journal since the last run:
  # - BPF program loads (the bpf rule, key "bpf", bpf(BPF_PROG_LOAD)). A load
  #   by systemd (PID 1, for unit IP filters, device and filesystem
  #   restrictions), by the running system's systemd as a logged-in user's
  #   manager (root's tries out which kinds of program the kernel takes when
  #   it starts), by a program named in knownLoaders (an executable in the
  #   Nix store) or by an executable in knownExecutables (an exact path, such
  #   as one inside a container's image) is known. So is a load by an
  #   executable in knownChildExecutables whose parent process (the record's
  #   ppid: its parent at the load, which for an orphan is whatever adopted
  #   it) made a known load as one of its listed parents, in the same boot
  #   and at most CHILD_WINDOW seconds before: PIDs wrap, and the window
  #   limits how long a process that reuses an exited parent's PID passes
  #   for it. Any other load is not.
  # - Kernel modules loaded after boot (KERN_MODULE records, from the modules
  #   rule), counting from nixhost-module-lock-point (multi-user.target
  #   reached and udev settled): what security.lockKernelModules would refuse.
  #   A load is placed by when it started, which is when the lock would
  #   refuse it: the record's own time, stamped as the syscall starts (to the
  #   millisecond), which journald keeps as _SOURCE_REALTIME_TIMESTAMP. The
  #   journal gets the record only once the module's init has returned, and
  #   a driver udev started loading at boot (amdgpu) can return after the
  #   lock point. The lock point is read to the microsecond, so a load in its
  #   own second falls on the right side of it.
  # - Kernel module loads refused with EPERM: under security.lockKernelModules
  #   every load after boot, otherwise a loader without CAP_SYS_MODULE. The
  #   kernel refuses before it names the module, so a refusal leaves no
  #   KERN_MODULE record and prints nothing; it leaves the modules rule's
  #   SYSCALL record (init_module or finit_module, success=no, exit=-1) and,
  #   under the same audit ID, a PROCTITLE record with the loader's command
  #   line. For modprobe and insmod that names what was asked for: for a
  #   module the kernel requests itself (a socket, link type or iptables
  #   match it has no code for), the alias its usermode helper modprobe is
  #   given, such as ipt_recent, which modprobe -R resolves to xt_recent.
  #   systemd-modules-load's refusals aren't counted: it loads the boot list
  #   again when a switch changes it, which under the lock waits for a
  #   reboot that reboot-detect already reports.
  counts_file=$STATE/bpf-loads
  modules_file=$STATE/module-late-loads
  refused_file=$STATE/module-refused-loads
  pending_file=$STATE/module-refused-pending
  cursor_file=$STATE/bpf-cursor
  last_unknown_file=$STATE/bpf-last-unknown
  parents_file=$STATE/bpf-parents
  CHILD_WINDOW=600
  declare -A counts=() known_names=() known_exes=() child_parents=() parent_exes=() parents=() late=() refused=() unmatched=()
  US=$'\x1f'
  # requested_module <command line>: the module a modprobe or insmod command
  # line asks for, an alias resolved as modprobe would; nothing for another
  # program, whose command line doesn't say.
  requested_module() {
    local -a words
    local word name="" next=""
    read -r -a words <<<"$1"
    # A PROCTITLE without a command line, such as a kernel thread's
    # proctitle=(null), which journald leaves out of _CMDLINE.
    [ "${#words[@]}" -gt 0 ] || return 0
    case "${words[0]##*/}" in
    modprobe | insmod) ;;
    *) return 0 ;;
    esac
    for word in "${words[@]:1}"; do
      if [ -n "$next" ]; then
        name=$word
        break
      fi
      case "$word" in
      --) next=1 ;;
      -*) ;;
      *)
        name=$word
        break
        ;;
      esac
    done
    name=${name##*/}
    name=${name%%.ko*}
    [ -n "$name" ] || return 0
    local resolved
    resolved=$(modprobe -R "$name" 2>/dev/null || true)
    resolved=${resolved%%$'\n'*}
    echo "${resolved:-$name}"
  }
  # refuse <module> <loader> <at>: count one refused load. Past MAX_SERIES
  # module and loader pairs, the rest count as "other".
  refuse() {
    local key=${1:-unknown}$US${2:-unknown} count last
    if [ -z "${refused[$key]+set}" ] && [ "${#refused[@]}" -ge "$MAX_SERIES" ]; then
      key=other${US}other
    fi
    IFS=$US read -r count last <<<"${refused[$key]:-0${US}0}"
    [ "$3" -le "$last" ] || last=$3
    refused[$key]=$((count + 1))$US$last
  }
  while read -r name; do
    known_names[$name]=1
  done < <(jq -r '.knownLoaders[]' "$SETTINGS")
  while read -r path; do
    known_exes[$path]=1
  done < <(jq -r '.knownExecutables[]' "$SETTINGS")
  while IFS=$'\x1f' read -r child parent; do
    child_parents["$child"$'\x1f'"$parent"]=1
    parent_exes[$parent]=1
  done < <(jq -r '.knownChildExecutables | to_entries[] | .key as $child | .value[] | [$child, .] | join("\u001f")' "$SETTINGS")
  # Known loads by a listed parent, by boot and PID: its children can come
  # in a later run. A line that isn't one is dropped: the time goes into
  # arithmetic, which would evaluate anything else as an expression.
  if [ -r "$parents_file" ]; then
    while IFS=$'\x1f' read -r parent_boot parent_pid parent_at parent_exe; do
      [[ $parent_pid =~ ^[0-9]+$ && $parent_at =~ ^[0-9]+$ ]] || continue
      parents["$parent_boot $parent_pid"]=$parent_at$'\x1f'$parent_exe
    done <"$parents_file"
  fi
  counts["systemd true"]=${counts["systemd true"]:-0}
  if [ -r "$counts_file" ]; then
    while read -r loader known count; do
      counts["$loader $known"]=$count
    done <"$counts_file"
  fi
  if [ -r "$modules_file" ]; then
    while read -r module count; do
      late[$module]=$count
    done <"$modules_file"
  fi
  # Counts and times go into arithmetic: a line without them is dropped.
  if [ -r "$refused_file" ]; then
    while IFS=$US read -r module loader count last; do
      [[ $count =~ ^[0-9]+$ && $last =~ ^[0-9]+$ ]] || continue
      refused["$module$US$loader"]=$count$US$last
    done <"$refused_file"
  fi
  # Refusals whose PROCTITLE record a later run will read (unmatched).
  if [ -r "$pending_file" ]; then
    while IFS=$US read -r pending_boot pending_id pending_at pending_comm; do
      [[ $pending_at =~ ^[0-9]+$ ]] || continue
      unmatched["$pending_boot $pending_id"]=$pending_at$US$pending_comm
    done <"$pending_file"
  fi
  systemd_exe=$(readlink -f /run/current-system/systemd/lib/systemd/systemd)
  boot_id=$(cat /proc/sys/kernel/random/boot_id)
  lock_point=$(systemctl show -p ActiveEnterTimestamp --value --timestamp=us+utc nixhost-module-lock-point.service)
  lock_point=$([ -z "$lock_point" ] || date -d "$lock_point" +%s%6N)
  if [ -s "$cursor_file" ]; then
    since=(--after-cursor="$(cat "$cursor_file")")
  else
    since=(--boot)
  fi
  cursor=""
  newest=0
  # One line per audit entry: its cursor, its kind (bpf for a successful
  # bpf-key load, module for a module load, refused for a refused one,
  # proctitle for a command line) and the details.
  while IFS=$'\x1f' read -r entry_cursor kind pid exe comm auid at entry_boot module ppid audit_id started cmdline uid; do
    cursor=$entry_cursor
    [ "$at" -le "$newest" ] || newest=$at
    if [ "$kind" = refused ]; then
      [ "${exe##*/}" = systemd-modules-load ] || unmatched["$entry_boot $audit_id"]=$at$US$comm
      continue
    fi
    if [ "$kind" = proctitle ]; then
      [ -n "${unmatched["$entry_boot $audit_id"]+set}" ] || continue
      IFS=$US read -r pending_at pending_comm <<<"${unmatched["$entry_boot $audit_id"]}"
      unset "unmatched[$entry_boot $audit_id]"
      refuse "$(requested_module "$cmdline")" "$pending_comm" "$pending_at"
      continue
    fi
    if [ "$kind" = module ]; then
      # Earlier boots' records (the end of the last one) can't be placed.
      if [ "$entry_boot" = "${boot_id//-/}" ] && [ -n "$lock_point" ] && [ "$started" -gt "$lock_point" ] && [ -n "$module" ]; then
        if [ -z "${late[$module]+set}" ] && [ "${#late[@]}" -ge "$MAX_SERIES" ]; then
          module=other
        fi
        late[$module]=$((${late[$module]:-0} + 1))
      fi
      continue
    fi
    [ "$kind" = bpf ] || continue
    loader=${exe##*/}
    loader=${loader#.}
    loader=${loader%-wrapped}
    known=false
    if [ "$pid" = 1 ]; then
      known=true
      loader=systemd
    elif [ "$exe" = "$systemd_exe" ] && [ "$ppid" = 1 ] && [ "$uid" = "$auid" ]; then
      known=true
    elif [[ $exe == /nix/store/* ]] && [ -n "${known_names[$loader]:-}" ]; then
      known=true
    elif [ -n "${known_exes[$exe]:-}" ]; then
      known=true
    elif [ -n "$ppid" ] && [ -n "${parents["$entry_boot $ppid"]:-}" ]; then
      IFS=$'\x1f' read -r parent_at parent_exe <<<"${parents["$entry_boot $ppid"]}"
      if [ -n "${child_parents["$exe"$'\x1f'"$parent_exe"]:-}" ] && [ $((at - parent_at)) -le "$CHILD_WINDOW" ]; then
        known=true
      fi
    fi
    if [ "$known" = true ] && [ -n "${parent_exes[$exe]:-}" ]; then
      parents["$entry_boot $pid"]=$at$'\x1f'$exe
    fi
    if [ "$known" = false ]; then
      [ -n "$loader" ] || loader=unknown
      [ "$auid" != 4294967295 ] || auid="unset" # no login uid: started by a service
      printf '%s\x1f%s\x1f%s\x1f%s\n' "$at" "$(label "$exe")" "$(label "$comm")" "$auid" >"$last_unknown_file"
      # Past MAX_SERIES unknown loaders, the rest count as "other".
      if [ -z "${counts["$loader false"]+set}" ] &&
        [ "$(printf '%s\n' "${!counts[@]}" | grep -c ' false$')" -ge "$MAX_SERIES" ]; then
        loader=other
      fi
    fi
    counts["$loader $known"]=$((${counts["$loader $known"]:-0} + 1))
  done < <(journalctl --quiet --no-pager --output=json "${since[@]}" _TRANSPORT=audit |
    jq -r 'def unquote: ltrimstr("\"") | rtrimstr("\"");
      # journalctl writes a field with unprintable bytes as an array of
      # them. One line per entry whatever the fields hold: an error here
      # would stop every later run at the same entry.
      def str: (if type == "array" then implode elif type == "string" then . else tostring end)
        | gsub("[[:cntrl:]]"; " ");
      (._AUDIT_FIELD_KEY // "" | str | unquote) as $key
      # A refused load: init_module or finit_module, from the rule with key
      # modules, returning -1 (EPERM). delete_module, which that rule also
      # records, is 176 on x86_64 and 106 on aarch64.
      | (if $key == "bpf" and ._AUDIT_FIELD_SUCCESS == "yes" then "bpf"
       elif ._AUDIT_TYPE_NAME == "KERN_MODULE" then "module"
       elif $key == "modules" and ._AUDIT_FIELD_SUCCESS == "no" and ._AUDIT_FIELD_EXIT == "-1"
         and ((._AUDIT_FIELD_ARCH // "" | str) + " " + (._AUDIT_FIELD_SYSCALL // "" | str) | IN("c000003e 176", "c00000b7 106") | not) then "refused"
       elif ._AUDIT_TYPE_NAME == "PROCTITLE" then "proctitle" else "" end) as $kind
      | [.__CURSOR, $kind,
      ._PID // "", ._EXE // "", ._COMM // "", ._AUDIT_LOGINUID // "unset",
      ((.__REALTIME_TIMESTAMP | tonumber) / 1000000 | floor | tostring),
      ._BOOT_ID // "", (if $kind == "module" then ._AUDIT_FIELD_NAME // "" else "" end),
      ._PPID // "", ._AUDIT_ID // "",
      # When a module load started, in microseconds: the receive time only
      # for a record without its own.
      (if $kind == "module" then ._SOURCE_REALTIME_TIMESTAMP // .__REALTIME_TIMESTAMP else "" end),
      (if $kind == "proctitle" then ._CMDLINE // "" else "" end),
      ._UID // ""]
      | map(str) | .[8] |= unquote | join("\u001f")')
  for entry in "${!counts[@]}"; do
    echo "$entry ${counts[$entry]}"
  done | sort >"$counts_file.tmp"
  mv -f "$counts_file.tmp" "$counts_file"
  # Dropped: entries more than twice the window before the newest record
  # read, which no child read later can need (later records come after it,
  # give or take a few out of order). Not counted back from now: runs can
  # be far apart, and a child read late can still be inside its window.
  for entry in "${!parents[@]}"; do
    IFS=$'\x1f' read -r parent_at parent_exe <<<"${parents[$entry]}"
    [ "$parent_at" -lt $((newest - 2 * CHILD_WINDOW)) ] ||
      printf '%s\x1f%s\x1f%s\x1f%s\n' "${entry% *}" "${entry#* }" "$parent_at" "$parent_exe"
  done >"$parents_file.tmp"
  mv -f "$parents_file.tmp" "$parents_file"
  for module in "${!late[@]}"; do
    echo "$module ${late[$module]}"
  done | sort >"$modules_file.tmp"
  mv -f "$modules_file.tmp" "$modules_file"
  # A refusal whose PROCTITLE record hasn't come yet waits for the next run;
  # one that never came within 10 minutes of the newest record read still
  # counts, for an unknown module.
  for entry in "${!unmatched[@]}"; do
    IFS=$US read -r pending_at pending_comm <<<"${unmatched[$entry]}"
    if [ "$pending_at" -lt $((newest - 600)) ]; then
      refuse unknown "$pending_comm" "$pending_at"
    else
      printf '%s\x1f%s\x1f%s\x1f%s\n' "${entry% *}" "${entry#* }" "$pending_at" "$pending_comm"
    fi
  done >"$pending_file.tmp"
  mv -f "$pending_file.tmp" "$pending_file"
  for entry in "${!refused[@]}"; do
    printf '%s\x1f%s\n' "$entry" "${refused[$entry]}"
  done | sort >"$refused_file.tmp"
  mv -f "$refused_file.tmp" "$refused_file"
  [ -z "$cursor" ] || echo "$cursor" >"$cursor_file"
  {
    echo "# HELP nixhost_bpf_loads_total BPF programs loaded, by loading program and whether it is a known loader."
    echo "# TYPE nixhost_bpf_loads_total counter"
    while read -r loader known count; do
      echo "nixhost_bpf_loads_total{loader=\"$(label "$loader")\",known=\"$known\"} $count"
    done <"$counts_file"
    if [ -s "$last_unknown_file" ]; then
      IFS=$'\x1f' read -r at exe comm auid <"$last_unknown_file"
      echo "# HELP nixhost_bpf_last_unknown_load_timestamp_seconds The last BPF load by a program that isn't a known loader."
      echo "# TYPE nixhost_bpf_last_unknown_load_timestamp_seconds gauge"
      echo "nixhost_bpf_last_unknown_load_timestamp_seconds{exe=\"$exe\",comm=\"$comm\",auid=\"$auid\"} $at"
    fi
    echo "# HELP nixhost_kernel_module_late_modules Kernel modules loaded after boot (after multi-user.target and udev settled): what security.lockKernelModules would refuse. Add each to boot.kernelModules (ethpandaops.kernelModules.allowlist) before locking."
    echo "# TYPE nixhost_kernel_module_late_modules gauge"
    echo "nixhost_kernel_module_late_modules ${#late[@]}"
    echo "# HELP nixhost_kernel_module_late_loads_total Loads of each kernel module after boot, at most $MAX_SERIES modules."
    echo "# TYPE nixhost_kernel_module_late_loads_total counter"
    while read -r module count; do
      echo "nixhost_kernel_module_late_loads_total{module=\"$(label "$module")\"} $count"
    done <"$modules_file"
    echo "# HELP nixhost_kernel_module_refused_loads_total Kernel module loads refused with EPERM (under security.lockKernelModules, every load after boot), by the module asked for (unknown when the loader isn't modprobe or insmod) and the program that asked (modprobe for the kernel's own requests), at most $MAX_SERIES series. Add the module to boot.kernelModules (ethpandaops.kernelModules.allowlist); it loads at the next boot."
    echo "# TYPE nixhost_kernel_module_refused_loads_total counter"
    while IFS=$US read -r module loader count last; do
      echo "nixhost_kernel_module_refused_loads_total{module=\"$(label "$module")\",loader=\"$(label "$loader")\"} $count"
    done <"$refused_file"
    echo "# HELP nixhost_kernel_module_refused_load_last_timestamp_seconds When each module and loader's last load was refused."
    echo "# TYPE nixhost_kernel_module_refused_load_last_timestamp_seconds gauge"
    while IFS=$US read -r module loader count last; do
      echo "nixhost_kernel_module_refused_load_last_timestamp_seconds{module=\"$(label "$module")\",loader=\"$(label "$loader")\"} $last"
    done <"$refused_file"
  } >>"$out"
fi

{
  echo "# HELP nixhost_kernel_last_run_timestamp_seconds When the kernel and audit check last finished."
  echo "# TYPE nixhost_kernel_last_run_timestamp_seconds gauge"
  echo "nixhost_kernel_last_run_timestamp_seconds $now"
} >>"$out"
write_metrics nixhost_kernel <"$out"
