"""Tests for the promoter's decisions. Run: python3 -m unittest (in this directory).

The plan below has the shape lib.rolloutPlan produces, with the classes a k3s
fleet adds (k3s-restart, and k3s-minor, which starts on the server and can't
be mixed with boot changes).
"""

import calendar
import copy
import json
import os
import time
import unittest

import logic

OLD, TARGET, NEWER = "a" * 40, "b" * 40, "c" * 40
NOW = calendar.timegm((2026, 11, 25, 10, 0, 0))  # a Wednesday, 10:00 UTC


def fp(**over):
    base = {
        "toplevel": "/nix/store/1-system.drv",
        "kernel": "/nix/store/k1.drv",
        "kernelVersion": "6.18.4",
        "initrd": "/nix/store/i1.drv",
        "systemd": "/nix/store/s1.drv",
        "kernelParams": ["audit=1"],
        "kernelModules": ["overlay"],
        "inhibitors": {"k3s-version": "1.35.10+k3s1"},
        "nixosRelease": "26.05",
        "k3sVersion": "1.35.10+k3s1",
        "k3sUnit": "u1",
    }
    base.update(over)
    return base


REBOOT_FIELDS = ["kernel", "initrd", "systemd", "kernelParams", "kernelModules", "inhibitors"]
CLASSES = [
    {"name": "switch"},
    {"name": "k3s-restart", "fields": ["k3sUnit"]},
    {"name": "reboot", "fields": REBOOT_FIELDS},
    {"name": "kernel-series", "series": ["kernelVersion"]},
    {"name": "release", "fields": ["nixosRelease"]},
    {"name": "k3s-minor", "series": ["k3sVersion"], "first": ["server"], "alone": ["kernel", "initrd", "systemd", "kernelParams", "kernelModules"]},
]
SOAK = {"switch": 5, "k3s-restart": 10, "reboot": 20, "kernel-series": 60, "release": 60, "k3s-minor": 60}


def host(env, group, node, canary=False, readiness=30):
    return {
        "env": env,
        "fleet": "fleet",
        "group": group,
        "canary": canary,
        "lead": False,
        "node": node,
        "deployBranch": f"deploy/{env}-{node}",
        "readinessMinutes": readiness,
        "trialMinutes": 20,
    }


PLAN = {
    "fleet": "fleet",
    "environmentOrder": ["staging", "production"],
    "environments": {
        "staging": {"waves": [{"name": "small", "hosts": ["s-small-1"]}, {"name": "server", "hosts": ["s-server"]}]},
        "production": {
            "waves": [
                {"name": "canary", "hosts": ["p-small-1"]},
                {"name": "large", "hosts": ["p-large-1", "p-large-2"]},
                {"name": "server", "hosts": ["p-server"]},
                {"name": "precious", "hosts": ["p-precious-1"], "last": True},
            ]
        },
    },
    "hosts": {
        "s-small-1": host("staging", "small", "small-1"),
        "s-server": host("staging", "server", "server"),
        "p-small-1": host("production", "small", "small-1", canary=True),
        "p-large-1": host("production", "large", "large-1"),
        "p-large-2": host("production", "large", "large-2", readiness=120),
        "p-server": host("production", "server", "server"),
        "p-precious-1": host("production", "precious", "precious-1"),
    },
    "classes": CLASSES,
    "groupCanaries": False,
    "soak": {"staging": {**SOAK, "reboot": 15}, "production": SOAK},
    "canaryExtra": {"switch": 30, "k3s-restart": 60, "reboot": 240, "kernel-series": 1440, "release": 1440, "k3s-minor": 1440},
    "promote": {"switch": 60, "k3s-restart": 120, "reboot": 360, "kernel-series": 1440, "release": 1440, "k3s-minor": 1440},
    "urgent": {"soak": 10, "promote": 60},
    "budgets": {"deploy": 20, "lock": 125, "drain": 20, "boot": 35, "readyMargin": 5, "regression": 30, "watchGrace": 10, "waitNotice": 120, "repost": 240},
    "windows": {},
    "alarms": [],
    "approveEvery": [],
    "holdFile": "rollout/hold",
    "sourceBranch": "master",
}
PROD = [h for w in PLAN["environments"]["production"]["waves"] for h in w["hosts"]]


def node(
    name,
    revision=TARGET,
    boot=None,
    boot_id="boot-1",
    kernel="6.18.4",
    reported=NOW,
    ready=True,
    unschedulable=False,
    reboot="false",
    held="",
    health="ok",
    readiness="ok",
    trial="none",
    boot_check="none",
    rollbacks=0,
    info_boot=None,
    info_kernel=None,
    labels=None,
    alarms="",
):
    ann = {
        "revision": revision,
        "boot-revision": boot or revision,
        "reboot-required": reboot,
        "reboot-held": held,
        "health": health,
        "readiness": readiness,
        "readiness-failing": "" if readiness == "ok" else "execution-synced",
        "rollbacks": str(rollbacks),
        "boot-id": boot_id,
        "kernel": kernel,
        "trial": trial,
        "boot-check": boot_check,
        "reported-at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(reported)),
    }
    if alarms is not None:
        ann["alarms"] = alarms
    return {
        "metadata": {"name": name, "annotations": {logic.ANNOTATION + k: v for k, v in ann.items()}, "labels": labels or {}},
        "spec": {"unschedulable": unschedulable},
        "status": {
            "conditions": [{"type": "Ready", "status": "True" if ready else "False"}],
            "nodeInfo": {"bootID": info_boot or boot_id, "kernelVersion": info_kernel or kernel},
        },
    }


def pod(name, node_name, ns="mainnet", labels=None, owner=("StatefulSet", "x"), ready=True, phase="Running"):
    return {
        "metadata": {"name": name, "namespace": ns, "labels": labels or {}, "ownerReferences": [{"kind": owner[0], "name": owner[1]}] if owner else []},
        "spec": {"nodeName": node_name},
        "status": {"phase": phase, "conditions": [{"type": "Ready", "status": "True" if ready else "False"}]},
    }


def sts(name, ns="mainnet", want=1, ready=1):
    return {"metadata": {"name": name, "namespace": ns}, "spec": {"replicas": want}, "status": {"readyReplicas": ready}}


def pdb(name, ns, selector, allowed):
    return {
        "metadata": {"name": name, "namespace": ns, "generation": 1},
        "spec": {"selector": selector},
        "status": {"observedGeneration": 1, "disruptionsAllowed": allowed},
    }


def nodes_on(rev=OLD, **over):
    """Every production Node running `rev`; over maps a node name to node() kwargs."""
    return {h: node(PLAN["hosts"][h]["node"], **{"revision": rev, **over.get(PLAN["hosts"][h]["node"], {})}) for h in PROD}


def snapshot(plan=None, nodes=None, pods=None, pdbs=None, statefulsets=None, hosts=None, **over):
    plan = plan or PLAN
    nodes = nodes if nodes is not None else nodes_on()
    cluster = logic.Cluster(nodes={n["metadata"]["name"]: n for n in nodes.values()}, pods=pods or [], pdbs=pdbs or [], statefulsets=statefulsets or [])
    state = {"target": TARGET, "baseline": {"unready": [], "notReadyNodes": []}, "hosts": copy.deepcopy(hosts or {})}
    state.update(over.pop("state", {}))
    s = dict(
        env="production",
        plan=plan,
        target=TARGET,
        state=state,
        now=NOW,
        refs={h: OLD for h in PROD},
        nodes={h: logic.NodeView(n["metadata"]["name"], n) for h, n in nodes.items()},
        cluster=cluster,
        classes={"p-server": "reboot"},
        provenance={h: "" for h in PROD},
    )
    s.update(over)
    return logic.Snapshot(**s)


def moved(at=NOW - 600, settled=None, cls="reboot", counts=0, boot_id="boot-0", **extra):
    hs = {"target": TARGET, "advancedAt": at, "class": cls, "counts": counts, "bootId": boot_id, "intent": True}
    if settled:
        hs["settledAt"] = settled
    hs.update(extra)
    return hs


class Classify(unittest.TestCase):
    def test_same_system_is_none(self):
        self.assertEqual(logic.classify(PLAN, fp(), fp(kernel="other")), "none")

    def test_new_user_is_switch(self):
        self.assertEqual(logic.classify(PLAN, fp(), fp(toplevel="2")), "switch")

    def test_k3s_flag_is_restart(self):
        self.assertEqual(logic.classify(PLAN, fp(), fp(toplevel="2", k3sUnit="u2")), "k3s-restart")

    def test_kernel_patch_is_reboot_even_with_a_unit_change(self):
        self.assertEqual(logic.classify(PLAN, fp(), fp(toplevel="2", k3sUnit="u2", kernel="k2", kernelVersion="6.18.5")), "reboot")

    def test_k3s_patch_is_reboot_through_its_inhibitor(self):
        new = fp(toplevel="2", k3sVersion="1.35.11+k3s1", inhibitors={"k3s-version": "1.35.11+k3s1"})
        self.assertEqual(logic.classify(PLAN, fp(), new), "reboot")

    def test_kernel_series_is_its_own_class(self):
        self.assertEqual(logic.classify(PLAN, fp(), fp(toplevel="2", kernel="k2", kernelVersion="6.19.1")), "kernel-series")

    def test_nixos_release_is_its_own_class(self):
        self.assertEqual(logic.classify(PLAN, fp(), fp(toplevel="2", systemd="s2", nixosRelease="26.11")), "release")

    def test_k3s_minor_wins_over_everything(self):
        new = fp(toplevel="2", kernel="k2", k3sVersion="1.36.1+k3s1", inhibitors={"k3s-version": "1.36.1+k3s1"})
        self.assertEqual(logic.classify(PLAN, fp(), new), "k3s-minor")
        self.assertEqual(logic.mixed(PLAN, "k3s-minor", fp(), new), ["kernel"])

    def test_pure_k3s_minor_is_not_mixed(self):
        new = fp(toplevel="2", k3sVersion="1.36.1+k3s1", inhibitors={"k3s-version": "1.36.1+k3s1"})
        self.assertEqual(logic.mixed(PLAN, "k3s-minor", fp(), new), [])

    def test_module_list_change_is_reboot(self):
        self.assertEqual(logic.classify(PLAN, fp(), fp(toplevel="2", kernelModules=["overlay", "wireguard"])), "reboot")

    def test_fields_the_old_fingerprint_lacks_are_unknown_not_changed(self):
        # A host's running commit, from before nixos-modules added kernelVersion
        # and nixosRelease, against a target that has them.
        old = {k: v for k, v in fp().items() if k not in ("kernelVersion", "nixosRelease")}
        self.assertEqual(logic.classify(PLAN, old, fp(toplevel="2")), "switch")
        self.assertEqual(logic.classify(PLAN, old, fp(toplevel="2", kernel="k2", kernelVersion="6.19.1")), "reboot")
        self.assertEqual(logic.mixed(PLAN, "k3s-minor", {k: v for k, v in fp().items() if k != "kernel"}, fp(kernel="k2")), [])

    def test_host_reboot_inputs_also_apply_to_custom_classes(self):
        old = fp(rebootInputs={"kernel-modules": "a"})
        new = fp(toplevel="2", rebootInputs={"kernel-modules": "b"})
        self.assertEqual(logic.classify(PLAN, old, new), "reboot")
        # From a fingerprint without rebootInputs, what both have decides,
        # and a locked audit rule set always counts.
        custom = {**PLAN, "classes": [{"name": "switch"}, {"name": "reboot", "fields": ["inhibitors"]}]}
        self.assertEqual(logic.classify(custom, fp(), new), "switch")
        self.assertEqual(logic.classify(custom, fp(), {**new, "kernel": "k2"}), "reboot")
        locked = {**new, "rebootInputs": {"etc/systemd/system/audit-rules-nixos.service": "u"}}
        self.assertEqual(logic.classify(custom, fp(), locked), "reboot")
        self.assertEqual(logic.classify(custom, locked, fp(toplevel="3")), "reboot")

    def test_unknown_start_is_reboot(self):
        self.assertEqual(logic.classify(PLAN, None, fp()), "reboot")


class Gates(unittest.TestCase):
    def test_blocks_when_node_holds_more_than_allowed(self):
        c = logic.Cluster(
            nodes={},
            pods=[pod("a", "n", labels={"app": "x"}), pod("b", "n", labels={"app": "x"})],
            pdbs=[pdb("p", "mainnet", {"matchLabels": {"app": "x"}}, 1)],
        )
        self.assertEqual(len(logic.pdb_blockers("n", c)), 1)

    def test_waits_for_the_current_budget(self):
        budget = pdb("p", "example", {}, 1)
        c = logic.Cluster(nodes={}, pods=[pod("a", "n", ns="example")], pdbs=[budget])
        budget["metadata"]["generation"] = 2
        self.assertTrue(logic.pdb_blockers("n", c))
        budget["status"]["observedGeneration"] = 2
        self.assertEqual(logic.pdb_blockers("n", c), [])

    def test_other_namespace_does_not_count(self):
        c = logic.Cluster(nodes={}, pods=[pod("a", "n", ns="other", labels={"app": "x"})], pdbs=[pdb("p", "mainnet", {"matchLabels": {"app": "x"}}, 0)])
        self.assertEqual(logic.pdb_blockers("n", c), [])

    def test_daemonset_and_finished_pods_do_not_count(self):
        c = logic.Cluster(
            nodes={},
            pods=[pod("a", "n", labels={"app": "x"}, owner=("DaemonSet", "d")), pod("b", "n", labels={"app": "x"}, phase="Succeeded")],
            pdbs=[pdb("p", "mainnet", {"matchLabels": {"app": "x"}}, 0)],
        )
        self.assertEqual(logic.pdb_blockers("n", c), [])

    def test_match_expressions(self):
        sel = {"matchExpressions": [{"key": "app", "operator": "In", "values": ["x", "y"]}, {"key": "skip", "operator": "DoesNotExist"}]}
        self.assertTrue(logic.labels_match(sel, {"app": "y"}))
        self.assertFalse(logic.labels_match(sel, {"app": "y", "skip": "1"}))
        self.assertFalse(logic.labels_match(sel, {"app": "z"}))

    def test_only_new_problems_count(self):
        c = logic.Cluster(nodes={"n1": node("n1", ready=False), "n2": node("n2", ready=False)}, statefulsets=[sts("a", ready=0), sts("b", ready=0)])
        self.assertEqual(
            logic.regressions({"unready": ["mainnet/StatefulSet/a"], "notReadyNodes": ["n1"]}, c),
            ["workload mainnet/StatefulSet/b not ready", "node n2 not Ready"],
        )


class Reports(unittest.TestCase):
    def view(self, **kw):
        return logic.NodeView("n", node("n", **kw))

    def test_back_on_target(self):
        self.assertEqual(logic.host_problems(self.view(), TARGET, NOW - 60), [])

    def test_each_reason(self):
        why = logic.host_problems(
            self.view(revision=OLD, boot=TARGET, reboot="true", health="failed", readiness="pending", ready=False, unschedulable=True), TARGET, NOW - 60
        )
        for part in ("not Ready", "cordoned", "runs aaaa", "reboot pending", "health failed", "readiness pending"):
            self.assertTrue(any(part in w for w in why), (part, why))

    def test_a_report_from_another_boot_is_not_trusted(self):
        v = self.view(info_boot="boot-2")
        self.assertFalse(v.trusted)
        self.assertIsNone(v.revision)
        self.assertEqual(logic.host_problems(v, TARGET, 0), ["its report doesn't match the kubelet's boot ID and kernel"])

    def test_a_report_with_another_kernel_is_not_trusted(self):
        self.assertFalse(self.view(info_kernel="6.18.5").trusted)

    def test_an_old_report_does_not_settle(self):
        self.assertIn("no report since it moved", logic.host_problems(self.view(reported=NOW - 3600), TARGET, NOW - 600))

    def test_trial_and_boot_check_must_be_done(self):
        why = logic.host_problems(self.view(trial="pending", boot_check="pending"), TARGET, 0)
        self.assertIn("trial boot pending", why)
        self.assertIn("boot check pending", why)

    def test_a_held_reboot_is_not_settled(self):
        self.assertIn("reboot held: trial-not-armed", logic.host_problems(self.view(reboot="true", held="trial-not-armed"), TARGET, 0))


class Order(unittest.TestCase):
    WAVES = PLAN["environments"]["production"]["waves"]

    def test_a_deferred_host_still_goes_before_the_last_wave(self):
        self.assertEqual(logic.host_order(self.WAVES, [], {"p-small-1"}), ["p-large-1", "p-large-2", "p-server", "p-small-1", "p-precious-1"])

    def test_first_hosts_lead(self):
        self.assertEqual(logic.host_order(self.WAVES, ["p-server"], set())[:2], ["p-server", "p-small-1"])

    def test_window(self):
        plan = {**PLAN, "windows": {"production": {"days": [1, 2, 3, 4, 5], "start": 8 * 60, "end": 16 * 60, "fromClass": "reboot"}}}
        self.assertTrue(logic.in_window(plan, "production", "reboot", NOW))
        self.assertFalse(logic.in_window(plan, "production", "reboot", NOW + 8 * 3600))
        self.assertFalse(logic.in_window(plan, "production", "reboot", NOW + 3 * 86400))  # Saturday
        self.assertTrue(logic.in_window(plan, "production", "switch", NOW + 8 * 3600))
        self.assertTrue(logic.in_window(plan, "staging", "reboot", NOW + 8 * 3600))


class Targets(unittest.TestCase):
    def test_keeps_its_target_mid_roll(self):
        self.assertFalse(logic.newer_target(NEWER, {"target": TARGET}, False))

    def test_takes_a_new_target_once_converged(self):
        self.assertTrue(logic.newer_target(NEWER, {"target": TARGET, "convergedTarget": TARGET}, False))

    def test_only_an_urgent_range_preempts(self):
        self.assertTrue(logic.newer_target(NEWER, {"target": TARGET}, True))

    def staged(self, *entries):
        return {"staged": [dict(commit=c, at=at, **{"class": cls}, **extra) for c, at, cls, extra in entries]}

    def test_a_switch_on_top_of_a_kernel_patch_waits_for_the_kernel_soak(self):
        first = self.staged((TARGET, NOW - 3 * 3600, "reboot", {}), (NEWER, NOW - 2 * 3600, "switch", {}))
        self.assertIsNone(logic.promote_target(first, {}, PLAN, NOW))
        self.assertEqual(logic.promote_target(first, {}, PLAN, NOW + 3 * 3600), NEWER)

    def test_starts_after_what_it_last_converged_on(self):
        first = self.staged((OLD, NOW - 9 * 3600, "reboot", {}), (TARGET, NOW - 2 * 3600, "switch", {}))
        self.assertEqual(logic.promote_target(first, {"convergedTarget": OLD}, PLAN, NOW), TARGET)

    def test_a_change_bigger_than_staging_saw_waits_for_approval(self):
        first = self.staged((TARGET, NOW - 2 * 86400, "k3s-minor", {"needsApproval": True}))
        self.assertIsNone(logic.promote_target(first, {}, PLAN, NOW))
        self.assertEqual(logic.promote_target(first, {"approved": [TARGET]}, PLAN, NOW), TARGET)

    def test_never_takes_a_commit_the_environment_before_halted_on(self):
        first = self.staged((OLD, NOW - 9 * 3600, "switch", {}), (TARGET, NOW - 2 * 3600, "switch", {}))
        self.assertEqual(logic.promote_target({**first, "target": TARGET}, {}, PLAN, NOW), TARGET)
        self.assertEqual(logic.promote_target({**first, "target": TARGET, "halted": {"reason": "health"}}, {}, PLAN, NOW), OLD)
        # An approval of the commit from before doesn't get past it either.
        self.assertEqual(logic.promote_target({**first, "target": TARGET, "halted": {"reason": "health"}}, {"approved": [TARGET]}, PLAN, NOW), OLD)
        # Neither does a newer commit started there since: a halt may be this one's.
        later = {**first, "target": NEWER, "convergedTarget": TARGET}
        self.assertEqual(logic.promote_target(later, {}, PLAN, NOW), TARGET)
        self.assertEqual(logic.promote_target({**later, "halted": {"reason": "health"}}, {}, PLAN, NOW), OLD)

    def test_waits_while_the_environment_before_watches_a_host_that_fails_on_the_commit(self):
        first = {**self.staged((TARGET, NOW - 2 * 3600, "switch", {})), "target": TARGET, "hosts": {"s1": {"target": TARGET, "watchSince": NOW - 60}}}
        self.assertIsNone(logic.promote_target(first, {}, PLAN, NOW))
        first["hosts"]["s1"].pop("watchSince")
        self.assertEqual(logic.promote_target(first, {}, PLAN, NOW), TARGET)

    def test_a_host_failing_on_the_commit_counts_when_a_newer_one_has_started_there(self):
        first = {**self.staged((TARGET, NOW - 2 * 3600, "switch", {})), "target": NEWER, "convergedTarget": TARGET}
        self.assertEqual(logic.promote_target({**first, "hosts": {"s1": {"target": NEWER, "settledAt": NOW}}}, {}, PLAN, NOW), TARGET)
        for failing in ({"hosts": {"s1": {"blockedSince": NOW}}}, {"hosts": {"s1": {"deferred": True}}}, {"regressionSince": NOW}):
            self.assertIsNone(logic.promote_target({**first, **failing}, {}, PLAN, NOW), failing)

    def test_takes_a_commit_the_environment_before_abandoned_only_within_a_later_one_it_converged_on(self):
        first = {**self.staged((TARGET, NOW - 2 * 86400, "switch", {})), "target": TARGET, "abandoned": [TARGET]}
        self.assertIsNone(logic.promote_target(first, {}, PLAN, NOW))
        self.assertIsNone(logic.promote_target(first, {"approved": [TARGET]}, PLAN, NOW))
        fixed = {**first, **self.staged((TARGET, NOW - 2 * 86400, "switch", {}), (NEWER, NOW - 86400, "switch", {})), "target": NEWER}
        self.assertEqual(logic.promote_target(fixed, {}, PLAN, NOW), NEWER)
        # A newer commit replacing one that halted there says as much.
        replaced = {**self.staged((TARGET, NOW - 2 * 86400, "switch", {})), "target": NEWER, "superseded": [TARGET]}
        self.assertIsNone(logic.promote_target(replaced, {}, PLAN, NOW))

    def test_an_urgent_commit_promotes_after_an_hour(self):
        first = self.staged((TARGET, NOW - 3700, "reboot", {"urgent": True}))
        self.assertEqual(logic.promote_target(first, {}, PLAN, NOW), TARGET)

    def test_a_commit_that_changes_no_host_has_no_promote_soak(self):
        # converge stages a commit as none when no host of that environment
        # or a later one changes with it. A later environment that never
        # converged reads the whole history, none commits included, and a
        # plan has no promote soak for none.
        day = 86400
        c = [d * 40 for d in "123456789"]
        history = self.staged(
            (c[0], NOW - 13 * day, "release", {}),
            (c[1], NOW - 12 * day, "switch", {}),
            (c[2], NOW - 12 * day + 3600, "switch", {}),
            (c[3], NOW - 12 * day + 3 * 3600, "none", {}),
            (c[4], NOW - 12 * day + 6 * 3600, "none", {}),
            (c[5], NOW - 11 * day, "reboot", {}),
            (c[6], NOW - 11 * day + 3600, "switch", {}),
            (c[7], NOW - 2 * 3600, "reboot", {}),
        )
        self.assertEqual(logic.promote_target(history, {}, PLAN, NOW), c[6])
        self.assertEqual(logic.promote_target(history, {}, PLAN, NOW + 5 * 3600), c[7])
        # Staged this minute, it's eligible at once, urgent or not.
        for extra in ({}, {"urgent": True}):
            latest = self.staged((c[6], NOW - 3600, "switch", {}), (c[8], NOW, "none", extra))
            self.assertEqual(logic.promote_target(latest, {}, PLAN, NOW), c[8])

    def test_an_environment_that_approves_every_commit_takes_only_an_approved_one(self):
        plan = {**PLAN, "approveEvery": ["production"]}
        first = self.staged((TARGET, NOW - 2 * 86400, "switch", {}), (NEWER, NOW - 86400, "switch", {}))
        self.assertEqual(logic.promote_target(first, {}, PLAN, NOW, "production"), NEWER)
        self.assertIsNone(logic.promote_target(first, {}, plan, NOW, "production"))
        self.assertEqual(logic.promote_target(first, {}, plan, NOW, "staging"), NEWER)
        # The newest approved one, with the commits before it.
        self.assertEqual(logic.promote_target(first, {"approved": [TARGET]}, plan, NOW, "production"), TARGET)
        self.assertEqual(logic.promote_target(first, {"approved": [NEWER]}, plan, NOW, "production"), NEWER)
        # Only once its promote soak is over.
        self.assertIsNone(logic.promote_target(first, {"approved": [NEWER]}, plan, NOW - 86400 + 60, "production"))
        # A commit that changes it more than the one before saw still needs its own.
        bigger = self.staged((TARGET, NOW - 2 * 86400, "k3s-minor", {"needsApproval": True}), (NEWER, NOW - 86400, "switch", {}))
        self.assertIsNone(logic.promote_target(bigger, {"approved": [NEWER]}, plan, NOW, "production"))

    def test_since_when_the_next_commit_has_waited_for_approval(self):
        # From the end of its promote soak, a reboot's 6 hours.
        first = self.staged((TARGET, NOW - 7 * 3600, "reboot", {"needsApproval": True}), (NEWER, NOW - 3600, "switch", {}))
        self.assertEqual(logic.approval_wait(first, {}, PLAN, NOW), NOW - 3600)
        self.assertEqual(logic.approval_wait(first, {}, PLAN, NOW - 3600 - 1), 0)
        # Approved, abandoned, or converged past, nothing waits.
        self.assertEqual(logic.approval_wait(first, {"approved": [TARGET]}, PLAN, NOW), 0)
        self.assertEqual(logic.approval_wait(first, {"abandoned": [TARGET]}, PLAN, NOW), 0)
        self.assertEqual(logic.approval_wait(first, {"convergedTarget": NEWER}, PLAN, NOW), 0)
        # A commit no person has to approve waits for nobody.
        self.assertEqual(logic.approval_wait(self.staged((TARGET, NOW - 7 * 3600, "reboot", {})), {}, PLAN, NOW), 0)
        # An earlier commit still soaking keeps the later one from counting.
        soaking = self.staged((OLD, NOW - 3600, "reboot", {}), (TARGET, NOW - 1800, "switch", {"needsApproval": True}))
        self.assertEqual(logic.approval_wait(soaking, {}, PLAN, NOW), 0)
        # An environment that approves every commit waits on each.
        plan = {**PLAN, "approveEvery": ["production"]}
        every = self.staged((TARGET, NOW - 2 * 3600, "switch", {}))
        self.assertEqual(logic.approval_wait(every, {}, plan, NOW, "production"), NOW - 3600)
        self.assertEqual(logic.approval_wait(every, {}, plan, NOW, "staging"), 0)
        # There, a later approved commit brings the earlier one: nothing waits
        # on a person, neither while it soaks nor after.
        later = self.staged((TARGET, NOW - 2 * 86400, "switch", {}), (NEWER, NOW - 60, "reboot", {}))
        self.assertEqual(logic.approval_wait(later, {"approved": [NEWER]}, plan, NOW, "production"), 0)
        self.assertEqual(logic.approval_wait(later, {"approved": [NEWER]}, plan, NOW + 7 * 3600, "production"), 0)
        # Unless the earlier one needs its own approval, as promote_target holds.
        bigger = self.staged((TARGET, NOW - 2 * 86400, "k3s-minor", {"needsApproval": True}), (NEWER, NOW - 86400, "switch", {}))
        self.assertIsNone(logic.promote_target(bigger, {"approved": [NEWER]}, plan, NOW, "production"))
        self.assertEqual(logic.approval_wait(bigger, {"approved": [NEWER]}, plan, NOW, "production"), NOW - 86400)


class Step(unittest.TestCase):
    def test_classifies_then_checks_provenance_then_advances_the_canary(self):
        s = snapshot(provenance={})
        self.assertEqual((logic.plan_step(s).kind, logic.plan_step(s).host), ("need", "p-small-1"))
        s.classes["p-small-1"] = "reboot"
        self.assertEqual(logic.plan_step(s).data, {"need": "provenance"})
        s.provenance["p-small-1"] = ""
        a = logic.plan_step(s)
        self.assertEqual((a.kind, a.host, a.reason), ("advance", "p-small-1", "reboot"))

    def test_an_unsigned_commit_halts_at_once(self):
        s = snapshot(classes={"p-server": "reboot", "p-small-1": "switch"}, provenance={"p-small-1": "not signed by an allowed key: cccc"})
        a = logic.plan_step(s)
        self.assertEqual((a.kind, a.host), ("halt", "p-small-1"))

    def test_unmigrated_hosts_are_left_alone(self):
        s = snapshot(refs={h: None for h in PROD})
        self.assertEqual(logic.plan_step(s).kind, "done")

    def test_waits_while_a_host_deploys(self):
        s = snapshot(hosts={"p-small-1": moved()}, refs={**{h: OLD for h in PROD}, "p-small-1": TARGET}, nodes=nodes_on(OLD))
        a = logic.plan_step(s)
        self.assertEqual((a.kind, a.data["state"]), ("wait", "deploy"))

    def test_halts_past_the_deploy_budget_and_names_it(self):
        hs = moved(at=NOW - 3600, state="deploy", stateSince=NOW - 21 * 60)
        s = snapshot(hosts={"p-small-1": hs}, refs={**{h: OLD for h in PROD}, "p-small-1": TARGET}, nodes=nodes_on(OLD))
        a = logic.plan_step(s)
        self.assertEqual((a.kind, a.data["state"]), ("halt", "deploy"))

    def test_a_reboot_gets_its_drain_and_boot_budgets_not_the_deploy_one(self):
        # Waiting 30 min on a drain halts (drain budget 20); 30 min in a trial boot doesn't (35).
        draining = nodes_on(OLD, **{"small-1": dict(boot=TARGET, reboot="true", unschedulable=True, reported=NOW, boot_id="boot-0")})
        hs = moved(at=NOW - 3600, state="drain", stateSince=NOW - 30 * 60)
        s = snapshot(hosts={"p-small-1": hs}, refs={**{h: OLD for h in PROD}, "p-small-1": TARGET}, nodes=draining)
        self.assertEqual(logic.plan_step(s).data["state"], "drain")
        self.assertEqual(logic.plan_step(s).kind, "halt")
        booting = nodes_on(OLD, **{"small-1": dict(revision=TARGET, boot_id="boot-1", trial="pending", boot_check="pending")})
        hs = moved(at=NOW - 3600, state="boot", stateSince=NOW - 30 * 60)
        s = snapshot(hosts={"p-small-1": hs}, refs={**{h: OLD for h in PROD}, "p-small-1": TARGET}, nodes=booting)
        a = logic.plan_step(s)
        self.assertEqual((a.kind, a.data["state"]), ("wait", "boot"))

    def test_a_two_hour_readiness_check_gets_two_hours(self):
        syncing = nodes_on(OLD, **{"large-2": dict(revision=TARGET, readiness="pending")})
        hs = moved(at=NOW - 7000, state="ready", stateSince=NOW - 100 * 60, cls="switch")
        refs = {**{h: TARGET for h in ["p-small-1", "p-large-1"]}, "p-large-2": TARGET, "p-server": OLD, "p-precious-1": OLD}
        hosts = {"p-small-1": moved(settled=NOW - 9000), "p-large-1": moved(settled=NOW - 8000), "p-large-2": hs}
        nodes = {**syncing, "p-small-1": node("small-1"), "p-large-1": node("large-1")}
        a = logic.plan_step(snapshot(hosts=hosts, refs=refs, nodes=nodes))
        self.assertEqual((a.kind, a.data.get("state")), ("wait", "ready"))

    def test_a_failed_readiness_check_halts(self):
        nodes = nodes_on(OLD, **{"small-1": dict(revision=TARGET, readiness="failed")})
        s = snapshot(hosts={"p-small-1": moved()}, refs={**{h: OLD for h in PROD}, "p-small-1": TARGET}, nodes=nodes)
        a = logic.plan_step(s)
        self.assertEqual((a.kind, a.data["state"]), ("halt", "ready"))

    def test_a_failing_host_with_its_breaker_open_halts_at_once(self):
        nodes = nodes_on(OLD, **{"small-1": {"revision": TARGET, "health": "failed"}})
        nodes["p-small-1"]["metadata"]["annotations"][logic.ANNOTATION + "rollback-breaker"] = "open"
        s = snapshot(
            hosts={"p-small-1": moved(at=NOW - 60, state="deploy", stateSince=NOW - 60)}, refs={**{h: OLD for h in PROD}, "p-small-1": TARGET}, nodes=nodes
        )
        a = logic.plan_step(s)
        self.assertEqual((a.kind, a.data["state"]), ("halt", "breaker"))

    def test_a_failing_host_with_its_breaker_closed_waits_within_its_budget(self):
        nodes = nodes_on(OLD, **{"small-1": {"revision": TARGET, "health": "failed"}})
        nodes["p-small-1"]["metadata"]["annotations"][logic.ANNOTATION + "rollback-breaker"] = "closed"
        s = snapshot(
            hosts={"p-small-1": moved(at=NOW - 60, state="deploy", stateSince=NOW - 60)}, refs={**{h: OLD for h in PROD}, "p-small-1": TARGET}, nodes=nodes
        )
        a = logic.plan_step(s)
        self.assertEqual((a.kind, a.host, a.data["state"]), ("wait", "p-small-1", "deploy"))

    def test_halts_on_a_rollback(self):
        nodes = nodes_on(OLD, **{"small-1": dict(rollbacks=1)})
        s = snapshot(hosts={"p-small-1": moved()}, refs={**{h: OLD for h in PROD}, "p-small-1": TARGET}, nodes=nodes)
        self.assertEqual(logic.plan_step(s).kind, "halt")

    def test_a_trial_that_reverts_after_its_host_settled_halts_the_roll(self):
        # The next host must not move on stale health while a trial reverts.
        refs = {**{h: OLD for h in PROD}, "p-small-1": TARGET}
        nodes = nodes_on(OLD, **{"small-1": dict(revision=OLD, boot=OLD, boot_id="boot-2", rollbacks=1)})
        s = snapshot(hosts={"p-small-1": moved(settled=NOW - 300)}, refs=refs, nodes=nodes)
        self.assertEqual(logic.plan_step(s).kind, "halt")

    def test_a_settled_host_that_stops_reporting_halts_after_the_grace(self):
        refs = {**{h: OLD for h in PROD}, "p-small-1": TARGET}
        nodes = nodes_on(OLD, **{"small-1": dict(revision=TARGET, info_boot="boot-9")})
        s = snapshot(hosts={"p-small-1": moved(settled=NOW - 300)}, refs=refs, nodes=nodes)
        a = logic.plan_step(s)
        self.assertEqual((a.kind, a.host), ("wait", "p-small-1"))
        s = snapshot(hosts={"p-small-1": moved(settled=NOW - 3000, watchSince=NOW - 11 * 60)}, refs=refs, nodes=nodes)
        self.assertEqual(logic.plan_step(s).kind, "halt")

    def test_settles_then_soaks_longer_after_the_first_canary(self):
        refs = {**{h: OLD for h in PROD}, "p-small-1": TARGET}
        nodes = {**nodes_on(OLD), "p-small-1": node("small-1")}
        s = snapshot(hosts={"p-small-1": moved()}, refs=refs, nodes=nodes)
        self.assertEqual(logic.plan_step(s).kind, "settle")
        s.state["hosts"]["p-small-1"]["settledAt"] = NOW
        s.now = NOW + 3600
        self.assertEqual(logic.plan_step(s).kind, "wait")  # 20 + 240 minutes after a reboot
        s.now = NOW + 261 * 60
        s.classes["p-large-1"] = "reboot"
        self.assertEqual(logic.plan_step(s).kind, "advance")

    def test_urgent_soaks_are_short_but_keep_the_canary(self):
        refs = {**{h: OLD for h in PROD}, "p-small-1": TARGET}
        nodes = {**nodes_on(OLD), "p-small-1": node("small-1")}
        s = snapshot(hosts={"p-small-1": moved(settled=NOW)}, refs=refs, nodes=nodes, urgent=True, classes={"p-server": "reboot", "p-large-1": "reboot"})
        s.now = NOW + 9 * 60
        self.assertEqual(logic.plan_step(s).kind, "wait")
        s.now = NOW + 10 * 60
        self.assertEqual(logic.plan_step(s).kind, "advance")

    def test_group_canaries_soak_the_first_host_and_bake_the_group_once(self):
        plan = {**PLAN, "groupCanaries": True}
        refs = {**{h: OLD for h in PROD}, "p-small-1": TARGET, "p-large-1": TARGET}
        nodes = {**nodes_on(OLD), "p-small-1": node("small-1"), "p-large-1": node("large-1")}
        hosts = {"p-small-1": moved(at=NOW - 90000, settled=NOW - 80000), "p-large-1": moved(at=NOW - 2000, settled=NOW - 600)}
        s = snapshot(plan=plan, hosts=hosts, refs=refs, nodes=nodes, classes={"p-server": "reboot", "p-large-2": "reboot"})
        self.assertEqual(logic.plan_step(s).kind, "wait")  # the group's first host soaks 20 min
        s.now = NOW + 15 * 60
        self.assertEqual((logic.plan_step(s).kind, logic.plan_step(s).host), ("advance", "p-large-2"))
        # The group's second host settles: no soak of its own, but the group bakes before the server.
        s.refs["p-large-2"] = TARGET
        s.state["hosts"]["p-large-2"] = moved(at=NOW, settled=NOW + 16 * 60)
        s.nodes["p-large-2"] = logic.NodeView("large-2", node("large-2", reported=NOW + 15 * 60))
        s.now = NOW + 17 * 60
        a = logic.plan_step(s)
        self.assertEqual(a.kind, "wait")
        self.assertIn("baking", a.reason)

    def test_without_group_canaries_every_host_soaks(self):
        # The last to settle is the group's second host, which with group
        # canaries wouldn't soak but bake.
        refs = {**{h: OLD for h in PROD}, "p-small-1": TARGET, "p-large-1": TARGET, "p-large-2": TARGET}
        nodes = {**nodes_on(OLD), "p-small-1": node("small-1"), "p-large-1": node("large-1"), "p-large-2": node("large-2")}
        hosts = {
            "p-small-1": moved(at=NOW - 90000, settled=NOW - 80000),
            "p-large-1": moved(at=NOW - 4000, settled=NOW - 3000),
            "p-large-2": moved(at=NOW - 2000, settled=NOW - 600),
        }
        a = logic.plan_step(snapshot(hosts=hosts, refs=refs, nodes=nodes))
        self.assertEqual((a.kind, a.host), ("wait", "p-large-2"))
        self.assertIn("soaking", a.reason)
        # A soak ends by itself: nothing blocks the roll.
        self.assertEqual(a.data, {})

    def test_a_host_after_the_canary_that_a_pdb_or_its_readiness_blocks_is_deferred(self):
        refs = {**{h: OLD for h in PROD}, "p-small-1": TARGET}
        hosts = {"p-small-1": moved(at=NOW - 90000, settled=NOW - 80000)}
        pdbs = [pdb("geth", "mainnet", {"matchLabels": {"app": "geth"}}, 0)]
        for over in (
            dict(nodes={**nodes_on(OLD), "p-small-1": node("small-1")}, pods=[pod("geth-0", "large-1", labels={"app": "geth"})], pdbs=pdbs),
            dict(nodes={**nodes_on(OLD, **{"large-1": dict(readiness="pending")}), "p-small-1": node("small-1")}),
        ):
            a = logic.plan_step(snapshot(hosts=hosts, refs=refs, classes={"p-server": "reboot", "p-large-1": "reboot"}, **over))
            self.assertEqual((a.kind, a.host), ("defer", "p-large-1"))

    def test_a_canary_waits_for_whatever_blocks_it(self):
        # Deferred, it would give its place, and production's longer soak
        # after its first canary, to a host that isn't one.
        geth = pod("geth-0", "small-1", labels={"app": "geth"}, owner=("StatefulSet", "geth"))
        for why, over in (
            ("mainnet/geth allows 0, node has 1", dict(pods=[geth], pdbs=[pdb("geth", "mainnet", {"matchLabels": {"app": "geth"}}, 0)])),
            ("not ready: execution-synced", dict(nodes=nodes_on(OLD, **{"small-1": dict(readiness="pending")}))),
            ("not ready: mainnet/StatefulSet/geth", dict(pods=[geth], statefulsets=[sts("geth", ready=0)])),
        ):
            a = logic.plan_step(snapshot(classes={"p-server": "reboot", "p-small-1": "reboot"}, **over))
            self.assertEqual((a.kind, a.host), ("wait", "p-small-1"), why)
            self.assertIn(why, a.reason)
            self.assertEqual(a.data, {"blocked": True}, why)

    def test_a_switch_ignores_pdbs(self):
        pods = [pod("geth-0", "small-1", labels={"app": "geth"})]
        s = snapshot(classes={"p-server": "reboot", "p-small-1": "switch"}, pods=pods, pdbs=[pdb("geth", "mainnet", {"matchLabels": {"app": "geth"}}, 0)])
        self.assertEqual(logic.plan_step(s).kind, "advance")

    def test_the_server_is_classified_before_anything_else(self):
        s = snapshot(classes={})
        self.assertEqual((logic.plan_step(s).kind, logic.plan_step(s).host), ("need", "p-server"))

    def test_k3s_minor_starts_on_the_server(self):
        a = logic.plan_step(snapshot(classes={"p-server": "k3s-minor"}))
        self.assertEqual((a.kind, a.host, a.reason), ("advance", "p-server", "k3s-minor"))

    def test_a_mixed_k3s_minor_halts(self):
        s = snapshot(classes={"p-server": "k3s-minor"}, mixed={"p-server": ["kernel"]})
        self.assertEqual(logic.plan_step(s).kind, "halt")

    def test_the_hold_waits(self):
        a = logic.plan_step(snapshot(held=True))
        self.assertEqual((a.kind, a.data), ("wait", {"held": True}))

    def test_a_testing_branch_halts(self):
        self.assertEqual(logic.plan_step(snapshot(testing=["testing-p-small-1"])).kind, "halt")

    def test_an_unchanged_system_is_skipped(self):
        s = snapshot(classes={"p-server": "reboot", "p-small-1": "none"})
        self.assertEqual(logic.plan_step(s).kind, "skip")

    def test_a_recorded_move_that_did_not_push_is_pushed(self):
        s = snapshot(hosts={"p-small-1": moved()})
        self.assertEqual((logic.plan_step(s).kind, logic.plan_step(s).host), ("push", "p-small-1"))

    def adopt_all(self, s):
        """Records each host plan_step finds moved outside the promoter as
        promote.py does; returns which were settled, and the next action."""
        adopted = {}
        while (a := logic.plan_step(s)).kind == "adopt":
            settled = adopted[a.host] = a.data["settled"]
            hs = moved(at=NOW, settled=NOW if settled else None, boot_id="boot-1", intent=False, branch=a.data["branch"], outside=True)
            s.state["hosts"][a.host] = hs if settled else {**hs, "state": "deploy", "stateSince": NOW}
        return adopted, a

    def test_a_host_a_person_moved_to_the_target_counts_only_once_it_runs_it(self):
        # Every branch pushed to the target by hand; large-1 hasn't taken it.
        # The reports are from before the run, as the reporter writes every 10 minutes.
        refs = {h: TARGET for h in PROD}
        nodes = {**{h: node(PLAN["hosts"][h]["node"], reported=NOW - 300) for h in PROD}, "p-large-1": node("large-1", revision=OLD, reported=NOW - 300)}
        s = snapshot(refs=refs, nodes=nodes)
        adopted, a = self.adopt_all(s)
        self.assertEqual(adopted, {h: h != "p-large-1" for h in PROD})
        # The hosts already settled stay settled on the same reports.
        self.assertEqual((a.kind, a.host, a.data.get("state")), ("wait", "p-large-1", "deploy"))
        self.assertIn(f"runs {OLD[:12]}", a.reason)
        # Once it reports the target, it settles, and only then does the environment converge.
        s.now = NOW + 60
        s.nodes["p-large-1"] = logic.NodeView("large-1", node("large-1", reported=s.now))
        self.assertEqual((logic.plan_step(s).kind, logic.plan_step(s).host), ("settle", "p-large-1"))
        s.state["hosts"]["p-large-1"]["settledAt"] = s.now
        self.assertEqual(logic.plan_step(s).kind, "converge")

    def test_a_report_from_before_the_move_counts_only_for_a_host_a_person_moved(self):
        refs = {**{h: OLD for h in PROD}, "p-small-1": TARGET}
        nodes = {**nodes_on(OLD), "p-small-1": node("small-1", reported=NOW - 900)}
        for hs, kind in ((moved(at=NOW - 600, boot_id="boot-1"), "wait"), (moved(at=NOW - 600, boot_id="boot-1", outside=True), "settle")):
            a = logic.plan_step(snapshot(hosts={"p-small-1": hs}, refs=refs, nodes=nodes))
            self.assertEqual((a.kind, a.host), (kind, "p-small-1"), hs)
        self.assertEqual(a.reason, "back on its branch's commit")

    def test_a_branch_a_person_pushed_past_the_target_is_watched_on_its_own_commit(self):
        # The canary's branch is past the target, the rest behind it.
        refs = {**{h: OLD for h in PROD}, "p-small-1": NEWER}
        nodes = {**nodes_on(OLD), "p-small-1": node("small-1", revision=NEWER, reported=NOW - 300)}
        s = snapshot(refs=refs, nodes=nodes, past={"p-small-1"}, classes={"p-server": "reboot", "p-large-1": "reboot"})
        adopted, a = self.adopt_all(s)
        self.assertEqual(adopted, {"p-small-1": True})
        # It isn't moved back, and the next host waits out the first canary's
        # soak, as a reboot (20 + 240 minutes), from when it was found.
        self.assertEqual((a.kind, a.host), ("wait", "p-small-1"))
        self.assertIn("soaking until", a.reason)
        s.now = NOW + 261 * 60
        self.assertEqual((logic.plan_step(s).kind, logic.plan_step(s).host), ("advance", "p-large-1"))

    def test_a_recorded_move_whose_branch_a_person_moved_since_is_not_pushed_again(self):
        # Pushed past the target, before or after the host settled: adopted on its branch's commit.
        for hs in (moved(), moved(settled=NOW - 300)):
            s = snapshot(hosts={"p-small-1": hs}, refs={**{h: OLD for h in PROD}, "p-small-1": NEWER}, past={"p-small-1"})
            a = logic.plan_step(s)
            self.assertEqual((a.kind, a.host, a.data["branch"]), ("adopt", "p-small-1", NEWER))
        # Anywhere the target isn't a fast-forward of: a halt, not a push git refuses.
        s = snapshot(hosts={"p-small-1": moved()}, refs={**{h: OLD for h in PROD}, "p-small-1": NEWER}, provenance={})
        self.assertEqual(logic.plan_step(s).data, {"need": "provenance"})
        s.provenance["p-small-1"] = f"{TARGET[:12]} isn't a fast-forward of {NEWER[:12]}"
        a = logic.plan_step(s)
        self.assertEqual((a.kind, a.host, a.data), ("halt", "p-small-1", {"state": "provenance"}))

    def test_an_unreachable_cluster_api_holds_the_host_in_flight_to_the_budget_of_its_last_state(self):
        refs = {**{h: OLD for h in PROD}, "p-small-1": TARGET}

        def step(state, minutes):
            hs = moved(at=NOW - 3 * 3600, state=state, stateSince=NOW - minutes * 60)
            return logic.plan_step(snapshot(hosts={"p-small-1": hs}, refs=refs, nodes={}, unreachable=True))

        # 30 minutes into kured's lock (125) or a trial boot (35): not back yet.
        for state in ("lock", "boot"):
            a = step(state, 30)
            self.assertEqual((a.kind, a.host, a.data), ("wait", "p-small-1", {"state": state, "stateSince": NOW - 30 * 60}))
            self.assertEqual(a.reason, f"{state}: the cluster API doesn't answer")
        # 30 minutes into a drain (20): past its budget.
        a = step("drain", 30)
        self.assertEqual((a.kind, a.host, a.data), ("halt", "p-small-1", {"state": "drain"}))
        self.assertEqual(a.reason, "past its drain budget: the cluster API doesn't answer")

    def test_an_unreachable_cluster_api_with_no_host_in_flight_decides_nothing(self):
        refs = {**{h: OLD for h in PROD}, "p-small-1": TARGET}
        s = snapshot(hosts={"p-small-1": moved(settled=NOW - 300)}, refs=refs, nodes={}, unreachable=True)
        self.assertEqual(logic.plan_step(s).kind, "fail")
        self.assertEqual(logic.plan_step(snapshot(nodes={}, unreachable=True)).kind, "fail")
        # What needs no cluster still happens: a recorded move is pushed, a halt stays.
        self.assertEqual(logic.plan_step(snapshot(hosts={"p-small-1": moved()}, nodes={}, unreachable=True)).kind, "push")
        self.assertEqual(logic.plan_step(snapshot(nodes={}, unreachable=True, state={"halted": {"reason": "x", "host": "p-small-1"}})).kind, "halt")

    def test_halted_stays_halted(self):
        self.assertEqual(logic.plan_step(snapshot(state={"halted": {"reason": "x", "host": "p-small-1"}})).kind, "halt")

    def test_converges_when_every_host_runs_the_target(self):
        refs = {h: TARGET for h in PROD}
        nodes = {h: node(PLAN["hosts"][h]["node"]) for h in PROD}
        hosts = {h: moved(settled=NOW - 3600 * 30) for h in PROD}
        self.assertEqual(logic.plan_step(snapshot(refs=refs, nodes=nodes, hosts=hosts)).kind, "converge")

    def test_the_revert_lane_skips_readiness_and_regressions_but_keeps_pdbs(self):
        nodes = nodes_on(OLD, **{"small-1": dict(readiness="failed", ready=False)})
        s = snapshot(classes={"p-server": "reboot", "p-small-1": "switch"}, nodes=nodes, lane={"p-small-1"}, statefulsets=[sts("geth", ready=0)])
        self.assertEqual(logic.plan_step(s).kind, "advance")
        pods = [pod("geth-0", "small-1", labels={"app": "geth"})]
        s = snapshot(
            classes={"p-server": "reboot", "p-small-1": "reboot"},
            nodes=nodes,
            lane={"p-small-1"},
            pods=pods,
            pdbs=[pdb("g", "mainnet", {"matchLabels": {"app": "geth"}}, 0)],
        )
        a = logic.plan_step(s)
        self.assertEqual((a.kind, a.host), ("wait", "p-small-1"))
        self.assertIn("mainnet/g allows 0", a.reason)

    def servers(self, down=(), rebooting=(), cls="reboot", canary=False, **over):
        """A snapshot of three control-plane nodes, some down or rebooting."""
        plan = copy.deepcopy(PLAN)
        names = ["p-a", "p-b", "p-c"]
        plan["environments"]["production"]["waves"] = [{"name": "canary" if canary else "server", "hosts": names}]
        plan["hosts"].update({h: host("production", "server", h[2:]) for h in names})
        nodes = {}
        for h in names:
            labels = {logic.CONTROL_PLANE_LABEL: ""} | (dict([logic.REBOOTING_LABEL]) if h in rebooting else {})
            nodes[h] = node(h[2:], revision=OLD, ready=h not in down, labels=labels)
        fields = dict(plan=plan, nodes=nodes, refs={h: OLD for h in names}, classes={h: cls for h in names}, provenance={h: "" for h in names})
        return snapshot(**{**fields, **over})

    def test_no_control_plane_node_reboots_while_another_is_down(self):
        self.assertEqual(logic.plan_step(self.servers()).kind, "advance")
        # Not even one that was down when the roll started, which is no regression.
        base = {"baseline": {"unready": [], "notReadyNodes": ["c"]}}
        for down in ({"down": {"p-c"}, "state": base}, {"rebooting": {"p-c"}}):
            a = logic.plan_step(self.servers(**down))
            self.assertEqual((a.kind, a.host), ("defer", "p-a"))
            self.assertIn("control-plane node c", a.reason)
        # A change that needs no reboot goes on.
        self.assertEqual(logic.plan_step(self.servers(down={"p-c"}, state=base, cls="switch")).kind, "advance")

    def test_of_the_hosts_on_a_bad_commit_the_control_plane_node_that_is_down_moves_first(self):
        for canary in (False, True):
            s = self.servers(down={"p-b"}, canary=canary, lane={"p-a", "p-b"})
            steps = [logic.plan_step(s)]
            while steps[-1].kind == "defer":
                s.state["hosts"][steps[-1].host] = {"target": TARGET, "deferred": True}
                steps.append(logic.plan_step(s))
            self.assertEqual([(a.kind, a.host) for a in steps], [("defer", "p-a"), ("advance", "p-b")])
        # The one that is up waits until the other is back.
        up = self.servers(down={"p-b"}, lane={"p-a"}, refs={"p-a": OLD, "p-b": TARGET, "p-c": OLD})
        up.state["hosts"] = {"p-b": moved(settled=NOW - 3600), "p-a": {"target": TARGET, "deferred": True}}
        self.assertEqual(logic.plan_step(up).kind, "wait")

    def test_while_the_roll_waits_no_host_moves_and_one_in_flight_stays_watched(self):
        self.assertEqual(logic.plan_step(snapshot(classes={"p-server": "reboot", "p-small-1": "reboot"})).kind, "advance")
        a = logic.plan_step(snapshot(classes={"p-server": "reboot", "p-small-1": "reboot"}, waits="staging halted"))
        self.assertEqual((a.kind, a.host, a.reason), ("wait", None, "staging halted"))
        refs = {**{h: OLD for h in PROD}, "p-small-1": TARGET}
        flying = dict(
            hosts={"p-small-1": moved(at=NOW - 3 * 3600, state="boot", stateSince=NOW - 2 * 3600)},
            refs=refs,
            nodes=nodes_on(OLD, **{"small-1": dict(ready=False)}),
            waits="staging halted",
        )
        self.assertEqual((logic.plan_step(snapshot(**flying)).kind, logic.plan_step(snapshot(**flying)).host), ("halt", "p-small-1"))

    def test_a_regression_waits_then_halts(self):
        s = snapshot(classes={"p-server": "reboot", "p-small-1": "switch"}, statefulsets=[sts("geth", ready=0)])
        a = logic.plan_step(s)
        self.assertEqual((a.kind, a.data["regressionSince"]), ("wait", NOW))
        s = snapshot(classes={"p-server": "reboot", "p-small-1": "switch"}, statefulsets=[sts("geth", ready=0)], state={"regressionSince": NOW - 31 * 60})
        self.assertEqual(logic.plan_step(s).kind, "halt")

    def test_a_host_moves_only_on_a_recent_report_without_gated_alarms(self):
        plan = {**PLAN, "alarms": ["smart", "raid-degraded", "disk-full"]}
        classes = {"p-server": "reboot", "p-small-1": "switch"}

        def step(**small):
            return logic.plan_step(snapshot(plan=plan, classes=classes, nodes=nodes_on(OLD, **{"small-1": small})))

        self.assertEqual((step().kind, step().host), ("advance", "p-small-1"))
        # Kinds not gated on don't matter, and without the gate nothing does.
        self.assertEqual(step(alarms="failed-unit:broken.service,drift:etc_modified_files,kernel:stale").kind, "advance")
        self.assertEqual(logic.plan_step(snapshot(classes=classes, nodes=nodes_on(OLD, **{"small-1": dict(alarms="disk-full:/")}))).kind, "advance")
        for small, why in (
            (dict(alarms="drift:unexpected_listeners,smart:sda,disk-full:/nix"), "alarms: smart:sda, disk-full:/nix"),
            (dict(alarms="smart:stale"), "alarms: smart:stale"),
            (dict(alarms="disk-full:check-failed"), "alarms: disk-full:check-failed"),
            (dict(alarms=None), "alarms: not reported"),
            (dict(reported=NOW - 16 * 60), "alarms: report 16 min old"),
            (dict(reported=NOW + 60 * 60), "alarms: report dated 60 min in the future"),
            (dict(info_boot="boot-2"), "alarms: no trusted report"),
        ):
            a = step(**small)
            # The canary waits for its alarms rather than give its place to the next host.
            self.assertEqual((a.kind, a.host), ("wait", "p-small-1"), small)
            self.assertIn(why, a.reason, small)
            self.assertNotIn("drift", a.reason, small)
        # A report from 14 minutes ago, or 2 minutes ahead, still counts.
        self.assertEqual(step(reported=NOW - 14 * 60).kind, "advance")
        self.assertEqual(step(reported=NOW + 2 * 60).kind, "advance")

    def test_a_host_after_the_canary_defers_on_alarms(self):
        plan = {**PLAN, "alarms": ["smart"]}
        refs = {**{h: OLD for h in PROD}, "p-small-1": TARGET}
        nodes = {**nodes_on(OLD, **{"large-1": dict(alarms="smart:sda")}), "p-small-1": node("small-1")}
        hosts = {"p-small-1": moved(at=NOW - 90000, settled=NOW - 80000)}
        a = logic.plan_step(snapshot(plan=plan, hosts=hosts, refs=refs, nodes=nodes, classes={"p-server": "reboot", "p-large-1": "switch"}))
        self.assertEqual((a.kind, a.host), ("defer", "p-large-1"))

    def test_without_any_alarms_report_the_wait_says_how_to_turn_the_gate_on(self):
        plan = {**PLAN, "alarms": ["smart"]}
        classes = {"p-server": "reboot", "p-small-1": "switch"}
        none = {n: dict(alarms=None) for n in ("small-1", "large-1", "large-2", "server", "precious-1")}
        a = logic.plan_step(snapshot(plan=plan, classes=classes, nodes=nodes_on(OLD, **none)))
        self.assertIn("by any host of production", a.reason)
        # One host that reports them shows the reporter is out there.
        a = logic.plan_step(snapshot(plan=plan, classes=classes, nodes=nodes_on(OLD, **{**none, "server": {}})))
        self.assertEqual(a.reason, "alarms: not reported")

    def test_the_revert_lane_skips_alarms(self):
        plan = {**PLAN, "alarms": ["failed-unit"]}
        nodes = nodes_on(OLD, **{"small-1": dict(alarms="failed-unit:broken.service")})
        s = snapshot(plan=plan, classes={"p-server": "reboot", "p-small-1": "switch"}, nodes=nodes, lane={"p-small-1"})
        self.assertEqual(logic.plan_step(s).kind, "advance")

    def test_a_moved_host_settles_only_without_gated_alarms(self):
        plan = {**PLAN, "alarms": ["smart"]}
        refs = {**{h: OLD for h in PROD}, "p-small-1": TARGET}

        def step(alarms, settled=None, lane=frozenset(), **extra):
            nodes = {**nodes_on(OLD), "p-small-1": node("small-1", alarms=alarms)}
            return logic.plan_step(snapshot(plan=plan, hosts={"p-small-1": moved(settled=settled, **extra)}, refs=refs, nodes=nodes, lane=set(lane)))

        self.assertEqual(step("failed-unit:x.service").kind, "settle")
        a = step("smart:sda")
        self.assertEqual((a.kind, a.data.get("state")), ("wait", "ready"))
        self.assertIn("alarms: smart:sda", a.reason)
        # A revert moves a host whatever it reports, and settles it the same way.
        self.assertEqual(step("smart:sda", lane={"p-small-1"}).kind, "settle")
        # Once settled, an alarm it reports later halts the roll after the grace.
        a = step("smart:sda", settled=NOW - 300)
        self.assertEqual(a.kind, "wait")
        self.assertIn("watching", a.reason)
        self.assertEqual(step("smart:sda", settled=NOW - 3000, watchSince=NOW - 11 * 60).kind, "halt")

    def test_a_reboot_outside_the_promotion_window_waits(self):
        plan = {**PLAN, "windows": {"production": {"days": [1, 2, 3, 4, 5], "start": 0, "end": 8 * 60, "fromClass": "reboot"}}}
        self.assertEqual(logic.plan_step(snapshot(plan=plan, classes={"p-server": "reboot", "p-small-1": "reboot"})).kind, "wait")
        self.assertEqual(logic.plan_step(snapshot(plan=plan, classes={"p-server": "reboot", "p-small-1": "switch"})).kind, "advance")


WIDE = ["p-wide-1", "p-wide-2", "p-wide-3", "p-wide-4"]
BATCHED = copy.deepcopy(PLAN)
BATCHED.update({"groupCanaries": True, "batch": {"switch": 2}})
BATCHED["environments"]["production"]["waves"].insert(1, {"name": "wide", "hosts": WIDE})
BATCHED["hosts"].update({h: host("production", "wide", h[2:]) for h in WIDE})
BATCHED_HOSTS = [h for w in BATCHED["environments"]["production"]["waves"] for h in w["hosts"]]


class Batches(unittest.TestCase):
    """A wave's hosts moving together, for a class the plan batches."""

    def snap(self, flying, classes, settled=("p-small-1", "p-wide-1"), plan=BATCHED, pods=(), pdbs=(), **over):
        """The `settled` hosts settled on the target an hour ago (the canary
        and the wide wave's first host, which soaked); each `flying` host
        moved a minute ago and still runs OLD; every other host is on OLD.
        `over` maps a host to its Node's node() kwargs or its record's."""
        refs, hosts = {h: OLD for h in BATCHED_HOSTS}, {}
        for h in settled:
            refs[h], hosts[h] = TARGET, moved(at=NOW - 7200, settled=NOW - 3600, cls="switch")
        for h in flying:
            refs[h] = TARGET
            hosts[h] = {**moved(at=NOW - 60, cls="switch", state="deploy", stateSince=NOW - 60), **over.pop(h, {})}
        nodes = {h: node(plan["hosts"][h]["node"], revision=TARGET if h in settled else OLD, **over.get(h, {})) for h in BATCHED_HOSTS}
        return snapshot(
            plan=plan, nodes=nodes, refs=refs, hosts=hosts, pods=list(pods), pdbs=list(pdbs),
            classes={"p-server": "reboot", **classes}, provenance={h: "" for h in BATCHED_HOSTS},
        )  # fmt: skip

    def test_hosts_of_a_wave_join_up_to_the_batch_and_wait_together(self):
        classes = {h: "switch" for h in WIDE + ["p-large-1"]}
        a = logic.plan_step(self.snap(["p-wide-2"], classes))
        self.assertEqual((a.kind, a.host, a.reason), ("advance", "p-wide-3", "switch"))
        # Two in flight fill a batch of two: p-wide-4 waits, and so does every
        # in-flight host's budget clock, not just the first's.
        a = logic.plan_step(self.snap(["p-wide-2", "p-wide-3"], classes))
        self.assertEqual((a.kind, a.host), ("wait", "p-wide-2"))
        self.assertEqual(a.data["flight"]["p-wide-3"], {"state": "deploy", "stateSince": NOW - 60})
        # The last of a wave doesn't pull the next wave's first host in.
        a = logic.plan_step(self.snap(["p-wide-4"], classes, settled=("p-small-1", "p-wide-1", "p-wide-2", "p-wide-3")))
        self.assertEqual((a.kind, a.host), ("wait", "p-wide-4"))

    def test_the_first_host_of_a_wave_moves_alone(self):
        a = logic.plan_step(self.snap(["p-wide-1"], {h: "switch" for h in WIDE}, settled=("p-small-1",)))
        self.assertEqual((a.kind, a.host), ("wait", "p-wide-1"))

    def test_what_keeps_a_host_out_of_a_batch(self):
        cache = pod("cache-1", "wide-3", ns="apps", owner=("StatefulSet", "cache"))
        proxies = [pod(f"proxy-{n}", n, ns="net", labels={"app": "proxy"}, owner=None) for n in ("wide-2", "wide-3")]
        proxy_pdb = pdb("proxy", "net", {"matchLabels": {"app": "proxy"}}, 1)
        for why, over in (
            ("its class's batch is one", dict(classes={"p-wide-3": "k3s-restart"})),
            ("a reboot moves alone, whatever the plan says", dict(classes={"p-wide-3": "reboot"}, plan={**BATCHED, "batch": {"switch": 2, "reboot": 4}})),
            ("a workload of a host in flight", dict(pods=[cache], **{"p-wide-2": {"workloads": ["apps/StatefulSet/cache"]}})),
            ("a PodDisruptionBudget of a host in flight", dict(pods=proxies, pdbs=[proxy_pdb])),
            ("not ready, so not deferred either", {"p-wide-3": {"readiness": "pending"}}),
        ):
            classes = {h: "switch" for h in WIDE}
            classes.update(over.pop("classes", {}))
            a = logic.plan_step(self.snap(["p-wide-2"], classes, **over))
            self.assertEqual((a.kind, a.host), ("wait", "p-wide-2"), why)
        # Another workload joins.
        a = logic.plan_step(self.snap(["p-wide-2"], {h: "switch" for h in WIDE}, pods=[cache], **{"p-wide-2": {"workloads": ["apps/StatefulSet/other"]}}))
        self.assertEqual((a.kind, a.host), ("advance", "p-wide-3"))

    def test_no_host_joins_while_one_in_flight_fails_its_health_checks(self):
        def step(**report):
            s = self.snap(["p-wide-2"], {h: "switch" for h in WIDE})
            name = BATCHED["hosts"]["p-wide-2"]["node"]
            s.nodes["p-wide-2"] = logic.NodeView(name, node(name, health="failed", **report))
            return logic.plan_step(s)

        a = step(revision=TARGET)
        self.assertEqual((a.kind, a.host), ("wait", "p-wide-2"))
        # A failure it reported before it moved is the old system's.
        a = step(revision=OLD, reported=NOW - 120)
        self.assertEqual((a.kind, a.host), ("advance", "p-wide-3"))

    def test_no_host_is_classified_when_none_could_join(self):
        # A full batch, or a reboot in flight: the run waits instead of
        # classifying the next host, which takes minutes.
        a = logic.plan_step(self.snap(["p-wide-2", "p-wide-3"], {"p-wide-2": "switch", "p-wide-3": "switch"}))
        self.assertEqual((a.kind, a.host), ("wait", "p-wide-2"))
        a = logic.plan_step(self.snap(["p-wide-2"], {"p-wide-2": "reboot"}, **{"p-wide-2": {"class": "reboot"}}))
        self.assertEqual((a.kind, a.host), ("wait", "p-wide-2"))

    def test_a_host_in_flight_past_its_budget_halts_behind_one_that_isnt(self):
        a = logic.plan_step(self.snap(["p-wide-2", "p-wide-3"], {}, **{"p-wide-3": {"stateSince": NOW - 21 * 60}}))
        self.assertEqual((a.kind, a.host, a.data["state"]), ("halt", "p-wide-3", "deploy"))


class GeneratedPlan(unittest.TestCase):
    """The plan nixos-modules' lib.rolloutPlan generates (the rollout-plan
    check passes its JSON in PLAN_JSON) has every key the promoter reads."""

    def setUp(self):
        path = os.environ.get("PLAN_JSON")
        if not path:
            self.skipTest("PLAN_JSON isn't set")
        with open(path) as f:
            self.plan = json.load(f)

    def test_the_promoter_can_step_through_it(self):
        plan = self.plan
        self.assertGreater(plan["budgets"]["repost"], 0)
        for env in plan["environmentOrder"]:
            for cls in logic.class_names(plan):
                logic.promote_target({"staged": [{"commit": TARGET, "at": 0, "class": cls}]}, {}, plan, NOW, env)
            hosts = [h for w in logic.waves_of(plan, env) for h in w["hosts"]]
            for cls in logic.class_names(plan)[1:]:
                logic.soak_minutes(plan, env, logic.waves_of(plan, env), hosts[0], cls, False)
                self.assertIn(cls, plan["promote"])
            for h in hosts:
                for state in ("deploy", "lock", "drain", "boot", "ready"):
                    logic.budget_minutes(plan, h, state)
            nodes = {h: logic.NodeView(f"n-{h}", node(f"n-{h}", revision=OLD)) for h in hosts}
            s = logic.Snapshot(
                env=env, plan=plan, target=TARGET, state={"target": TARGET, "hosts": {}}, now=NOW,
                refs={h: OLD for h in hosts}, nodes=nodes, cluster=logic.Cluster(nodes={}),
                classes={h: "reboot" for h in hosts}, provenance={h: "" for h in hosts},
            )  # fmt: skip
            a = logic.plan_step(s)
            self.assertEqual((a.kind, a.host), ("advance", logic.waves_of(plan, env)[0]["hosts"][0]))


if __name__ == "__main__":
    unittest.main()
