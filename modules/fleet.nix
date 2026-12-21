# What every host of a fleet built with lib.mkFleet gets from the fleet's
# fleet.nix: its name, where comin pulls from, its environment's admin
# webhook, its labels, where its logs and metrics go and which log target
# its ban list is fetched with, the tailnet and vulnix. lib.mkFleet sets ethpandaops.fleet.* from fleet.nix and the host's
# directory; every value here is a default a cluster, pool or host file can
# override.
{
  config,
  lib,
  ...
}:
let
  inherit (lib) mkOption types;
  cfg = config.ethpandaops.fleet;
  settings = cfg.settings;
  node = cfg.node;
  secrets = config.sops.secrets;
  logs = config.ethpandaops.monitoring.logs;
  logUsers = lib.optionalAttrs logs.enable (lib.mapAttrs (_: t: t.user) logs.targets);
in
{
  options.ethpandaops.fleet = {
    settings = mkOption {
      type = types.attrs;
      readOnly = true;
      description = "The fleet's fleet.nix, evaluated, with repoName.";
    };
    environment = mkOption {
      type = types.attrs;
      readOnly = true;
      description = "The host's environment, as fleet.nix lists it.";
    };
    node = {
      env = mkOption {
        type = types.str;
        readOnly = true;
        description = "The environment, from the host's directory.";
      };
      name = mkOption {
        type = types.str;
        readOnly = true;
        description = "The host's directory name.";
      };
      configName = mkOption {
        type = types.str;
        readOnly = true;
        description = "The flake configuration, OS host name and nixhost label (fleet.nix naming).";
      };
      installed = mkOption {
        type = types.bool;
        readOnly = true;
        description = ''
          Whether the host runs this configuration (host.json). One that isn't
          installed yet evaluates and builds, but nothing deploys to it and its
          secrets may still be placeholders.
        '';
      };
      ageRecipient = mkOption {
        type = types.nullOr types.str;
        readOnly = true;
        description = "The age form of the host's SSH host key (host.json), which its secrets are encrypted to.";
      };
      address = mkOption {
        type = types.nullOr types.str;
        readOnly = true;
        description = "Where people and scripts reach the host over SSH (host.json), if set.";
      };
      facts = mkOption {
        type = types.attrs;
        readOnly = true;
        description = "Every other value in host.json, for the fleet's own modules.";
      };
      dir = mkOption {
        type = types.path;
        readOnly = true;
        description = "The host's directory.";
      };
    };
    cluster.secretsFile = mkOption {
      type = types.path;
      description = "clusters/<env>/secrets.yaml: what every host of the environment can decrypt, its admin webhook among it.";
    };
    vulnixWhitelist = mkOption {
      type = types.path;
      readOnly = true;
      description = "vulnix-whitelist.toml at the fleet's root, which the cve-scan workflow proposes entries for.";
    };
    inventory = mkOption {
      type = types.attrs;
      readOnly = true;
      description = "What scripts and workflows read about the host without building it (`nix eval --json .#inventory`).";
    };
  };

  config = {
    networking.hostName = node.configName;

    ethpandaops = {
      host = {
        fleet = settings.name;
        environment = node.env;
      };

      secrets.file = node.dir + "/secrets.yaml";

      deploy = {
        repository = "ssh://git@github.com/${settings.repository}.git";
        # The deploy workflow or the promoter fast-forwards it; never a person.
        branch = lib.mkDefault ((import ./deploy/branches.nix).fleetBranch node.configName);
        # The source branch keeping commits the deploy branch lacks is how a
        # stalled deploy shows (nixhost_deploy_source_ahead).
        sourceBranch = lib.mkDefault "master";
        sourceMode = lib.mkDefault cfg.environment.deploy;
        # The promoter halts on a testing-* branch: only deploy/* moves a
        # node it rolls.
        testingBranch = lib.mkIf (cfg.environment.deploy == "promoter") (lib.mkDefault "");
        deployKeyFile = lib.mkIf (settings.deployKey == "sops") (
          lib.mkDefault secrets.comin-deploy-key.path
        );
      };

      notify.admins = [
        {
          type = "discord";
          urlFile = secrets.admin-webhook.path;
        }
      ];

      banlist.logTarget = lib.mkIf (settings.banlist.logTarget != null) (
        lib.mkDefault settings.banlist.logTarget
      );

      monitoring = {
        logs = lib.mkIf (settings.logs != null) {
          enable = true;
          targets = lib.mapAttrs (_: t: {
            inherit (t) endpoint;
            user = t.userPrefix + node.configName;
            passwordFile = secrets.${t.passwordSecret}.path;
          }) settings.logs;
        };
        metrics.targets = lib.mapAttrs (_: t: {
          inherit (t) url;
          user = t.userPrefix + node.configName;
          passwordFile = secrets.${t.passwordSecret}.path;
        }) settings.metrics;
        tailscale =
          if settings.tailnet != null then
            {
              inherit (settings.tailnet) loginServer tags;
              authKeyFile = secrets.tailscale-authkey.path;
            }
          else
            { enable = false; };
        vulnix = lib.mkIf settings.vulnix {
          enable = true;
          # Triaged entries, each with its reason; cve-scan proposes more.
          whitelist = builtins.readFile cfg.vulnixWhitelist;
        };
      };
    };

    sops.secrets = lib.mkMerge (
      [
        {
          comin-deploy-key = lib.mkIf (settings.deployKey == "sops") { };
          # One webhook per environment, for the hosts' notices.
          admin-webhook.sopsFile = lib.mkDefault cfg.cluster.secretsFile;
          tailscale-authkey = lib.mkIf (settings.tailnet != null) { };
        }
      ]
      # Each target's password, which its fluent-bit or vmagent reads when
      # it starts.
      ++ lib.mapAttrsToList (name: t: {
        ${t.passwordSecret}.restartUnits = [ "${logs.targets.${name}.unit}.service" ];
      }) (if settings.logs == null then { } else settings.logs)
      ++ lib.mapAttrsToList (name: t: {
        ${t.passwordSecret}.restartUnits = [ "vmagent-${name}.service" ];
      }) settings.metrics
    );

    ethpandaops.fleet.inventory = {
      inherit (node)
        env
        name
        configName
        installed
        ageRecipient
        address
        ;
      deploy = cfg.environment.deploy;
      deployBranch = config.ethpandaops.deploy.branch;
      deployKey = settings.deployKey;
      deployKeyFile = config.ethpandaops.deploy.deployKeyFile;
      # The host's user at each log and metric target, and at the log target
      # when there's only one (null otherwise).
      inherit logUsers;
      logsUser =
        if lib.length (lib.attrNames logUsers) == 1 then lib.head (lib.attrValues logUsers) else null;
      metricUsers = lib.mapAttrs (_: t: t.user) config.ethpandaops.monitoring.metrics.targets;
      tailnet = settings.tailnet != null;
      # The keys the configuration reads from the host's own file and from its
      # environment's, so scripts can tell which are missing without
      # decrypting anything.
      secrets = lib.mapAttrs (_: files: map (s: s.key) files) (
        lib.groupBy (s: if s.sopsFile == cfg.cluster.secretsFile then "cluster" else "host") (
          lib.mapAttrsToList (_: s: { inherit (s) key sopsFile; }) secrets
        )
      );
    };

    assertions = [
      {
        assertion = config.ethpandaops.host.environment == node.env;
        message = "ethpandaops.fleet: ethpandaops.host.environment must be the host's environment, ${node.env}: scrapes label it so, and the host states it.";
      }
      {
        assertion = config.networking.hostName == node.configName;
        message = "ethpandaops.fleet: networking.hostName must be the configuration's name, ${node.configName}: comin builds nixosConfigurations.<host name>.";
      }
      {
        assertion = lib.any (u: u.sudo) (lib.attrValues config.ethpandaops.users);
        message = "ethpandaops.fleet: no account in ethpandaops.users has sudo (users.nix): nobody could administer ${node.configName} once it's installed.";
      }
    ];
  };
}
