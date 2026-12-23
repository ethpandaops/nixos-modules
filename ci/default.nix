# The scripts behind the reusable workflows in .github/workflows (host-check,
# host-deploy, host-promote, update-nixpkgs, refresh-keys, bump-modules,
# cve-scan, kernel-series, nixos-release, and fleet-plan and
# fleet-deploy-plan for lib.mkFleet's), fleet-deploy-auto, which an
# updater task runs instead of check's deploy job, and update-inputs and
# land-updates, which updater tasks run to propose every flake input and to
# land lock-file proposals whose check passed. A host repo's workflow
# runs the ones its own flake.lock pins:
#   nix run --inputs-from . nixos-modules#host-deploy -- --host <host> --sha <commit>
# so they move with the repo's nixos-modules lock, not with the workflow's
# pin. They use the runner's nix and git, so the checkout's credentials and
# Nix settings apply. workflows-read-only is behind one of lib.mkFleet's
# checks instead, and `fleet deploy` runs fleet-deploy-plan and host-deploy
# from a person's checkout.
{ pkgs }:
let
  script =
    name: runtimeInputs:
    pkgs.writeShellApplication {
      inherit name;
      # lib.sh has functions not every script calls.
      excludeShellChecks = [ "SC2329" ];
      runtimeInputs =
        with pkgs;
        [
          coreutils
          gawk
          gnugrep
          gnused
          jq
        ]
        ++ runtimeInputs;
      text = ''
        ${builtins.readFile ./lib.sh}
        ${builtins.readFile (./. + "/${name}.sh")}
      '';
    };
  update-nixpkgs = script "update-nixpkgs" [ pkgs.gh ];
  # The promoter (rollout/promoter): Python's standard library, read-only
  # kubectl, gh for the check workflow's runs, and ssh-keygen and gpg for
  # `git verify-commit`.
  host-promote = pkgs.writeShellApplication {
    name = "host-promote";
    runtimeInputs = with pkgs; [
      python3 # urllib with TLS, for Discord
      kubectl
      gh
      openssh
      gnupg
    ];
    text = ''
      exec python3 ${../rollout/promoter}/promote.py "$@"
    '';
  };
  cve-evidence = script "cve-evidence" [ ];
  host-deploy = script "host-deploy" [ ];
in
{
  inherit
    update-nixpkgs
    cve-evidence
    host-promote
    host-deploy
    ;
  host-check = script "host-check" [ ];
  refresh-keys = script "refresh-keys" (
    with pkgs;
    [
      gh
      curl
      openssh
      diffutils
    ]
  );
  bump-modules = script "bump-modules" [ pkgs.gh ];
  cve-scan = script "cve-scan" (
    with pkgs;
    [
      gh
      curl
      vulnix
      python3Minimal # tomllib, to read the whitelist
      update-nixpkgs
      cve-evidence
    ]
  );
  kernel-series = script "kernel-series" [ pkgs.gh ];
  # lib.mkFleet's plans, for host-fleet-plan and host-fleet-deploy-plan.
  fleet-plan = script "fleet-plan" [ ];
  fleet-deploy-plan = script "fleet-deploy-plan" [ pkgs.gh ];
  # What check deploys on master, for an updater task to poll.
  fleet-deploy-auto = script "fleet-deploy-auto" [
    pkgs.gh
    host-deploy
  ];
  # lib.mkFleet's checks.workflows-read-only.
  workflows-read-only = script "workflows-read-only" (
    with pkgs;
    [
      findutils
      yq-go
    ]
  );
  nixos-release = script "nixos-release" [ pkgs.gh ];
  # Every flake input, proposed in one pull request, as an updater task.
  update-inputs = script "update-inputs" [ pkgs.gh ];
  # Lock-file proposals whose check passed, landed, as an updater task.
  land-updates = script "land-updates" [ pkgs.gh ];
}
