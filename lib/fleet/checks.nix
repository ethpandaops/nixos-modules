# A fleet's flake checks (lib.mkFleet), which its check workflow builds with
# `nix flake check`. The fleet adds its own in checks.nix at its root.
#
# Each fails when it can't read what it checks: a missing or unparsable
# file, an empty list where something should be, a tool that didn't run.
# None passes by checking nothing.
{
  lib,
  pkgs,
  root,
  nixos-modules,
  generated,
  fleet,
  hosts,
  inventory,
  rolloutPlan,
  sops,
}:
let
  encrypted = file: builtins.pathExists file && lib.hasInfix "\nsops:\n" (builtins.readFile file);
  src = lib.cleanSource root;
  clusterSecretsFiles = lib.filter (f: baseNameOf f == "secrets.yaml") (
    lib.optionals (builtins.pathExists (root + "/clusters")) (
      lib.filesystem.listFilesRecursive (root + "/clusters")
    )
  );

  # Each secrets file a host reads, who must be able to decrypt it, and which
  # keys the configuration reads from it.
  secretFiles =
    let
      admins = map (a: a.pgp) fleet.admins;
      hostFiles = lib.mapAttrsToList (name: host: {
        label = "${name}'s secrets.yaml";
        file = host.config.ethpandaops.secrets.file;
        required = inventory.${name}.installed;
        keys = inventory.${name}.secrets.host or [ ];
        ages = lib.optional (inventory.${name}.ageRecipient != null) inventory.${name}.ageRecipient;
        inherit admins;
      }) hosts;
      envFiles = lib.concatMap (
        env:
        let
          inEnv = lib.filterAttrs (_: i: i.env == env) inventory;
          readers = lib.filterAttrs (_: i: (i.secrets.cluster or [ ]) != [ ]) inEnv;
        in
        lib.optional (readers != { }) {
          label = "clusters/${env}/secrets.yaml";
          file = root + "/clusters/${env}/secrets.yaml";
          required = lib.any (i: i.installed) (lib.attrValues readers);
          keys = lib.unique (lib.concatMap (i: i.secrets.cluster) (lib.attrValues readers));
          ages = lib.filter (a: a != null) (map (i: i.ageRecipient) (lib.attrValues inEnv));
          inherit admins;
        }
      ) (lib.unique (map (i: i.env) (lib.attrValues inventory)));
    in
    hostFiles ++ envFiles;

  # The generated workflows the repository holds, each by the revision and
  # the hash of the reusable workflows it calls that its header records.
  workflowDir = root + "/.github/workflows";
  headerOf =
    text:
    let
      rev = builtins.match ".*# nixos-modules-rev: ([0-9a-f]+)\n.*" text;
      hash = builtins.match ".*# nixos-modules-workflows: ([0-9a-f]+)\n.*" text;
    in
    if rev == null || hash == null then
      null
    else
      {
        rev = lib.head rev;
        hash = lib.head hash;
      };
  generatedHere = lib.filter (f: f != null) (
    map
      (
        f:
        let
          path = ".github/workflows/${f}";
          text = builtins.readFile (workflowDir + "/${f}");
        in
        if headerOf text == null then null else { inherit path text; }
      )
      (lib.attrNames (lib.optionalAttrs (builtins.pathExists workflowDir) (builtins.readDir workflowDir)))
  );
  workflowProblems =
    let
      want = lib.attrNames (
        generated.render {
          rev = "0";
          hash = "0";
        }
      );
      one =
        path:
        let
          file = root + "/${path}";
          text = if builtins.pathExists file then builtins.readFile file else null;
          h = if text == null then null else headerOf text;
        in
        if text == null then
          [ "${path} is missing" ]
        else if h == null then
          [ "${path} has no generated header" ]
        else
          lib.optional (h.hash != generated.hashes.${path} && h.hash != generated.allWrappersHash)
            "${path}: a reusable workflow it calls changed after ${builtins.substring 0 12 h.rev}, which it pins"
          ++ lib.optional (
            text != (generated.render h).${path}
          ) "${path} isn't what fleet.nix gives now (edited by hand, or fleet.nix changed since)";
    in
    lib.concatMap one want
    ++ map (g: "${g.path} was generated but isn't any more: delete it") (
      lib.filter (g: !(lib.elem g.path want)) generatedHere
    );

  agentsFile = root + "/AGENTS.md";
  agentsProblems =
    let
      text = if builtins.pathExists agentsFile then builtins.readFile agentsFile else null;
    in
    if text == null then
      [ "AGENTS.md is missing" ]
    else
      lib.optional (!lib.hasInfix generated.agentsBlock text)
        "AGENTS.md's block between ${generated.markers.begin} and ${generated.markers.end} isn't this nixos-modules' text";

  own =
    if builtins.pathExists (root + "/checks.nix") then
      import (root + "/checks.nix") {
        inherit
          pkgs
          lib
          hosts
          root
          ;
      }
    else
      { };

  shellScripts = lib.filter (lib.hasSuffix ".sh") (
    map (f: lib.removePrefix "${toString root}/" (toString f)) (lib.filesystem.listFilesRecursive root)
  );

  shared = {
    formatting = pkgs.runCommand "formatting" { nativeBuildInputs = [ pkgs.nixfmt ]; } ''
      cd ${src}
      find . -name '*.nix' -print0 | xargs -0 --no-run-if-empty nixfmt --check
      echo "nixfmt: $(find . -name '*.nix' | wc -l) files"
      touch $out
    '';

    # The generated workflows are what fleet.nix and this revision give, and
    # every workflow lints.
    workflows =
      assert lib.assertMsg (workflowProblems == [ ]) (
        "the generated workflows are out of step; run `nix run .#fleet -- upgrade`:\n  - "
        + lib.concatStringsSep "\n  - " workflowProblems
      );
      pkgs.runCommand "workflows"
        {
          nativeBuildInputs = [
            pkgs.actionlint
            pkgs.shellcheck
          ];
        }
        ''
          cd ${src}
          actionlint -config-file .github/actionlint.yaml .github/workflows/*.yaml
          echo "actionlint: $(ls .github/workflows/*.yaml | wc -l) workflows"
          touch $out
        '';

    agents =
      assert lib.assertMsg (agentsProblems == [ ]) (
        lib.concatStringsSep "; " agentsProblems + ": run `nix run .#fleet -- upgrade`"
      );
      pkgs.writeText "agents" "AGENTS.md carries this nixos-modules' block\n";

    # .sops.yaml is what `fleet sops-config` writes.
    sops-config =
      assert lib.assertMsg (
        builtins.readFile (root + "/.sops.yaml") == sops
      ) ".sops.yaml is stale: run `nix run .#fleet -- sops-config`";
      pkgs.writeText "sops-config" sops;
  }
  # A fleet with no host yet (every environment off) has no secrets file a
  # host reads, so it gets no check of them, the way a fleet without shell
  # scripts gets no shell check: either would pass on an empty list. With a
  # host, each check fails on an empty one.
  // lib.optionalAttrs (hosts != { }) {
    # Each secrets file an installed host reads is sops-encrypted, holds every
    # key the host's configuration reads from it, and is encrypted to exactly
    # the admins and the hosts .sops.yaml names: a host missing from it can't
    # decrypt at boot, and one that left it still can. A host not installed
    # yet may still hold its placeholder, which is listed.
    secrets =
      pkgs.runCommand "secrets"
        {
          nativeBuildInputs = [
            pkgs.jq
            pkgs.yq-go
          ];
          spec = builtins.toJSON (
            map (f: {
              inherit (f)
                label
                required
                keys
                ages
                admins
                ;
              file = if builtins.pathExists f.file then "${f.file}" else null;
              encrypted = encrypted f.file;
            }) secretFiles
          );
          passAsFile = [ "spec" ];
        }
        ''
          set -uo pipefail
          n=$(jq length "$specPath") || exit 1
          [ "$n" -gt 0 ] || { echo "no secrets files to check: every host reads at least its own"; exit 1; }
          failed=0
          for i in $(seq 0 $((n - 1))); do
            f=$(jq -c ".[$i]" "$specPath")
            label=$(jq -r .label <<<"$f")
            file=$(jq -r '.file // ""' <<<"$f")
            if [ -z "$file" ]; then
              echo "FAIL $label: missing"; failed=1; continue
            fi
            if [ "$(jq -r .encrypted <<<"$f")" != true ]; then
              if [ "$(jq -r .required <<<"$f")" = true ]; then
                echo "FAIL $label: not sops-encrypted, and an installed host reads it (fleet secrets)"; failed=1
              else
                echo "note $label: not encrypted yet (its host isn't installed)"
              fi
              continue
            fi
            if ! doc=$(yq -o json "$file"); then
              echo "FAIL $label: doesn't parse as YAML"; failed=1; continue
            fi
            problems=$(jq -r --argjson want "$f" '
              def sorted: map(ascii_downcase) | sort;
              [ ($want.keys[] as $k | select(getpath($k | split("/")) == null)
                  | "has no \($k), which the configuration reads"),
                ((.sops.age // [] | map(.recipient) | sorted) as $have
                  | ($want.ages | sorted) as $ages
                  | select($have != $ages)
                  | "age recipients \($have) differ from \($ages): fleet sops-config, then fleet secrets updatekeys"),
                ((.sops.pgp // [] | map(.fp) | sorted) as $have
                  | ($want.admins | sorted) as $admins
                  | select($have != $admins)
                  | "PGP recipients \($have) differ from fleet.nix admins \($admins): fleet secrets updatekeys")
              ] | .[]' <<<"$doc") || { echo "FAIL $label: couldn't read its sops metadata"; failed=1; continue; }
            if [ -n "$problems" ]; then
              sed "s|^|FAIL $label: |" <<<"$problems"; failed=1
            else
              echo "ok   $label: $(jq '.keys | length' <<<"$f") keys, $(jq '.ages | length' <<<"$f") hosts, $(jq '.admins | length' <<<"$f") admins"
            fi
          done
          [ "$failed" = 0 ] || exit 1
          touch $out
        '';
  }
  # Any secrets.yaml under clusters/ is checked, a host's or not.
  // lib.optionalAttrs (hosts != { } || clusterSecretsFiles != [ ]) {
    # A secrets.yaml that isn't encrypted holds only REPLACE placeholders: a
    # real value typed into one would be in git, readable from every host.
    secrets-plaintext = pkgs.runCommand "secrets-plaintext" { nativeBuildInputs = [ pkgs.yq-go ]; } ''
      set -uo pipefail
      cd ${src}
      mapfile -t files < <(find clusters -name secrets.yaml | sort)
      [ "''${#files[@]}" -gt 0 ] || { echo "no secrets.yaml under clusters/"; exit 1; }
      failed=0
      for f in "''${files[@]}"; do
        if grep -q '^sops:' "$f"; then continue; fi
        bad=$(yq -o json '[.. | select(tag != "!!map" and tag != "!!seq" and . != "REPLACE")] | length' "$f") || {
          echo "FAIL $f: doesn't parse"; failed=1; continue; }
        if [ "$bad" != 0 ]; then
          echo "FAIL $f isn't encrypted and holds $bad value(s) other than REPLACE: if any is real, rotate it, then encrypt it (fleet secrets)"
          failed=1
        fi
      done
      [ "$failed" = 0 ] || exit 1
      echo "''${#files[@]} secrets.yaml files: each encrypted or placeholders only"
      touch $out
    '';
  }
  // lib.optionalAttrs (fleet.ci.writer == "external") {
    # Something outside GitHub Actions moves this fleet's deploy branches
    # (ci.writer "external"), so no workflow may: every one the repository
    # holds, generated or written by hand, has top-level permissions, grants
    # no write and names no secret. checks.workflows holds only the
    # generated ones to fleet.nix, and a hand-written one that can push
    # would move hosts all the same.
    workflows-read-only = pkgs.runCommand "workflows-read-only" { } ''
      ${lib.getExe nixos-modules.packages.${pkgs.stdenv.hostPlatform.system}.workflows-read-only} ${src}
      touch $out
    '';
  }
  # Only a fleet with shell scripts of its own gets the check that lints
  # them, so it never passes on an empty list.
  // lib.optionalAttrs (shellScripts != [ ]) {
    shell = pkgs.runCommand "shell" { nativeBuildInputs = [ pkgs.shellcheck ]; } ''
      cd ${src}
      shellcheck -x ${lib.concatMapStringsSep " " lib.escapeShellArg shellScripts}
      echo "shellcheck: ${toString (builtins.length shellScripts)} scripts"
      touch $out
    '';
  }
  // lib.optionalAttrs (rolloutPlan != null) {
    # Every host of a promoter environment is in exactly one wave.
    rollout-plan =
      let
        envs = lib.filter (e: e.enable && e.deploy == "promoter") fleet.environments;
        inWaves =
          env: lib.sort lib.lessThan (lib.concatMap (w: w.hosts) rolloutPlan.environments.${env}.waves);
        covered = lib.all (e: inWaves e.name == fleet.hosts.${e.name}) envs;
      in
      assert lib.assertMsg covered "rollout/plan.nix leaves a host out of the waves, or lists one twice";
      pkgs.writeText "rollout-plan.json" (builtins.toJSON rolloutPlan);
  }
  # Each installed host's whole system, as comin builds it, which includes
  # sops-nix's check that every secret it declares is in its file.
  // lib.mapAttrs' (
    name: _: lib.nameValuePair "system-${name}" hosts.${name}.config.system.build.toplevel
  ) (lib.filterAttrs (_: i: i.installed) inventory);

  clash = lib.intersectLists (lib.attrNames shared) (lib.attrNames own);
in
assert lib.assertMsg (
  clash == [ ]
) "checks.nix redefines lib.mkFleet's checks ${toString clash}: give the fleet's own another name";
shared // own
