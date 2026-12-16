# Kubernetes checks and the Node reporter on a single-node k3s server with
# no network (its one image is preloaded): a k8sNode health check and a
# k8sPod readiness check through the kubelet's own credentials, readiness
# pending until the pod on this node is Ready, the
# nixos.ethpandaops.io/* annotations on the Node, whose boot-id and kernel
# match what the kubelet reports, and, with every check off, the
# every-minute run keeping the status fresh so the Node reports healthy.
{
  self,
  lib,
  pkgs,
  ...
}:
let
  revision = "89abcdef0123456789abcdef0123456789abcdef";
  image = pkgs.dockerTools.buildLayeredImage {
    name = "test.local/pause";
    tag = "local";
    contents = pkgs.buildEnv {
      name = "nixhost-test-image";
      paths = [
        pkgs.tini
        (lib.hiPrio pkgs.coreutils)
        pkgs.busybox
      ];
    };
    config.Entrypoint = [
      "/bin/tini"
      "--"
      "/bin/sleep"
      "inf"
    ];
  };
  # Pinned to the node, so the scheduler isn't involved.
  pod = pkgs.writeText "pod.yaml" ''
    apiVersion: v1
    kind: Pod
    metadata:
      name: nixhost-test
      namespace: default
      labels:
        app: nixhost-test
    spec:
      nodeName: machine
      containers:
      - name: test
        image: test.local/pause:local
        imagePullPolicy: Never
        command: ["sleep", "inf"]
  '';
in
{
  name = "k3s-checks";

  nodes.machine = {
    imports = [
      self.nixosModules.deploy
      self.nixosModules.reboot-detect
      self.nixosModules.node-report
    ];
    virtualisation = {
      memorySize = 2560;
      diskSize = 4096;
      cores = 2;
    };
    services.k3s = {
      enable = true;
      role = "server";
      disable = [
        "coredns"
        "local-storage"
        "metrics-server"
        "servicelb"
        "traefik"
      ];
      images = [ image ];
      extraFlags = [ "--pause-image test.local/pause:local" ];
    };
    environment.systemPackages = [ pkgs.kubectl ];

    ethpandaops.deploy = {
      # comin isn't run here, nor the network checks.
      repository = "/var/lib/remote.git";
      deployKeyFile = null;
      healthCheck = {
        dnsName = null;
        checkRemote = false;
      };
    };
    services.comin.enable = lib.mkForce false;
    system.configurationRevision = revision;

    ethpandaops.kubernetes = {
      kubeconfig = "/var/lib/rancher/k3s/agent/kubelet.kubeconfig";
      nodeName = "machine";
      unit = "k3s.service";
    };
    # The same system without the Node reporter's timer, to switch from.
    specialisation.no-report.configuration.systemd.timers.nixhost-node-report.enable =
      lib.mkForce false;
    # The same system with every check off.
    specialisation.no-checks.configuration.ethpandaops.checks = {
      default-route.enable = false;
      firewall.enable = false;
      node.enable = false;
      node-ready.enable = false;
      pod.enable = false;
    };
    ethpandaops.checks = {
      # No sshd in this VM: a fleet turns a built-in check off like this.
      sshd.enable = false;
      # A health check because it says so; Kubernetes checks are readiness
      # checks by default.
      node = {
        kind = "health";
        k8sNode = { };
      };
      node-ready.k8sNode = { };
      pod.k8sPod = {
        namespace = "default";
        selector = "app=nixhost-test";
      };
    };
  };

  testScript = ''
    import json
    import re

    admin = "kubectl --kubeconfig /etc/rancher/k3s/k3s.yaml"
    prefix = "nixos.ethpandaops.io/"

    def sh(command):
        return machine.succeed(command).strip()

    def status():
        return json.loads(sh("cat /run/nixhost/checks/status.json"))

    def node():
        return json.loads(sh(f"{admin} get node machine -o json"))

    def annotations():
        a = node()["metadata"].get("annotations") or {}
        return {k.removeprefix(prefix): v for k, v in a.items() if k.startswith(prefix)}

    machine.wait_for_unit("k3s.service")
    machine.wait_until_succeeds(f"{admin} get node machine -o jsonpath='{{.status.conditions[?(@.type==\"Ready\")].status}}' | grep -qx True", timeout=300)
    machine.wait_until_succeeds("test -r /var/lib/rancher/k3s/agent/kubelet.kubeconfig")

    with subtest("k3s starts the Node reporter, which reports without being asked"):
        machine.succeed("systemctl is-active nixhost-node-report.timer")
        machine.wait_until_succeeds(f"{admin} get node machine -o go-template='{{{{index .metadata.annotations \"{prefix}reported-at\"}}}}' | grep -q Z", timeout=180)

    with subtest("a live switch to a system with the Node reporter starts it, k3s running on"):
        k3s_since = sh("systemctl show -p ActiveEnterTimestampMonotonic --value k3s.service")
        machine.succeed("/run/booted-system/specialisation/no-report/bin/switch-to-configuration test")
        machine.fail("systemctl is-active nixhost-node-report.timer")
        machine.succeed("/run/booted-system/bin/switch-to-configuration test")
        machine.succeed("systemctl is-active nixhost-node-report.timer")
        assert sh("systemctl show -p ActiveEnterTimestampMonotonic --value k3s.service") == k3s_since

    # The periodic runs are on timers; the test runs them itself.
    machine.succeed("systemctl stop nixhost-checks.timer nixhost-node-report.timer nixhost-checks.service nixhost-node-report.service")

    with subtest("the kubelet's credentials read the Node; with no pod yet, readiness is pending"):
        machine.wait_until_succeeds("systemctl start nixhost-checks.service && grep -qx 'nixhost_check_ok{check=\"node\",kind=\"health\"} 1' /var/lib/node-exporter/nixhost_checks.prom", timeout=120)
        s = status()
        assert s["health"] == "ok" and s["readiness"] == "pending", s
        assert s["checks"]["node"]["kind"] == "health" and s["checks"]["node"]["message"] == "Node machine is Ready", s
        assert s["checks"]["node-ready"]["kind"] == "readiness" and s["checks"]["node-ready"]["ok"], s
        p = s["checks"]["pod"]
        assert p["kind"] == "readiness" and not p["ok"] and p["timeout"] == 1800, p
        assert p["message"] == "0 of 0 pods app=nixhost-test in default on machine are Ready; 1 needed", p
        machine.succeed("systemctl start nixhost-reboot-detect.service nixhost-node-report.service")
        a = annotations()
        assert a["readiness"] == "pending" and a["readiness-failing"] == "pod", a

    with subtest("once the pod on this node is Ready, readiness is ok"):
        machine.wait_until_succeeds(f"{admin} get serviceaccount default")
        machine.succeed(f"{admin} apply -f ${pod}")
        machine.succeed(f"{admin} wait --for=condition=Ready pod/nixhost-test --timeout=180s")
        machine.succeed("systemctl start nixhost-checks.service")
        s = status()
        assert s["readiness"] == "ok" and s["health"] == "ok", s
        assert s["checks"]["pod"]["message"] == "1 of 1 pods app=nixhost-test in default on machine are Ready", s

    with subtest("a different system or an old result cannot report success"):
        path = "/run/nixhost/checks/status.json"
        verdict = {k: s[k] for k in ("system", "revision", "updatedAt", "health", "readiness")}
        for change in ({"system": "old"}, {"revision": "old"}, {"updatedAt": 1}):
            machine.succeed(f"echo '{json.dumps(verdict | change)}' >{path}", "systemctl start nixhost-node-report.service")
            a = annotations()
            assert a["health"] == a["readiness"] == "unknown", a
        machine.succeed("systemctl start nixhost-checks.service")

    with subtest("the Node reporter's annotations, with the kubelet's boot ID and kernel"):
        machine.succeed("systemctl start nixhost-node-report.service")
        n = node()
        a = annotations()
        info = n["status"]["nodeInfo"]
        assert a["boot-id"] == info["bootID"] == sh("cat /proc/sys/kernel/random/boot_id"), (a, info)
        assert a["kernel"] == info["kernelVersion"] == sh("uname -r"), (a, info)
        assert a["revision"] == "${revision}" and a["boot-revision"] == "${revision}", a
        assert a["health"] == "ok" and a["readiness"] == "ok" and a["readiness-failing"] == "", a
        assert a["reboot-required"] == "false" and a["reboot-held"] == "", a
        assert a["rollbacks"] == "0" and a["rollback-breaker"] == "closed", a
        assert a["trial"] == "none" and a["boot-check"] == "none", a
        assert re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ", a["reported-at"]), a
        # Unchanged values aren't written again within 10 minutes. Run again
        # in a later second, so a write would change reported-at.
        machine.wait_until_succeeds(f"[ $(date -u +%s) -gt $(date -u -d {a['reported-at']} +%s) ]")
        machine.succeed("systemctl start nixhost-node-report.service")
        assert annotations()["reported-at"] == a["reported-at"]

    with subtest("the host's own alarms: none on a clean host, and a failed unit is one until it's reset"):
        assert annotations()["alarms"] == "", annotations()
        machine.fail("systemd-run --unit=alarm-test --wait false")
        machine.succeed("systemctl is-failed alarm-test.service", "systemctl start nixhost-node-report.service")
        assert "failed-unit:alarm-test.service" in annotations()["alarms"].split(","), annotations()
        machine.succeed("systemctl reset-failed alarm-test.service", "systemctl start nixhost-node-report.service")
        assert "failed-unit:alarm-test.service" not in annotations()["alarms"].split(","), annotations()

    with subtest("a report while the API is away waits for it instead of failing, as under a live switch that restarts k3s"):
        before = annotations()["reported-at"]
        machine.succeed("systemctl stop k3s.service", "rm /run/nixhost/node-report.last")
        machine.succeed("systemctl start --no-block nixhost-node-report.service")
        machine.sleep(15)
        assert sh("systemctl show -p ActiveState --value nixhost-node-report.service") == "activating"
        machine.succeed("systemctl start k3s.service")
        machine.wait_until_succeeds("systemctl show -p ActiveState --value nixhost-node-report.service | grep -qx inactive", timeout=200)
        assert sh("systemctl show -p Result --value nixhost-node-report.service") == "success"
        assert annotations()["reported-at"] != before, annotations()

    with subtest("with every check off, the every-minute run still rewrites the status, so the Node stays healthy and ready"):
        machine.succeed("/run/booted-system/specialisation/no-checks/bin/switch-to-configuration test")
        # The switch may start the every-minute run: hold its timer and let
        # that run finish, so the deploy check writes last.
        machine.succeed("systemctl stop nixhost-checks.timer")
        machine.wait_until_succeeds("systemctl show -p ActiveState --value nixhost-checks.service | grep -qx inactive")
        # A deploy check writes the status once; the Node reporter takes it
        # as unknown five minutes later unless something rewrites it.
        machine.succeed("systemctl start nixhost-health-check.service")
        deployed = status()
        assert deployed["phase"] == "deploy" and deployed["checks"] == {}, deployed
        assert deployed["health"] == deployed["readiness"] == "ok", deployed
        machine.succeed("systemctl start nixhost-checks.timer")
        retry(lambda _: status()["phase"] == "periodic", timeout_seconds=150)
        s = status()
        assert s["checks"] == {} and s["health"] == s["readiness"] == "ok", s
        machine.succeed("systemctl start nixhost-node-report.service")
        a = annotations()
        assert a["health"] == a["readiness"] == "ok" and a["readiness-failing"] == "", a
  '';
}
