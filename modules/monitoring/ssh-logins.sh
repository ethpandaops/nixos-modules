# Count successful SSH logins from the journal, by user and by whether the key
# is one the running configuration pins for that user (the store copy of
# /etc/ssh/authorized_keys.d, not the live one, which root can edit), or a
# certificate from a user CA its sshd_config trusts. sshd accepts only those
# here, so an unknown key means a live file or sshd's configuration was
# changed. Also the last login per user on a console (a tty, a serial line or
# a provider's console page), which sshd never sees. Only root's lines count:
# anyone can log a line as sshd or login with logger.
now=$(date +%s)
current=$(readlink -f /run/current-system)
keys_dir=$current/etc/ssh/authorized_keys.d
counts_file=$STATE/ssh-logins
cursor_file=$STATE/ssh-cursor
last_unknown_file=$STATE/ssh-last-unknown
console_file=$STATE/console-logins

declare -A known=() known_ca=() counts=() console=()
for file in "$keys_dir"/*; do
  [ -f "$file" ] || continue
  user=${file##*/}
  # <user>.mode, .uid and .gid tell activation how to copy <user>'s file.
  case "$user" in *.mode | *.uid | *.gid) continue ;; esac
  counts["$user known"]=0
  counts["$user unknown"]=0
  while read -r _ fingerprint _; do
    known["$user $fingerprint"]=1
  done < <(ssh-keygen -l -f "$file" 2>/dev/null || true)
done

while read -r option files; do
  [ "${option,,}" = trustedusercakeys ] || continue
  for file in $files; do
    case "$file" in /etc/*) file=$current$file ;; esac
    while read -r _ fingerprint _; do
      known_ca["$fingerprint"]=1
    done < <(ssh-keygen -l -f "$file" 2>/dev/null || true)
  done
done <"$current/etc/ssh/sshd_config"

if [ -r "$counts_file" ]; then
  while read -r user key count; do
    # A 0 is only a seed; seed only users who have a key file now.
    [ "$count" != 0 ] || [ -n "${counts["$user $key"]+set}" ] || continue
    counts["$user $key"]=$count
  done <"$counts_file"
fi

if [ -r "$console_file" ]; then
  while read -r user at; do
    console[$user]=$at
  done <"$console_file"
fi

if [ -s "$cursor_file" ]; then
  since=(--after-cursor="$(cat "$cursor_file")")
else
  since=(--boot)
fi
# Accepted publickey for alice from 192.0.2.1 port 51234 ssh2: ED25519 SHA256:...
# and for a certificate, whose key ID can hold spaces:
# ... ssh2: ED25519-CERT SHA256:... ID alice@laptop (serial 1) CA ECDSA SHA256:...
accepted='^Accepted ([^ ]+) for ([^ ]+) from ([^ ]+) port [0-9]+ [^ :]+(: ([^ ]+) (SHA256:[^ ]+))?'
certificate='-CERT SHA256:[^ ]+ ID .* CA [^ ]+ (SHA256:[^ ]+)$'
console_opened='^pam_unix\(login:session\): session opened for user ([^ (]+)'
cursor=""
while IFS= read -r line; do
  if [[ $line == "-- cursor: "* ]]; then
    cursor=${line#-- cursor: }
    continue
  fi
  message=${line#*]: }
  if [[ $message =~ $console_opened ]]; then
    console[${BASH_REMATCH[1]}]=${line%%.*}
    continue
  fi
  [[ $message =~ $accepted ]] || continue
  method=${BASH_REMATCH[1]} user=${BASH_REMATCH[2]} from=${BASH_REMATCH[3]} fingerprint=${BASH_REMATCH[6]}
  key=unknown
  if [ "$method" = publickey ] && [ -n "${known["$user $fingerprint"]:-}" ]; then
    key=known
  elif [ "$method" = publickey ] && [[ $message =~ $certificate ]] && [ -n "${known_ca["${BASH_REMATCH[1]}"]:-}" ]; then
    key=known
  fi
  counts["$user $key"]=$((${counts["$user $key"]:-0} + 1))
  if [ "$key" = unknown ]; then
    printf '%s %s %s %s %s\n' "${line%%.*}" "$user" "$method" "${fingerprint:-none}" "$from" >"$last_unknown_file"
  fi
done < <(journalctl --quiet --no-pager --output=short-unix --show-cursor "${since[@]}" \
  --identifier=sshd --identifier=sshd-session --identifier=sshd-auth --identifier=login _UID=0)

for entry in "${!counts[@]}"; do
  echo "$entry ${counts[$entry]}"
done | sort >"$counts_file.tmp"
mv -f "$counts_file.tmp" "$counts_file"
for user in "${!console[@]}"; do
  echo "$user ${console[$user]}"
done | sort >"$console_file.tmp"
mv -f "$console_file.tmp" "$console_file"
[ -z "$cursor" ] || echo "$cursor" >"$cursor_file"

{
  echo "# HELP nixhost_ssh_logins_total Successful SSH logins by user, and whether the configuration pins the key for that user or trusts the CA that signed it."
  echo "# TYPE nixhost_ssh_logins_total counter"
  while read -r user key count; do
    echo "nixhost_ssh_logins_total{user=\"$(label "$user")\",key=\"$key\"} $count"
  done <"$counts_file"
  if [ -s "$last_unknown_file" ]; then
    read -r at user method fingerprint from <"$last_unknown_file"
    echo "# HELP nixhost_ssh_last_unknown_login_timestamp_seconds The last login with a key the configuration neither pins for that user nor trusts a CA for."
    echo "# TYPE nixhost_ssh_last_unknown_login_timestamp_seconds gauge"
    echo "nixhost_ssh_last_unknown_login_timestamp_seconds{user=\"$(label "$user")\",method=\"$(label "$method")\",fingerprint=\"$(label "$fingerprint")\",from=\"$(label "$from")\"} $at"
  fi
  if [ -s "$console_file" ]; then
    echo "# HELP nixhost_console_last_login_timestamp_seconds The last login on a console, by user."
    echo "# TYPE nixhost_console_last_login_timestamp_seconds gauge"
    while read -r user at; do
      echo "nixhost_console_last_login_timestamp_seconds{user=\"$(label "$user")\"} $at"
    done <"$console_file"
  fi
  echo "# HELP nixhost_ssh_logins_last_run_timestamp_seconds When the SSH login count last ran."
  echo "# TYPE nixhost_ssh_logins_last_run_timestamp_seconds gauge"
  echo "nixhost_ssh_logins_last_run_timestamp_seconds $now"
} | write_metrics nixhost_ssh
