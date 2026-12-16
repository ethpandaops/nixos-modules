# The host's metrics pushed with Prometheus remote write to each of
# monitoring.metrics.targets, besides being scraped: node-exporter's (every
# nixhost_* metric with them) and comin's exporter's, as jobs node and comin,
# each series labelled nixhost, fleet and environment (labels.nix). Here the
# box sets those labels itself, so a target that shouldn't take its word for
# them sets them from the credential at its end.
#
# Each target has a vmagent of its own (vmagent-<target>.service) that
# scrapes both every 30 s, with its own queue on disk and its own retries,
# so a target that's down or misconfigured holds up none of the others, and
# changing one restarts only its own. While its endpoint is unreachable a
# vmagent keeps up to 1 GiB, dropping the oldest beyond that.
# nixhost_remote_write_up and vmagent's queue and delivery counters, each
# labelled with its target, go to node-exporter.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.ethpandaops.monitoring.metrics;
  monitoring = config.ethpandaops.monitoring;
  target = import ./target.nix { inherit lib; };

  # Where each target's vmagent serves its own counters: a socket, so no
  # port can clash.
  socket = name: "/run/vmagent-${name}/http.sock";

  labels = {
    nixhost = config.networking.hostName;
    inherit (config.ethpandaops.host) fleet environment;
  };
  scrape = job: port: {
    job_name = job;
    static_configs = [
      {
        targets = [ "127.0.0.1:${toString port}" ];
        inherit labels;
      }
    ];
  };
  scrapeConfig = (pkgs.formats.yaml { }).generate "vmagent-scrape.yaml" {
    global = {
      scrape_interval = "30s";
      # node-exporter's systemd collector can take more than the default 10 s
      # on a busy host.
      scrape_timeout = "25s";
    };
    scrape_configs = [
      (scrape "node" monitoring.nodeExporterPort)
    ]
    ++ lib.optional (config.services.comin.enable or false) (
      scrape "comin" config.services.comin.exporter.port
    );
  };

  # Each credential file the target has, by the flag that takes it.
  credentialFlags = t: {
    password = lib.optional (t.passwordFile != null) "basicAuth.passwordFile";
    ca = lib.optional (t.tls.caFile != null) "tlsCAFile";
    cert = lib.optional (t.tls.certFile != null) "tlsCertFile";
    key = lib.optional (t.tls.keyFile != null) "tlsKeyFile";
  };

  start =
    name: t:
    pkgs.writeShellScript "vmagent-${name}" ''
      # "$@": tests add -dryRun.
      exec ${pkgs.vmagent}/bin/vmagent ${
        lib.escapeShellArgs (
          [
            "-promscrape.config=${scrapeConfig}"
            "-httpListenAddr=unix:${socket name}"
            "-remoteWrite.url=${t.url}"
            # vmagent's least is about 512 MiB.
            "-remoteWrite.maxDiskUsagePerURL=1GiB"
          ]
          ++ lib.optional (t.user != null) "-remoteWrite.basicAuth.username=${t.user}"
        )
      } \
        -remoteWrite.tmpDataPath="$STATE_DIRECTORY" ${
          lib.concatStringsSep " " (
            lib.concatLists (
              lib.mapAttrsToList (
                file: flags: map (flag: "-remoteWrite.${flag}=\"$CREDENTIALS_DIRECTORY/${file}\"") flags
              ) (credentialFlags t)
            )
          )
        } "$@"
    '';

  metrics = pkgs.writeShellApplication {
    name = "nixhost-remote-write-metrics";
    runtimeInputs = with pkgs; [
      coreutils
      curl
      gawk
    ];
    text = ''
      FILE=nixhost_remote_write
      UP=nixhost_remote_write_up
      UP_HELP="Whether the vmagent that pushes the host's metrics to a target answers."
      URL_PATH=/metrics
      FAMILIES="vmagent_remotewrite_pending_data_bytes vmagent_remotewrite_requests_total vmagent_remotewrite_retries_count_total vmagent_remotewrite_packets_dropped_total"
      TARGETS=${
        lib.escapeShellArg (
          lib.concatMapStrings (name: "${name} unix:${socket name}\n") (lib.attrNames cfg.targets)
        )
      }
      ${config.ethpandaops.lib.shell}
      ${builtins.readFile ./target-metrics.sh}
    '';
  };
in
{
  imports = [ ../metrics.nix ];

  options.ethpandaops.monitoring.metrics.targets = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule {
        options = target.options // {
          url = lib.mkOption {
            type = lib.types.str;
            example = "https://metrics.example.org/api/v1/write";
            description = "The remote write URL, path and all.";
          };
        };
      }
    );
    default = { };
    example = lib.literalExpression ''
      {
        main = {
          url = "https://metrics.example.org/api/v1/write";
          user = "host-''${config.networking.hostName}";
          passwordFile = config.sops.secrets.remote-write-password.path;
        };
      }
    '';
    description = ''
      Where the host pushes its metrics with Prometheus remote write, each
      target by its own vmagent (vmagent-<name>.service): one down or
      misconfigured holds up none of the others. Empty, the host is only
      scraped.
    '';
  };

  config = lib.mkIf (cfg.targets != { }) {
    assertions = lib.concatLists (
      lib.mapAttrsToList (
        name: t:
        let
          where = "ethpandaops.monitoring.metrics.targets.${name}";
        in
        [
          {
            assertion = builtins.match "https?://[^/@]+(/.*)?" t.url != null;
            message = "${where}.url must look like https://host[:port]/path without embedded credentials.";
          }
        ]
        ++ target.assertions where (lib.hasPrefix "https://" t.url) name t
      ) cfg.targets
    );

    systemd.services =
      lib.mapAttrs' (
        name: t:
        lib.nameValuePair "vmagent-${name}" {
          description = "Push the host's metrics to ${name}";
          wantedBy = [ "multi-user.target" ];
          after = [ "network-online.target" ];
          wants = [ "network-online.target" ];
          serviceConfig = {
            DynamicUser = true;
            StateDirectory = "vmagent-${name}";
            RuntimeDirectory = "vmagent-${name}";
            LoadCredential = target.credentials t;
            ExecStart = start name t;
            Restart = "always";
          };
        }
      ) cfg.targets
      // {
        nixhost-remote-write-metrics = {
          description = "Export vmagent's queue and delivery counters";
          startLimitIntervalSec = 0;
          serviceConfig = {
            Type = "oneshot";
            ExecStart = lib.getExe metrics;
          };
        };
      };
    systemd.timers.nixhost-remote-write-metrics = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "1min";
        OnUnitActiveSec = "1min";
      };
    };
  };
}
