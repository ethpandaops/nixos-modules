{
  description = "NixOS modules";

  # Make these follow your own nixpkgs, so your flake.lock has one nixpkgs:
  #   inputs.nixos-modules.inputs.nixpkgs.follows = "nixpkgs";
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    srvos = {
      url = "github:nix-community/srvos";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    comin = {
      url = "github:nlewo/comin";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.treefmt-nix.inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      srvos,
      disko,
      sops-nix,
      comin,
    }:
    let
      inherit (nixpkgs) lib;
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};

      # A `key` lets the module system import each module once, even when a
      # configuration imports it directly and through `default`.
      module = name: imports: {
        key = "github:ethpandaops/nixos-modules#nixosModules.${name}";
        _file = "${self}/flake.nix#nixosModules.${name}";
        inherit imports;
      };
    in
    {
      nixosModules = {
        base = module "base" [
          srvos.nixosModules.server
          ./modules/base.nix
          ./modules/kernel-modules.nix
        ];
        users = module "users" [ ./modules/users.nix ];
        secrets = module "secrets" [
          sops-nix.nixosModules.sops
          ./modules/secrets.nix
        ];
        deploy = module "deploy" [
          comin.nixosModules.comin
          (
            { lib, pkgs, ... }:
            {
              # comin's module takes its package from pkgs, which only has it
              # with comin's overlay; a host's nixpkgs stays as it is.
              services.comin.package = lib.mkDefault comin.packages.${pkgs.stdenv.hostPlatform.system}.comin;
            }
          )
          {
            # Read by the deploy lag check for nixhost_modules_last_modified_timestamp_seconds.
            environment.etc."nixhost/modules.json".text = builtins.toJSON {
              rev = self.rev or "dirty";
              lastModified = self.lastModified or 0;
            };
          }
          ./modules/deploy
          ./modules/fingerprint.nix
          ./modules/rollout/options.nix
        ];
        node-report = module "node-report" [ ./modules/rollout/node-report.nix ];
        reboot-detect = module "reboot-detect" [ ./modules/updates/reboot-detect.nix ];
        reboot-interactive = module "reboot-interactive" [
          self.nixosModules.reboot-detect
          self.nixosModules.users
          ./modules/updates/reboot-interactive.nix
        ];
        monitoring = module "monitoring" [ ./modules/monitoring ];
        banlist = module "banlist" [ ./modules/banlist ];
        static-network = module "static-network" [ ./modules/static-network.nix ];
        digitalocean = module "digitalocean" [
          disko.nixosModules.disko
          ./modules/digitalocean.nix
        ];
        k3s = module "k3s" [
          self.nixosModules.secrets
          self.nixosModules.deploy
          ./modules/k3s.nix
        ];
        raid1-disks = module "raid1-disks" [
          disko.nixosModules.disko
          ./modules/raid1-disks.nix
        ];
        # For md arrays laid out some other way; raid1-disks includes it.
        mdadm-events = module "mdadm-events" [ ./modules/mdadm-events.nix ];
        # What lib.mkFleet adds to every host of a fleet.
        fleet = module "fleet" [ ./modules/fleet.nix ];
        # Jobs on timers against GitHub repositories, which push only through
        # a pusher that holds the GitHub App keys (updater/), for one
        # dedicated host.
        updater = module "updater" [ ./modules/updater ];
        # NixOS guests in Firecracker microVMs under its jailer, each with a
        # default-deny network policy of its own.
        microvm = module "microvm" [
          self.nixosModules.base
          ./modules/microvm.nix
        ];

        # What every server gets. Add static-network and raid1-disks for bare
        # metal, and reboot-interactive for a box with an interactive user.
        default = module "default" [
          self.nixosModules.base
          self.nixosModules.users
          self.nixosModules.secrets
          self.nixosModules.deploy
          self.nixosModules.node-report
          self.nixosModules.reboot-detect
          self.nixosModules.monitoring
          self.nixosModules.banlist
        ];
      };

      # rolloutPlan: a fleet's staged rollout from its hosts' configurations,
      # which the promoter (rollout/promoter, host-promote) follows.
      lib.rolloutPlan = import ./lib/rollout-plan.nix { inherit lib; };

      # mkFleet: a fleet repository's whole flake from its fleet.nix and
      # clusters/ (lib/fleet), with the `fleet` command below.
      lib.mkFleet = import ./lib/fleet { nixos-modules = self; };

      # The scripts behind the reusable workflows, for host repos' CI (ci/),
      # and `fleet`, the command for fleet repositories (fleet/), which
      # also builds for an Apple Silicon Mac.
      packages = {
        ${system} = import ./ci { inherit pkgs; } // {
          fleet = (import ./fleet { inherit pkgs lib; }).fleet;
        };
        aarch64-darwin.fleet =
          (import ./fleet {
            pkgs = nixpkgs.legacyPackages.aarch64-darwin;
            inherit lib;
          }).fleet;
      };

      formatter.${system} = pkgs.nixfmt-tree;

      checks.${system} = import ./tests {
        inherit
          self
          pkgs
          lib
          nixpkgs
          disko
          ;
      };

      # VM tests that CI's runners can't run, to run by hand
      # (`nix build -L .#tests.<name>`) on a host with KVM on bare metal.
      # microvm-firecracker boots Firecracker guests inside the test's VM.
      legacyPackages.${system}.tests.microvm-firecracker = pkgs.testers.runNixOSTest {
        imports = [ (import ./tests/vm/microvm-firecracker.nix { inherit self lib pkgs; }) ];
        globalTimeout = 1200;
      };
    };
}
