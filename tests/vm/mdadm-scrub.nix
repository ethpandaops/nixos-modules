# The scrub (mdadm-scrub.nix) and the degraded-array reminder
# (mdadm-events.nix) on arrays laid out as a server has them: two mirrors
# on the same two disks, which md checks one at a time, and a stripe beside
# them; then a mirror missing a member and one that's auto-read-only. Checks
# run at 1000 KiB/s, so one of the 64 MiB mirrors lasts about a minute,
# which leaves a poll of the scrub time to see it run before it's stopped.
{ self, ... }:
{
  name = "mdadm-scrub";

  nodes.server = {
    imports = [
      self.nixosModules.mdadm-events
      ./notify-sink.nix
    ];
    ethpandaops.notify.admins = [
      {
        type = "webhook";
        url = "http://127.0.0.1:8000/";
      }
    ];
    ethpandaops.mdadm.scrub = {
      minSpeed = 1000;
      maxSpeed = 1000;
    };
    # mdadm's monitor looks every 60 s; the test's checks are shorter.
    boot.swraid.mdadmConf = "MONITORDELAY 2";
    virtualisation.emptyDiskImages = [
      256
      256
      128
    ];
  };

  testScript = ''
    import json, re

    def dev(name):
        return server.succeed(f"basename $(readlink -f /dev/md/{name})").strip()

    def attr(name, a):
        return server.succeed(f"cat /sys/block/{dev(name)}/md/{a}").strip()

    def state(name):
        uuid = attr(name, "uuid")
        return json.loads(server.succeed(f"cat /var/lib/nixhost-mdadm-scrub/{uuid}.json 2>/dev/null || echo '{{}}'"))

    def limits(name):
        return (attr(name, "sync_speed_min"), attr(name, "sync_speed_max"))

    def metric(name, array):
        text = server.succeed("cat /var/lib/node-exporter/nixhost_md_scrub.prom")
        m = re.findall(rf'^{name}{{device="{dev(array)}",level="raid1"(?:,reason="([a-z-]+)")?}} (\S+)$', text, re.M)
        return m[0] if m else None

    def notices(pattern):
        # The sink's log starts with its first notification. Whether mdadm's
        # monitor has sent one by now depends on where its poll fell while
        # the arrays were created.
        return int(server.succeed(f"cat /var/lib/notify-sink.log 2>/dev/null | grep -c '{pattern}' || true"))

    cursor = ""

    def scrub_runs():
        global cursor
        cursor = server.succeed("journalctl -n 0 --show-cursor").strip().split("cursor: ")[-1]
        server.succeed("systemctl start nixhost-mdadm-scrub.service")

    def scrub_ends(timeout=60):
        server.wait_until_succeeds("test $(systemctl show -P ActiveState nixhost-mdadm-scrub.service) = inactive", timeout=timeout)
        assert server.succeed("systemctl show -P Result nixhost-mdadm-scrub.service").strip() == "success"

    def logged(text):
        """Whether the last run of the scrub logged the line."""
        server.wait_until_succeeds(f"journalctl -u nixhost-mdadm-scrub.service -o cat --after-cursor='{cursor}' | grep -qxF '{text}'", timeout=10)

    start_all()
    server.wait_for_unit("multi-user.target")
    server.wait_for_unit("notify-sink.service")

    with subtest("the scrub's window and mdadm's reminder are on timers"):
        assert "*-*-* 01:00:00 UTC" in server.succeed("systemctl show -P TimersCalendar nixhost-mdadm-scrub.timer")
        server.succeed("systemctl is-active nixhost-mdadm-scrub.timer mdmonitor-oneshot.timer")
        # The test runs them itself, whatever the clock says.
        server.succeed("systemctl stop nixhost-mdadm-scrub.timer mdmonitor-oneshot.timer")

    server.succeed(
        "printf ',64M\\n,64M\\n,\\n' | sfdisk -q /dev/vdb",
        "printf ',64M\\n,64M\\n,\\n' | sfdisk -q /dev/vdc",
        "printf ',64M\\n,32M\\n,\\n' | sfdisk -q /dev/vdd",
        "udevadm settle",
        "mdadm --create /dev/md/small --run --assume-clean --level=1 --raid-devices=2 /dev/vdb1 /dev/vdc1",
        "mdadm --create /dev/md/large --run --assume-clean --level=1 --raid-devices=2 /dev/vdb2 /dev/vdc2",
        "mdadm --create /dev/md/stripe --run --level=0 --raid-devices=2 /dev/vdb3 /dev/vdc3",
        "mdadm --create /dev/md/half --run --assume-clean --level=1 --raid-devices=2 /dev/vdd1 missing",
        "mdadm --create /dev/md/unused --run --assume-clean --level=1 --raid-devices=2 /dev/vdd2 /dev/vdd3",
        "udevadm settle",
        # One 64 KiB block of small's second copy differs from its first.
        "m=$(basename $(readlink -f /dev/md/small)); dd if=/dev/urandom of=/dev/vdc1 bs=64K count=1 oflag=direct conv=notrunc seek=$(( ($(cat /sys/block/$m/md/dev-vdc1/offset) + 2048) / 128 ))",
    )
    # Never written since it started, as an unused swap mirror stays. md
    # refuses the switch while anything else has the array open, as mdadm's
    # monitor and udev do for a moment after it's created.
    server.wait_until_succeeds(f"echo read-auto > /sys/block/{dev('unused')}/md/array_state")
    server.wait_for_unit("mdmonitor.service")

    with subtest("a check by hand counts the differing sectors"):
        server.succeed(f"echo check > /sys/block/{dev('small')}/md/sync_action")
        server.wait_until_succeeds(f"test $(cat /sys/block/{dev('small')}/md/sync_action) = idle")
        by_hand = int(attr("small", "mismatch_cnt"))
        assert by_hand > 0, by_hand

    with subtest("a check waiting its turn is paused where it was, counting nothing"):
        # A check by someone else holds the disks small shares, at 1 KiB/s.
        server.succeed(
            f"echo 1 > /sys/block/{dev('large')}/md/sync_speed_min",
            f"echo 1 > /sys/block/{dev('large')}/md/sync_speed_max",
            f"echo check > /sys/block/{dev('large')}/md/sync_action",
        )
        scrub_runs()
        server.wait_until_succeeds(f"test $(cat /sys/block/{dev('small')}/md/sync_completed) = delayed")
        assert attr("small", "sync_action") == "check"
        server.succeed("systemctl stop nixhost-mdadm-scrub.service")
        scrub_ends()
        logged(f"{dev('large')}: busy, not checked")
        logged(f"{dev('half')}: degraded, not checked")
        logged(f"{dev('unused')}: read-only, not checked")
        logged(f"{dev('small')}: check paused at sector 0; the next window resumes it")
        assert attr("small", "sync_action") == "idle"
        assert attr("large", "sync_action") == "check", "the scrub stopped someone else's check"
        s = state("small")
        assert s["position"] == 0 and s["found"] == 0, s
        assert attr("small", "sync_speed_min").endswith("(system)"), attr("small", "sync_speed_min")
        assert metric("nixhost_md_scrub_progress_ratio", "small") == ("", "0"), metric("nixhost_md_scrub_progress_ratio", "small")
        assert metric("nixhost_md_scrub_skipped", "large") == ("busy", "1")
        assert metric("nixhost_md_scrub_skipped", "half") == ("degraded", "1")
        assert metric("nixhost_md_scrub_skipped", "unused") == ("read-only", "1")
        assert dev("stripe") not in server.succeed("cat /var/lib/node-exporter/nixhost_md_scrub.prom")
        server.succeed(
            f"echo idle > /sys/block/{dev('large')}/md/sync_action",
            f"echo system > /sys/block/{dev('large')}/md/sync_speed_min",
            f"echo system > /sys/block/{dev('large')}/md/sync_speed_max",
            f"echo 0 > /sys/block/{dev('large')}/md/sync_min",
        )

    with subtest("both mirrors are checked to the end, one after the other"):
        sent = notices(f"RebuildFinished on /dev/{dev('small')}")
        # small has limits of its own, as an mdadm.conf SYSFS line sets them;
        # large has the kernel's.
        server.succeed(
            f"echo 7 > /sys/block/{dev('small')}/md/sync_speed_min",
            f"echo 300000 > /sys/block/{dev('small')}/md/sync_speed_max",
        )
        own = ("7 (local)", "300000 (local)")
        scrub_runs()
        scrub_ends(timeout=400)
        for name, found in [("small", by_hand), ("large", 0)]:
            s = state(name)
            assert s["position"] is None and s["completedAt"] > 0 and s["mismatches"] == found, (name, s)
            assert metric("nixhost_md_scrub_mismatch_sectors", name) == ("", str(found))
            assert metric("nixhost_md_scrub_progress_ratio", name) is None
            assert metric("nixhost_md_scrub_skipped", name) is None
            if name == "small":
                assert limits("small") == own, limits("small")
            else:
                assert all(v.endswith(" (system)") for v in limits(name)), limits(name)
            assert attr(name, "sync_min") == "0" and attr(name, "sync_max") == "max"
        assert attr("unused", "array_state") == "read-auto"
        assert attr("half", "sync_action") == "idle"
        logged(f"{dev('small')}: check complete, {by_hand} sectors differed between copies")
        logged(f"{dev('large')}: check complete, 0 sectors differed between copies")
        # mdadm-events sends what mdadm's monitor saw the check find.
        server.wait_until_succeeds(
            f"test $(grep -c 'RAID check found mismatches.*RebuildFinished on /dev/{dev('small')}' /var/lib/notify-sink.log) -gt {sent}"
        )
        assert notices(f"RebuildFinished on /dev/{dev('large')}") == 0

    with subtest("a mirror checked within the interval isn't due"):
        before = state("small")["completedAt"]
        scrub_runs()
        scrub_ends()
        server.wait_until_succeeds(
            f"journalctl -u nixhost-mdadm-scrub.service -o cat --after-cursor='{cursor}' | grep -q '^{dev('small')}: checked .*, not due$'"
        )
        assert state("small")["completedAt"] == before
        status = server.succeed("nixhost-mdadm-scrub status")
        print(status)
        assert f"/dev/md/small ({dev('small')}), raid1: checked " in status and f", {by_hand} sectors differed; next due " in status, status
        assert f"/dev/md/half ({dev('half')}), raid1: never checked to the end; left alone while degraded" in status, status
        assert "stripe" not in status, status

    with subtest("a round stopped part of the way resumes there, and adds up what it finds"):
        # Last checked long ago.
        uuid = attr("small", "uuid")
        server.succeed(f"echo '{json.dumps(state('small') | {'completedAt': 1})}' > /var/lib/nixhost-mdadm-scrub/{uuid}.json")
        scrub_runs()
        server.wait_until_succeeds(f"grep -q '\"position\":[1-9]' /var/lib/nixhost-mdadm-scrub/{uuid}.json", timeout=90)
        assert attr("small", "sync_speed_min") == "1000 (local)", attr("small", "sync_speed_min")
        server.succeed("systemctl stop nixhost-mdadm-scrub.service")
        scrub_ends()
        assert limits("small") == own, limits("small")
        s = state("small")
        assert 0 < s["position"] < s["size"] and s["completedAt"] == 1, s
        assert 0 < float(metric("nixhost_md_scrub_progress_ratio", "small")[1]) < 1
        scrub_runs()
        server.wait_until_succeeds(f"test $(cat /sys/block/{dev('small')}/md/sync_action) = check")
        # md rounds the start down to 4 KiB.
        assert int(attr("small", "sync_min")) == s["position"] // 8 * 8, (attr("small", "sync_min"), s)
        scrub_ends(timeout=200)
        s = state("small")
        assert s["position"] is None and s["completedAt"] > 1 and s["mismatches"] == by_hand, s
        assert limits("small") == own, limits("small")

    with subtest("mdadm's reminder sends a degraded array again each time it runs"):
        sent = notices("DegradedArray on")
        for n in [1, 2]:
            server.succeed("systemctl start mdmonitor-oneshot.service")
            server.wait_until_succeeds(f"test $(grep -c 'DegradedArray on' /var/lib/notify-sink.log) -eq {sent + n}")
        assert notices(f"RAID array degraded.*DegradedArray on /dev/{dev('half')}") >= 2
        assert notices(f"DegradedArray on /dev/{dev('small')}") == 0
  '';
}
