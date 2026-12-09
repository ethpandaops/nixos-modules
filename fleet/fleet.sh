# fleet <command> [args]: the tools for a fleet repository built with
# nixos-modules' lib.mkFleet. Run inside the fleet's checkout, with
# `nix run .#fleet -- <command>` or from its dev shell.
set -euo pipefail

usage() {
  cat <<'USAGE'
usage: fleet <command> [args]

  init <owner/repo>        start a new fleet's repository, in an empty checkout of it
  new-host <env> <node>    add a host: directory, SSH host key, .sops.yaml, the check workflow
  secrets <...>            webhooks, deploy keys and other secrets, never printed
  install <config> --target <user@address>
                           install a host behind a gate and a person's go
  deploy <env> [--sha <commit>] [--break-glass]
                           move an environment's hosts to a commit behind the deploy gates and a person's go
  doctor [--live]          is the fleet wired up: repository, secrets, GitHub, Discord, external checks
  record <...>             the records branch: what was done to each host
  eval-hosts [<config>...] every host's system evaluates
  placeholders [--strict]  REPLACE markers and TODO(live) facts left
  sops-config              .sops.yaml from fleet.nix and host.json
  same-systems <base>      does a change alter any host's system?
  leak-check <checkout>    nothing of this fleet's in what's about to go public
  published <owner/repo> <dir> [<since>]
                           what a public repository published on GitHub, for leak-check to read
  upgrade                  the generated workflows and AGENTS.md block, at the locked nixos-modules
  status                   the locked nixos-modules against master, and the generated files
USAGE
}

cmd=${1:-help}
shift || true
case "$cmd" in
init | new-host | secrets | install | deploy | doctor | record | eval-hosts | placeholders | sops-config | same-systems | leak-check | published | upgrade | status)
  exec "fleet-$cmd" "$@"
  ;;
help | -h | --help) usage ;;
*)
  usage >&2
  exit 2
  ;;
esac
