# The journal shipped off the box over OTLP/HTTP with fluent-bit, so a record
# of what happened on the box outlives the box: every unit's output, sshd and
# sudo, and audit records for changes to accounts, sudo rules, SSH
# configuration and kernel modules, for every BPF program loaded and for
# every command a person who logged in runs (userCommands), as root or not,
# each with the login uid that no one, root included, can change once the
# session has it (loginuidImmutable). Container output (Docker's journald
# log driver) stays on the box. The module and BPF rules are
# monitoring.kernel's (kernel.audit); with that off, this loads them itself.
#
# Entries reach each endpoint as OTLP log records: the message as the body,
# the syslog priority as the severity, the unit, identifier, process and audit
# fields as attributes, and host.name, ethpandaops.fleet and
# deployment.environment (ethpandaops.host) as resource attributes.
#
# It goes to each of logs.targets. Each target has a fluent-bit of its own
# (fluent-bit-<target>.service) with its own place in the journal, its own
# buffer on disk and its own retries, so a target that's down or
# misconfigured holds up none of the others, and changing one restarts only
# its own. The target default keeps the unit and state the one endpoint had
# before there were targets (fluent-bit.service, /var/lib/fluent-bit), so a
# host that shipped then carries on from its place in the journal, its
# buffer with it. (One fluent-bit with an output per target shares one task table:
# an endpoint down for about a day can fill it, and then nothing reaches the
# others either.) While its endpoint is unreachable a fluent-bit keeps
# retrying and buffers up to 512 MB, dropping the oldest beyond that.
# nixhost_logs_up and fluent-bit's own counters
# (fluentbit_output_proc_records_total and others), each labelled with its
# target, go to node-exporter.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.ethpandaops.monitoring.logs;
  kernel = config.ethpandaops.monitoring.kernel;
  target = import ./target.nix { inherit lib; };

  # scheme, host, port
  parse = builtins.match "(https?)://([^:/@]+)(:([0-9]+))?/?";

  ports = lib.mapAttrs (_: t: t.metricsPort) cfg.targets;

  settings =
    name: t:
    let
      url = parse t.endpoint;
      tls = lib.elemAt url 0 == "https";
    in
    {
      service = {
        flush = 5;
        grace = 20;
        http_server = "on";
        http_listen = "127.0.0.1";
        http_port = ports.${name};
        # fluent-bit runs as a dynamic user; STATE_DIRECTORY is the target's
        # own, which systemd links to /var/lib/private.
        "storage.path" = "\${STATE_DIRECTORY}/storage";
        "storage.sync" = "normal";
      };
      pipeline = {
        inherit (cfg) inputs;
        outputs = [
          (
            {
              name = "opentelemetry";
              # Whatever logs.inputs reads.
              match = "*";
              host = lib.elemAt url 1;
              port =
                if lib.elemAt url 3 != null then
                  lib.elemAt url 3
                else if tls then
                  "443"
                else
                  "80";
              tls = if tls then "on" else "off";
              "tls.verify" = "on";
              "tls.verify_hostname" = "on";
              logs_body_key = "$body";
              logs_body_key_attributes = "on";
              logs_severity_text_message_key = "severity_text";
              logs_severity_number_message_key = "severity_number";
              compress = "gzip";
              # Keep retrying; the oldest chunks go once the buffer is full.
              retry_limit = "no_limits";
              "storage.total_limit_size" = "512M";
            }
            // lib.optionalAttrs (t.user != null) {
              http_user = t.user;
              # Set from the credential when the service starts.
              http_passwd = "\${OTLP_PASSWORD}";
            }
            // lib.optionalAttrs (t.tls.caFile != null) { "tls.ca_file" = "\${CREDENTIALS_DIRECTORY}/ca"; }
            // lib.optionalAttrs (t.tls.certFile != null) {
              "tls.crt_file" = "\${CREDENTIALS_DIRECTORY}/cert";
              "tls.key_file" = "\${CREDENTIALS_DIRECTORY}/key";
            }
          )
        ];
      };
    };

  metrics = pkgs.writeShellApplication {
    name = "nixhost-logs-metrics";
    runtimeInputs = with pkgs; [
      coreutils
      curl
      gawk
    ];
    text = ''
      FILE=nixhost_logs
      UP=nixhost_logs_up
      UP_HELP="Whether the fluent-bit that ships the journal to a target answers."
      URL_PATH=/api/v2/metrics/prometheus
      FAMILIES="fluentbit_input_records_total fluentbit_output_proc_records_total fluentbit_output_errors_total fluentbit_output_retries_failed_total fluentbit_output_dropped_records_total"
      TARGETS=${
        lib.escapeShellArg (
          lib.concatStrings (lib.mapAttrsToList (name: port: "${name} 127.0.0.1:${toString port}\n") ports)
        )
      }
      ${config.ethpandaops.lib.shell}
      ${builtins.readFile ./target-metrics.sh}
    '';
  };
in
{
  imports = [ ../metrics.nix ];

  options.ethpandaops.monitoring.logs = {
    enable = lib.mkEnableOption "shipping the journal, with audit records, over OTLP/HTTP";
    targets = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule (
          { name, ... }:
          {
            options = target.options // {
              endpoint = lib.mkOption {
                type = lib.types.str;
                example = "https://otlp.example.org";
                description = "The OTLP/HTTP endpoint, without a path; logs go to its /v1/logs.";
              };
              metricsPort = lib.mkOption {
                # fluent-bit runs as a dynamic user, which can't bind below 1024.
                type = lib.types.ints.between 1024 65535;
                default =
                  if name == "default" then
                    2020
                  else
                    20000 + lib.fromHexString (builtins.substring 0 3 (builtins.hashString "sha256" name));
                defaultText = "2020 for default, otherwise a stable port in 20000–24095 derived from the name";
                description = "Loopback port serving this target's counters. Set explicitly if ports collide.";
              };
              unit = lib.mkOption {
                type = lib.types.str;
                readOnly = true;
                default = if name == "default" then "fluent-bit" else "fluent-bit-${name}";
                defaultText = "fluent-bit-<name>, or fluent-bit for default";
                description = ''
                  The unit that ships to the target (<unit>.service), and its
                  state directory under /var/lib. default's are fluent-bit, as
                  the one endpoint's were before targets.
                '';
              };
            };
          }
        )
      );
      default = { };
      example = lib.literalExpression ''
        {
          main = {
            endpoint = "https://otlp.example.org";
            user = "host-''${config.networking.hostName}";
            passwordFile = config.sops.secrets.otlp-password.path;
          };
          archive = {
            endpoint = "https://otlp.example.net:4318";
            tls.caFile = "/etc/ssl/example-ca.pem";
          };
        }
      '';
      description = ''
        Where the journal goes, each target by its own fluent-bit
        (fluent-bit-<name>.service): one down or misconfigured holds up none
        of the others. The target named default runs as fluent-bit.service,
        with /var/lib/fluent-bit, as the one endpoint did before targets.
      '';
    };
    inputs = lib.mkOption {
      type = lib.types.listOf lib.types.attrs;
      internal = true;
      description = ''
        The fluent-bit inputs, with their processors, that every target's
        fluent-bit runs and ships. ''${STATE_DIRECTORY} in a value is the
        target's own state directory, for an input's db.
      '';
    };

    userCommands = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Record every program a person who logged in runs, whatever runs
          it: an interactive shell, with or without its rc files, a script
          or an editor's server. An audit rule (key user-exec) records each
          with its arguments, as the shell expanded them, and the login uid
          the session started with, which sudo and su keep; a command run
          as root keeps the key root-exec. Builtins and assignments aren't
          programs, so they aren't recorded. Nor is a run that finds no
          file (ENOENT): an editor's server, Python and anything else that
          uses execvp try each directory of PATH in turn, and on NixOS the
          program is usually in one of the last.
        '';
      };
      excludeExecutables = lib.mkOption {
        type = lib.types.listOf lib.types.pathInStore;
        default = [ ];
        example = lib.literalExpression "[ (lib.getExe config.programs.git.package) ]";
        description = ''
          Executables in the Nix store whose runs user-exec doesn't record,
          for a helper an editor's server or a prompt runs all the time.
          Only the executable itself: whatever it runs (git's hooks,
          aliases, pager or ssh) is still recorded, and run as root it is
          still root-exec's. The exact file, not a link to it, and not a
          wrapper script, whose process is its interpreter's. An editor's
          own server can't be listed: it's in the user's home directory,
          where anyone could put another program in its place.
        '';
      };
    };
    loginuidImmutable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Make a process's login uid unchangeable once set
        (auditctl --loginuid-immutable), even by root, so a root shell
        can't drop or change the login uid its audit records carry.
        sshd, login and systemd's user managers start without one and set
        it once, and sudo and su keep it, so they work as before. What
        stops working is a second login inside a session: an sshd or
        login started from a shell rather than by systemd, or a container
        started from a shell without a user namespace (such as
        systemd-nspawn run by hand). A login there as anyone but the
        session's own user fails where pam_loginuid is required, as it
        is on NixOS outside containers. Containers that systemd or a
        daemon starts (Docker, k3s, NixOS containers, machinectl) start
        without a login uid, so a login inside sets one as before, and in
        a user namespace pam_loginuid ignores the failure. The kernel
        keeps the setting until a reboot, so turning this off takes one.
      '';
    };

    # Before logs.targets, the one endpoint; set, they make targets.default.
    endpoint = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      visible = false;
      description = "Superseded by targets.<name>.endpoint: sets targets.default.endpoint.";
    };
    user = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      visible = false;
      description = "Superseded by targets.<name>.user: sets targets.default.user.";
    };
    passwordFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      visible = false;
      description = "Superseded by targets.<name>.passwordFile: sets targets.default.passwordFile.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = lib.allUnique (lib.attrValues ports);
        message = "ethpandaops.monitoring.logs: duplicate metrics ports (${builtins.toJSON ports}). Set a distinct metricsPort for each target.";
      }
      {
        assertion = cfg.targets != { };
        message = "ethpandaops.monitoring.logs is on with no targets: list at least one in ethpandaops.monitoring.logs.targets.";
      }
    ]
    ++ lib.concatLists (
      lib.mapAttrsToList (
        name: t:
        let
          where = "ethpandaops.monitoring.logs.targets.${name}";
          url = parse t.endpoint;
        in
        [
          {
            assertion = url != null;
            message = "${where}.endpoint must look like https://host[:port] without embedded credentials.";
          }
        ]
        ++ target.assertions where (lib.hasPrefix "https://" t.endpoint) name t
      ) cfg.targets
    );

    warnings = lib.optional (cfg.endpoint != null) (
      "ethpandaops.monitoring.logs.endpoint, user and passwordFile are superseded by "
      + "ethpandaops.monitoring.logs.targets.<name>: they set targets.default, so set "
      + "targets.default.{endpoint,user,passwordFile} instead."
    );

    ethpandaops.monitoring.logs.targets = lib.mkIf (cfg.endpoint != null) {
      default = {
        inherit (cfg) endpoint;
      }
      // lib.optionalAttrs (cfg.user != null) { inherit (cfg) user; }
      // lib.optionalAttrs (cfg.passwordFile != null) { inherit (cfg) passwordFile; };
    };

    ethpandaops.monitoring.logs.inputs = [
      {
        name = "systemd";
        tag = "journal";
        # Where it got to in the journal; on first start, it begins now.
        db = "\${STATE_DIRECTORY}/journal.db";
        read_from_tail = "on";
        "storage.type" = "filesystem";
        processors.logs = [
          {
            name = "lua";
            script = "${./journal.lua}";
            call = "journal_to_otlp";
            type_int_key = "severity_number";
          }
          { name = "opentelemetry_envelope"; }
          {
            name = "content_modifier";
            context = "otel_resource_attributes";
            action = "upsert";
            key = "host.name";
            value = config.networking.hostName;
          }
          {
            name = "content_modifier";
            context = "otel_resource_attributes";
            action = "upsert";
            key = "service.name";
            value = "journald";
          }
          {
            name = "content_modifier";
            context = "otel_resource_attributes";
            action = "upsert";
            key = "deployment.environment";
            value = config.ethpandaops.host.environment;
          }
          {
            name = "content_modifier";
            context = "otel_resource_attributes";
            action = "upsert";
            key = "ethpandaops.fleet";
            value = config.ethpandaops.host.fleet;
          }
        ];
      }
    ];

    systemd.services =
      lib.mapAttrs' (
        name: t:
        lib.nameValuePair t.unit {
          description = "Ship the journal to ${name}";
          wantedBy = [ "multi-user.target" ];
          after = [ "network-online.target" ];
          wants = [ "network-online.target" ];
          serviceConfig = {
            DynamicUser = true;
            # The whole journal, not only its own.
            SupplementaryGroups = "systemd-journal";
            StateDirectory = t.unit;
            LoadCredential = target.credentials t;
            ExecStart = pkgs.writeShellScript "fluent-bit-${name}" ''
              ${lib.optionalString (t.passwordFile != null) ''
                OTLP_PASSWORD=$(<"$CREDENTIALS_DIRECTORY/password")
                export OTLP_PASSWORD
              ''}
              # "$@": tests add --dry-run.
              exec ${lib.getExe pkgs.fluent-bit} --config ${
                (pkgs.formats.yaml { }).generate "fluent-bit-${name}.yaml" (settings name t)
              } "$@"
            '';
            Restart = "always";
            # Past fluent-bit's own grace (service.grace), so it can flush.
            TimeoutStopSec = 30;
          };
        }
      ) cfg.targets
      // {
        nixhost-logs-metrics = {
          description = "Export fluent-bit's delivery counters";
          startLimitIntervalSec = 0;
          serviceConfig = {
            Type = "oneshot";
            ExecStart = lib.getExe metrics;
          };
        };
      };

    # auditd takes the kernel's audit records; journald gets a copy (its
    # audit socket is always on), and fluent-bit ships it.
    security.auditd = {
      enable = true;
      # The journal is what's shipped; an audit.log as well would only grow.
      settings.write_logs = lib.mkDefault false;
    };
    security.audit = {
      # A default, so a host can lock the rules ("lock").
      enable = lib.mkDefault true;
      # As monitoring.kernel sets it, for when that's off: until auditd
      # starts at boot nothing drains the queue, and NixOS's 1024 lost
      # thousands on every boot on a real server.
      backlogLimit = lib.mkDefault 8192;
      rules =
        lib.optionals (!(kernel.enable && kernel.audit)) kernel.auditRules
        ++ [
          "-w /etc/passwd -p wa -k identity"
          "-w /etc/group -p wa -k identity"
          "-w /etc/shadow -p wa -k identity"
          "-w /etc/sudoers -p wa -k sudoers"
          "-w /etc/sudoers.d -p wa -k sudoers"
          "-w /etc/ssh -p wa -k ssh"
          "-w /root/.ssh -p wa -k ssh"
          # Commands run as root by a person: after sudo (a login uid of a
          # user), or in a root login. Services have no login uid. execveat
          # runs a program as execve does (fexecve calls it).
          "-a always,exit -F arch=b64 -S execve,execveat -F euid=0 -F auid>=1000 -F auid!=unset -k root-exec"
          "-a always,exit -F arch=b32 -S execve,execveat -F euid=0 -F auid>=1000 -F auid!=unset -k root-exec"
          "-a always,exit -F arch=b64 -S execve,execveat -F auid=0 -k root-exec"
          "-a always,exit -F arch=b32 -S execve,execveat -F auid=0 -k root-exec"
        ]
        # Every other command a person runs. The kernel takes the first rule
        # that matches, so these come after root-exec, which keeps a root
        # command's key and its runs of the executables left out here.
        ++ lib.optionals cfg.userCommands.enable (
          lib.concatMap (exe: [
            "-a never,exit -F arch=b64 -S execve,execveat -F auid>=1000 -F auid!=unset -F exe=${exe}"
            "-a never,exit -F arch=b32 -S execve,execveat -F auid>=1000 -F auid!=unset -F exe=${exe}"
          ]) cfg.userCommands.excludeExecutables
          ++ [
            "-a always,exit -F arch=b64 -S execve,execveat -F auid>=1000 -F auid!=unset -F exit!=-ENOENT -k user-exec"
            "-a always,exit -F arch=b32 -S execve,execveat -F auid>=1000 -F auid!=unset -F exit!=-ENOENT -k user-exec"
          ]
        )
        # A setting, not a rule, which auditctl locks: loading the rules
        # again sets it again, and only a reboot clears it.
        ++ lib.optional cfg.loginuidImmutable "--loginuid-immutable";
    };

    systemd.timers.nixhost-logs-metrics = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "1min";
        OnUnitActiveSec = "1min";
      };
    };
  };
}
