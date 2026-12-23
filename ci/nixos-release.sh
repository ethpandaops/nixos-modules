# nixos-release [--branch master] [--mode push|pr]: two weeks after the next
# NixOS release is out (nixpkgs has its YY.MM tag), propose moving the repo
# to it (nixos-26.05 to nixos-26.11, say) on the nixos-release branch
# with a pull request (or an issue, lib.sh's propose), whose check shows
# whether every host builds. A person reads the release notes and lands it: a
# renamed option fails to build, but a service whose behaviour changed builds
# and then breaks at runtime, so it never merges itself.
#
# It renames the release in flake.nix's input URLs (nixos-YY.MM, and
# release-YY.MM for inputs such as home-manager that follow it) and locks
# them again; system.stateVersion stays. One release at a time.
#
# Two weeks, because a release's security support ends about a month after
# the next one is out (26.05's on 31 December, four weeks after 26.11's tag):
# by then the new release has had its first fixes, and two weeks are left to
# read the notes, land it and reboot before the old one goes unsupported.
#
# UPDATER_NOW (epoch seconds) is the clock the two weeks are measured at, so
# a run can be replayed at its inputs.
branch=master mode=push
while [ "$#" -gt 0 ]; do
  case "$1" in
  --branch)
    branch=$2
    shift 2
    ;;
  --mode)
    mode=$2
    shift 2
    ;;
  *)
    echo "usage: nixos-release [--branch master] [--mode push|pr]" >&2
    exit 2
    ;;
  esac
done
min_days=14

ref=$(jq -r .nodes.nixpkgs.original.ref flake.lock)
if ! [[ $ref =~ ^nixos-([0-9]{2})\.(05|11)$ ]]; then
  echo "nixpkgs follows $ref, not a NixOS release; nothing to do"
  exit 0
fi
release=${ref#nixos-}
if [ "${BASH_REMATCH[2]}" = 05 ]; then
  next="${BASH_REMATCH[1]}.11"
else
  next="$(printf '%02d' $((10#${BASH_REMATCH[1]} + 1))).05"
fi
# A proposal still open for this release has landed (an issue doesn't close
# itself on landing the way a pull request does).
current="flake.nix follows nixos-$release, the newest release out $min_days days"
# Only GitHub saying there's no such tag means it isn't out: any other
# failure (an outage, a rate limit, a token gh can't use) fails the run
# rather than close a proposal over a lookup that didn't happen.
error=$(mktemp)
if ! object=$(gh api "repos/NixOS/nixpkgs/git/ref/tags/$next" --jq '"\(.object.type) \(.object.sha)"' 2>"$error"); then
  if ! grep -q '(HTTP 404)' "$error"; then
    cat "$error" >&2
    echo "::error::couldn't look up nixpkgs' $next tag on GitHub, so whether NixOS $next is out is unknown"
    exit 1
  fi
  echo "NixOS $next isn't out yet"
  close_proposal nixos-release "$branch" "$current."
  exit 0
fi
read -r type sha <<<"$object"
if [ "$type" = tag ]; then
  released=$(gh api "repos/NixOS/nixpkgs/git/tags/$sha" --jq .tagger.date)
else
  released=$(gh api "repos/NixOS/nixpkgs/git/commits/$sha" --jq .committer.date)
fi
now=$(utc +%s)
if [ "$(date -u -d "$released + $min_days days" +%s)" -gt "$now" ]; then
  echo "NixOS $next came out on ${released:0:10}; proposing it from $(date -u -d "$released + $min_days days" +%Y-%m-%d)"
  close_proposal nixos-release "$branch" "$current."
  exit 0
fi

pr_branch=$(proposal_branch nixos-release "$next")
open=$(proposal "$pr_branch" "$branch")
if [ -n "$open" ] && rev=$(fetched "$pr_branch") &&
  [ "$(git show "$rev:flake.lock" | jq -r .nodes.nixpkgs.original.ref)" = "nixos-$next" ]; then
  echo "$open already moves to NixOS $next; close it for a fresh one"
  exit 0
fi

sed -i -E "s/\b(nixos|release)-${release//./[.]}\b/\1-$next/g" flake.nix
nix flake lock
if [ "$(jq -r .nodes.nixpkgs.original.ref flake.lock)" != "nixos-$next" ]; then
  echo "::error::flake.lock's nixpkgs doesn't follow nixos-$next after renaming $ref in flake.nix"
  exit 1
fi
message=$(mktemp)
{
  echo "flake: NixOS $release -> $next"
  echo
  echo "NixOS $next came out on ${released:0:10}. This moves flake.nix's inputs from"
  echo "the $release release to $next; check shows whether every host builds."
  echo
  echo "Read the release notes before merging, the incompatible changes above all:"
  echo "https://nixos.org/manual/nixos/stable/release-notes#sec-release-$next-incompatibilities"
  echo "A renamed or removed option fails to build, but a service whose behaviour"
  echo "changed builds and then breaks at runtime. system.stateVersion stays as it"
  echo "is. Once this lands, update-nixpkgs follows nixos-$next. It never merges"
  echo "itself."
  echo
  echo "Update: nixos-release"
} >"$message"
cat "$message"
follow_root_lock
commit_as_bot "$message" flake.nix "${locks[@]}"
propose "$mode" "$branch" "$message" "$pr_branch"
