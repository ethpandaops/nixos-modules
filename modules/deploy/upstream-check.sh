# Is the remote branch ahead of what comin last deployed, and since when?
# With a source branch (such as master), is it ahead of the deploy branch?
# Also reports how old the running nixpkgs and nixos-modules are.
now=$(date +%s)
deployed=""
deployed_at=0
deployed_system=""
if [ -r "$STATE_DIR/deployed.json" ]; then
  deployed=$(jq -r .sha "$STATE_DIR/deployed.json")
  deployed_at=$(jq -r .at "$STATE_DIR/deployed.json")
  deployed_system=$(jq -r '.system // ""' "$STATE_DIR/deployed.json")
fi

branch=$(setting .branch)
source=$(setting .sourceBranch)
source_mode=$(setting .sourceMode)
check_ok=0
ahead=0
since_file=$STATE_DIR/upstream-ahead-since
source_since_file=$STATE_DIR/source-ahead-since
refs=$(git_remote "refs/heads/$branch" ${source:+"refs/heads/$source"}) || refs=""
upstream=$(awk -v ref="refs/heads/$branch" '$2 == ref { print $1 }' <<<"$refs")
source_head=""
[ -z "$source" ] || source_head=$(awk -v ref="refs/heads/$source" '$2 == ref { print $1 }' <<<"$refs")
if [ -n "$upstream" ]; then
  check_ok=1
  if [ "$upstream" != "$deployed" ]; then
    ahead=1
    [ -s "$since_file" ] || echo "$now" >"$since_file"
  else
    rm -f "$since_file"
  fi
else
  echo "could not read the remote branch"
fi

# The source branch differing from the deploy branch: commits that never
# reached it. Right after a push it differs for as long as CI takes.
source_ahead=""
if [ -n "$upstream" ] && [ -n "$source_head" ]; then
  if [ "$source_head" != "$upstream" ]; then
    source_ahead=1
    [ -s "$source_since_file" ] || echo "$now" >"$source_since_file"
  else
    source_ahead=0
    rm -f "$source_since_file"
  fi
fi

# A tip comin won't deploy for its signature. With allowedSignersFile or
# gpgPublicKeyFiles set, comin skips a commit no listed key signed and keeps
# running what it has, saying so only in its own journal at info level. So
# read comin's own verdict (comin status) and say it where people look: a
# metric, and a notice to the admins once per tip, again each day it stays.
signed=$(setting .signed)
signature_ok=""
unsigned=""
unsigned_file=$STATE_DIR/unsigned-tip
if [ -n "$signed" ]; then
  signature_ok=0
  # comin's verdict is about the branch's tip only when its last pass chose
  # that commit: the remote it came from fetched, and the branch it came from
  # was read at that commit. Before comin's first fetch there's no commit,
  # and after a failed one comin checks no commit at all and calls the last
  # one it chose unsigned. Either way, whether the tip is signed is unknown.
  # shellcheck disable=SC2016 # jq's $s
  current='. as $s
    | ($s.selected_commit_id // "") as $tip
    | [.remotes[]?
        | select(.name == $s.selected_remote_name and (.fetch_error_msg // "") == "")
        | (.main, .testing)
        | objects
        | select(.name == $s.selected_branch_name and (.error_msg // "") == "" and .commit_id == $tip)]
    | if $tip != "" and length > 0 then $tip else "" end'
  tip=""
  if status=$(timeout 30 comin status --json --unix-socket-path "$(setting .cominSocket)" 2>/dev/null) &&
    repo=$(jq -ce '.fetcher.git_repository_status | objects' <<<"$status" 2>/dev/null); then
    tip=$(jq -r "$current" <<<"$repo") || tip=""
    [ -n "$tip" ] || echo "comin's last fetch didn't choose the branch's tip, so whether it's signed is unknown"
  else
    echo "could not read comin's status, so whether the tip is signed is unknown"
  fi
  if [ -n "$tip" ]; then
    signature_ok=1
    if [ "$(jq -r '.selected_commit_should_be_signed' <<<"$repo")" = true ] &&
      [ "$(jq -r '.selected_commit_signed' <<<"$repo")" != true ]; then
      unsigned=1
      tip_branch=$(jq -r '.selected_branch_name // ""' <<<"$repo")
      tip_msg=$(jq -r '.selected_commit_msg // "" | split("\n")[0] | .[0:100]' <<<"$repo")
      # unsigned-tip: "<tip> <when last noticed>", then since when.
      noted_tip="" noted_at=0 since=$now
      if [ -r "$unsigned_file" ]; then
        read -r noted_tip noted_at <"$unsigned_file" || true
        [ "$noted_tip" = "$tip" ] && since=$(sed -n 2p "$unsigned_file") || noted_at=0
      fi
      [[ $noted_at =~ ^[0-9]+$ ]] || noted_at=0
      [[ $since =~ ^[0-9]+$ ]] || since=$now
      if [ $((now - noted_at)) -ge 86400 ]; then
        # The commit comin last deployed is what the host runs only while its
        # system is still the current one: a health-check rollback, or a
        # reboot out of a test deploy, leaves deployed.json behind, and a
        # deploy with boot runs only after the next reboot.
        if [ -z "$deployed" ]; then
          running="what it runs now"
        elif [ "$deployed_system" = "$(readlink -f /run/current-system)" ]; then
          running=${deployed:0:12}
        else
          running="its current system, which isn't that of ${deployed:0:12}, the commit it last deployed (which runs from the next boot, or a rollback or a switch came since)"
        fi
        notify_admins warning "Deploy tip isn't signed" \
          "${tip_branch:-the deploy branch} is at ${tip:0:12} (\"$tip_msg\"), which no key this host takes (its allowed signers or GPG keys) signed, so comin won't deploy it: the host keeps running $running. A listed signer deploys it by pushing a commit they signed on top (git commit --allow-empty -S)."
        noted_at=$now
      fi
      printf '%s %s\n%s\n' "$tip" "$noted_at" "$since" >"$unsigned_file.new" && mv "$unsigned_file.new" "$unsigned_file"
    else
      unsigned=0
      rm -f "$unsigned_file"
    fi
  fi
fi

{
  echo "# HELP nixhost_deploy_upstream_check_ok Whether the last read of the remote branch worked."
  echo "# TYPE nixhost_deploy_upstream_check_ok gauge"
  echo "nixhost_deploy_upstream_check_ok $check_ok"
  echo "# HELP nixhost_deploy_upstream_ahead Whether the remote branch differs from the deployed commit."
  echo "# TYPE nixhost_deploy_upstream_ahead gauge"
  echo "nixhost_deploy_upstream_ahead $ahead"
  if [ -s "$since_file" ]; then
    echo "# HELP nixhost_deploy_upstream_ahead_since_timestamp_seconds Since when the remote branch has been ahead."
    echo "# TYPE nixhost_deploy_upstream_ahead_since_timestamp_seconds gauge"
    echo "nixhost_deploy_upstream_ahead_since_timestamp_seconds $(cat "$since_file")"
  fi
  if [ -n "$source" ] && [ -n "$source_mode" ]; then
    echo "# HELP nixhost_deploy_source_mode How the deploy branch follows the source branch ($source): auto, manual or promoter."
    echo "# TYPE nixhost_deploy_source_mode gauge"
    echo "nixhost_deploy_source_mode{mode=\"$source_mode\"} 1"
  fi
  if [ -n "$source_ahead" ]; then
    echo "# HELP nixhost_deploy_source_ahead Whether the source branch ($source) differs from the deploy branch."
    echo "# TYPE nixhost_deploy_source_ahead gauge"
    echo "nixhost_deploy_source_ahead $source_ahead"
    if [ -s "$source_since_file" ]; then
      echo "# HELP nixhost_deploy_source_ahead_since_timestamp_seconds Since when the source branch has differed from the deploy branch."
      echo "# TYPE nixhost_deploy_source_ahead_since_timestamp_seconds gauge"
      echo "nixhost_deploy_source_ahead_since_timestamp_seconds $(cat "$source_since_file")"
    fi
  fi
  if [ -n "$signature_ok" ]; then
    echo "# HELP nixhost_deploy_signature_check_ok Whether comin's status says whether the branch's tip is signed: 0 when it can't be read, or comin's last fetch failed or chose no commit."
    echo "# TYPE nixhost_deploy_signature_check_ok gauge"
    echo "nixhost_deploy_signature_check_ok $signature_ok"
  fi
  if [ -n "$unsigned" ]; then
    echo "# HELP nixhost_deploy_tip_unsigned Whether comin skipped the branch's tip because no key it takes (allowed signers or GPG keys) signed it."
    echo "# TYPE nixhost_deploy_tip_unsigned gauge"
    echo "nixhost_deploy_tip_unsigned $unsigned"
    if [ "$unsigned" = 1 ]; then
      echo "# HELP nixhost_deploy_tip_unsigned_since_timestamp_seconds Since when the tip comin skipped for its signature has been the tip."
      echo "# TYPE nixhost_deploy_tip_unsigned_since_timestamp_seconds gauge"
      echo "nixhost_deploy_tip_unsigned_since_timestamp_seconds $(sed -n 2p "$unsigned_file")"
    fi
  fi
  echo "# HELP nixhost_deploy_last_deployed_timestamp_seconds When comin last deployed successfully."
  echo "# TYPE nixhost_deploy_last_deployed_timestamp_seconds gauge"
  echo "nixhost_deploy_last_deployed_timestamp_seconds $deployed_at"
  # 26.05.20261121.94c3211 -> 2026-11-21
  if [[ "$(setting .nixosVersion)" =~ \.([0-9]{8})\. ]]; then
    echo "# HELP nixhost_nixpkgs_last_modified_timestamp_seconds Commit date of the running nixpkgs."
    echo "# TYPE nixhost_nixpkgs_last_modified_timestamp_seconds gauge"
    echo "nixhost_nixpkgs_last_modified_timestamp_seconds $(date -u -d "${BASH_REMATCH[1]}" +%s)"
  fi
  if [ -r /etc/nixhost/modules.json ]; then
    echo "# HELP nixhost_modules_last_modified_timestamp_seconds Commit date of the running nixos-modules."
    echo "# TYPE nixhost_modules_last_modified_timestamp_seconds gauge"
    echo "nixhost_modules_last_modified_timestamp_seconds $(jq -r .lastModified /etc/nixhost/modules.json)"
    echo "# HELP nixhost_modules_info The running nixos-modules commit."
    echo "# TYPE nixhost_modules_info gauge"
    echo "nixhost_modules_info{rev=\"$(jq -r '.rev | gsub("[^0-9a-z]"; "")' /etc/nixhost/modules.json)\"} 1"
  fi
} | write_metrics nixhost_deploy
