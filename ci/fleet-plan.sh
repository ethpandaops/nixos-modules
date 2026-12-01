# fleet-plan: what a fleet's workflows do, from its fleet.nix (`nix eval
# .#ci`, lib.mkFleet), for the reusable host-fleet-plan workflow every
# generated scheduled workflow calls first. Writes ci=<json> to
# $GITHUB_OUTPUT (or stdout) with an `act` entry per job: true only when
# fleet.nix turns the job on and it has something to act on. Every job that
# doesn't act says why, in the log and the run's summary.
#
# It fails when fleet.nix names another repository than the one it runs in:
# every host's comin pulls the repository fleet.nix names, so a copy that
# kept another fleet's name must not deploy or update anything.
ci=$(nix eval --json .#ci)
fleet_repo=$(nix eval --raw .#fleet.repository)
here=${GITHUB_REPOSITORY:-$fleet_repo}
summary=${GITHUB_STEP_SUMMARY:-/dev/null}

if [ "$fleet_repo" != "$here" ]; then
  echo "::error::fleet.nix says repository = \"$fleet_repo\", but this is $here. Fix fleet.nix: comin pulls the repository it names."
  exit 1
fi

# act: on in fleet.nix, and something to act on.
ci=$(jq -c '
  (.build != "") as $built
  | .act = {
      updateNixpkgs: (.jobs.updateNixpkgs and $built),
      refreshKeys: (.jobs.refreshKeys and .keysHost != ""),
      bumpModules: (.jobs.bumpModules and $built),
      cveScan: (.jobs.cveScan and .vulnix and $built),
      kernelSeries: (.jobs.kernelSeries and $built),
      nixosRelease: .jobs.nixosRelease,
      promote: (.jobs.promote and .promoterInstalled)
    }' <<<"$ci")

{
  echo "### What this fleet's CI does (fleet.nix)"
  echo
  jq -r '
    (.build != "") as $built
    | .vulnix as $vulnix
    | .promoterInstalled as $promotable
    | .jobs | to_entries[]
    | "- \(.key): " + (if .value | not then "**off** in fleet.nix ci.jobs"
        elif .key == "cveScan" and ($vulnix | not) then "**off**: fleet.nix vulnix is false"
        elif .key == "promote" and ($promotable | not) then "**nothing to act on**: no installed host in a promoter environment"
        elif ($built | not) and (.key != "nixosRelease") then "**nothing to act on**: no installed host yet (host.json installed)"
        else "on" end)' <<<"$ci"
  jq -r '"- deploy after check on master: " + (if .autoTargets == [] then "**nothing**: no installed host in an auto environment"
    else (.autoTargets | map("\(.host) → \(.branch)") | join(", ")) end)' <<<"$ci"
  jq -r '.environments[] | "- \(.name): " + (if .enable then "deploy \(.deploy), hosts \(.hosts | join(" ")), installed \(.installed | join(" ") | if . == "" then "none" else . end)" else "**off**" end)' <<<"$ci"
} | tee -a "$summary"

if [ -n "${GITHUB_OUTPUT:-}" ]; then
  echo "ci=$ci" >>"$GITHUB_OUTPUT"
else
  echo "ci=$ci"
fi
