# Known vulnerabilities in the running system, as nixhost_vulnix_* textfile
# metrics: vulnix matches the runtime closure of /run/current-system against
# NVD's CVE feeds, less what the configuration whitelists.
#
# Two whitelists, merged by vulnix: the triage (structured entries, each a
# VEX not_affected justification with its evidence and an expiry date,
# vulnix-triage.nix holding the ones about packages as nixpkgs builds them)
# and the host's own free-form one. vulnix merges entries for the same
# package across them: their CVEs add up, and the merged entry expires on
# the later until either of them has. So a whitelist entry for a package
# the triage has would keep the triage's CVEs masked past its until, and
# the configuration warns about one.
#
# vulnix refreshes from NVD's small "modified" feed when its cache is under a
# week old and otherwise downloads and parses the last six yearly feeds
# (about 200 MB compressed, several GB of memory). A daily scan keeps the
# cache warm, so only the first one pays that.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.ethpandaops.monitoring.vulnix;

  # The justifications VEX defines for a not_affected status (CISA's
  # minimum requirements; OpenVEX, CSAF and SPDX 3 use the same five, and
  # CycloneDX has its own).
  justifications = [
    "component_not_present"
    "vulnerable_code_not_present"
    "vulnerable_code_not_in_execute_path"
    "vulnerable_code_cannot_be_controlled_by_adversary"
    "inline_mitigations_already_exist"
  ];

  # A YYYY-MM-DD day that exists: vulnix fails the whole scan on one that
  # doesn't, such as 2027-02-31 or year 0 (Python's dates start at 1).
  date = lib.types.addCheck (lib.types.strMatching "[0-9]{4}-[0-9]{2}-[0-9]{2}") (
    s:
    let
      ymd = map lib.toIntBase10 (lib.splitString "-" s);
      y = builtins.elemAt ymd 0;
      m = builtins.elemAt ymd 1;
      d = builtins.elemAt ymd 2;
      leap = lib.mod y 4 == 0 && (lib.mod y 100 != 0 || lib.mod y 400 == 0);
      days = [
        31
        (if leap then 29 else 28)
        31
        30
        31
        30
        31
        31
        30
        31
        30
        31
      ];
    in
    y >= 1 && m >= 1 && m <= 12 && d >= 1 && d <= builtins.elemAt days (m - 1)
  );

  entry = lib.types.submodule {
    options = {
      cve = lib.mkOption {
        type = lib.types.nonEmptyListOf (lib.types.strMatching "CVE-[0-9]{4}-[0-9]{4,}");
        description = "The CVEs the package isn't affected by.";
      };
      justification = lib.mkOption {
        type = lib.types.enum justifications;
        description = "Why it isn't affected, as a VEX not_affected justification.";
      };
      comment = lib.mkOption {
        type = lib.types.strMatching ".*[^[:space:]].*";
        description = "The evidence for the justification, in the package as built: a fixed version, the patch that fixes it, the product NVD actually means.";
      };
      until = lib.mkOption {
        type = date;
        example = "2027-03-01";
        description = "The day vulnix stops applying the entry (YYYY-MM-DD), so the CVE is reported again unless someone has rechecked it and moved the date.";
      };
      issueUrl = lib.mkOption {
        type = lib.types.nullOr (lib.types.strMatching "https?://[^/[:space:]]+/[^[:space:]]+");
        default = null;
        description = "Where the triage is discussed or tracked.";
      };
    };
  };

  triage = lib.filterAttrs (_: e: e != null) cfg.triage;

  # vulnix-whitelist(5) TOML; a JSON string or list is a valid TOML one. The
  # justification leads the comment: vulnix warns about keys it doesn't know.
  render =
    name: e:
    lib.concatStringsSep "\n" (
      [
        "[${builtins.toJSON name}]"
        "cve = ${builtins.toJSON e.cve}"
        "until = ${builtins.toJSON e.until}"
        "comment = ${builtins.toJSON "${e.justification}: ${e.comment}"}"
      ]
      ++ lib.optional (e.issueUrl != null) "issue_url = ${builtins.toJSON e.issueUrl}"
    );
  triageWhitelist = lib.concatMapStrings (name: render name triage.${name} + "\n\n") (
    lib.attrNames triage
  );

  # The triage's packages the host's whitelist has a ["name"] section for.
  overlap = lib.intersectLists (lib.attrNames triage) (
    lib.concatMap (
      line:
      let
        m = builtins.match "[[:space:]]*\\[\"([^\"]+)\"].*" line;
      in
      lib.optionals (m != null) m
    ) (lib.splitString "\n" cfg.whitelist)
  );

  scan = pkgs.writeShellApplication {
    name = "nixhost-vulnix";
    runtimeInputs = [
      cfg.package
      pkgs.coreutils
      pkgs.jq
    ];
    text = ''
      WHITELIST=${
        lib.optionalString (cfg.whitelist != "") (pkgs.writeText "vulnix-whitelist.toml" cfg.whitelist)
      }
      TRIAGE=${lib.optionalString (triage != { }) (pkgs.writeText "vulnix-triage.toml" triageWhitelist)}
      TRIAGE_UNTIL=${
        pkgs.writeText "vulnix-triage-until.json" (builtins.toJSON (lib.mapAttrs (_: e: e.until) triage))
      }
      MAX_SERIES=20
      TRIES=5
      RETRY_SECONDS=${toString cfg.updateRetrySeconds}
      ${config.ethpandaops.lib.shell}
      ${builtins.readFile ./vulnix.sh}
    '';
  };
in
{
  imports = [
    ../metrics.nix
    ./vulnix-triage.nix
  ];

  options.ethpandaops.monitoring.vulnix = {
    enable = lib.mkEnableOption "a daily vulnix scan of the running system";
    package = lib.mkPackageOption pkgs "vulnix" { };
    whitelist = lib.mkOption {
      type = lib.types.lines;
      default = "";
      example = ''
        ["openssl-3.0.15"]
        cve = ["CVE-2024-0001"]
        comment = "not reachable here: we don't use the affected API"
      '';
      description = "The host's own vulnix whitelist (TOML, see vulnix-whitelist(5)), beside the triage: triaged CVEs not to report. Pin versions and list CVEs, so a new version or CVE is reported again. For a package the triage has, define its triage entry instead: vulnix merges the two.";
    };
    triage = lib.mkOption {
      type = lib.types.attrsOf (lib.types.nullOr entry);
      default = { };
      example = lib.literalExpression ''
        {
          "openssl-3.0.15" = {
            cve = [ "CVE-2024-0001" ];
            justification = "vulnerable_code_not_present";
            comment = "Fixed by a patch nixpkgs applies (CVE-2024-0001.patch).";
            until = "2027-03-01";
          };
          # Drop an entry this module sets.
          "zlib-1.3.2" = lib.mkForce null;
        }
      '';
      description = "Triaged false matches, keyed by the package's exact name and version as vulnix reports it, each a VEX not_affected statement with its evidence and an expiry date. This module sets entries for packages as nixpkgs builds them, at default priority: a host replaces one by defining it, or drops one with lib.mkForce null.";
    };
    triageWhitelist = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = triageWhitelist;
      defaultText = lib.literalMD "the triage as vulnix whitelist TOML";
      description = "The triage as vulnix whitelist TOML, which the scan passes to vulnix beside the host's whitelist.";
    };
    calendar = lib.mkOption {
      type = lib.types.str;
      default = "daily";
      description = "When to scan (systemd OnCalendar).";
    };
    updateRetrySeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 60;
      description = "How long the scan waits to run vulnix again when it couldn't reach NVD (no answer within 10 s, or an error); each later wait is twice the one before. After 5 tries (by default 1, 2, 4 and 8 minutes apart) the scan fails.";
    };
    memoryMax = lib.mkOption {
      type = lib.types.str;
      default = "8G";
      description = "Memory limit for the scan. The first one parses NVD's yearly feeds and needs several GB.";
    };
  };

  config = lib.mkIf cfg.enable {
    # A version, and only the characters a store path's name can have, less
    # + before the version: a key without a version would cover every
    # version, one with a character such as \ would make the expiry metric
    # unreadable, and vulnix's whitelist refuses a name with + ("invalid
    # package selector"), failing the scan.
    assertions = lib.mapAttrsToList (name: _: {
      assertion = builtins.match "[A-Za-z0-9_.-]+-[0-9][A-Za-z0-9+._?=-]*" name != null;
      message = "ethpandaops.monitoring.vulnix.triage.\"${name}\": key it by the package's name and version as vulnix reports it, such as \"zlib-1.3.2\" (vulnix can't whitelist a name with +).";
    }) triage;

    warnings = map (
      name:
      "ethpandaops.monitoring.vulnix: the whitelist and the triage both have \"${name}\". vulnix merges them into one entry, which masks the CVEs of both until the later of their until dates, so the triage's can stay masked past its own; move the whitelist's CVEs into triage.\"${name}\" instead."
    ) overlap;

    systemd.services.nixhost-vulnix = {
      description = "Scan the running system for known vulnerabilities (vulnix)";
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      startLimitIntervalSec = 0;
      environment = {
        LANG = "C.UTF-8";
        # Through the daemon: the store database is read-only here, and so
        # is /root, so nix keeps its cache with vulnix's.
        NIX_REMOTE = "daemon";
        XDG_CACHE_HOME = "/var/cache/nixhost-vulnix";
      };
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe scan;
        CacheDirectory = "nixhost-vulnix";
        TimeoutStartSec = "2h";
        MemoryMax = cfg.memoryMax;
        Nice = 19;
        IOSchedulingClass = "idle";
        ProtectSystem = "strict";
        ReadWritePaths = [ config.ethpandaops.metrics.textfileDir ];
        ProtectHome = true;
        PrivateTmp = true;
        NoNewPrivileges = true;
      };
    };
    systemd.timers.nixhost-vulnix = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.calendar;
        RandomizedDelaySec = "1h";
        Persistent = true;
      };
    };
  };
}
