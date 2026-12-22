# The options of a fleet's fleet.nix (lib.mkFleet). Every value that names
# something of the fleet's own (its repository, people, endpoints, runners,
# webhook names) is required and has no default, so a fleet states it and
# nothing here guesses it. A misspelt key or a wrong type stops evaluation.
{ lib, config, ... }:
let
  inherit (lib) mkOption types;
  name = types.strMatching "[a-z0-9][a-z0-9-]*";

  environment = types.submodule {
    options = {
      name = mkOption {
        type = name;
        description = "The environment, as in clusters/<name>/ and the hosts' environment label.";
      };
      enable = mkOption {
        type = types.bool;
        description = ''
          Whether the environment runs hosts. An enabled environment must have
          at least one host and a disabled one none, so one that lost its
          hosts, or a host left in one that's off, fails evaluation instead of
          deploying nothing.
        '';
      };
      deploy = mkOption {
        type = types.enum [
          "auto"
          "manual"
          "promoter"
        ];
        description = ''
          How a commit reaches the environment's hosts: auto, once check
          passes on master; manual, when a person dispatches the deploy
          workflow for it, and only with a commit every installed host of the
          enabled environment before it already has; promoter, node by node
          with the staged rollout (rollout/plan.nix, Kubernetes nodes).
        '';
      };
    };
  };

  # A place every host ships to: its address, and each host's user and
  # password there, the password's key by target name.
  target =
    address: what: passwordKey: passwordKeyText:
    types.submodule (
      { name, ... }:
      {
        options = {
          ${address} = mkOption {
            type = types.str;
            description = what;
          };
          userPrefix = mkOption {
            type = types.str;
            description = "Each host is user <userPrefix><configuration> there.";
          };
          passwordSecret = mkOption {
            type = types.str;
            default = passwordKey name;
            defaultText = passwordKeyText;
            description = "The key in each host's secrets.yaml that holds its password there.";
          };
        };
      }
    );

  logTarget =
    target "endpoint" "The OTLP endpoint each host ships its journal to."
      # default's is the key one endpoint had before targets.
      (name: if name == "default" then "otlp-password" else "otlp-password-${name}")
      "otlp-password-<target>, or otlp-password for the target default";
  metricTarget = target "url" "The Prometheus remote write URL each host pushes its metrics to." (
    name: "remote-write-password-${name}"
  ) "remote-write-password-<target>";
  # logs as fleet.nix had it before it could list several: one endpoint,
  # which is the target default.
  oneEndpoint = types.addCheck types.attrs (l: builtins.isString (l.endpoint or null));

  externalCheck = types.submodule {
    options = {
      name = mkOption {
        type = name;
        description = "The check's name in the doctor's and the install gate's results.";
      };
      description = mkOption {
        type = types.str;
        description = "What it verifies, as the gate prints it.";
      };
      command = mkOption {
        type = types.nonEmptyListOf types.str;
        description = ''
          The command, run from the repository root with two more arguments:
          a file holding `nix eval --json .#inventory`, then the hosts it
          checks, space-separated (one host for the install gate, every
          installed one for the doctor). Exit 0 with a line saying what it saw
          passes; 1 is a problem it found; 2 is something it couldn't read.
          The words are passed as they are: a command that needs the
          environment is a script of the fleet's own.
        '';
      };
    };
  };
in
{
  options = {
    layout = mkOption {
      type = types.ints.positive;
      description = "The layout of the fleet's repository this file was written for. lib.mkFleet refuses one it doesn't know.";
    };
    repository = mkOption {
      type = types.strMatching "[A-Za-z0-9-]+/[A-Za-z0-9._-]+";
      description = "The fleet's GitHub repository, owner/name, which every host's comin pulls.";
    };
    name = mkOption {
      type = name;
      description = "The fleet label (ethpandaops.host.fleet) on every metric series and log record.";
    };
    system = mkOption {
      type = types.enum [ "x86_64-linux" ];
      default = "x86_64-linux";
      description = "The system the checks, packages and dev shell are for.";
    };
    naming = mkOption {
      type = types.enum [
        "env-node"
        "node"
      ];
      description = ''
        How clusters/<env>/hosts/<node> becomes the configuration, OS host
        name and nixhost label: env-node gives <env>-<node>, for fleets whose
        environments reuse node names; node gives <node>, which must then be
        unique across the fleet.
      '';
    };
    environments = mkOption {
      type = types.nonEmptyListOf environment;
      description = "Every environment, in rollout order.";
    };
    modules = mkOption {
      type = types.listOf types.str;
      description = "The nixosModules of this flake every host imports, by name.";
    };
    deployKey = mkOption {
      type = types.enum [
        "sops"
        "file"
      ];
      description = ''
        Where comin's read-only deploy key lives on a host: sops, as
        comin-deploy-key in its secrets.yaml; file, at
        ethpandaops.deploy.deployKeyFile, copied in at install.
      '';
    };
    migratesInPlace = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Whether the fleet's hosts move to their configuration in place, from
        the system each runs now, by the fleet's own means. A host that isn't
        installed is then a live machine, not an empty one, and `fleet
        install` refuses every host of the fleet, --facter and --reinstall
        included: its kexec stops whatever the machine runs, and its install
        wipes the disks the configuration names.
      '';
    };
    admins = mkOption {
      type = types.nonEmptyListOf (
        types.submodule {
          options = {
            login = mkOption { type = types.str; };
            pgp = mkOption {
              type = types.strMatching "[0-9A-F]{40}";
              description = "The PGP fingerprint sops encrypts every secrets file to.";
            };
          };
        }
      );
      description = "Who can decrypt every secrets file.";
    };
    webhooks = {
      ci = mkOption {
        type = types.str;
        description = "The name Discord must have for the CI webhook, the repository's CI_WEBHOOK secret.";
      };
      admin = mkOption {
        type = types.functionTo types.str;
        description = "The name Discord must have for an environment's admin webhook, from the environment's name.";
      };
    };
    tailnet = mkOption {
      type = types.nullOr (
        types.submodule {
          options = {
            loginServer = mkOption {
              type = types.str;
              description = "The Headscale or Tailscale control server the hosts join.";
            };
            tags = mkOption {
              type = types.nonEmptyListOf types.str;
              description = "The tags the hosts' single-use auth keys carry.";
            };
          };
        }
      );
      description = "The tailnet each host joins with tailscale-authkey from its secrets, for its exporters; null when the hosts are scraped some other way.";
    };
    logs = mkOption {
      type = types.nullOr (types.coercedTo oneEndpoint (l: { default = l; }) (types.attrsOf logTarget));
      example = lib.literalExpression ''
        {
          default = { endpoint = "https://otlp.example.org"; userPrefix = "host-"; };
          archive = { endpoint = "https://otlp.example.net"; userPrefix = "example-"; };
        }
      '';
      description = ''
        Where each host ships its journal, by target name, each target by a
        fluent-bit of its own; null ships nothing. `{ endpoint; userPrefix; }`
        alone is the target default. default keeps the unit, journal position
        and buffer the one endpoint had before targets, and its password key,
        otlp-password.
      '';
    };
    banlist.logTarget = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "default";
      description = ''
        The logs target whose endpoint and credentials each host's ban list
        is fetched with (ethpandaops.banlist.logTarget). null leaves it to
        ethpandaops.banlist: the one log target, when there's just one.
      '';
    };
    metrics = mkOption {
      type = types.attrsOf metricTarget;
      default = { };
      description = "Where each host pushes its metrics, by target name, besides being scraped; {} pushes nothing.";
    };
    vulnix = mkOption {
      type = types.bool;
      description = "Scan every host daily with vulnix against vulnix-whitelist.toml, and run the cve-scan workflow.";
    };
    externalChecks = mkOption {
      type = types.listOf externalCheck;
      default = [ ];
      description = "Checks of systems outside this repository that the doctor and the install gate run.";
    };
    leakCheck = {
      terms = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = "More words `fleet leak-check` treats as the fleet's own, beyond the names it derives.";
      };
      patterns = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = "Extended regular expressions it treats as the fleet's own, beyond the one it derives: every `<owner>/nixos-<name>` repository of the fleet's owner but `<owner>/nixos-modules`.";
      };
      allow = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = "Matches of a term or pattern that are public anyway, each the whole match (so an allowed word doesn't hide a name containing it), such as a pool named by a common word.";
      };
    };
    ci = {
      writer = mkOption {
        type = types.enum [
          "workflows"
          "external"
        ];
        default = "workflows";
        description = ''
          What moves the deploy branches and lands the daily jobs' commits.
          workflows: the generated workflows, with GITHUB_TOKEN's contents:
          write. external: something outside GitHub Actions that holds its
          own credentials, such as a person running `fleet deploy` from
          their checkout or a service of the fleet's; then no generated
          workflow can write or read a secret (only check is generated, and
          checks.workflows-read-only holds every workflow in the repository
          to that), so nothing a runner does can move a host. mode,
          minAgeHours and jobs stay the fleet's request either way, which
          `nix eval .#ci` gives whatever does the work.
        '';
      };
      mode = mkOption {
        type = types.enum [
          "push"
          "pr"
        ];
        description = "How the daily jobs land: push commits to master, which deploys like any commit; pr opens a pull request a person merges.";
      };
      minAgeHours = mkOption {
        type = types.ints.unsigned;
        description = "How old a nixpkgs channel release or a nixos-modules commit must be before the daily jobs take it.";
      };
      jobs = mkOption {
        type = types.submodule {
          options =
            lib.genAttrs [
              "updateNixpkgs"
              "refreshKeys"
              "bumpModules"
              "cveScan"
              "kernelSeries"
              "nixosRelease"
            ] (_: mkOption { type = types.bool; })
            // {
              promote = mkOption {
                type = types.bool;
                default = true;
                description = ''
                  Run the promoter every 10 minutes for the "promoter"
                  environments, as host-promote expects: it moves at most one
                  host a run. Off, the promoter moves hosts only when a person
                  dispatches it. Nothing to act on without a promoter
                  environment with an installed host.
                '';
              };
            };
        };
        description = "Which scheduled workflows act. A daily job that doesn't still runs its plan job, which says why; promote, off, has no schedule at all, and runs only when a person dispatches it.";
      };
      kernelSeriesAutoMerge = mkOption {
        type = types.bool;
        description = "Land the kernel-series proposal once its check passes (mode push only).";
      };
      runners = {
        small = mkOption {
          type = types.str;
          description = "runs-on for jobs that build nothing: a label, or JSON for labels or a runner group.";
        };
        large = mkOption {
          type = types.str;
          description = "runs-on for jobs that build a host's system.";
        };
        check = mkOption {
          type = types.str;
          default = config.ci.runners.large;
          defaultText = lib.literalExpression "ci.runners.large";
          description = ''
            runs-on for check's check job alone. It reads, holds no secret
            and gives no job that writes anything but its verdict, so it can
            run where a write token or a secret can't, such as a pool other
            repositories share: a runner there can pass a commit that should
            fail, never push one.
          '';
        };
      };
    };
  };
}
