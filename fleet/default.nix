# The `fleet` command for repositories built with lib.mkFleet: each
# subcommand is fleet-<name>, which is lib.sh, gate.sh and <name>.sh in that
# order, or doctor.py for `fleet doctor`, with what it runs pinned here. They use the caller's nix and git,
# so the checkout's credentials and Nix settings apply.
{ pkgs, lib }:
let
  common = with pkgs; [
    coreutils
    diffutils
    findutils
    gawk
    git
    gnugrep
    gnused
    gnutar
    hostname
    jq
    util-linux
    yq-go
  ];

  # The CI scripts `fleet deploy` runs from a person's checkout, so a
  # deploy by hand takes the deploy workflow's gates and builds as it does.
  ci = import ../ci { inherit pkgs lib; };

  # The nixpkgs branch this nixos-modules is locked to, which `fleet init`
  # starts a new fleet on.
  nixpkgsRef = (lib.importJSON ../flake.lock).nodes.nixpkgs.original.ref;

  # Every command's text, for the package and for tests/fleet.
  text =
    name:
    builtins.readFile ./lib.sh
    + builtins.readFile ./gate.sh
    + builtins.replaceStrings [ "@nixpkgsRef@" "@deployKeys@" ] [ nixpkgsRef deployKeys ] (
      builtins.readFile (./. + "/${name}.sh")
    );

  # deploy.sh's expression for the keys a host's comin takes, between single
  # quotes there.
  deployKeys =
    let
      expr = builtins.readFile ./deploy-keys.nix;
    in
    assert lib.assertMsg (!lib.hasInfix "'" expr) "fleet/deploy-keys.nix can't hold a single quote";
    expr;

  command =
    name: runtimeInputs:
    pkgs.writeShellApplication {
      name = "fleet-${name}";
      runtimeInputs = common ++ runtimeInputs;
      # Each script sets its own options: the gates run without errexit.
      bashOptions = [ ];
      # gate.sh and lib.sh have functions not every command calls, and sed
      # on a here-string keeps multi-line indentation simple.
      excludeShellChecks = [
        "SC2329"
        "SC2001"
      ];
      text = text name;
    };

  commands = {
    init = command "init" [ ];
    new-host = command "new-host" (
      with pkgs;
      [
        openssh
        ssh-to-age
      ]
    );
    secrets = command "secrets" (
      with pkgs;
      [
        curl
        gh
        gnupg
        openssh
        sops
      ]
    );
    install = command "install" (
      with pkgs;
      [
        gh
        gnupg
        nixos-anywhere
        openssh
        sops
        ssh-to-age
      ]
    );
    deploy = command "deploy" [
      ci.fleet-deploy-plan
      ci.host-deploy
      pkgs.gnupg # gpg, for git verify-commit against a host's GPG keys
      pkgs.openssh # ssh-keygen, for git verify-commit
    ];
    # Python, with its own copy of gate.sh's runner.
    doctor = pkgs.writeShellApplication {
      name = "fleet-doctor";
      runtimeInputs =
        common
        ++ (with pkgs; [
          curl
          gh
          gnupg
          openssh
          python3
          sops
        ]);
      text = ''
        exec python3 ${./doctor.py} "$@"
      '';
    };
    record = command "record" [ ];
    eval-hosts = command "eval-hosts" [ ];
    placeholders = command "placeholders" [ ];
    sops-config = command "sops-config" [ ];
    same-systems = command "same-systems" [ ];
    leak-check = command "leak-check" [ ];
    published = command "published" [ pkgs.gh ];
    upgrade = command "upgrade" [ ];
    status = command "status" [ pkgs.gh ];
  };
in
{
  inherit text;
  names = lib.attrNames commands;
  fleet = pkgs.writeShellApplication {
    name = "fleet";
    runtimeInputs = lib.attrValues commands;
    bashOptions = [ ];
    text = builtins.readFile ./fleet.sh;
  };
}
