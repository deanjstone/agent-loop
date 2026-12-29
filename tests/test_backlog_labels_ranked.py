"""queue --takeable --ranked (example_conf#1057): the AFK picker's order as a pure function.

`rank_rows(rows, rules)` takes plain row dicts and a rules object and returns the
rows in pick order with rank, group, map_rank and lane. No gh, no clock, no files,
so loop-state or the ops hub can adopt it unchanged. Runs under pytest or
`python3 -m unittest tests.test_backlog_labels_ranked` (CI runs it through bats).
"""
import importlib.util
import json
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest import mock

SCRIPT = Path(__file__).resolve().parent.parent / "hooks" / "backlog-labels.py"
spec = importlib.util.spec_from_file_location("backlog_labels", SCRIPT)
bl = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bl)

RULES = {
    "order_groups": ["bug", "exhosta", "map_child", "rest"],
    "map_order": ["deanjstone/frontend#136", "deanjstone/example_conf#1048",
                  "deanjstone/example_conf#1005"],
    "repo_holds": ["deanjstone/budget"],
    "take_next": [],
}


def row(repo, number, wave="W1", created="2026-10-01T00:00:00Z", labels=(), title=None,
        parent_ref="", parent_is_map=False, is_bug=False):
    return {
        "repo": repo, "number": number, "title": title or "issue {}".format(number),
        "wave": wave, "created_at": created, "labels": list(labels),
        "parent_ref": parent_ref, "parent_is_map": parent_is_map, "is_bug": is_bug,
    }


def refs(ranked):
    return [bl.short_ref(r) for r in ranked]


class RankRows(unittest.TestCase):
    def test_bug_ahead_of_exhosta(self):
        ranked = bl.rank_rows([
            row("deanjstone/exhosta", 1),
            row("deanjstone/argus", 2, is_bug=True, created="2026-10-09T00:00:00Z"),
        ], RULES)
        self.assertEqual(refs(ranked), ["argus#2", "exhosta#1"])
        self.assertEqual([r["group"] for r in ranked], ["bug", "exhosta"])

    def test_exhosta_ahead_of_a_map_child(self):
        ranked = bl.rank_rows([
            row("deanjstone/argus", 2, parent_ref="deanjstone/frontend#136", parent_is_map=True,
                created="2026-09-01T00:00:00Z"),
            row("deanjstone/exhosta", 1, created="2026-10-09T00:00:00Z"),
        ], RULES)
        self.assertEqual(refs(ranked), ["exhosta#1", "argus#2"])
        self.assertEqual([r["group"] for r in ranked], ["exhosta", "map_child"])

    def test_map_child_ahead_of_the_rest(self):
        ranked = bl.rank_rows([
            row("deanjstone/argus", 1, created="2026-08-01T00:00:00Z"),
            row("deanjstone/argus", 2, parent_ref="deanjstone/example_conf#1005", parent_is_map=True,
                created="2026-10-01T00:00:00Z"),
        ], RULES)
        self.assertEqual(refs(ranked), ["argus#2", "argus#1"])
        self.assertEqual([r["group"] for r in ranked], ["map_child", "rest"])

    def test_map_children_in_map_order_then_unlisted_maps_last(self):
        ranked = bl.rank_rows([
            row("deanjstone/argus", 5, parent_ref="deanjstone/other#9", parent_is_map=True,
                created="2026-01-01T00:00:00Z"),
            row("deanjstone/argus", 4, parent_ref="deanjstone/example_conf#1005", parent_is_map=True,
                created="2026-01-02T00:00:00Z"),
            row("deanjstone/argus", 3, parent_ref="deanjstone/example_conf#1048", parent_is_map=True,
                created="2026-01-03T00:00:00Z"),
            row("deanjstone/frontend", 2, parent_ref="deanjstone/frontend#136", parent_is_map=True,
                created="2026-01-04T00:00:00Z"),
        ], RULES)
        self.assertEqual(refs(ranked), ["frontend#2", "argus#3", "argus#4", "argus#5"])
        self.assertEqual([r["map_rank"] for r in ranked], [0, 1, 2, 3])

    def test_a_parent_that_is_not_a_map_is_not_a_map_child(self):
        ranked = bl.rank_rows([
            row("deanjstone/argus", 1, parent_ref="deanjstone/argus#50", parent_is_map=False),
        ], RULES)
        self.assertEqual(ranked[0]["group"], "rest")
        self.assertIsNone(ranked[0]["map_rank"])

    def test_a_bug_keeps_group_one_whatever_its_map(self):
        ranked = bl.rank_rows([
            row("deanjstone/argus", 1, parent_ref="deanjstone/frontend#136", parent_is_map=True,
                created="2026-01-01T00:00:00Z"),
            row("deanjstone/argus", 2, parent_ref="deanjstone/other#9", parent_is_map=True, is_bug=True,
                created="2026-02-01T00:00:00Z"),
        ], RULES)
        self.assertEqual(refs(ranked), ["argus#2", "argus#1"])
        self.assertIsNone(ranked[0]["map_rank"])

    def test_within_a_group_wave_then_oldest(self):
        ranked = bl.rank_rows([
            row("deanjstone/argus", 1, wave="Later", created="2026-01-01T00:00:00Z"),
            row("deanjstone/argus", 2, wave="W1", created="2026-03-01T00:00:00Z"),
            row("deanjstone/argus", 3, wave="W1", created="2026-02-01T00:00:00Z"),
        ], RULES)
        self.assertEqual(refs(ranked), ["argus#3", "argus#2", "argus#1"])

    def test_held_repo_excluded(self):
        ranked = bl.rank_rows([
            row("deanjstone/budget", 321, is_bug=True),
            row("deanjstone/argus", 1),
        ], RULES)
        self.assertEqual(refs(ranked), ["argus#1"])

    def test_repo_holds_accept_the_directives_shape(self):
        rules = dict(RULES, repo_holds=[{"repo": "deanjstone/budget", "reason": "held"}])
        ranked = bl.rank_rows([row("deanjstone/budget", 1), row("deanjstone/argus", 2)], rules)
        self.assertEqual(refs(ranked), ["argus#2"])

    def test_research_routed_to_the_child_lane(self):
        ranked = bl.rank_rows([
            row("deanjstone/argus", 1, labels=["wayfinder:research"]),
            row("deanjstone/argus", 2, title="Research: which queue", created="2026-10-02T00:00:00Z"),
            row("deanjstone/argus", 3, title="Fix the thing", created="2026-10-03T00:00:00Z"),
            row("deanjstone/argus", 4, title="Researching is not a prefix", created="2026-10-04T00:00:00Z"),
        ], RULES)
        self.assertEqual({bl.short_ref(r): r["lane"] for r in ranked},
                         {"argus#1": "child", "argus#2": "child", "argus#3": "slot", "argus#4": "slot"})

    def test_next_overrides_everything(self):
        ranked = bl.rank_rows([
            row("deanjstone/argus", 1, is_bug=True, wave="W1"),
            row("deanjstone/exhosta", 2),
            row("deanjstone/argus", 3, wave="Later", labels=["next"], created="2026-10-09T00:00:00Z"),
        ], RULES)
        self.assertEqual(refs(ranked), ["argus#3", "argus#1", "exhosta#2"])

    def test_oldest_next_first(self):
        ranked = bl.rank_rows([
            row("deanjstone/argus", 1, labels=["next"], created="2026-10-02T00:00:00Z"),
            row("deanjstone/argus", 2, labels=["next"], created="2026-10-01T00:00:00Z"),
        ], RULES)
        self.assertEqual(refs(ranked), ["argus#2", "argus#1"])

    def test_take_next_after_next_and_before_the_groups(self):
        rules = dict(RULES, take_next=["deanjstone/argus#9", "deanjstone/argus#8"])
        ranked = bl.rank_rows([
            row("deanjstone/argus", 1, is_bug=True),
            row("deanjstone/argus", 8, wave="Later"),
            row("deanjstone/argus", 9, wave="Later"),
            row("deanjstone/argus", 7, labels=["next"], wave="Later"),
        ], rules)
        self.assertEqual(refs(ranked), ["argus#7", "argus#9", "argus#8", "argus#1"])

    def test_efficiency_labels_ahead_of_every_group_oldest_first(self):
        ranked = bl.rank_rows([
            row("deanjstone/argus", 1, is_bug=True, created="2026-01-01T00:00:00Z"),
            row("deanjstone/exhosta", 2, created="2026-01-02T00:00:00Z"),
            row("deanjstone/argus", 3, labels=["efficiency:orchestrator"], wave="Later",
                created="2026-10-05T00:00:00Z"),
            row("deanjstone/example_conf", 4, labels=["efficiency:exhosta"], wave="W2",
                created="2026-10-01T00:00:00Z"),
            row("deanjstone/argus", 5, parent_ref="deanjstone/frontend#136", parent_is_map=True),
        ], RULES)
        self.assertEqual(refs(ranked), ["example_conf#4", "argus#3", "argus#1", "exhosta#2", "argus#5"])

    def test_efficiency_dx_ranks_in_efficiency_first_tier_ahead_of_bugs_and_maps(self):
        ranked = bl.rank_rows([
            row("deanjstone/argus", 1, is_bug=True, wave="W1", created="2026-01-01T00:00:00Z"),
            row("deanjstone/argus", 2, parent_ref="deanjstone/frontend#136", parent_is_map=True,
                wave="W1", created="2026-01-02T00:00:00Z"),
            row("deanjstone/example_conf", 3, labels=["efficiency:dx"], wave="Later",
                created="2026-10-03T00:00:00Z"),
            row("deanjstone/argus", 4, labels=["efficiency:orchestrator"], wave="Later",
                created="2026-10-05T00:00:00Z"),
            row("deanjstone/example_conf", 5, labels=["efficiency:exhosta"], wave="W2",
                created="2026-10-01T00:00:00Z"),
        ], RULES)
        self.assertEqual(refs(ranked),
                         ["example_conf#5", "example_conf#3", "argus#4", "argus#1", "argus#2"])

    def test_efficiency_rows_keep_their_own_group(self):
        ranked = bl.rank_rows([
            row("deanjstone/argus", 1, labels=["efficiency:orchestrator"], is_bug=True),
            row("deanjstone/argus", 2, labels=["efficiency:exhosta"]),
        ], RULES)
        self.assertEqual({bl.short_ref(r): r["group"] for r in ranked},
                         {"argus#1": "bug", "argus#2": "rest"})

    def test_next_and_take_next_still_ahead_of_efficiency(self):
        rules = dict(RULES, take_next=["deanjstone/argus#9"])
        ranked = bl.rank_rows([
            row("deanjstone/argus", 1, labels=["efficiency:orchestrator"]),
            row("deanjstone/argus", 9, wave="Later"),
            row("deanjstone/argus", 7, labels=["next"], wave="Later"),
        ], rules)
        self.assertEqual(refs(ranked), ["argus#7", "argus#9", "argus#1"])

    def test_efficiency_row_in_a_held_repo_is_still_left_out(self):
        ranked = bl.rank_rows([
            row("deanjstone/budget", 1, labels=["efficiency:exhosta"]),
            row("deanjstone/argus", 2),
        ], RULES)
        self.assertEqual(refs(ranked), ["argus#2"])

    def test_a_held_lane_is_left_out_whatever_the_repo(self):
        rules = dict(RULES, lane_holds=["child"])
        ranked = bl.rank_rows([
            row("deanjstone/argus", 1, labels=["wayfinder:research"]),
            row("deanjstone/argus", 2, title="Research: which queue"),
            row("deanjstone/argus", 3, title="Fix the thing"),
            row("deanjstone/research", 4, title="Fix the other thing"),
        ], rules)
        self.assertEqual(refs(ranked), ["argus#3", "research#4"])

    def test_a_held_slot_lane_leaves_research_in_the_child_lane(self):
        rules = dict(RULES, lane_holds=["slot"])
        ranked = bl.rank_rows([
            row("deanjstone/argus", 1, labels=["wayfinder:research"]),
            row("deanjstone/argus", 2, title="Fix the thing"),
        ], rules)
        self.assertEqual(refs(ranked), ["argus#1"])
        self.assertEqual(ranked[0]["lane"], "child")

    def test_ranks_are_one_based_and_consecutive(self):
        ranked = bl.rank_rows([row("deanjstone/argus", 1), row("deanjstone/argus", 2)], RULES)
        self.assertEqual([r["rank"] for r in ranked], [1, 2])

    def test_input_rows_are_not_mutated(self):
        rows = [row("deanjstone/argus", 1)]
        bl.rank_rows(rows, RULES)
        self.assertNotIn("rank", rows[0])


class IsBug(unittest.TestCase):
    def test_label_issue_type_or_fix_title(self):
        self.assertTrue(bl.is_bug_issue(["bug"], "", "anything"))
        self.assertTrue(bl.is_bug_issue(["type:bug"], "", "anything"))
        self.assertTrue(bl.is_bug_issue(["Bug"], "", "anything"))
        self.assertTrue(bl.is_bug_issue([], "Bug", "anything"))
        self.assertTrue(bl.is_bug_issue([], "", "fix: the thing"))
        self.assertTrue(bl.is_bug_issue([], "", "Fix(hooks): the thing"))

    def test_neither(self):
        self.assertFalse(bl.is_bug_issue(["enhancement"], "Task", "feat: add fix: later"))
        self.assertFalse(bl.is_bug_issue(["type:feat", "wave:w1"], "", "feat: add fix: later"))
        self.assertFalse(bl.is_bug_issue([], "", "fixture cleanup"))
        self.assertFalse(bl.is_bug_issue([], None, "prefix: fix: x"))


class LabelFile(unittest.TestCase):
    """The tables come from labels/labels.json, not from literals in the script (example_conf#1323)."""

    DOC = json.loads((Path(__file__).resolve().parent.parent / "labels" / "labels.json").read_text())

    def test_every_table_row_is_the_files(self):
        for table, family in ((bl.WAVE_LABELS, "wave"), (bl.MODE_LABELS, "mode"), (bl.MODEL_LABELS, "model")):
            self.assertEqual(list(table), self.DOC["families"][family]["labels"])
            for name, (colour, description, _display) in table.items():
                self.assertEqual((colour, description),
                                 (self.DOC["labels"][name]["color"], self.DOC["labels"][name]["description"]))

    def test_wave_order_is_the_files_order(self):
        self.assertEqual(bl.WAVE_ORDER, ["W1", "W2", "W3", "Later", "Held"])
        self.assertEqual(bl.WAVE_PRECEDENCE, ["Held", "Later", "W3", "W2", "W1"])

    def test_a_missing_file_is_an_error_not_an_empty_taxonomy(self):
        with self.assertRaises(bl.LabelFileError):
            bl.load_label_doc("/nonexistent/labels.json")

    def test_a_file_of_another_version_is_refused(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "labels.json"
            path.write_text(json.dumps(dict(self.DOC, version=2)))
            with self.assertRaises(bl.LabelFileError):
                bl.load_label_doc(str(path))

    def test_a_file_without_the_wave_family_is_refused(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "labels.json"
            families = {k: v for k, v in self.DOC["families"].items() if k != "wave"}
            path.write_text(json.dumps(dict(self.DOC, families=families)))
            with self.assertRaises(bl.LabelFileError):
                bl.load_label_doc(str(path))

    def test_the_names_the_code_reads_are_all_declared(self):
        self.assertEqual([n for n in bl.CODE_READS if n not in self.DOC["labels"]], [])
        for name in ("wave:w1", "mode:afk", "needs:owner", "steer:next", "type:bug", "wayfinder:map",
                     "wayfinder:research", "efficiency:exhosta", "efficiency:orchestrator",
                     "efficiency:dx", "model:opus"):
            self.assertIn(name, bl.CODE_READS)


class Aliases(unittest.TestCase):
    def test_canonical_maps_an_old_name_and_leaves_a_current_one(self):
        self.assertEqual(bl.canonical("bug"), "type:bug")
        self.assertEqual(bl.canonical("Bug"), "type:bug")
        self.assertEqual(bl.canonical("next"), "steer:next")
        self.assertEqual(bl.canonical("type:bug"), "type:bug")
        self.assertEqual(bl.canonical("wave:w1"), "wave:w1")

    def test_names_for_lists_the_current_name_and_every_old_one(self):
        self.assertEqual(bl.names_for("type:bug"), {"type:bug", "bug"})
        self.assertEqual(bl.names_for("steer:next"), {"steer:next", "next"})
        self.assertEqual(bl.names_for("wave:w1"), {"wave:w1"})

    def test_either_next_name_steers(self):
        for label in ("next", "steer:next"):
            ranked = bl.rank_rows([
                row("deanjstone/argus", 1, is_bug=True),
                row("deanjstone/argus", 2, wave="Later", labels=[label], created="2026-10-09T00:00:00Z"),
            ], RULES)
            self.assertEqual(refs(ranked), ["argus#2", "argus#1"], label)

    def test_either_name_filters_by_label(self):
        self.assertTrue(bl.has_label({"labels": ["next"]}, "steer:next"))
        self.assertTrue(bl.has_label({"labels": ["steer:next"]}, "next"))
        self.assertTrue(bl.has_label({"labels": ["bug"]}, "type:bug"))
        self.assertFalse(bl.has_label({"labels": ["wave:w1"]}, "next"))
        self.assertTrue(bl.has_label({"labels": []}, None))

    def test_the_type_of_a_row_is_its_single_type_label(self):
        self.assertEqual(bl.label_type(["bug", "wave:w1"]), "bug")
        self.assertEqual(bl.label_type(["type:feat"]), "feat")
        self.assertEqual(bl.label_type(["enhancement"]), "feat")
        self.assertEqual(bl.label_type(["type:feat", "type:docs"]), "")
        self.assertEqual(bl.label_type(["wave:w1"]), "")

    def test_a_wave_or_mode_is_read_from_the_current_names(self):
        self.assertEqual(bl.label_wave(["wave:held", "wave:w1"]), "Held")
        self.assertEqual(bl.label_wave(["wave:triage"]), "Later")
        self.assertEqual(bl.label_mode(["mode:afk"]), "AFK")
        self.assertEqual(bl.label_mode(["mode:afk", "mode:hitl"]), "")


class ReadGaps(unittest.TestCase):
    def test_a_name_present_under_its_old_name_is_not_a_gap(self):
        everything = {n.lower() for name in bl.CODE_READS for n in bl.names_for(name)}
        self.assertEqual(bl.label_read_gaps(everything - {"type:bug", "steer:next"}), [])

    def test_a_name_that_exists_nowhere_is_a_gap(self):
        everything = {n.lower() for name in bl.CODE_READS for n in bl.names_for(name)}
        self.assertEqual(bl.label_read_gaps(everything - {"needs:owner"}), ["needs:owner"])
        self.assertEqual(bl.label_read_gaps(everything - {"type:bug", "bug"}), ["type:bug"])

    def test_no_repo_at_all_is_every_name(self):
        self.assertEqual(bl.label_read_gaps(set()), list(bl.CODE_READS))


class PlaceSchema(unittest.TestCase):
    def test_the_placement_answer_carries_a_type(self):
        schema = json.loads(bl.PLACE_SCHEMA)
        self.assertEqual(schema["properties"]["type"]["enum"],
                         ["bug", "build", "chore", "ci", "docs", "feat", "perf", "refactor", "revert",
                          "security", "test"])
        self.assertIn("type", schema["required"])
        self.assertEqual(sorted(schema["required"]), ["reason", "type", "wave"])


class LoadRules(unittest.TestCase):
    """parse_rules takes the directives record with its version added (example_conf#1154)."""

    def test_reads_the_record_keys(self):
        rules = bl.parse_rules({
            "version": 1, "repo_holds": [{"repo": "deanjstone/budget", "reason": "held"}],
            "take_next": ["deanjstone/argus#1"], "order_groups": ["bug", "rest"],
            "map_order": ["deanjstone/argus#2"]})
        self.assertEqual(rules["repo_holds"], ["deanjstone/budget"])
        self.assertEqual(rules["take_next"], ["deanjstone/argus#1"])
        self.assertEqual(rules["order_groups"], ["bug", "rest"])
        self.assertEqual(rules["map_order"], ["deanjstone/argus#2"])

    def test_absent_keys_default_to_the_plain_queue_order(self):
        rules = bl.parse_rules({"version": 1})
        self.assertEqual(rules, {"repo_holds": [], "lane_holds": [], "take_next": [], "order_groups": [],
                                 "map_order": [], "lift_scope": None,
                                 "priority": {"maps": [], "labels": [], "issues": [], "paused": False}})

    def test_live_lane_holds_override_is_read_as_a_gate(self):
        data = {"version": 1, "overrides": [{"key": "lane_holds", "value": ["child"],
                                              "until": "2026-11-04T18:00:00+11:00",
                                              "reason": "Owner, 4 Nov 2026 11:00 AEDT: pause research"}]}
        live = datetime(2026, 11, 4, 12, 0, tzinfo=timezone(timedelta(hours=11)))
        self.assertEqual(bl.parse_rules(data, live)["lane_holds"], ["child"])

    def test_a_live_research_pause_leaves_research_out_of_the_pick(self):
        data = {"version": 1, "repo_holds": [], "take_next": [], "order_groups": [], "map_order": [],
                "overrides": [{"key": "lane_holds", "value": ["child"],
                               "until": "2026-12-10T22:00:00+11:00",
                               "reason": "Owner, 10 Dec 2026 12:51 AEDT: Pause until 22:00"}]}
        now = datetime(2026, 12, 10, 13, 0, tzinfo=timezone(timedelta(hours=11)))
        rules = bl.parse_rules(data, now)
        ranked = bl.rank_rows([
            row("acme-org/research", 75, title="Research: which queue"),
            row("acme-org/config", 2192, title="fix: tick starts research children"),
        ], rules)
        self.assertEqual(refs(ranked), ["config#2192"])

    def test_expired_lane_holds_override_is_ignored(self):
        data = {"version": 1, "overrides": [{"key": "lane_holds", "value": ["child"],
                                              "until": "2026-11-04T18:00:00+11:00", "reason": "pause"}]}
        gone = datetime(2026, 11, 4, 18, 0, tzinfo=timezone(timedelta(hours=11)))
        self.assertEqual(bl.parse_rules(data, gone)["lane_holds"], [])

    def test_live_repo_holds_override_joins_the_holds(self):
        data = {"version": 1, "repo_holds": [{"repo": "deanjstone/budget", "reason": "held"}],
                "overrides": [{"key": "repo_holds", "value": ["deanjstone/example_app_1"],
                               "until": "2026-11-04T18:00:00+11:00",
                               "reason": "Owner, 4 Nov 2026 11:00 AEDT: pause"}]}
        live = datetime(2026, 11, 4, 12, 0, tzinfo=timezone(timedelta(hours=11)))
        self.assertEqual(bl.parse_rules(data, live)["repo_holds"], ["deanjstone/budget", "deanjstone/example_app_1"])

    def test_expired_repo_holds_override_is_ignored(self):
        data = {"version": 1, "overrides": [{"key": "repo_holds", "value": ["deanjstone/example_app_1"],
                                              "until": "2026-11-04T18:00:00+11:00", "reason": "pause"}]}
        gone = datetime(2026, 11, 4, 18, 0, tzinfo=timezone(timedelta(hours=11)))
        self.assertEqual(bl.parse_rules(data, gone)["repo_holds"], [])


class LiftScope(unittest.TestCase):
    """A scoped budget lift (example_conf#1772): a live `budget_lift_scope` override narrows a live budget lift
    to listed maps' children and listed issues. Rows are marked in or out; nothing is marked without a scope."""

    SCOPE = {"maps": ["acme-org/example_conf#1763", "acme-org/exhosta#515"],
             "issues": ["acme-org/example_conf#1772"]}
    LIVE = datetime(2026, 11, 27, 12, 0, tzinfo=timezone(timedelta(hours=11)))

    def record(self, *overrides):
        return {"version": 118, "overrides": [
            {"key": key, "value": value, "until": "2026-11-28T08:00:00+11:00",
             "reason": "Owner, 27 Nov 2026 08:16 AEDT: scoped"} for key, value in overrides]}

    def test_the_scope_applies_while_a_budget_lift_is_live(self):
        for lift in (("ignore_weekly_budget", True),
                     ("lift_budget_rung", {"slots": 1, "weekly_ceiling_percent": 90})):
            rules = bl.parse_rules(self.record(lift, ("budget_lift_scope", self.SCOPE)), self.LIVE)
            self.assertEqual(rules["lift_scope"], self.SCOPE, lift)

    def test_a_scope_with_no_live_lift_is_not_a_scope(self):
        rules = bl.parse_rules(self.record(("budget_lift_scope", self.SCOPE)), self.LIVE)
        self.assertIsNone(rules["lift_scope"])

    def test_a_lift_with_no_scope_is_unscoped(self):
        rules = bl.parse_rules(self.record(("ignore_weekly_budget", True)), self.LIVE)
        self.assertIsNone(rules["lift_scope"])

    def test_an_expired_scope_is_dropped(self):
        late = datetime(2026, 11, 28, 8, 0, tzinfo=timezone(timedelta(hours=11)))
        rules = bl.parse_rules(self.record(("ignore_weekly_budget", True), ("budget_lift_scope", self.SCOPE)), late)
        self.assertIsNone(rules["lift_scope"])

    def test_rows_are_marked_in_for_a_scoped_map_child_or_issue(self):
        rules = dict(RULES, lift_scope=self.SCOPE)
        ranked = bl.rank_rows([
            row("acme-org/example_conf", 1527, parent_ref="acme-org/example_conf#1668", parent_is_map=True),
            row("acme-org/example_conf", 1790, parent_ref="acme-org/example_conf#1763", parent_is_map=True),
            row("acme-org/exhosta", 520, parent_ref="acme-org/exhosta#515", parent_is_map=True),
            row("acme-org/example_conf", 1772),
            row("acme-org/example_conf", 1532),
        ], rules)
        marks = {bl.short_ref(r): r["lift_scope"] for r in ranked}
        self.assertEqual(marks, {"example_conf#1527": "out", "example_conf#1790": "in", "exhosta#520": "in",
                                 "example_conf#1772": "in", "example_conf#1532": "out"})

    def test_the_scope_matches_across_the_owner_move(self):
        rules = dict(RULES, lift_scope=self.SCOPE)
        ranked = bl.rank_rows([
            row("deanjstone/example_conf", 1790, parent_ref="deanjstone/example_conf#1763", parent_is_map=True),
            row("deanjstone/example_conf", 1772),
        ], rules)
        self.assertEqual([r["lift_scope"] for r in ranked], ["in", "in"])

    def test_no_row_is_marked_without_a_scope(self):
        ranked = bl.rank_rows([row("deanjstone/argus", 1)], dict(RULES, lift_scope=None))
        self.assertIsNone(ranked[0]["lift_scope"])
        ranked = bl.rank_rows([row("deanjstone/argus", 1)], RULES)
        self.assertIsNone(ranked[0]["lift_scope"])

    def test_within_scope_keeps_only_the_in_rows_and_everything_with_no_scope(self):
        rules = dict(RULES, lift_scope=self.SCOPE)
        ranked = bl.rank_rows([row("acme-org/example_conf", 1772), row("acme-org/example_conf", 1532)], rules)
        self.assertEqual(refs(bl.within_lift_scope(ranked)), ["example_conf#1772"])
        free = bl.rank_rows([row("deanjstone/argus", 1)], RULES)
        self.assertEqual(refs(bl.within_lift_scope(free)), ["argus#1"])

    def test_a_scoped_map_with_no_open_child_is_named(self):
        rules = dict(RULES, lift_scope=self.SCOPE)
        rows = [row("acme-org/example_conf", 1790, parent_ref="acme-org/example_conf#1763", parent_is_map=True)]
        self.assertEqual(bl.childless_scoped_maps(rows, rules), ["acme-org/exhosta#515"])
        self.assertEqual(bl.childless_scoped_maps(rows, dict(RULES, lift_scope=None)), [])


class RankRowsAcrossOwners(unittest.TestCase):
    """A repo that moved to acme-org is the same repo for the directives' refs and repo names
    (example_conf#1479): a take_next, map_order or repo_holds entry written before the move still
    matches after it, and the other way round, so the directives need no change at the move."""

    def test_take_next_written_for_the_old_owner_matches_the_moved_repo(self):
        rules = dict(RULES, take_next=["deanjstone/example_conf#1440"])
        ranked = bl.rank_rows([
            row("deanjstone/argus", 1, created="2026-01-01T00:00:00Z"),
            row("acme-org/example_conf", 1440, created="2026-12-01T00:00:00Z"),
        ], rules)
        self.assertEqual(refs(ranked), ["example_conf#1440", "argus#1"])

    def test_take_next_written_for_the_new_owner_matches_the_old_repo(self):
        rules = dict(RULES, take_next=["acme-org/example_conf#1440"])
        ranked = bl.rank_rows([
            row("deanjstone/argus", 1, created="2026-01-01T00:00:00Z"),
            row("deanjstone/example_conf", 1440, created="2026-12-01T00:00:00Z"),
        ], rules)
        self.assertEqual(refs(ranked), ["example_conf#1440", "argus#1"])

    def test_map_order_matches_a_map_that_moved(self):
        ranked = bl.rank_rows([
            row("deanjstone/argus", 5, parent_ref="deanjstone/other#9", parent_is_map=True,
                created="2026-01-01T00:00:00Z"),
            row("acme-org/example_conf", 3, parent_ref="acme-org/example_conf#1048", parent_is_map=True,
                created="2026-01-03T00:00:00Z"),
        ], RULES)
        self.assertEqual(refs(ranked), ["example_conf#3", "argus#5"])
        self.assertEqual([r["map_rank"] for r in ranked], [1, 3])

    def test_repo_holds_hold_the_moved_repo(self):
        ranked = bl.rank_rows([row("acme-org/budget", 1), row("deanjstone/argus", 2)], RULES)
        self.assertEqual(refs(ranked), ["argus#2"])

    def test_two_different_repos_stay_apart(self):
        rules = dict(RULES, take_next=["deanjstone/example_conf#1440"])
        ranked = bl.rank_rows([
            row("deanjstone/argus", 1, created="2026-01-01T00:00:00Z"),
            row("acme-org/example_conf-web", 1440, created="2026-12-01T00:00:00Z"),
        ], rules)
        self.assertEqual(refs(ranked), ["argus#1", "example_conf-web#1440"])

    def test_take_next_matches_across_the_rename_to_config(self):
        """example_conf#1405: the repo is the same one under its old and its new name."""
        for old, new in (("acme-org/example_conf", "acme-org/config"),
                         ("acme-org/config", "acme-org/example_conf"),
                         ("deanjstone/example_conf", "acme-org/config")):
            rules = dict(RULES, take_next=[old + "#1440"])
            ranked = bl.rank_rows([
                row("deanjstone/argus", 1, created="2026-01-01T00:00:00Z"),
                row(new, 1440, created="2026-12-01T00:00:00Z"),
            ], rules)
            self.assertEqual([r["number"] for r in ranked], [1440, 1])

    def test_the_rename_folds_only_the_exact_repo_name(self):
        self.assertEqual(bl.fold_owner("acme-org/example_conf-web#1"), "deanjstone/example_conf-web#1")
        self.assertEqual(bl.fold_owner("other-org/example_conf#1"), "other-org/example_conf#1")
        self.assertEqual(bl.fold_owner("example_conf"), "example_conf")

    def test_the_rows_keep_their_own_owner(self):
        ranked = bl.rank_rows([row("acme-org/example_conf", 7)], RULES)
        self.assertEqual(ranked[0]["repo"], "acme-org/example_conf")

    def test_filing_wave_is_later_for_every_repo_argus_config_included(self):
        self.assertEqual(bl.filing_wave("deanjstone/example_conf"), ("wave:later", "Later"))
        self.assertEqual(bl.filing_wave("acme-org/example_conf"), ("wave:later", "Later"))
        self.assertEqual(bl.filing_wave("acme-org/example_app_6"), ("wave:later", "Later"))
        self.assertEqual(bl.filing_wave("deanjstone/argus"), ("wave:later", "Later"))


class OneBugSlotAndSecurityOrder(unittest.TestCase):
    """config#1947: at most one running bug slot; 2nd slot picks type:security ahead of dev work in a different repo."""

    def test_security_ranks_ahead_of_dev_work_even_without_security_in_order_groups(self):
        ranked = bl.rank_rows([
            row("deanjstone/exhosta", 1, created="2026-01-01T00:00:00Z"),
            row("deanjstone/argus", 2, parent_ref="deanjstone/frontend#136", parent_is_map=True,
                created="2026-01-02T00:00:00Z"),
            row("deanjstone/argus", 3, created="2026-01-03T00:00:00Z"),
            row("deanjstone/atto", 4, labels=["type:security"], created="2026-02-01T00:00:00Z"),
            row("deanjstone/argus", 5, is_bug=True, created="2026-03-01T00:00:00Z"),
        ], RULES)
        self.assertEqual(refs(ranked), ["argus#5", "atto#4", "exhosta#1", "argus#2", "argus#3"])
        self.assertEqual([r["group"] for r in ranked], ["bug", "security", "exhosta", "map_child", "rest"])

    def test_security_alias_and_title_prefix_recognised(self):
        self.assertTrue(bl.is_security_issue(["type:security"], "anything"))
        self.assertTrue(bl.is_security_issue(["security"], "anything"))
        self.assertTrue(bl.is_security_issue([], "security: harden auth"))
        self.assertTrue(bl.is_security_issue([], "security(api): validate token"))
        self.assertFalse(bl.is_security_issue(["type:feat"], "feat: security notes"))
        self.assertIn("type:security", bl.CODE_READS)

    def test_second_bug_skipped_when_a_bug_slot_is_running(self):
        ranked = bl.rank_rows([
            row("acme-org/config", 1910, is_bug=True, created="2026-01-01T00:00:00Z"),
            row("acme-org/atto", 10, labels=["type:feat"], created="2026-01-02T00:00:00Z"),
            row("acme-org/atto", 11, labels=["type:security"], created="2026-01-03T00:00:00Z"),
        ], RULES, running_bug=True, running_repos={"acme-org/config"})
        self.assertEqual(refs(ranked), ["atto#11", "atto#10"])

    def test_second_bug_skipped_even_with_steer_next_or_take_next(self):
        rules = dict(RULES, take_next=["acme-org/config#1911"])
        ranked = bl.rank_rows([
            row("acme-org/config", 1910, is_bug=True, labels=["steer:next"]),
            row("acme-org/config", 1911, is_bug=True),
            row("acme-org/atto", 12, labels=["type:security"]),
        ], rules, running_bug=True, running_repos={"acme-org/config"})
        self.assertEqual(refs(ranked), ["atto#12"])

    def test_second_slot_prefers_security_over_dev_and_efficiency_over_repo_spread(self):
        # config#2461 cause 4: an efficiency row in a busy repo ranks ahead of plain work in idle repos.
        ranked = bl.rank_rows([
            row("acme-org/config", 1920, labels=["type:security"], created="2026-01-01T00:00:00Z"),
            row("acme-org/config", 1921, labels=["efficiency:orchestrator"], created="2026-01-01T00:00:00Z"),
            row("acme-org/atto", 20, labels=["type:feat"], created="2026-01-02T00:00:00Z"),
            row("acme-org/atto", 21, labels=["type:security"], created="2026-01-05T00:00:00Z"),
        ], RULES, running_bug=True, running_repos={"deanjstone/example_conf"})
        self.assertEqual(refs(ranked), ["config#1921", "atto#21", "atto#20", "config#1920"])

    def test_same_repo_non_bug_still_available_when_no_other_repo_has_work(self):
        ranked = bl.rank_rows([
            row("acme-org/config", 1920, labels=["type:feat"]),
        ], RULES, running_bug=True, running_repos={"acme-org/config"})
        self.assertEqual(refs(ranked), ["config#1920"])

    def test_security_ahead_of_dev_even_when_order_groups_is_empty_for_second_slot(self):
        rules = dict(RULES, order_groups=[])
        ranked = bl.rank_rows([
            row("acme-org/atto", 1, labels=["type:feat"], created="2026-01-01T00:00:00Z"),
            row("acme-org/atto", 2, labels=["type:security"], created="2026-01-05T00:00:00Z"),
        ], rules, running_bug=True, running_repos={"acme-org/config"})
        self.assertEqual(refs(ranked), ["atto#2", "atto#1"])


PRIORITY_MAP = "deanjstone/tracker#1"
PRIORITY_RULES = dict(RULES, map_order=[PRIORITY_MAP, "deanjstone/example_conf#1048"],
                      priority={"maps": [PRIORITY_MAP], "labels": ["efficiency:orchestrator"], "paused": False})


def under(row_, *ancestors):
    """A row whose ancestor chain (nearest first) is `ancestors`, as annotate_ancestors leaves it."""
    row_["ancestors"] = list(ancestors)
    if ancestors:
        row_["parent_ref"] = ancestors[0]
        row_["parent_is_map"] = True
    return row_


class PriorityClass(unittest.TestCase):
    """fix config#2461: the owner's priority path ranks first, is exempt from the one-bug rule, and can pause the rest."""

    def test_a_nested_map_child_takes_the_rank_of_its_listed_ancestor(self):
        # tracker#68 sits under tracker#9 (not listed), which sits under tracker#1 (listed, first).
        rules = dict(RULES, map_order=[PRIORITY_MAP, "deanjstone/example_conf#1048"])
        nested = under(row("acme-org/tracker", 68), "deanjstone/tracker#9", PRIORITY_MAP)
        direct = under(row("deanjstone/example_conf", 5), "deanjstone/example_conf#1048")
        ranked = bl.rank_rows([direct, nested], rules)
        self.assertEqual(refs(ranked), ["tracker#68", "example_conf#5"])
        self.assertEqual([r["map_rank"] for r in ranked], [0, 1])

    def test_an_efficiency_row_in_a_busy_repo_outranks_a_plain_row_in_an_idle_repo(self):
        ranked = bl.rank_rows([
            row("deanjstone/exhosta", 4, created="2026-01-01T00:00:00Z"),
            row("deanjstone/example_conf", 3, labels=["efficiency:dx"], created="2026-02-01T00:00:00Z"),
        ], RULES, running_repos={"deanjstone/example_conf"})
        self.assertEqual(refs(ranked), ["example_conf#3", "exhosta#4"])

    def test_a_priority_row_ranks_first_behind_only_steer_next(self):
        rules = dict(PRIORITY_RULES, take_next=["deanjstone/argus#9"])
        ranked = bl.rank_rows([
            row("deanjstone/argus", 9, created="2026-01-01T00:00:00Z"),
            row("deanjstone/argus", 8, is_bug=True, created="2026-01-02T00:00:00Z"),
            row("deanjstone/exhosta", 7, labels=["efficiency:orchestrator"], created="2026-03-01T00:00:00Z"),
            row("deanjstone/argus", 6, labels=["steer:next"], created="2026-04-01T00:00:00Z"),
        ], rules)
        self.assertEqual(refs(ranked), ["argus#6", "exhosta#7", "argus#9", "argus#8"])

    def test_a_priority_bug_runs_while_another_bug_runs_and_other_bugs_do_not(self):
        priority_bug = under(row("deanjstone/argus", 1, is_bug=True), PRIORITY_MAP)
        other_bug = row("deanjstone/argus", 2, is_bug=True)
        ranked = bl.rank_rows([priority_bug, other_bug], PRIORITY_RULES, running_bug=True,
                              running_repos={"deanjstone/argus"})
        self.assertEqual(refs(ranked), ["argus#1"])

    def test_a_bug_blocking_a_priority_row_is_in_the_class(self):
        blocked = dict(row("deanjstone/exhosta", 3, labels=["efficiency:orchestrator"]),
                       blocked_by=[{"repo": "deanjstone/argus", "number": 7, "state": "OPEN"}])
        blocker = row("deanjstone/argus", 7, is_bug=True)
        other_bug = row("deanjstone/argus", 8, is_bug=True)
        reasons = bl.priority_reasons([blocked, blocker, other_bug], PRIORITY_RULES)
        self.assertEqual(reasons, {bl.fold_owner("deanjstone/exhosta#3"): "label",
                                   bl.fold_owner("deanjstone/argus#7"): "blocks"})
        ranked = bl.rank_rows([blocked, blocker, other_bug], PRIORITY_RULES, running_bug=True)
        self.assertEqual(refs(ranked), ["exhosta#3", "argus#7"])
        self.assertEqual([r["priority"] for r in ranked], ["label", "blocks"])

    def test_a_blocker_chain_of_three_or_more_stays_in_the_class_to_any_depth(self):
        # fix config#2502: context#610 -> 609 -> 608 -> argus#24 (listed label) -> context#432.
        top = dict(row("deanjstone/context", 610, labels=["efficiency:orchestrator"]),
                   blocked_by=[{"repo": "deanjstone/context", "number": 609, "state": "OPEN"}])
        middle = dict(row("deanjstone/context", 609), blocked_by=[{"repo": "deanjstone/context", "number": 608, "state": "OPEN"}])
        lower = dict(row("deanjstone/context", 608), blocked_by=[{"repo": "deanjstone/argus", "number": 24, "state": "OPEN"}])
        argus = dict(row("deanjstone/argus", 24), blocked_by=[{"repo": "deanjstone/context", "number": 432, "state": "OPEN"}])
        floor = row("deanjstone/context", 432)
        off_path = row("deanjstone/exhosta", 5)
        reasons = bl.priority_reasons([top, middle, lower, argus, floor, off_path], PRIORITY_RULES)
        self.assertEqual(reasons, {
            bl.fold_owner("deanjstone/context#610"): "label",
            bl.fold_owner("deanjstone/context#609"): "blocks",
            bl.fold_owner("deanjstone/context#608"): "blocks",
            bl.fold_owner("deanjstone/argus#24"): "blocks",
            bl.fold_owner("deanjstone/context#432"): "blocks",
        })

    def test_a_blocker_cycle_terminates_and_keeps_each_row_once(self):
        first = dict(row("deanjstone/argus", 1, labels=["efficiency:orchestrator"]),
                     blocked_by=[{"repo": "deanjstone/argus", "number": 2, "state": "OPEN"}])
        second = dict(row("deanjstone/argus", 2),
                      blocked_by=[{"repo": "deanjstone/argus", "number": 1, "state": "OPEN"}])
        reasons = bl.priority_reasons([first, second], PRIORITY_RULES)
        self.assertEqual(reasons, {bl.fold_owner("deanjstone/argus#1"): "label",
                                   bl.fold_owner("deanjstone/argus#2"): "blocks"})

    def test_a_closed_blocker_in_the_middle_cuts_the_chain(self):
        top = dict(row("deanjstone/argus", 1, labels=["efficiency:orchestrator"]),
                   blocked_by=[{"repo": "deanjstone/argus", "number": 2, "state": "CLOSED"}])
        closed_middle = dict(row("deanjstone/argus", 2),
                             blocked_by=[{"repo": "deanjstone/argus", "number": 3, "state": "OPEN"}])
        below = row("deanjstone/argus", 3)
        reasons = bl.priority_reasons([top, closed_middle, below], PRIORITY_RULES)
        self.assertEqual(reasons, {bl.fold_owner("deanjstone/argus#1"): "label"})

    def test_a_blocker_outside_the_loaded_rows_is_not_in_the_class(self):
        top = dict(row("deanjstone/argus", 1, labels=["efficiency:orchestrator"]),
                   blocked_by=[{"repo": "deanjstone/context", "number": 99, "state": "OPEN"}])
        reasons = bl.priority_reasons([top], PRIORITY_RULES)
        self.assertEqual(reasons, {bl.fold_owner("deanjstone/argus#1"): "label"})

    def test_no_priority_list_leaves_the_order_unchanged(self):
        rows = [
            row("deanjstone/exhosta", 1, created="2026-01-01T00:00:00Z"),
            row("deanjstone/argus", 2, is_bug=True, created="2026-01-02T00:00:00Z"),
            row("deanjstone/argus", 3, labels=["efficiency:orchestrator"], created="2026-01-03T00:00:00Z"),
            row("deanjstone/atto", 4, labels=["type:security"], created="2026-01-04T00:00:00Z"),
        ]
        without = bl.rank_rows(rows, RULES)
        with_empty = bl.rank_rows(rows, dict(RULES, priority={"maps": [], "labels": [], "paused": False}))
        self.assertEqual(refs(without), refs(with_empty))
        self.assertEqual([r["priority"] for r in with_empty], ["", "", "", ""])

    def test_pause_keeps_only_the_priority_class_and_counts_the_rest(self):
        rules = dict(PRIORITY_RULES, priority=dict(PRIORITY_RULES["priority"], paused=True))
        rows = [
            row("deanjstone/argus", 1),
            row("deanjstone/argus", 2, labels=["efficiency:orchestrator"]),
            row("deanjstone/atto", 3, labels=["type:security"]),
            under(row("acme-org/tracker", 4), PRIORITY_MAP),
        ]
        kept, left_out = bl.apply_priority_pause(rows, rules)
        self.assertEqual(sorted(refs(kept)), ["argus#2", "tracker#4"])
        self.assertEqual(left_out, 2)

    def test_pause_off_keeps_every_row(self):
        kept, left_out = bl.apply_priority_pause([row("deanjstone/argus", 1)], PRIORITY_RULES)
        self.assertEqual(refs(kept), ["argus#1"])
        self.assertEqual(left_out, 0)

    def test_pause_keeps_a_blocker_of_a_priority_row_that_is_not_among_the_candidates(self):
        # config#2569: the priority row is mode:hitl (not takeable), so the ranked queue drops it before
        # pause; its AFK blocker is still in the priority class through the full row set.
        rules = dict(PRIORITY_RULES, priority=dict(PRIORITY_RULES["priority"], paused=True))
        blocked = dict(row("deanjstone/argus", 1, labels=["efficiency:orchestrator"]),
                       blocked_by=[{"repo": "deanjstone/argus", "number": 2, "state": "OPEN"}])
        blocker = row("deanjstone/argus", 2)
        other = row("deanjstone/atto", 3)
        kept, left_out = bl.apply_priority_pause([blocker, other], rules, context=[blocked, blocker, other])
        self.assertEqual(refs(kept), ["argus#2"])
        self.assertEqual(left_out, 1)
        ranked = bl.rank_rows([blocker, other], rules, priority_context=[blocked, blocker, other])
        self.assertEqual(refs(ranked), ["argus#2", "atto#3"])
        self.assertEqual([r["priority"] for r in ranked], ["blocks", ""])

    def test_pause_keeps_the_takeable_blocker_of_a_blocked_priority_row(self):
        # config#2531: the priority row is AFK but blocked by an open issue, so it is not a candidate; its
        # takeable blocker must stay in the paused class through the full row set.
        rules = dict(PRIORITY_RULES, priority=dict(PRIORITY_RULES["priority"], paused=True))
        blocked = dict(row("acme-org/tracker", 88, labels=["efficiency:orchestrator"]),
                       blocked_by=[{"repo": "acme-org/tracker", "number": 105, "state": "OPEN"}])
        blocker = row("acme-org/tracker", 105)
        other = row("deanjstone/atto", 3)
        kept, left_out = bl.apply_priority_pause([blocker, other], rules, context=[blocked, blocker, other])
        self.assertEqual(refs(kept), ["tracker#105"])
        self.assertEqual(left_out, 1)
        ranked = bl.rank_rows([blocker, other], rules, priority_context=[blocked, blocker, other])
        self.assertEqual(refs(ranked), ["tracker#105", "atto#3"])
        self.assertEqual([r["priority"] for r in ranked], ["blocks", ""])

    def test_ancestors_are_the_chain_of_open_parents_at_any_depth(self):
        grand = row("acme-org/tracker", 1)
        parent = dict(row("acme-org/tracker", 9), parent_ref="deanjstone/tracker#1")
        child = dict(row("acme-org/tracker", 68), parent_ref="deanjstone/tracker#9")
        bl.annotate_ancestors([grand, parent, child])
        self.assertEqual(child["ancestors"], ["deanjstone/tracker#9", "deanjstone/tracker#1"])
        self.assertEqual(grand["ancestors"], [])

    def test_parse_rules_reads_the_priority_record_and_refuses_a_malformed_one(self):
        rules = bl.parse_rules({"priority": {"maps": ["deanjstone/tracker#1"], "labels": ["efficiency:orchestrator"],
                                             "issues": ["deanjstone/argus#7"], "paused": True}})
        self.assertEqual(rules["priority"], {"maps": ["deanjstone/tracker#1"],
                                             "labels": ["efficiency:orchestrator"],
                                             "issues": ["deanjstone/argus#7"], "paused": True})
        with self.assertRaises(bl.GhError):
            bl.parse_rules({"priority": {"maps": "deanjstone/tracker#1"}})
        with self.assertRaises(bl.GhError):
            bl.parse_rules({"priority": {"paused": "yes"}})
        with self.assertRaises(bl.GhError):
            bl.parse_rules({"priority": {"paused": True}})
        with self.assertRaises(bl.GhError):
            bl.parse_rules({"priority": {"issues": "deanjstone/argus#7"}})
        with self.assertRaises(bl.GhError):
            bl.parse_rules({"priority": {"issues": ["deanjstone/argus"]}})
        with self.assertRaises(bl.GhError):
            bl.parse_rules({"priority": {"issues": [{"issue": "deanjstone/argus#7", "until": "soon"}]}})
        with self.assertRaises(bl.GhError):
            bl.parse_rules({"priority": {"issues": [{"issue": "deanjstone/argus#7", "extra": 1}]}})


class PriorityChildOfListedIssue(unittest.TestCase):
    """fix config#2676: a child of a listed priority issue is in the class even without a sub-issue link."""

    def test_a_child_of_a_listed_issue_is_in_the_class_as_ancestor(self):
        rules = bl.parse_rules({"version": 1, "priority": {"issues": ["deanjstone/example_memory#683"], "paused": True}})
        parent = takeable_row("deanjstone/example_memory", 683)
        child = under(takeable_row("deanjstone/example_ops", 40), "deanjstone/example_memory#683")
        other = takeable_row("deanjstone/exhosta", 1, created="2026-01-01T00:00:00Z")
        reasons = bl.priority_reasons([parent, child, other], rules)
        self.assertEqual(reasons, {bl.fold_owner("deanjstone/example_memory#683"): "exempt",
                                   bl.fold_owner("deanjstone/example_ops#40"): "ancestor"})
        status = bl.priority_status([parent, child, other], rules,
                                    ["deanjstone/example_ops#40", "deanjstone/exhosta#1"], slotted=set())
        self.assertTrue(status["priority"]["deanjstone/example_ops#40"])
        self.assertFalse(status["priority"]["deanjstone/exhosta#1"])

    def test_a_declared_parent_line_links_a_child_without_a_sub_issue(self):
        body = "Context.\n\nParent: deanjstone/example_memory#683\n"
        self.assertEqual(bl.declared_parent_ref(body), "deanjstone/example_memory#683")
        self.assertEqual(bl.declared_parent_ref("no parent here"), "")
        self.assertEqual(bl.declared_parent_ref("Parent: not-a-ref\n"), "")


class PriorityExemptIssues(unittest.TestCase):
    """config#2616: priority.issues is the structured pause exemption priority_reasons reads."""

    def rules(self, issues, paused=True):
        return bl.parse_rules({"version": 1, "priority": {"issues": issues, "paused": paused}})

    def test_a_listed_issue_is_exempt_with_reason_exempt_and_ranks_first(self):
        rules = self.rules(["deanjstone/argus#7"])
        listed = takeable_row("deanjstone/argus", 7)
        other = takeable_row("deanjstone/argus", 8, created="2026-01-01T00:00:00Z")
        reasons = bl.priority_reasons([listed, other], rules)
        self.assertEqual(reasons, {bl.fold_owner("deanjstone/argus#7"): "exempt"})
        ranked = bl.rank_rows([other, listed], rules)
        self.assertEqual(refs(ranked), ["argus#7", "argus#8"])
        self.assertEqual([r["priority"] for r in ranked], ["exempt", ""])
        kept, left_out = bl.apply_priority_pause([other, listed], rules)
        self.assertEqual(refs(kept), ["argus#7"])
        self.assertEqual(left_out, 1)
        status = bl.priority_status([listed, other], rules, ["deanjstone/argus#7", "deanjstone/argus#8"],
                                    slotted=set())
        self.assertTrue(status["priority"]["deanjstone/argus#7"])
        self.assertFalse(status["priority"]["deanjstone/argus#8"])
        self.assertEqual(status["reasons"]["deanjstone/argus#7"], "exempt")

    def test_without_the_key_the_same_issue_is_not_in_the_class(self):
        rules = bl.parse_rules({"version": 1, "priority": {"paused": False}})
        listed = takeable_row("deanjstone/argus", 7)
        self.assertEqual(bl.priority_reasons([listed], rules), {})
        status = bl.priority_status([listed], rules, ["deanjstone/argus#7"], slotted=set())
        self.assertFalse(status["priority"]["deanjstone/argus#7"])
        self.assertEqual(status["reasons"]["deanjstone/argus#7"], "")

    def test_an_expired_until_is_ignored_and_a_live_one_applies(self):
        rules = self.rules([
            {"issue": "deanjstone/argus#7", "until": "2000-01-01T00:00:00+00:00"},
            {"issue": "deanjstone/argus#8", "until": "2099-01-01T00:00:00+00:00"},
        ])
        expired = takeable_row("deanjstone/argus", 7)
        live = takeable_row("deanjstone/argus", 8)
        reasons = bl.priority_reasons([expired, live], rules)
        self.assertEqual(reasons, {bl.fold_owner("deanjstone/argus#8"): "exempt"})
        kept, left_out = bl.apply_priority_pause([expired, live], rules)
        self.assertEqual(refs(kept), ["argus#8"])
        self.assertEqual(left_out, 1)

    def test_an_exempt_row_is_reason_exempt_even_when_it_also_matches_a_label(self):
        rules = bl.parse_rules({"version": 1, "priority": {
            "labels": ["efficiency:orchestrator"], "issues": ["deanjstone/argus#7"], "paused": True}})
        listed = takeable_row("deanjstone/argus", 7, labels=["mode:afk", "type:feat", "efficiency:orchestrator"])
        self.assertEqual(bl.priority_reasons([listed], rules), {bl.fold_owner("deanjstone/argus#7"): "exempt"})


def takeable_row(repo, number, **kwargs):
    """A row takeable() accepts: AFK, placed, unclaimed, nothing blocking. Extra fields by keyword."""
    base = row(repo, number, **kwargs)
    base.update({"mode": "AFK", "category": "", "assignees": [], "blocked_by": [], "needs_owner": False,
                 "not_before": None, "open_sub_issues": 0, "source": "github"})
    return base


def advisory_body(vulnerable, patched):
    return "\n".join([
        "<!-- ghsa:GHSA-abcd-efgh-ijkl -->",
        "Dependabot alert for **left-pad**: a bug.",
        "",
        "- Severity: high",
        "- Vulnerable versions: {}".format(vulnerable),
        "- First patched version: {}".format(patched),
        "- Found in: `package.json`",
    ])


class AdvisoryBumpLeftToRenovate(unittest.TestCase):
    """example_conf/2222: queue --takeable leaves out an advisory a version bump clears, unless it needs code."""

    def advisory(self, vulnerable, patched):
        advisory = takeable_row("deanjstone/email", 16, labels=["mode:afk", "type:security"],
                                 title="security: advisory")
        advisory["body"] = advisory_body(vulnerable, patched)
        return advisory

    def test_non_breaking_bump_is_left_to_renovate(self):
        self.assertFalse(bl.takeable(self.advisory("< 2.3.1", "2.3.1")))

    def test_bump_within_the_same_major_range_is_left_to_renovate(self):
        self.assertFalse(bl.takeable(self.advisory(">= 2.0.0, <= 2.4.0", "2.4.1")))

    def test_no_patched_version_stays_takeable(self):
        self.assertTrue(bl.takeable(self.advisory("< 2.3.1", "none yet")))

    def test_breaking_major_bump_stays_takeable(self):
        self.assertTrue(bl.takeable(self.advisory("< 1.9.0", "2.0.0")))

    def test_unreadable_range_stays_takeable(self):
        self.assertTrue(bl.takeable(self.advisory("see the advisory", "2.3.1")))

    def test_non_advisory_security_issue_is_unchanged(self):
        plain = takeable_row("deanjstone/email", 40, labels=["mode:afk", "type:security"],
                             title="security: fix token check")
        plain["body"] = "Fix the token check."
        self.assertTrue(bl.takeable(plain))


class PriorityStatus(unittest.TestCase):
    """config#2462: the tick's read of the priority class for a list of refs (backlog-labels.py priority)."""

    def test_reports_each_ref_and_whether_priority_work_waits(self):
        rules = dict(PRIORITY_RULES, priority=dict(PRIORITY_RULES["priority"], paused=True))
        priority_row = under(takeable_row("acme-org/tracker", 68, labels=["mode:afk", "type:feat"]), PRIORITY_MAP)
        chore = takeable_row("deanjstone/argus", 9, labels=["mode:afk", "type:chore"])
        status = bl.priority_status([priority_row, chore], rules,
                                    ["deanjstone/tracker#68", "deanjstone/argus#9"], slotted=set())
        self.assertEqual(status, {"paused": True, "waiting": True, "waiting_count": 1, "finished_maps": [],
                                  "priority": {"deanjstone/tracker#68": True, "deanjstone/argus#9": False},
                                  "reasons": {"deanjstone/tracker#68": "ancestor", "deanjstone/argus#9": ""}})

    def test_nothing_waits_when_the_priority_row_is_already_slotted(self):
        rules = dict(PRIORITY_RULES, priority=dict(PRIORITY_RULES["priority"], paused=False))
        priority_row = under(takeable_row("acme-org/tracker", 68, labels=["mode:afk", "type:feat"]), PRIORITY_MAP)
        status = bl.priority_status([priority_row], rules, ["deanjstone/tracker#68"],
                                    slotted={"deanjstone/tracker#68"})
        self.assertEqual(status, {"paused": False, "waiting": False, "waiting_count": 0, "finished_maps": [],
                                  "priority": {"deanjstone/tracker#68": True},
                                  "reasons": {"deanjstone/tracker#68": "ancestor"}})

    def test_a_research_row_the_queue_skips_is_not_counted_as_waiting(self):
        """config#2670: the queue drops a research child whose findings are on the issue, so the count must too."""
        rules = dict(PRIORITY_RULES, priority=dict(PRIORITY_RULES["priority"], paused=True))
        research = under(takeable_row("deanjstone/argus", 2056, labels=["mode:afk", "wayfinder:research"]), PRIORITY_MAP)
        status = bl.priority_status([research], rules, ["deanjstone/argus#2056"], slotted=set(),
                                    research_reason=lambda row: "a findings comment is on the issue")
        self.assertEqual(status["waiting_count"], 0)
        self.assertFalse(status["waiting"])
        counted = bl.priority_status([research], rules, ["deanjstone/argus#2056"], slotted=set(),
                                     research_reason=lambda row: None)
        self.assertEqual(counted["waiting_count"], 1)

    def test_a_slot_lane_needs_owner_row_is_not_takeable_or_counted_as_waiting(self):
        """config#2822: a needs:owner GitHub issue is not takeable in any lane, so priority_status drops it too."""
        rules = dict(PRIORITY_RULES, priority=dict(PRIORITY_RULES["priority"], paused=True))
        waiting_bug = under(takeable_row("acme-org/tracker", 69, labels=["mode:afk", "type:bug", "needs:owner"]),
                            PRIORITY_MAP)
        ready_bug = under(takeable_row("acme-org/tracker", 70, labels=["mode:afk", "type:bug"]), PRIORITY_MAP)
        waiting_research = under(
            takeable_row("deanjstone/argus", 2057, labels=["mode:afk", "wayfinder:research", "needs:owner"]),
            PRIORITY_MAP)
        self.assertFalse(bl.takeable(waiting_bug, slotted=set()))
        self.assertFalse(bl.takeable(waiting_research, slotted=set()))
        self.assertTrue(bl.takeable(ready_bug, slotted=set()))
        status = bl.priority_status([waiting_bug], rules, ["deanjstone/tracker#69"], slotted=set())
        self.assertEqual(status["waiting_count"], 0)
        self.assertFalse(status["waiting"])
        self.assertTrue(status["priority"]["deanjstone/tracker#69"])
        counted = bl.priority_status([waiting_bug, ready_bug], rules,
                                     ["deanjstone/tracker#69", "deanjstone/tracker#70"], slotted=set())
        self.assertEqual(counted["waiting_count"], 1)
        self.assertTrue(counted["waiting"])

    def test_cli_accepts_no_refs_and_exits_zero(self):
        """config#2480: start_order reads the priority class with no refs when nothing is waiting to resume."""
        received = []

        def fake_priority(args):
            received.append(args.refs)
            return 0

        original = bl.cmd_priority
        bl.cmd_priority = fake_priority
        try:
            exit_code = bl.main(["priority"])
        finally:
            bl.cmd_priority = original
        self.assertEqual(exit_code, 0)
        self.assertEqual(received, [[]])


def search_node(repo, number, parent=None, author="deanjstone", state="OPEN"):
    """A search node as GraphQL returns it; `parent` is owner/repo#N, or None for no sub-issue link."""
    node = {"id": "I_{}_{}".format(repo, number), "number": number, "title": "Issue {}".format(number),
            "body": "", "url": "https://github.com/{}/issues/{}".format(repo, number), "state": state,
            "createdAt": "2026-10-01T00:00:00Z", "updatedAt": "2026-10-01T00:00:00Z", "issueType": None,
            "repository": {"nameWithOwner": repo}, "labels": {"nodes": [{"name": "wave:w1"}, {"name": "mode:afk"}]},
            "assignees": {"nodes": []}, "subIssuesSummary": None, "blockedBy": {"nodes": []},
            "author": {"login": author}, "parent": None}
    if parent:
        parent_repo, parent_number = parent.rsplit("#", 1)
        node["parent"] = {"number": int(parent_number), "repository": {"nameWithOwner": parent_repo},
                          "labels": {"nodes": []}}
    return node


class AncestorsThroughAnyOpenIssue(unittest.TestCase):
    """config#2682: a chain runs through every open issue the reader sees, not only the rows it keeps, so a
    grandchild of a listed map is in its class when the sub-map between them is out of scope or untrusted."""

    SCOPE = {"deanjstone/frontend"}
    TRUSTED = {"deanjstone"}

    def read(self, nodes):
        with mock.patch.object(bl, "search_open_nodes", lambda scope: nodes):
            return bl.read_open_issues(self.SCOPE, trusted=self.TRUSTED)

    def test_a_chain_runs_through_an_untrusted_sub_map_which_is_not_a_row(self):
        rows = self.read([search_node("deanjstone/frontend", 347, parent="deanjstone/tracker#121"),
                          search_node("acme-org/tracker", 121, parent="deanjstone/tracker#1", author="stranger")])
        self.assertEqual(refs(rows), ["frontend#347"])
        self.assertEqual(rows[0]["ancestors"], ["deanjstone/tracker#121", "deanjstone/tracker#1"])
        rules = {"priority": {"maps": ["deanjstone/tracker#1"], "labels": [], "issues": [], "paused": False}}
        self.assertEqual(bl.priority_reasons(rows, rules), {"deanjstone/frontend#347": "ancestor"})

    def test_a_chain_runs_through_a_sub_map_in_a_repo_outside_the_scope(self):
        rows = self.read([search_node("deanjstone/frontend", 347, parent="deanjstone/tracker#121"),
                          search_node("acme-org/tracker", 121, parent="deanjstone/tracker#1")])
        self.assertEqual(refs(rows), ["frontend#347"])
        self.assertEqual(rows[0]["ancestors"], ["deanjstone/tracker#121", "deanjstone/tracker#1"])

    def test_a_sibling_off_the_tree_keeps_an_empty_chain(self):
        rows = self.read([search_node("deanjstone/frontend", 347, parent="deanjstone/tracker#121"),
                          search_node("deanjstone/frontend", 348)])
        self.assertEqual({row["number"]: row["ancestors"] for row in rows},
                         {347: ["deanjstone/tracker#121"], 348: []})

    def test_a_cycle_ends_the_chain(self):
        rows = self.read([search_node("deanjstone/frontend", 1, parent="deanjstone/frontend#2"),
                          search_node("deanjstone/frontend", 2, parent="deanjstone/frontend#1")])
        by_number = {row["number"]: row for row in rows}
        self.assertEqual(by_number[1]["ancestors"], ["deanjstone/frontend#2"])
        self.assertEqual(by_number[2]["ancestors"], ["deanjstone/frontend#1"])

    def test_the_chain_stops_at_the_depth_bound(self):
        nodes = [search_node("deanjstone/frontend", number, parent="deanjstone/frontend#{}".format(number + 1))
                 for number in range(1, bl.ANCESTOR_LEVELS + 6)]
        rows = self.read(nodes)
        first = next(row for row in rows if row["number"] == 1)
        self.assertEqual(len(first["ancestors"]), bl.ANCESTOR_LEVELS)
        self.assertEqual(first["ancestors"][0], "deanjstone/frontend#2")


if __name__ == "__main__":
    unittest.main()
