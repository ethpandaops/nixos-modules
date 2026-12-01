# Jobs on timers against GitHub repositories, which push only through one
# small process that holds the GitHub App keys and enforces each job's
# limits. Run it on one dedicated host to take every write off CI runners.
#
# Three parts:
#   - a decider per task, updater-<repository>-<task>.service: a oneshot
#     on a timer, as the repository's own user (updater-<repository>), with
#     no credential. updater-run fetches the repository with a read token
#     the pusher gives it, holds while the hold file is on the default
#     branch's tip, and otherwise runs the task's command at that tip. The
#     command calls updater-push for each ref it wants moved.
#   - the pusher (updater/pusher.py), one instance per connection on
#     /run/updater/pusher.sock, which only the deciders' group `updater`
#     may open. It's the only process with the keys: the caller's uid says
#     which repository a request may concern and its unit which task, and
#     every update must pass that task's rules (updater/rules.py) before it
#     pushes with a token for that repository alone. A repository whose
#     apply is false only says what it would push.
#   - metrics: each task's ExecStopPost (with full privileges, running this
#     module's code, never the repository's) writes updater_* from the run's
#     outcome, and the pusher's turns the refusals it counted into
#     updater_pusher_refusals_total.
#
# The jobs' code comes from the repositories they govern, so the trust line
# is the repository: anything a task runs can act as its repository's user,
# and so ask for that repository's read token. What it can't do is write
# anything its task's rules refuse, read another repository, or read a key.
{
  config,
  lib,
  pkgs,
  utils,
  ...
}:
let
  cfg = config.ethpandaops.updater;
  repos = cfg.repositories;
  socketPath = "/run/updater/pusher.sock";
  stateOf = name: "/var/lib/updater-${name}";
  unitOf = name: task: "updater-${name}-${task}";
  remoteOf = r: "${lib.removeSuffix "/" cfg.gitUrl}/${r.slug}.git";

  # Only what runs, so a change to the tests doesn't change the systems.
  src = lib.fileset.toSource {
    root = ../../updater;
    fileset = lib.fileset.unions [
      ../../updater/client.py
      ../../updater/github.py
      ../../updater/pusher.py
      ../../updater/rules.py
    ];
  };
  python = pkgs.python3;

  push = pkgs.writeShellApplication {
    name = "updater-push";
    runtimeInputs = [
      pkgs.git
      python
    ];
    text = ''
      exec python3 ${src}/client.py push "$@"
    '';
  };
  run = pkgs.writeShellApplication {
    name = "updater-run";
    runtimeInputs = with pkgs; [
      coreutils
      git
      jq
      python
    ];
    text = ''
      CLIENT=${src}/client.py
      ${builtins.readFile ./run.sh}
    '';
  };
  taskMetrics = pkgs.writeShellApplication {
    name = "updater-metrics";
    runtimeInputs = with pkgs; [
      coreutils
      gawk
      jq
    ];
    text = ''
      ${config.ethpandaops.lib.shell}
      ${builtins.readFile ./metrics.sh}
    '';
  };
  pusherMetrics = pkgs.writeShellApplication {
    name = "updater-pusher-metrics";
    runtimeInputs = with pkgs; [
      coreutils
      jq
    ];
    text = ''
      STATE=/var/lib/updater-pusher
      TASKS=${
        pkgs.writeText "updater-tasks.json" (
          builtins.toJSON (lib.mapAttrs (_: r: lib.attrNames r.tasks) repos)
        )
      }
      ${config.ethpandaops.lib.shell}
      ${builtins.readFile ./pusher-metrics.sh}
    '';
  };

  pusherConfig = pkgs.writeText "updater-pusher.json" (
    builtins.toJSON {
      inherit (cfg) apiUrl gitUrl;
      repositories = lib.mapAttrs (name: r: {
        inherit (r)
          slug
          appId
          installationId
          apply
          defaultBranch
          ;
        user = "updater-${name}";
        remote = remoteOf r;
        tasks = lib.mapAttrs (task: t: {
          unit = "${unitOf name task}.service";
          inherit (t)
            refs
            paths
            proposalPrefix
            deployRefs
            ;
        }) r.tasks;
      }) repos;
    }
  );

  # Every task's unit, for the checks on names.
  units = lib.concatLists (
    lib.mapAttrsToList (name: r: map (unitOf name) (lib.attrNames r.tasks)) repos
  );

  # An exact branch, or a prefix ending in /*.
  refPattern = lib.types.strMatching "refs/heads/([^*]*[^*/]|([^*]+/)?[*])";

  # Sandboxing every decider and the pusher share.
  sandbox = {
    ProtectSystem = "strict";
    ProtectHome = true;
    PrivateTmp = true;
    PrivateDevices = true;
    NoNewPrivileges = true;
    RestrictAddressFamilies = [
      "AF_UNIX"
      "AF_INET"
      "AF_INET6"
    ];
    ProtectKernelTunables = true;
    ProtectKernelModules = true;
    ProtectKernelLogs = true;
    ProtectControlGroups = true;
    ProtectClock = true;
    ProtectHostname = true;
    RestrictNamespaces = true;
    RestrictRealtime = true;
    RestrictSUIDSGID = true;
    LockPersonality = true;
    PrivateIPC = true;
    RemoveIPC = true;
    SystemCallArchitectures = "native";
    SystemCallFilter = [ "@system-service" ];
    SystemCallErrorNumber = "EPERM";
    CapabilityBoundingSet = "";
    UMask = "0077";
  };

  taskOptions = {
    options = {
      command = lib.mkOption {
        type = lib.types.nonEmptyListOf lib.types.str;
        example = [
          "nix"
          "run"
          ".#update"
        ];
        description = "What to run in the checkout, at the default branch's tip, as the repository's user. It calls `updater-push` for each ref it wants moved, and sees UPDATER_REPOSITORY, UPDATER_TASK and UPDATER_APPLY (1 or 0).";
      };
      schedule = lib.mkOption {
        type = lib.types.str;
        example = "daily";
        description = "When to run (systemd OnCalendar). A run missed while the host was off runs at boot.";
      };
      refs = lib.mkOption {
        type = lib.types.nonEmptyListOf refPattern;
        example = [
          "refs/heads/master"
          "refs/heads/update/*"
        ];
        description = "The refs the task may update: an exact refs/heads/<branch>, or a prefix ending in /*.";
      };
      paths = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [
          "flake.lock"
          "keys/*.keys"
        ];
        description = "Globs every path a change to the default branch or a proposal may touch, from the repository's root: * within a path segment, ** across segments. With none, such a change can't touch anything.";
      };
      proposalPrefix = lib.mkOption {
        type = lib.types.nullOr (lib.types.strMatching "refs/heads/.+/");
        default = null;
        example = "refs/heads/update/";
        description = "Refs under this prefix are proposals: the task may create, force-update and delete them. Every other ref only fast-forwards.";
      };
      deployRefs = lib.mkOption {
        type = lib.types.listOf refPattern;
        default = [ ];
        example = [ "refs/heads/deploy/*" ];
        description = "Deploy branches among the refs: each moves only to a commit already on the default branch, and only with the system the host built from it (`updater-push --toplevel`).";
      };
      memoryMax = lib.mkOption {
        type = lib.types.str;
        default = "4G";
        description = "The run's memory limit (MemoryMax). Evaluating a NixOS system takes a few GB.";
      };
      runtimeMax = lib.mkOption {
        type = lib.types.str;
        default = "1h";
        description = "How long a run may take before systemd stops it (TimeoutStartSec, a oneshot's RuntimeMaxSec); it counts as an error.";
      };
      environment = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = { };
        example = {
          GIT_AUTHOR_NAME = "updater";
          GIT_AUTHOR_EMAIL = "updater@example.org";
          GIT_COMMITTER_NAME = "updater";
          GIT_COMMITTER_EMAIL = "updater@example.org";
        };
        description = "Environment for the command, such as the identity its commits carry.";
      };
    };
  };

  repositoryOptions = {
    options = {
      slug = lib.mkOption {
        type = lib.types.strMatching "[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+";
        example = "example/fleet-a";
        description = "The repository on GitHub, owner/name.";
      };
      appId = lib.mkOption {
        type = lib.types.ints.positive;
        description = "The GitHub App's ID.";
      };
      installationId = lib.mkOption {
        type = lib.types.ints.positive;
        description = "The App's installation on the repository's owner.";
      };
      keyFile = lib.mkOption {
        type = lib.types.path;
        example = "/run/secrets/updater-app-key";
        description = "The App's PEM private key on the host, such as a sops secret's path. Only the pusher reads it, as a systemd credential; never a Nix store path, which every user can read.";
      };
      apply = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Push what the rules allow. Off, the pusher checks every request and answers what it would push (a dry run).";
      };
      defaultBranch = lib.mkOption {
        type = lib.types.strMatching "[A-Za-z0-9._/-]+";
        default = "master";
        description = "The branch tasks start from, and deploy branches move along.";
      };
      holdFile = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = ".updater-hold";
        description = "A path in the repository: while it's on the default branch's tip, no task of the repository runs (the outcome is held).";
      };
      tasks = lib.mkOption {
        type = lib.types.attrsOf (lib.types.submodule taskOptions);
        default = { };
        description = "The jobs, each a unit updater-<repository>-<task> on its own timer with its own rules.";
      };
    };
  };
in
{
  imports = [ ../metrics.nix ];

  options.ethpandaops.updater = {
    enable = lib.mkEnableOption "jobs on timers against GitHub repositories, which push only through a pusher that holds the GitHub App keys";
    apiUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://api.github.com";
      description = "GitHub's REST API, where the pusher asks for installation tokens.";
    };
    gitUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://github.com";
      description = "Where the repositories are, as <gitUrl>/<slug>.git.";
    };
    repositories = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule repositoryOptions);
      default = { };
      example = lib.literalExpression ''
        {
          fleet-a = {
            slug = "example/fleet-a";
            appId = 123456;
            installationId = 7890123;
            keyFile = config.sops.secrets.updater-app-key.path;
            apply = true;
            holdFile = ".updater-hold";
            tasks.nixpkgs = {
              command = [ "nix" "run" ".#update-nixpkgs" ];
              schedule = "Mon..Fri 06:00";
              refs = [ "refs/heads/update/*" ];
              paths = [ "flake.lock" ];
              proposalPrefix = "refs/heads/update/";
            };
          };
        }
      '';
      description = "The repositories, by a short name: its user is updater-<name>, its key credential <name>-key.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions =
      lib.concatLists (
        lib.mapAttrsToList (
          name: r:
          [
            {
              assertion = !builtins.isPath r.keyFile && !lib.hasPrefix "${builtins.storeDir}/" r.keyFile;
              message = "ethpandaops.updater.repositories.${name}.keyFile is ${
                if builtins.isPath r.keyFile then "a Nix path, which goes to the store" else "in the Nix store"
              }, where every user on the host can read it. Give the key's path on the host, such as a sops secret's.";
            }
            {
              assertion = builtins.match "[a-z0-9][a-z0-9-]*" name != null && name != "pusher";
              message = "ethpandaops.updater.repositories.\"${name}\": a repository's name is lowercase letters, digits and -, and not \"pusher\" (it names users and units).";
            }
            {
              assertion = lib.stringLength "updater-${name}" <= 32;
              message = "ethpandaops.updater.repositories.${name}: updater-${name} is too long for a user name (32 characters).";
            }
          ]
          ++ lib.mapAttrsToList (task: _: {
            assertion = builtins.match "[a-z0-9][a-z0-9-]*" task != null;
            message = "ethpandaops.updater.repositories.${name}.tasks.\"${task}\": a task's name is lowercase letters, digits and -.";
          }) r.tasks
        ) repos
      )
      ++ [
        {
          assertion = lib.length units == lib.length (lib.unique units);
          message = "ethpandaops.updater: two repository and task names make the same unit name (${
            toString (lib.filter (u: lib.count (v: v == u) units > 1) (lib.unique units))
          }).";
        }
      ];

    # Tasks build through the Nix daemon, and the pusher asks it whether a
    # deploy's system is valid. base lets only people's accounts use the
    # daemon; this adds the updater's users to that list. A list here
    # replaces Nix's default of every user, so a host without base that
    # wants others on the daemon lists them too.
    nix.settings.allowed-users = [
      "@updater"
      "updater-pusher"
    ];

    users.groups = {
      updater = { };
      updater-pusher = { };
    }
    // lib.mapAttrs' (name: _: lib.nameValuePair "updater-${name}" { }) repos;
    users.users = {
      updater-pusher = {
        isSystemUser = true;
        group = "updater-pusher";
      };
    }
    // lib.mapAttrs' (
      name: _:
      lib.nameValuePair "updater-${name}" {
        isSystemUser = true;
        group = "updater-${name}";
        # The group that may open the pusher's socket.
        extraGroups = [ "updater" ];
        home = stateOf name;
      }
    ) repos;

    systemd.sockets.updater-pusher = {
      description = "The updater's pusher, which holds the GitHub App keys";
      wantedBy = [ "sockets.target" ];
      socketConfig = {
        ListenStream = socketPath;
        SocketGroup = "updater";
        SocketMode = "0660";
        Accept = true;
        # Every series from the start, before the first request.
        ExecStartPost = lib.getExe pusherMetrics;
      };
    };

    systemd.services = {
      "updater-pusher@" = {
        description = "The updater's pusher, for one request";
        path = [
          pkgs.git
          pkgs.openssl
          config.nix.package
        ];
        environment = {
          HOME = "/var/lib/updater-pusher";
          # nix-store --check-validity asks the daemon: the store's database
          # is read-only here.
          NIX_REMOTE = "daemon";
        };
        serviceConfig = sandbox // {
          ExecStart = "${python.interpreter} ${src}/pusher.py ${pusherConfig}";
          ExecStopPost = "+${lib.getExe pusherMetrics}";
          User = "updater-pusher";
          Group = "updater-pusher";
          StandardInput = "socket";
          StandardOutput = "socket";
          StandardError = "journal";
          # toString: a Nix path (refused above) must not reach the store here.
          LoadCredential = lib.mapAttrsToList (name: r: "${name}-key:${toString r.keyFile}") repos;
          StateDirectory = "updater-pusher";
          StateDirectoryMode = "0700";
          # Mirrors of the repositories, which the rules read.
          ReadWritePaths = [ "/var/lib/updater-pusher" ];
          RuntimeMaxSec = "20min";
          MemoryMax = "2G";
          MemoryDenyWriteExecute = true;
          # Not ProtectProc=invisible: the pusher reads the caller's
          # /proc/<pid>/cgroup to tell which task's unit it runs in.
        };
      };
    }
    // lib.concatMapAttrs (
      name: r:
      lib.mapAttrs' (
        task: t:
        lib.nameValuePair (unitOf name task) {
          description = "Updater: ${task} on ${r.slug}";
          wants = [
            "network-online.target"
            "updater-pusher.socket"
          ];
          after = [
            "network-online.target"
            "updater-pusher.socket"
          ];
          startLimitIntervalSec = 0;
          path = [
            push
            pkgs.bash
            pkgs.coreutils
            pkgs.git
            config.nix.package
          ];
          environment = {
            HOME = stateOf name;
            # Builds go through the daemon; the store is read-only here.
            NIX_REMOTE = "daemon";
          }
          // t.environment
          // {
            UPDATER_REPOSITORY = name;
            UPDATER_TASK = task;
            UPDATER_APPLY = if r.apply then "1" else "0";
            UPDATER_REMOTE = remoteOf r;
            UPDATER_GIT_URL = cfg.gitUrl;
            UPDATER_DEFAULT_BRANCH = r.defaultBranch;
            UPDATER_HOLD_FILE = toString r.holdFile;
            UPDATER_SOCKET = socketPath;
          };
          serviceConfig = sandbox // {
            # One run at a time: starting a oneshot that's running waits for it.
            Type = "oneshot";
            User = "updater-${name}";
            Group = "updater-${name}";
            ExecStart = "${lib.getExe run} ${utils.escapeSystemdExecArgs t.command}";
            # The module's code, not the repository's, with the privileges
            # to write the textfile directory.
            ExecStopPost = "+${lib.getExe taskMetrics} ${name} ${task} ${if r.apply then "1" else "0"} ${stateOf name}/${task}/outcome.json";
            StateDirectory = "updater-${name}";
            StateDirectoryMode = "0700";
            ReadWritePaths = [ (stateOf name) ];
            # The keys are the pusher's alone, whatever their files' modes.
            InaccessiblePaths = lib.mapAttrsToList (_: r': "-${toString r'.keyFile}") repos;
            ProtectProc = "invisible";
            MemoryMax = t.memoryMax;
            # A oneshot's run is its start, so this is its RuntimeMaxSec,
            # which systemd ignores for Type=oneshot.
            TimeoutStartSec = t.runtimeMax;
          };
        }
      ) r.tasks
    ) repos;

    systemd.timers = lib.concatMapAttrs (
      name: r:
      lib.mapAttrs' (
        task: t:
        lib.nameValuePair (unitOf name task) {
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnCalendar = t.schedule;
            Persistent = true;
          };
        }
      ) r.tasks
    ) repos;
  };
}
