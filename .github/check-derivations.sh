#!/usr/bin/env bash
# check-derivations.sh <side>=<commit>...: every flake check's derivation at
# each commit, as nix-eval-jobs JSON lines whose attrPath is
# [<side>, <check>], such as `check-derivations.sh head=HEAD base=HEAD^1`.
# check.yaml compares a pull request's with its base's.
#
# Each commit's files are copied out of git with one time throughout, so
# that as a path the flake has no revision and the same lastModified: the
# revision stamp every system with `deploy` carries (modules.json) is then
# the same at every commit, and only a real change alters a derivation.
set -euo pipefail
tmp=${RUNNER_TEMP:-$(mktemp -d)}
sides=""
for arg in "$@"; do
  side=${arg%%=*}
  dir=$tmp/tree-$side
  mkdir "$dir"
  git archive "${arg#*=}" | tar -x -C "$dir"
  find "$dir" -exec touch -h -d @1 {} +
  sides="$sides $side = checks \"$dir\";"
done
# Two workers: one evaluating a reboot trial peaks at about 5 GB, and a
# GitHub-hosted runner has 16. --max-memory-size is a restart threshold up to
# nix-eval-jobs 2.35.2; from 2.35.3 workers times it is a budget, which a
# reboot trial overruns, so it would get no derivation and run every time, with
# a warning from check.yaml that it failed to evaluate.
exec nix shell --inputs-from . nixpkgs#nix-eval-jobs -c nix-eval-jobs --impure --workers 2 --max-memory-size 2048 \
  --expr "let checks = dir: (builtins.getFlake \"path:\${dir}\").checks.x86_64-linux // { recurseForDerivations = true; }; in {$sides }"
