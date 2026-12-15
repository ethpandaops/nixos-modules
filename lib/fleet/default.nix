# lib.mkFleet: a whole fleet's flake outputs from its fleet.nix and its
# clusters/ directory, so a fleet repository holds its own values and this
# flake holds the code, versioned by the fleet's flake.lock.
#
#   outputs = { self, nixpkgs, nixos-modules }:
#     nixos-modules.lib.mkFleet { inherit self nixpkgs; root = ./.; };
#
# A host is clusters/<env>/hosts/<node>/: default.nix, host.json
# (`installed`, `ageRecipient`, optionally `address` and the fleet's own
# facts), secrets.yaml and anything they import. Its configuration is, in
# order: the nixosModules fleet.nix lists, nixosModules.fleet, the fleet's
# modules/, users.nix, clusters/<env>/cluster.nix, the host's directory, then
# the `modules` the fleet's flake passes, which can use its other outputs.
#
# Nothing here falls back quietly: an environment, host or file that's
# missing, extra or malformed stops evaluation with every problem listed.
{
  # This flake, for its nixosModules and its own sources.
  nixos-modules,
}:
{
  # The fleet's flake, nixpkgs, and its root as a path (`./.`), which keeps
  # each file a host reads its own store path.
  self,
  nixpkgs,
  root,
  # More modules every host imports, last.
  modules ? [ ],
}:
let
  inherit (nixpkgs) lib;

  # The fleet repository layouts this version builds. A later one that moves
  # files bumps it, and `fleet upgrade` carries a fleet across.
  layouts = [ 1 ];

  fleet =
    (lib.evalModules {
      modules = [
        ./schema.nix
        (root + "/fleet.nix")
      ];
    }).config;

  system = fleet.system;
  pkgs = nixpkgs.legacyPackages.${system};
  repoName = lib.last (lib.splitString "/" fleet.repository);
  envNames = map (e: e.name) fleet.environments;
  envByName = lib.listToAttrs (map (e: lib.nameValuePair e.name e) fleet.environments);
  clusters = root + "/clusters";

  dirsIn =
    dir:
    lib.optionals (builtins.pathExists dir) (
      lib.attrNames (lib.filterAttrs (_: type: type == "directory") (builtins.readDir dir))
    );
  hostsIn = env: dirsIn (clusters + "/${env}/hosts");
  configName = env: node: if fleet.naming == "node" then node else "${env}-${node}";
  hostDir = env: node: clusters + "/${env}/hosts/${node}";
  hostJson =
    env: node:
    let
      file = hostDir env node + "/host.json";
    in
    if builtins.pathExists file then lib.importJSON file else null;

  allHosts = lib.concatMap (
    env:
    map (node: {
      inherit env node;
      name = configName env node;
      json = hostJson env node;
    }) (hostsIn env)
  ) envNames;

  problems =
    let
      dupEnvs = lib.filter (n: lib.count (m: m == n) envNames > 1) (lib.unique envNames);
      names = map (h: h.name) allHosts;
      dupNames = lib.filter (n: lib.count (m: m == n) names > 1) (lib.unique names);
      validJson =
        j:
        builtins.isAttrs j
        && builtins.isBool (j.installed or null)
        && (j ? ageRecipient)
        && (j.ageRecipient == null || builtins.match "age1[a-z0-9]{58}" j.ageRecipient != null);
      # Every value `fleet init` left for the fleet to fill, by its path.
      unfilled =
        where: v:
        if builtins.isString v then
          lib.optional (lib.hasInfix "REPLACE" v) where
        else if builtins.isList v then
          lib.concatLists (lib.imap0 (i: unfilled "${where}[${toString i}]") v)
        else if builtins.isAttrs v then
          lib.concatLists (lib.mapAttrsToList (n: unfilled (if where == "" then n else "${where}.${n}")) v)
        else
          [ ];
    in
    map (p: "fleet.nix: ${p} is still REPLACE: fill it in") (
      unfilled "" (removeAttrs fleet [ "_module" ])
      ++ lib.concatMap (
        e: lib.optional (lib.hasInfix "REPLACE" (fleet.webhooks.admin e)) "webhooks.admin \"${e}\""
      ) envNames
    )
    ++
      lib.optional (!lib.elem fleet.layout layouts)
        "fleet.nix is for layout ${toString fleet.layout}; this nixos-modules builds layouts ${toString layouts}: run `fleet upgrade`, or bump nixos-modules"
    ++ map (e: "fleet.nix lists the environment ${e} more than once") dupEnvs
    ++ lib.optional (
      fleet.banlist.logTarget != null && !(fleet.logs != null && fleet.logs ? ${fleet.banlist.logTarget})
    ) "fleet.nix: banlist.logTarget is ${fleet.banlist.logTarget}, which isn't one of its logs targets"
    ++ map (d: "clusters/${d} isn't an environment in fleet.nix: add it there or remove it") (
      lib.filter (d: !(lib.elem d envNames)) (dirsIn clusters)
    )
    ++ lib.concatMap (
      e:
      let
        n = builtins.length (hostsIn e.name);
      in
      lib.optional (
        !builtins.pathExists (clusters + "/${e.name}/cluster.nix")
      ) "clusters/${e.name}/cluster.nix is missing"
      ++ lib.optional (
        e.enable && n == 0
      ) "${e.name} is enabled in fleet.nix but has no hosts in clusters/${e.name}/hosts/"
      ++
        lib.optional (!e.enable && n > 0)
          "${e.name} is disabled in fleet.nix but has hosts in clusters/${e.name}/hosts/: enable it or move them out"
    ) fleet.environments
    ++ map (
      n: "two hosts are both configuration ${n}: with naming = \"node\" node names must be unique"
    ) dupNames
    ++ lib.concatMap (
      h:
      let
        dir = "clusters/${h.env}/hosts/${h.node}";
      in
      lib.optional (
        builtins.match "[a-z0-9][a-z0-9-]*" h.node == null
      ) "${dir}: a host name is lower case letters, digits and dashes"
      ++ lib.optional (
        !builtins.pathExists (hostDir h.env h.node + "/default.nix")
      ) "${dir}/default.nix is missing"
      ++ lib.optional (h.json == null) "${dir}/host.json is missing (`fleet new-host` writes it)"
      ++
        lib.optional (h.json != null && !validJson h.json)
          "${dir}/host.json needs \"installed\" (true or false) and \"ageRecipient\" (an age1... recipient, or null before the host key exists)"
      ++
        lib.optional (h.json != null && validJson h.json && h.json.installed && h.json.ageRecipient == null)
          "${dir}/host.json: an installed host has an age recipient (its SSH host key's), or nothing can decrypt its secrets"
    ) allHosts;

  checked =
    if problems == [ ] then
      true
    else
      throw "the fleet doesn't hold together:\n  - ${lib.concatStringsSep "\n  - " problems}";

  enabledEnvs = lib.filter (e: e.enable) fleet.environments;

  settings = fleet // {
    inherit repoName;
  };

  mkHost =
    env: node:
    let
      json = hostJson env node;
    in
    nixpkgs.lib.nixosSystem {
      modules =
        map (
          m: nixos-modules.nixosModules.${m} or (throw "fleet.nix: nixos-modules has no nixosModules.${m}")
        ) fleet.modules
        ++ [
          nixos-modules.nixosModules.fleet
          (root + "/modules")
          (root + "/users.nix")
          (clusters + "/${env}/cluster.nix")
          (hostDir env node)
          {
            ethpandaops.fleet = {
              inherit settings;
              environment = envByName.${env};
              node = {
                inherit env;
                name = node;
                configName = configName env node;
                inherit (json) installed ageRecipient;
                address = json.address or null;
                facts = removeAttrs json [
                  "installed"
                  "ageRecipient"
                  "address"
                ];
                dir = hostDir env node;
              };
              cluster.secretsFile = clusters + "/${env}/secrets.yaml";
              vulnixWhitelist = root + "/vulnix-whitelist.toml";
            };
            # nixos-version --configuration-revision, and a rollout's view
            # of which commit a host runs.
            system.configurationRevision = self.rev or self.dirtyRev or null;
          }
        ]
        ++ modules;
    };

  hosts =
    assert checked;
    lib.listToAttrs (
      lib.concatMap (
        e: map (node: lib.nameValuePair (configName e.name node) (mkHost e.name node)) (hostsIn e.name)
      ) enabledEnvs
    );

  inventory = lib.mapAttrs (_: host: host.config.ethpandaops.fleet.inventory) hosts;

  hostsOf =
    env: lib.sort lib.lessThan (lib.attrNames (lib.filterAttrs (_: i: i.env == env) inventory));
  installedOf = env: lib.filter (h: inventory.${h}.installed) (hostsOf env);
  all = lib.sort lib.lessThan (lib.attrNames hosts);
  installed = lib.filter (h: inventory.${h}.installed) all;
  targetsOf =
    hs:
    map (h: {
      host = h;
      branch = inventory.${h}.deployBranch;
    }) hs;

  ci = fleet.ci // {
    inherit (fleet) vulnix;
    hosts = all;
    # The hosts the daily jobs build and scan: the installed ones. Until one
    # is, they have nothing to build, and the plan says so.
    build = lib.concatStringsSep " " installed;
    # refresh-keys builds one host: every host has the same users.nix.
    keysHost = if installed == [ ] then "" else builtins.head installed;
    environments = map (e: {
      inherit (e) name enable deploy;
      hosts = hostsOf e.name;
      installed = installedOf e.name;
      targets = targetsOf (installedOf e.name);
    }) fleet.environments;
    promoter = lib.any (e: e.enable && e.deploy == "promoter") fleet.environments;
    # Whether a scheduled promoter run has a host to move.
    promoterInstalled = lib.any (
      e: e.enable && e.deploy == "promoter" && installedOf e.name != [ ]
    ) fleet.environments;
    promoterEnvironments = map (e: e.name) (
      lib.filter (e: e.enable && e.deploy == "promoter") fleet.environments
    );
    # What moves once check passes on master: each installed host of an
    # enabled "auto" environment.
    autoTargets = lib.concatMap (e: targetsOf (installedOf e.name)) (
      lib.filter (e: e.enable && e.deploy == "auto") fleet.environments
    );
  };

  fleetView = (removeAttrs fleet [ "webhooks" ]) // {
    inherit repoName;
    # fleet leak-check also blocks every repository of the fleet's owner
    # named as a fleet's is, nixos-<name>, but the owner's nixos-modules:
    # each fleet would otherwise list the same pattern.
    leakCheck =
      let
        owner = lib.head (lib.splitString "/" fleet.repository);
      in
      fleet.leakCheck
      // {
        patterns = lib.unique ([ "${lib.escapeRegex owner}/nixos-[a-z0-9-]+" ] ++ fleet.leakCheck.patterns);
        allow = lib.unique ([ "${owner}/nixos-modules" ] ++ fleet.leakCheck.allow);
      };
    webhooks = {
      inherit (fleet.webhooks) ci;
      admin = lib.genAttrs envNames fleet.webhooks.admin;
    };
    # From the directories, not the evaluated hosts, so `fleet new-host`
    # can add the first host of an environment that can't evaluate without
    # one; everything that reads .#inventory still needs a sound layout.
    hosts = lib.genAttrs envNames (env: lib.sort lib.lessThan (map (configName env) (hostsIn env)));
    # The NixOS release of the locked nixpkgs: a new host's stateVersion.
    nixosRelease = lib.trivial.release;
    inherit problems;
  };

  sopsConfig = import ./sops.nix {
    inherit lib fleet;
    hosts = map (h: {
      inherit (h) env node name;
      age = h.json.ageRecipient or null;
    }) (lib.filter (h: envByName.${h.env}.enable) allHosts);
    environments = map (e: e.name) enabledEnvs;
  };

  rolloutPlan =
    if ci.promoter then
      import (root + "/rollout/plan.nix") {
        inherit nixos-modules hosts;
      }
    else
      null;

  generated = import ./files.nix {
    inherit
      lib
      nixos-modules
      fleet
      ci
      all
      ;
  };

  outputs = {
    nixosConfigurations = hosts;
    inherit
      inventory
      ci
      sopsConfig
      rolloutPlan
      ;
    fleet = fleetView;
    # What `fleet upgrade` writes: { "<path>" = "<text>"; }, pinned to the
    # locked nixos-modules; fleetRender gives them for another pin
    # ({ rev }, and `hash` to record that hash in every file instead of
    # each one's own), and fleetAgentsBlock is AGENTS.md's shared block.
    fleetFiles = generated.files;
    fleetRender = generated.render;
    fleetAgentsBlock = generated.agentsBlock;
    # The layout problems, for nixos-modules' own tests.
    fleetProblems = problems;

    checks.${system} = import ./checks.nix {
      inherit
        lib
        pkgs
        root
        nixos-modules
        generated
        ;
      fleet = fleetView;
      inherit hosts inventory rolloutPlan;
      sops = sopsConfig;
    };

    formatter.${system} = pkgs.nixfmt-tree;

    # `nix run .#fleet`. An app, not a package: `nix eval .#fleet` looks in
    # packages before the flake's own outputs, and has to find the view.
    apps.${system}.fleet = {
      type = "app";
      program = "${nixos-modules.packages.${system}.fleet}/bin/fleet";
      meta.description = "The fleet command (nixos-modules' fleet/)";
    };

    devShells.${system}.default = pkgs.mkShellNoCC {
      packages = [
        nixos-modules.packages.${system}.fleet
        pkgs.sops
        pkgs.age
        pkgs.ssh-to-age
        pkgs.gnupg
        pkgs.jq
        pkgs.yq-go
        pkgs.gh
        pkgs.kubectl
        pkgs.nixos-anywhere
      ];
    };
  };
in
outputs
