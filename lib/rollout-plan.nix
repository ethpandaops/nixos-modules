# lib.rolloutPlan: the plan a fleet's promoter follows (rollout/promoter),
# from what every host says about itself. In the fleet's flake:
#
#   rolloutPlan = nixos-modules.lib.rolloutPlan {
#     hosts = self.nixosConfigurations;
#     environments = [ "staging" "production" ];
#     groups = [ "small" "large" "server" ];
#     last = [ "precious" ];
#   };
#
# and `nix eval --json .#rolloutPlan` is what the promoter reads.
#
# Every host must be a Kubernetes node (ethpandaops.kubernetes.nodeName): the
# promoter reads what a host runs, and whether it's healthy and ready, from
# the annotations node-report writes on its Node.
#
# Order, outermost first: environment (ethpandaops.host.environment, in
# `environments` order; a later one takes only commits the one before
# converged on and soaked), then waves: the canaries (ethpandaops.rollout.
# canary, cheapest group first, a `last` group's after the rest), each
# element of `groups` in order (a group, its `lead` host first, or a list of
# groups that roll as one wave, in the list's order), groups not listed,
# then the `last` groups but their canaries. One host moves at a time per
# environment, or a batch of one wave's hosts for a class `batch` lists.
#
# A change's class decides the soak. classify compares a host's fingerprint
# (ethpandaops.fingerprint) at the commit it runs and at the target: none when
# the revision-free system is the same, otherwise the most disruptive class
# whose `fields` differ (or whose `series` fields differ in major.minor). A
# class can name groups that go `first` and fields it must not be mixed with
# (`alone`). Every field a class names must be a key of every host's
# fingerprint, or evaluation stops: a key a fleet adds (a k3s version, say)
# comes from a module of its own. Soaks are minutes: per canary (and, with group canaries, per
# wave's first host, then one bake at the wave's end), the extra for a later
# environment's first canary, and the promote soak before the next
# environment may take a commit.
{ lib }:
{
  hosts,
  environments ? [
    "staging"
    "production"
  ],
  groups ? [ ],
  last ? [ ],
  groupCanaries ? true,
  classes ? [
    { name = "switch"; }
    {
      name = "reboot";
      fields = [
        "kernel"
        "initrd"
        "systemd"
        "kernelParams"
        "kernelModules"
        "inhibitors"
      ];
    }
    {
      name = "kernel-series";
      series = [ "kernelVersion" ];
    }
    {
      name = "release";
      fields = [ "nixosRelease" ];
    }
  ],
  soak ? { },
  canaryExtra ? { },
  promote ? { },
  urgent ? { },
  # env -> { days = [ 1 2 3 4 5 ]; start = "08:00"; end = "17:00"; fromClass = "reboot"; }, UTC, Monday is 1.
  windows ? { },
  # kured's flags, in minutes, for the lock and drain budgets.
  kured ? { },
  budgets ? { },
  # How many hosts of one wave may be in flight at once, by class, such as
  # { switch = 3; }; a class it doesn't list moves one host at a time. Only
  # classes before reboot: a halt can't stop kured rebooting a host whose
  # new boot is already staged, so a reboot moves alone. Never the
  # canaries, nor while a wave's first host soaks (groupCanaries) or a host
  # in flight reports failed health, and never two hosts carrying pods of
  # one Deployment, StatefulSet or PodDisruptionBudget.
  batch ? { },
  # The environments that take a commit only once a person approved it
  # (host-promote --action approve --commit <commit>), such as
  # [ "production" ]; each one after the first, which takes master's newest
  # commit whose check passed. Empty, the default: only a commit that
  # changes an environment more than the one before saw waits for one.
  approveEvery ? [ ],
  # The kinds of alarm a host must not report to move (the
  # nixos.ethpandaops.io/alarms annotation the Node reporter writes; its
  # kinds are in alarmKinds below and modules/rollout/node-report.nix),
  # such as [ "smart" "raid-degraded" "disk-full" ]: what makes a move unsafe
  # and a deploy can't fix. A kind's `stale` and `check-failed` alarms count,
  # and with any kind listed, so does a report that's missing, more than 15
  # minutes old or from the future. A host that moved must keep reporting
  # none of them to settle. Empty, the default, turns the gate off.
  #
  # Turn it on in two steps: first let every environment converge on a
  # nixos-modules whose Node reporter writes alarms, with this still empty,
  # then list the kinds. Listed any earlier, every host waits for an alarms
  # report only the roll it's blocking would bring.
  alarms ? [ ],
  sourceBranch ? "master",
  stateBranch ? "rollout-state",
  holdFile ? "rollout/hold",
  checkWorkflow ? "check.yaml",
  vulnixWhitelist ? null,
}:
let
  info = lib.mapAttrs (
    _: host:
    let
      c = host.config;
      readiness = lib.filter (check: check.enable && check.kind == "readiness") (
        lib.attrValues (c.ethpandaops.checks or { })
      );
      trial = c.ethpandaops.reboot.trial or { enable = false; };
    in
    {
      env = c.ethpandaops.host.environment;
      fleet = c.ethpandaops.host.fleet;
      inherit (c.ethpandaops.rollout) group canary lead;
      node = c.ethpandaops.kubernetes.nodeName;
      deployBranch = c.ethpandaops.deploy.branch;
      # lib.mkFleet's host.json says whether the host runs this configuration
      # yet. `fleet install` pushes its deploy branch first, so an installed
      # one without its branch is a fault, and one that isn't installed has
      # none yet. For any other host it's null: a host without its branch
      # may not be migrated yet, and the promoter fails only when none of
      # them has one.
      installed = c.ethpandaops.fleet.inventory.installed or null;
      readinessMinutes = (lib.foldl' lib.max 0 (map (check: check.timeout) readiness) + 59) / 60;
      trialMinutes = if trial.enable then (trial.deadline + 59) / 60 else 0;
      # The keys comin accepts a commit signed by: its SSH allowed signers and
      # each GPG key file's text.
      signers =
        let
          f = c.ethpandaops.deploy.allowedSignersFile;
        in
        {
          ssh = if f == null then null else builtins.readFile f;
          gpg = map builtins.readFile c.ethpandaops.deploy.gpgPublicKeyFiles;
        };
    }
  ) hosts;

  # Each element of `groups` is one wave: a group, or a list of groups.
  waveGroups = map (g: if lib.isList g then g else [ g ]) groups;
  order = lib.concatLists waveGroups ++ last;
  groupIndex = g: lib.lists.findFirstIndex (x: x == g) (builtins.length order) order;
  byName = hs: lib.sort lib.lessThan (lib.attrNames hs);
  leadFirst =
    hs: lib.filter (h: hs.${h}.lead) (byName hs) ++ lib.filter (h: !hs.${h}.lead) (byName hs);

  wavesFor =
    env:
    let
      mine = lib.filterAttrs (_: h: h.env == env) info;
      canaries = lib.filterAttrs (_: h: h.canary) mine;
      rest = lib.filterAttrs (_: h: !h.canary) mine;
      inGroup = g: lib.filterAttrs (_: h: h.group == g) rest;
      waves = [
        {
          name = "canary";
          hosts = map (x: x.name) (
            lib.sort (a: b: if a.i == b.i then a.name < b.name else a.i < b.i) (
              lib.mapAttrsToList (name: h: {
                inherit name;
                i = groupIndex h.group;
              }) canaries
            )
          );
        }
      ]
      ++ map (gs: {
        name = lib.concatStringsSep "+" gs;
        hosts = lib.concatMap (g: leadFirst (inGroup g)) gs;
      }) waveGroups
      ++ [
        {
          name = "other";
          hosts = leadFirst (lib.filterAttrs (_: h: !(lib.elem h.group order)) rest);
        }
      ]
      ++ map (g: {
        name = g;
        hosts = leadFirst (inGroup g);
        last = true;
      }) last;
    in
    lib.filter (w: w.hosts != [ ]) waves;

  defaults = {
    soak = {
      staging = {
        switch = 5;
        reboot = 15;
        kernel-series = 30;
        release = 30;
      };
      production = {
        switch = 5;
        reboot = 20;
        kernel-series = 60;
        release = 60;
      };
    };
    canaryExtra = {
      switch = 30;
      reboot = 240;
      kernel-series = 1440;
      release = 1440;
    };
    promote = {
      switch = 60;
      reboot = 360;
      kernel-series = 1440;
      release = 1440;
    };
  };
  soakFor = lib.genAttrs environments (
    env: (defaults.soak.${env} or defaults.soak.production) // (soak.${env} or { })
  );
  canaryExtra' = defaults.canaryExtra // canaryExtra;
  promote' = defaults.promote // promote;
  classNames = map (c: c.name) classes;

  kured' = {
    period = 5;
    lockTtl = 120;
    drainTimeout = 15;
  }
  // kured;
  trialMinutes = lib.foldl' lib.max 0 (lib.mapAttrsToList (_: h: h.trialMinutes) info);
  budgets' = {
    deploy = 20;
    lock = kured'.period + kured'.lockTtl;
    drain = kured'.period + kured'.drainTimeout;
    # Through a trial boot and, if it fails, the boot back.
    boot = if trialMinutes > 0 then trialMinutes + 15 else 20;
    readyMargin = 5;
    regression = 30;
    watchGrace = 10;
    waitNotice = 120;
    # A halt, or a wait past waitNotice, posts again this long after its
    # last post, until a person resumes or abandons or the wait ends.
    repost = 240;
  }
  // budgets;

  clock =
    t:
    let
      m = builtins.match "([0-9][0-9]):([0-9][0-9])" t;
    in
    lib.toIntBase10 (builtins.elemAt m 0) * 60 + lib.toIntBase10 (builtins.elemAt m 1);

  alarmKinds = [
    "drift"
    "ssh-unknown-key"
    "kernel"
    "bpf-unknown-loader"
    "audit-lost"
    "smart"
    "raid-degraded"
    "disk-full"
    "failed-unit"
    "logs-not-shipping"
    "remote-write-not-shipping"
    "banlist-not-ready"
  ];

  signers = lib.unique (lib.mapAttrsToList (_: h: h.signers) info);
  # The promoter checks every commit it moves a host to against these.
  signer = lib.head (
    signers
    ++ [
      {
        ssh = null;
        gpg = [ ];
      }
    ]
  );
  fleets = lib.unique (lib.mapAttrsToList (_: h: h.fleet) info);

  waves = lib.genAttrs environments wavesFor;
  inWaves = lib.concatMap (env: lib.concatMap (w: w.hosts) waves.${env}) environments;

  missing = lib.concatMap (env: lib.filter (c: !(soakFor.${env} ? ${c})) classNames) environments;
  # The classes a batch may move: those before reboot.
  batchable = lib.take (lib.lists.findFirstIndex (c: c == "reboot") 0 classNames) classNames;

  # A class fires only on keys of the hosts' fingerprints
  # (ethpandaops.fingerprint): the promoter reads a key one side lacks as
  # unknown, not changed. So a misspelt class attribute, a class after the
  # first that compares nothing, and a field some host's fingerprint lacks
  # (misspelt, or one a fleet's module was meant to add) each make a class
  # that never fires for those hosts, without a word. Each one stops
  # evaluation instead.
  classAttrs = [
    "name"
    "fields"
    "series"
    "first"
    "alone"
  ];
  hostNames = byName hosts;
  fingerprintKeys = lib.mapAttrs (
    _: host: lib.attrNames (host.config.ethpandaops.fingerprint or { })
  ) hosts;
  # The fingerprint is a lazyAttrsOf, so listing its keys doesn't evaluate
  # them (toplevel is a second evaluation of the system). It also lists a
  # key whose only definition is a mkIf that's false, and reading that key
  # throws, as the promoter's evaluation of the whole fingerprint then
  # would. So every key a fleet adds has to read. The ones
  # modules/fingerprint.nix defines are unconditional, and reading them
  # would cost a derivation each (the whole system, for toplevel), so they
  # aren't read here.
  ownKeys = [
    "toplevel"
    "rebootInputs"
    "kernel"
    "kernelVersion"
    "initrd"
    "systemd"
    "kernelParams"
    "kernelModules"
    "nixosRelease"
    "inhibitors"
  ];
  unreadable = lib.concatLists (
    lib.mapAttrsToList (
      name: host:
      let
        fp = host.config.ethpandaops.fingerprint or { };
      in
      map (k: "${name}'s ethpandaops.fingerprint.${k}") (
        lib.filter (k: !(builtins.tryEval (builtins.deepSeq fp.${k} true)).success) (
          lib.subtractLists ownKeys (lib.attrNames fp)
        )
      )
    ) hosts
  );
  classProblems = lib.concatLists (
    lib.imap0 (
      i: c:
      let
        label = c.name or "number ${toString (i + 1)}";
        compared = (c.fields or [ ]) ++ (c.series or [ ]);
        lacking = f: lib.filter (h: !(lib.elem f fingerprintKeys.${h})) hostNames;
        some =
          hs: lib.concatStringsSep ", " (lib.take 5 hs) + lib.optionalString (builtins.length hs > 5) ", ...";
      in
      map (
        a: "class ${label} has an attribute ${a}; a class has ${lib.concatStringsSep ", " classAttrs}"
      ) (lib.subtractLists classAttrs (lib.attrNames c))
      ++ lib.optional (
        i > 0 && compared == [ ]
      ) "class ${label} compares nothing (no fields or series), so it never fires"
      ++ lib.concatMap (
        f:
        let
          l = lacking f;
        in
        lib.optional (l != [ ]) (
          if builtins.length l == builtins.length hostNames then
            "class ${label} names ${f}, which no host's ethpandaops.fingerprint has"
          else
            "class ${label} names ${f}, which the fingerprints of ${toString (builtins.length l)} of ${toString (builtins.length hostNames)} hosts lack: ${some l}"
        )
      ) (lib.unique (compared ++ (c.alone or [ ])))
    ) classes
  );
  windows' = lib.mapAttrs (_: w: {
    days =
      w.days or [
        1
        2
        3
        4
        5
      ];
    start = clock w.start;
    end = clock w.end;
    fromClass = w.fromClass or "reboot";
  }) windows;
in
assert lib.assertMsg (lib.all (h: h.node != null) (lib.attrValues info))
  "rolloutPlan: every host must set ethpandaops.kubernetes.nodeName; the promoter reads each host's state from its Node";
assert lib.assertMsg (unreadable == [ ]) (
  "rolloutPlan: these fingerprint keys are listed but have no value (a definition under a mkIf that's false?), and the promoter can't read a fingerprint with one:\n  - "
  + lib.concatStringsSep "\n  - " unreadable
  + "\ndefine each key on every host, unconditionally"
);
assert lib.assertMsg (classProblems == [ ]) (
  "rolloutPlan: these classes would never fire:\n  - "
  + lib.concatStringsSep "\n  - " classProblems
  + "\nadd each key to every host's ethpandaops.fingerprint (a fleet's own module can), or drop it from the class"
);
assert lib.assertMsg (lib.elem "reboot" classNames)
  "rolloutPlan: `classes` must have a reboot class; the drain gate and the promotion window start there";
assert lib.assertMsg (lib.all (w: lib.elem w.fromClass classNames) (
  lib.attrValues windows'
)) "rolloutPlan: a window's fromClass must be one of `classes`";
assert lib.assertMsg (lib.sort lib.lessThan inWaves == lib.sort lib.lessThan (lib.attrNames info))
  "rolloutPlan: every host must be in exactly one wave; check each host's environment is in `environments`";
assert lib.assertMsg
  (
    lib.isAttrs batch
    && lib.all (c: lib.elem c batchable) (lib.attrNames batch)
    && lib.all (n: lib.isInt n && n >= 1) (lib.attrValues batch)
  )
  "rolloutPlan: batch maps classes before reboot (${toString batchable}) to how many hosts of a wave may be in flight at once, 1 or more; a reboot moves one host at a time";
assert lib.assertMsg (missing == [ ]) "rolloutPlan: soak has no minutes for ${toString missing}";
assert lib.assertMsg (lib.all (
  c: canaryExtra' ? ${c} && promote' ? ${c}
) classNames) "rolloutPlan: canaryExtra and promote need minutes for every class";
assert lib.assertMsg (
  builtins.length signers <= 1
) "rolloutPlan: every host must deploy with the same allowedSignersFile and gpgPublicKeyFiles";
assert lib.assertMsg (builtins.length fleets <= 1) "rolloutPlan: every host must be in one fleet";
assert lib.assertMsg (lib.isList alarms && lib.all (k: lib.elem k alarmKinds) alarms)
  "rolloutPlan: alarms is a list of the kinds of alarm to gate on, each one of ${toString alarmKinds}";
assert lib.assertMsg
  (lib.isList approveEvery && lib.all (e: lib.elem e (lib.drop 1 environments)) approveEvery)
  "rolloutPlan: approveEvery is a list of environments after the first, each one of ${toString (lib.drop 1 environments)}; the first takes no commit by approval";
{
  fleet = lib.head (fleets ++ [ "fleet" ]);
  environmentOrder = environments;
  environments = lib.mapAttrs (_: ws: { waves = ws; }) waves;
  hosts = lib.mapAttrs (
    _: h:
    removeAttrs h [
      "signers"
      "trialMinutes"
    ]
  ) info;
  inherit
    classes
    groupCanaries
    batch
    alarms
    approveEvery
    sourceBranch
    stateBranch
    holdFile
    checkWorkflow
    vulnixWhitelist
    ;
  soak = soakFor;
  canaryExtra = canaryExtra';
  promote = promote';
  urgent = {
    soak = 10;
    promote = 60;
  }
  // urgent;
  budgets = budgets';
  kured = kured';
  windows = windows';
  allowedSigners = signer.ssh;
  gpgPublicKeys = signer.gpg;
}
