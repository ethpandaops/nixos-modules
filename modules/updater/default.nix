# Jobs on timers against GitHub repositories, which push only through one
# small process that holds the GitHub App keys and enforces each job's
# limits. Run it on one dedicated host to take every write off CI runners.
#
# Three parts:
#   - a decider per task, updater-<repository>-<task>.service: a oneshot
#     on a timer, as the repository's own user (updater-<repository>), with
#     no credential for GitHub: only the secrets its task lists in
#     credentials, such as a webhook URL, which systemd loads for that unit
#     alone. updater-run fetches the repository with a read token
#     the pusher gives it, holds while the hold file is on the default
#     branch's tip, and otherwise runs the task's command at that tip. The
#     command calls updater-push for each ref it wants moved, and
#     updater-propose for the pull request of each proposal it pushed.
#   - the pusher (updater/pusher.py), one instance per connection on
#     /run/updater/pusher.sock, which only the deciders' group `updater`
#     may open. It's the only process with the keys: the caller's uid says
#     which repository a request may concern and its unit which task, and
#     every update must pass that task's rules (updater/rules.py) before it
#     pushes with a token for that repository alone. Which rules apply
#     depends on the ref's class (the default branch, a proposal, a deploy
#     branch or a state branch), which this module works out for each of a
#     task's refs, refusing a configuration that leaves one in no class or
#     in two. Likewise it opens, updates and closes the pull request (or
#     issue) proposing one of the task's proposal branches into the default
#     branch, with a token for that repository's pull requests and issues
#     that can read its contents too, as GitHub opens a pull request only
#     for a token that can read its branch. A repository whose apply is
#     false only says what it would do, after rehearsing each push with a
#     write token and git push --dry-run. While the hold file is on the
#     default branch, the pusher refuses every push.
#   - metrics: each task's ExecStopPost (with full privileges, running this
#     module's code, never the repository's) writes updater_* from the run's
#     outcome and the facts its command reported (metrics.sh), and the
#     pusher's turns the refusals it counted into
#     updater_pusher_refusals_total.
#
# The jobs' code comes from the repositories they govern, so the trust line
# is the repository: anything a task runs can act as its repository's user,
# and so ask for that repository's read token. Every task of a repository
# runs as that user in one state directory, so such code can also change
# what another of its tasks runs next (that task's checkout, its git hooks).
# A task's own rules hold its job to its refs against the job's mistakes;
# against code acting as the user, the limit is what any of the
# repository's tasks may push. What it can't do is write anything all of
# them refuse, read another repository, or read a key.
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

  # The client's commands on each task's PATH: updater-push and
  # updater-propose ask the pusher to write, updater-read-token for a token
  # to read the repository with (as ci/lib.sh's gh does).
  client =
    name: op:
    pkgs.writeShellApplication {
      inherit name;
      runtimeInputs = [
        pkgs.git
        python
      ];
      text = ''
        exec python3 ${src}/client.py ${op} "$@"
      '';
    };
  push = client "updater-push" "push";
  propose = client "updater-propose" "propose";
  readToken = client "updater-read-token" "read-token";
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
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gawk
      pkgs.jq
      # systemd-analyze calendar: how often a task's schedule fires.
      config.systemd.package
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
          holdFile
          ;
        user = "updater-${name}";
        remote = remoteOf r;
        tasks = lib.mapAttrs (task: t: {
          unit = "${unitOf name task}.service";
          # Each pattern with its class, as worked out here, so the pusher
          # applies exactly the rules this module checked the settings for.
          refs = lib.mapAttrs (_: c: c.class) (classify r t);
          inherit (t) paths;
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

  # Ref patterns as sets of refs. A pattern ending in * is a prefix, matching
  # every longer ref that starts with what comes before the *; any other is
  # one exact ref. Two patterns overlap when some ref matches both: two exact
  # refs when they're equal; an exact ref and a prefix when the ref starts
  # with the prefix and is longer; two prefixes when one starts with the
  # other, since the longer prefix followed by any name matches both. A
  # pattern is inside another when every ref it matches, the other matches
  # too: an exact ref when the two overlap, a prefix when the other is a
  # prefix its own starts with.
  parsePattern = p: {
    exact = !lib.hasSuffix "*" p;
    prefix = lib.removeSuffix "*" p;
  };
  overlaps =
    a: b:
    let
      x = parsePattern a;
      y = parsePattern b;
    in
    if x.exact && y.exact then
      a == b
    else if x.exact then
      lib.hasPrefix y.prefix a && a != y.prefix
    else if y.exact then
      lib.hasPrefix x.prefix b && b != x.prefix
    else
      lib.hasPrefix x.prefix y.prefix || lib.hasPrefix y.prefix x.prefix;
  inside =
    a: b:
    let
      x = parsePattern a;
      y = parsePattern b;
    in
    if x.exact then overlaps a b else !y.exact && lib.hasPrefix y.prefix x.prefix;

  # The branches hosts apply by default (../deploy/branches.nix): the deploy
  # module's deploy, lib.mkFleet's deploy/<host> and the testing-<host> comin
  # applies with `test`. No state branch or proposal may be one.
  hostBranches =
    let
      b = import ../deploy/branches.nix;
    in
    map (n: "refs/heads/${n}") [
      b.branch
      (b.fleetBranch "*")
      (b.testingBranch "*")
    ];
  hostBranchList = lib.concatStringsSep ", " hostBranches;
  hostBranchesIn = p: lib.filter (overlaps p) hostBranches;

  # A task's ref classes, each a list of patterns. A ref's class decides
  # which of the pusher's rules its updates get (updater/rules.py).
  classesOf = r: t: {
    default = [ "refs/heads/${r.defaultBranch}" ];
    proposal = lib.optional (t.proposalPrefix != null) "${t.proposalPrefix}*";
    deploy = t.deployRefs;
    state = t.stateRefs;
  };
  # Each of a task's refs patterns with the one class that holds all of it
  # and that no other class overlaps; otherwise class is null and why says
  # what's wrong.
  classify =
    r: t:
    let
      classes = classesOf r t;
      names = lib.attrNames classes;
    in
    lib.genAttrs t.refs (
      ref:
      let
        overlapped = lib.filter (c: lib.any (overlaps ref) classes.${c}) names;
        holding = lib.filter (c: lib.any (inside ref) classes.${c}) names;
      in
      if lib.length overlapped == 1 && holding == overlapped then
        {
          class = lib.head overlapped;
          why = null;
        }
      else
        {
          class = null;
          why =
            if overlapped == [ ] then
              "in no class"
            else if lib.length overlapped > 1 then
              "in more than one class (${lib.concatStringsSep " and " overlapped})"
            else
              "only partly in one class (${lib.head overlapped})";
        }
    );

  # A secret's file on the host (what: its option; noun: what it holds), as
  # systemd loads it: never a Nix path or a path in the store, which every
  # user on the host can read.
  outsideStore = what: noun: path: {
    assertion = !builtins.isPath path && !lib.hasPrefix "${builtins.storeDir}/" path;
    message = "${what} is ${
      if builtins.isPath path then "a Nix path, which goes to the store" else "in the Nix store"
    }, where every user on the host can read it. Give the ${noun}'s path on the host, such as a sops secret's.";
  };

  # Every secret's file: the keys, and every task's credentials. No task can
  # reach any of them: systemd reads a task's own credentials before it
  # sandboxes the unit. toString: a Nix path (refused) must not reach the
  # store here.
  secretFiles = lib.unique (
    lib.mapAttrsToList (_: r: toString r.keyFile) repos
    ++ lib.concatMap (
      r: lib.concatMap (t: map toString (lib.attrValues t.credentials)) (lib.attrValues r.tasks)
    ) (lib.attrValues repos)
  );

  # A task's refs each in one class, and no state branch or proposal that
  # could be a branch hosts apply: such a branch would take any content (a
  # state branch's paths are free) or be rewritten (a proposal's history is).
  # Its credentials are named as variables, and outside the store.
  taskAssertions =
    name: r: task: t:
    let
      at = "ethpandaops.updater.repositories.${name}.tasks.${task}";
      # what: the option; value: as set; p: the refs it holds, as a pattern.
      hostBranch = what: value: p: {
        assertion = hostBranchesIn p == [ ];
        message = "${at}.${what}: ${value} could hold ${lib.concatStringsSep " or " (hostBranchesIn p)}, which hosts apply by default. A branch a host applies belongs in deployRefs.";
      };
    in
    lib.mapAttrsToList (ref: c: {
      assertion = c.class != null;
      message = "${at}.refs: ${ref} is ${c.why}. Each pattern is exactly one of the default branch (refs/heads/${r.defaultBranch}), under proposalPrefix, matched by deployRefs or matched by stateRefs: its class decides the rules its updates get.";
    }) (classify r t)
    ++ map (p: hostBranch "stateRefs" p p) t.stateRefs
    ++ lib.optional (t.proposalPrefix != null) (
      hostBranch "proposalPrefix" t.proposalPrefix "${t.proposalPrefix}*"
    )
    ++ lib.concatLists (
      lib.mapAttrsToList (cred: path: [
        {
          assertion = builtins.match "[A-Za-z_][A-Za-z0-9_]*" cred != null;
          message = "${at}.credentials.\"${cred}\": a credential's name is an environment variable's (letters, digits and _, not starting with a digit): the command finds it at \$${cred}_FILE.";
        }
        (outsideStore "${at}.credentials.${cred}" "secret" path)
      ]) t.credentials
    );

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
        description = "What to run in the checkout, at the default branch's tip, as the repository's user, such as one of this flake's daily jobs (ci/, which `ci/lib.sh` runs through the pusher when UPDATER_TASK is set). It calls `updater-push` for each ref it wants moved, `updater-propose` to open, update or close a proposal's pull request, and `updater-read-token` for a token to read the repository with. It sees UPDATER_REPOSITORY, UPDATER_TASK, UPDATER_APPLY (1 or 0), UPDATER_DEFAULT_BRANCH, UPDATER_PROPOSAL_PREFIX (empty for none), UPDATER_SUMMARY (a file in the task's state directory for the run's summary), UPDATER_FACTS (a file there for one JSON object of facts for the task's metrics, such as bump-modules' waiting_since and upstream_check_ok, which become updater_waiting_since_timestamp_seconds and updater_upstream_check_ok), GH_REPO (the slug), and <name>_FILE for each of its credentials.";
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
        description = "The refs the task may update: an exact refs/heads/<branch>, or a prefix ending in /*. Each pattern is exactly one class, which decides the rules its updates get: the default branch, a proposal (under proposalPrefix), a deploy branch (deployRefs) or a state branch (stateRefs). Evaluation fails for a pattern in no class, only partly in one, or in two.";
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
        description = "Refs under this prefix are proposals: the task may create, force-update and delete them, and their changes must stay within paths. Every other ref only fast-forwards. Evaluation fails for a prefix that could hold a branch hosts apply by default (${hostBranchList}).";
      };
      deployRefs = lib.mkOption {
        type = lib.types.listOf refPattern;
        default = [ ];
        example = [ "refs/heads/deploy/*" ];
        description = "Deploy branches: each moves only to a commit already on the default branch, and only with the system the host built from it (`updater-push --toplevel`). Every branch a host applies belongs here.";
      };
      stateRefs = lib.mkOption {
        type = lib.types.listOf refPattern;
        default = [ ];
        example = [ "refs/heads/rollout-state" ];
        description = "Branches no host ever applies, such as a rollout's state branch: each only fast-forwards and keeps the flake.lock rule, but may change any path. Evaluation fails for one that could hold a branch hosts apply by default (${hostBranchList}); a host's branch named otherwise can't be seen from here, so it's on you to keep it out. A branch a host applies belongs in deployRefs.";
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
        description = "Environment for the command, such as the identity its commits carry. It's in the Nix store, which every user on the host can read: a secret goes in credentials.";
      };
      credentials = lib.mkOption {
        type = lib.types.attrsOf lib.types.path;
        default = { };
        example = {
          ROLLOUT_DISCORD_WEBHOOK = "/run/secrets/promoter-webhook";
          KUBECONFIG = "/run/secrets/promoter-kubeconfig";
        };
        description = ''
          Secrets for the command, by name: each a file on the host, such as a sops secret's path, never a Nix path or a store path (evaluation fails for either). systemd loads each with LoadCredential into the run's credentials directory, which the repository's user can read; no task can read the files themselves, nor the keys.

          A repository is the boundary a credential is kept within, not a task: every task of a repository runs as its user, so while this task runs, the repository's other tasks can read its credentials directory too. Another repository's tasks can't. That is the boundary that holds anyway: every task of a repository runs code its own flake.lock picks, so whoever controls that repository could have this task itself read the credential. Give a task a secret only if the repository it runs for may have it.

          The command finds each at the path in <name>_FILE: ROLLOUT_DISCORD_WEBHOOK above as $ROLLOUT_DISCORD_WEBHOOK_FILE, which is $CREDENTIALS_DIRECTORY/ROLLOUT_DISCORD_WEBHOOK. A name is an environment variable's (letters, digits and _). A program that takes a secret's path in a variable of its own gets it from environment with systemd's %d, the credentials directory: `environment.KUBECONFIG = "%d/KUBECONFIG"` for kubectl.
        '';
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
        description = "Push what the rules allow. Off, the pusher checks every request and answers what it would push (a dry run), after rehearsing the push: it mints the write token and runs the same git push with --dry-run, which GitHub answers only for a token that may push, and which moves no ref. So a key or installation that can't write fails the dry run, before this is on. A rehearsal can't see branch protection or rulesets, which GitHub applies only to a real push.";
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
        description = "A path in the repository: while it's on the default branch's tip, no task of the repository runs (the outcome is held), and the pusher refuses every push to the repository, from a run that started before the file landed too.";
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
    jobs = lib.mkOption {
      type = lib.types.attrsOf lib.types.package;
      readOnly = true;
      default = import ../../ci { inherit pkgs lib; };
      defaultText = lib.literalMD "the daily jobs' scripts (ci/) at this module's revision";
      description = "The daily jobs (ci/) at this module's revision, such as jobs.refresh-keys: for a task that runs the host's own copy of a job rather than the one the repository's flake.lock pins.";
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
            (outsideStore "ethpandaops.updater.repositories.${name}.keyFile" "key" r.keyFile)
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
          ++ lib.concatLists (lib.mapAttrsToList (task: t: taskAssertions name r task t) r.tasks)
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
            propose
            readToken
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
          # Each credential's file, by systemd's %d (the unit's credentials
          # directory): the path, never the secret.
          // lib.mapAttrs' (cred: _: lib.nameValuePair "${cred}_FILE" "%d/${cred}") t.credentials
          // {
            UPDATER_REPOSITORY = name;
            UPDATER_TASK = task;
            UPDATER_APPLY = if r.apply then "1" else "0";
            UPDATER_REMOTE = remoteOf r;
            UPDATER_GIT_URL = cfg.gitUrl;
            UPDATER_DEFAULT_BRANCH = r.defaultBranch;
            UPDATER_HOLD_FILE = toString r.holdFile;
            # Empty for a task without proposals.
            UPDATER_PROPOSAL_PREFIX = toString t.proposalPrefix;
            UPDATER_SOCKET = socketPath;
            # The repository gh reads, with updater-read-token's token.
            GH_REPO = r.slug;
          };
          serviceConfig = sandbox // {
            # One run at a time: starting a oneshot that's running waits for it.
            Type = "oneshot";
            User = "updater-${name}";
            Group = "updater-${name}";
            ExecStart = "${lib.getExe run} ${utils.escapeSystemdExecArgs t.command}";
            # The module's code, not the repository's, with the privileges
            # to write the textfile directory.
            ExecStopPost = "+${lib.getExe taskMetrics} ${name} ${task} ${if r.apply then "1" else "0"} ${stateOf name}/${task}/outcome.json ${
              utils.escapeSystemdExecArgs [ t.schedule ]
            }";
            StateDirectory = "updater-${name}";
            StateDirectoryMode = "0700";
            ReadWritePaths = [ (stateOf name) ];
            # The task's own secrets, read by systemd before it sandboxes the
            # unit. toString: a Nix path (refused above) must not reach the
            # store here.
            LoadCredential = lib.mkIf (t.credentials != { }) (
              lib.mapAttrsToList (cred: path: "${cred}:${toString path}") t.credentials
            );
            # The keys are the pusher's alone, and credentials reach a task
            # only through a credentials directory, whatever their files'
            # modes: its own, or one of its repository's other tasks' while
            # that runs (the credentials option says why that's the
            # boundary).
            InaccessiblePaths = map (p: "-${p}") secretFiles;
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
