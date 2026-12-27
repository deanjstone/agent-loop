"""hooks/directives_effective.py (example_conf#1096): time-boxed owner overrides.

`effective(data, now)` applies the live entries of the directives' optional
`overrides` list over the base keys and reports which entries applied and which
expired. A pure function: no clock, no files. Runs under pytest or
`python3 -m unittest tests.test_directives_effective` (CI runs it through bats).
"""
import contextlib
import importlib.util
import io
import json
import os
import stat
import tempfile
import unittest
import unittest.mock
from datetime import datetime, timedelta, timezone
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "hooks" / "directives_effective.py"
spec = importlib.util.spec_from_file_location("directives_effective", SCRIPT)
de = importlib.util.module_from_spec(spec)
spec.loader.exec_module(de)

AEDT = timezone(timedelta(hours=11))
NOW = datetime(2026, 11, 4, 12, 0, tzinfo=AEDT)


def entry(key, value, until="2026-11-04T18:00:00+11:00", reason="Owner, 4 Nov 2026 11:00 AEDT: \"example reason\""):
    return {"key": key, "value": value, "until": until, "reason": reason}


def base(**extra):
    data = {"version": 3, "cadence_minutes": 30, "max_slots": 2, "repo_holds": [], "take_next": [],
            "ordering": [], "host_caps": {"hstb": 2, "exhosta": 1}, "max_memory_pressure": 20}
    data.update(extra)
    return data


class Effective(unittest.TestCase):
    def test_absent_overrides_change_nothing(self):
        eff, applied, expired = de.effective(base(), NOW)
        self.assertEqual(eff, base())
        self.assertEqual((applied, expired), ([], []))

    def test_empty_or_null_overrides_change_nothing(self):
        for value in ([], None):
            eff, applied, expired = de.effective(base(overrides=value), NOW)
            self.assertEqual(eff, base())
            self.assertEqual((applied, expired), ([], []))

    def test_live_override_replaces_a_scalar(self):
        eff, applied, _ = de.effective(base(overrides=[entry("max_slots", 1)]), NOW)
        self.assertEqual(eff["max_slots"], 1)
        self.assertNotIn("overrides", eff)
        self.assertEqual([a["key"] for a in applied], ["max_slots"])

    def test_override_sets_a_key_the_base_leaves_out(self):
        eff, _, _ = de.effective(base(overrides=[entry("max_load", 3)]), NOW)
        self.assertEqual(eff["max_load"], 3)

    def test_expired_override_is_ignored_and_reported(self):
        old = entry("max_slots", 1, until="2026-11-04T11:59:59+11:00")
        eff, applied, expired = de.effective(base(overrides=[old]), NOW)
        self.assertEqual(eff["max_slots"], 2)
        self.assertEqual(applied, [])
        self.assertEqual([e["key"] for e in expired], ["max_slots"])

    def test_until_is_exclusive(self):
        edge = entry("max_slots", 1, until="2026-11-04T12:00:00+11:00")
        eff, applied, expired = de.effective(base(overrides=[edge]), NOW)
        self.assertEqual(eff["max_slots"], 2)
        self.assertEqual((len(applied), len(expired)), (0, 1))

    def test_until_compares_across_offsets(self):
        utc = entry("max_slots", 1, until="2026-11-04T01:00:01+00:00")
        eff, _, _ = de.effective(base(overrides=[utc]), NOW)
        self.assertEqual(eff["max_slots"], 1)
        gone = entry("max_slots", 1, until="2026-11-04T00:59:59+00:00")
        eff, _, _ = de.effective(base(overrides=[gone]), NOW)
        self.assertEqual(eff["max_slots"], 2)

    def test_host_caps_merge_per_host(self):
        eff, _, _ = de.effective(base(overrides=[entry("host_caps", {"hstb": 0})]), NOW)
        self.assertEqual(eff["host_caps"], {"hstb": 0, "exhosta": 1})

    def test_host_caps_override_with_no_base_caps(self):
        data = base()
        del data["host_caps"]
        eff, _, _ = de.effective(dict(data, overrides=[entry("host_caps", {"exhosta": 0})]), NOW)
        self.assertEqual(eff["host_caps"], {"exhosta": 0})

    def test_repo_holds_append_with_the_override_reason(self):
        held = {"repo": "deanjstone/budget", "reason": "base hold"}
        ov = entry("repo_holds", ["deanjstone/example_app_1"], reason="Owner: pause example_app_1")
        eff, _, _ = de.effective(base(repo_holds=[held], overrides=[ov]), NOW)
        self.assertEqual(eff["repo_holds"], [held, {"repo": "deanjstone/example_app_1", "reason": "Owner: pause example_app_1"}])

    def test_repo_holds_does_not_duplicate_a_base_hold(self):
        held = {"repo": "deanjstone/budget", "reason": "base hold"}
        eff, _, _ = de.effective(base(repo_holds=[held], overrides=[entry("repo_holds", ["deanjstone/budget"])]), NOW)
        self.assertEqual(eff["repo_holds"], [held])

    def test_lane_holds_override_is_carried_while_live(self):
        ov = entry("lane_holds", ["child"], reason="Owner, 10 Dec 2026 12:51 AEDT: pause research until 22:00")
        eff, applied, _ = de.effective(base(overrides=[ov]), NOW)
        self.assertEqual(eff["lane_holds"], ["child"])
        self.assertEqual(applied, [ov])

    def test_lane_holds_unions_live_entries_and_keeps_base_lanes(self):
        ov_child = entry("lane_holds", ["child"])
        ov_both = entry("lane_holds", ["child", "slot"])
        eff, _, _ = de.effective(base(lane_holds=["slot"], overrides=[ov_child, ov_both]), NOW)
        self.assertEqual(eff["lane_holds"], ["slot", "child"])

    def test_lane_holds_is_absent_when_expired(self):
        ov = entry("lane_holds", ["child"], until="2026-11-04T11:00:00+11:00")
        eff, applied, expired = de.effective(base(overrides=[ov]), NOW)
        self.assertNotIn("lane_holds", eff)
        self.assertEqual((applied, expired), ([], [ov]))

    def test_lane_holds_rejects_an_unknown_lane(self):
        bad = [entry("lane_holds", ["research"]), entry("lane_holds", []), entry("lane_holds", "child")]
        eff, applied, _ = de.effective(base(overrides=bad), NOW)
        self.assertNotIn("lane_holds", eff)
        self.assertEqual(applied, [])

    def test_later_entry_wins_among_live_scalars(self):
        eff, applied, _ = de.effective(base(overrides=[entry("max_slots", 1), entry("max_slots", 3)]), NOW)
        self.assertEqual(eff["max_slots"], 3)
        self.assertEqual(len(applied), 2)

    def test_expired_entry_beside_live_one_of_the_same_key(self):
        old = entry("max_slots", 1, until="2026-11-03T00:00:00+11:00")
        eff, applied, expired = de.effective(base(overrides=[old, entry("max_slots", 3)]), NOW)
        self.assertEqual(eff["max_slots"], 3)
        self.assertEqual((len(applied), len(expired)), (1, 1))

    def test_malformed_entries_are_ignored_not_applied(self):
        bad = [
            "max_slots",
            {"key": "max_slots", "value": 1},
            entry("max_slots", 1, until="2026-11-05"),
            entry("max_slots", 1, until="2026-11-05T00:00:00"),
            entry("cadence_minutes", 1),
            entry("max_slots", 0),
            entry("max_slots", True),
            entry("repo_holds", "deanjstone/budget"),
            entry("host_caps", {"mars": 1}),
            entry("max_memory_pressure", 150),
        ]
        eff, applied, expired = de.effective(base(overrides=bad), NOW)
        self.assertEqual(eff, base())
        self.assertEqual((applied, expired), ([], []))

    def test_ignore_weekly_budget_override_sets_the_flag_while_live(self):
        eff, applied, _ = de.effective(base(overrides=[entry("ignore_weekly_budget", True)]), NOW)
        self.assertIs(eff["ignore_weekly_budget"], True)
        self.assertEqual(len(applied), 1)

    def test_ignore_weekly_budget_is_absent_when_expired_or_not_set(self):
        old = entry("ignore_weekly_budget", True, until="2026-11-03T00:00:00+11:00")
        eff, applied, expired = de.effective(base(overrides=[old]), NOW)
        self.assertNotIn("ignore_weekly_budget", eff)
        self.assertEqual((applied, len(expired)), ([], 1))

    def test_ignore_weekly_budget_takes_only_true(self):
        for value in (False, 1, "true", None, {"on": True}):
            eff, applied, _ = de.effective(base(overrides=[entry("ignore_weekly_budget", value)]), NOW)
            self.assertNotIn("ignore_weekly_budget", eff, value)
            self.assertEqual(applied, [], value)

    def test_allow_lease_failover_override_sets_the_flag_while_live(self):
        eff, applied, _ = de.effective(base(overrides=[entry("allow_lease_failover", True)]), NOW)
        self.assertIs(eff["allow_lease_failover"], True)
        self.assertEqual([a["key"] for a in applied], ["allow_lease_failover"])

    def test_allow_lease_failover_is_absent_when_expired_or_not_set(self):
        old = entry("allow_lease_failover", True, until="2026-11-03T00:00:00+11:00")
        eff, applied, expired = de.effective(base(overrides=[old]), NOW)
        self.assertNotIn("allow_lease_failover", eff)
        self.assertEqual((applied, len(expired)), ([], 1))

    def test_allow_lease_failover_takes_only_true(self):
        for value in (False, 1, "true", None, {"on": True}):
            problems = de.entry_problems(entry("allow_lease_failover", value), 2)
            self.assertTrue(any("allow_lease_failover must be true" in p for p in problems), value)
            eff, applied, _ = de.effective(base(overrides=[entry("allow_lease_failover", value)]), NOW)
            self.assertNotIn("allow_lease_failover", eff, value)
            self.assertEqual(applied, [], value)

    def test_field_text_prints_a_boolean_as_json(self):
        self.assertEqual(de.field_text({"ignore_weekly_budget": True}, "ignore_weekly_budget"), "true")
        self.assertEqual(de.field_text({}, "ignore_weekly_budget"), "")

    def test_lift_budget_rung_override_is_carried_while_live(self):
        lift = {"slots": 2, "models": ["sonnet"], "weekly_ceiling_percent": 85}
        eff, applied, _ = de.effective(base(overrides=[entry("lift_budget_rung", lift)]), NOW)
        self.assertEqual(eff["lift_budget_rung"], lift)
        self.assertEqual(eff["max_slots"], 2)
        self.assertEqual([a["key"] for a in applied], ["lift_budget_rung"])

    def test_lift_budget_rung_models_default_to_both(self):
        lift = {"slots": 1, "weekly_ceiling_percent": 100}
        eff, applied, _ = de.effective(base(overrides=[entry("lift_budget_rung", lift)]), NOW)
        self.assertEqual(eff["lift_budget_rung"], lift)
        self.assertEqual(len(applied), 1)

    def test_lift_budget_rung_is_absent_when_expired(self):
        lift = {"slots": 2, "weekly_ceiling_percent": 85}
        old = entry("lift_budget_rung", lift, until="2026-11-03T00:00:00+11:00")
        eff, applied, expired = de.effective(base(overrides=[old]), NOW)
        self.assertNotIn("lift_budget_rung", eff)
        self.assertEqual((applied, len(expired)), ([], 1))

    def test_lift_budget_rung_takes_the_servers_rules(self):
        good = {"slots": 2, "models": ["sonnet", "haiku"], "weekly_ceiling_percent": 85}
        self.assertEqual(de.entry_problems(entry("lift_budget_rung", good), 2), [])
        cases = {
            "slots 0": dict(good, slots=0),
            "slots above max_slots": dict(good, slots=3),
            "slots bool": dict(good, slots=True),
            "slots float": dict(good, slots=1.5),
            "slots missing": {k: v for k, v in good.items() if k != "slots"},
            "ceiling 0": dict(good, weekly_ceiling_percent=0),
            "ceiling above 100": dict(good, weekly_ceiling_percent=101),
            "ceiling bool": dict(good, weekly_ceiling_percent=True),
            "ceiling missing": {k: v for k, v in good.items() if k != "weekly_ceiling_percent"},
            "models empty": dict(good, models=[]),
            "models opus": dict(good, models=["sonnet", "opus"]),
            "models string": dict(good, models="sonnet"),
            "unknown field": dict(good, extra=1),
            "not a mapping": 2,
            "list": [2],
        }
        for label, value in cases.items():
            problems = de.entry_problems(entry("lift_budget_rung", value), 2)
            self.assertTrue(any("lift_budget_rung" in p for p in problems), label)
            eff, applied, _ = de.effective(base(overrides=[entry("lift_budget_rung", value)]), NOW)
            self.assertNotIn("lift_budget_rung", eff, label)
            self.assertEqual(applied, [], label)

    def test_lift_budget_rung_slots_is_not_bounded_without_a_max_slots(self):
        lift = {"slots": 9, "weekly_ceiling_percent": 85}
        self.assertEqual(de.entry_problems(entry("lift_budget_rung", lift), None), [])

    def test_field_text_prints_the_lift_budget_rung_as_json(self):
        lift = {"slots": 2, "models": ["sonnet"], "weekly_ceiling_percent": 85}
        self.assertEqual(json.loads(de.field_text({"lift_budget_rung": lift}, "lift_budget_rung")), lift)
        self.assertEqual(de.field_text({}, "lift_budget_rung"), "")

    def test_budget_lift_scope_override_is_carried_while_live(self):
        scope = {"maps": ["acme-org/example_conf#1763"], "issues": ["acme-org/example_conf#1772"]}
        eff, applied, _ = de.effective(base(overrides=[entry("budget_lift_scope", scope)]), NOW)
        self.assertEqual(eff["budget_lift_scope"], scope)
        self.assertEqual([a["key"] for a in applied], ["budget_lift_scope"])

    def test_budget_lift_scope_takes_maps_or_issues_alone(self):
        for scope in ({"maps": ["deanjstone/atto#22"]}, {"issues": ["deanjstone/atto#22"]}):
            self.assertEqual(de.entry_problems(entry("budget_lift_scope", scope), 2), [], scope)

    def test_budget_lift_scope_is_absent_when_expired(self):
        old = entry("budget_lift_scope", {"maps": ["deanjstone/atto#22"]}, until="2026-11-03T00:00:00+11:00")
        eff, applied, expired = de.effective(base(overrides=[old]), NOW)
        self.assertNotIn("budget_lift_scope", eff)
        self.assertEqual((applied, len(expired)), ([], 1))

    def test_budget_lift_scope_rejects_a_malformed_value(self):
        cases = {
            "empty mapping": {},
            "empty lists": {"maps": [], "issues": []},
            "empty maps list": {"maps": []},
            "unknown field": {"maps": ["deanjstone/atto#22"], "repos": ["deanjstone/atto"]},
            "ref without a number": {"maps": ["deanjstone/atto"]},
            "ref without an owner": {"issues": ["atto#22"]},
            "ref with a url": {"issues": ["https://github.com/deanjstone/atto/issues/22"]},
            "ref not a string": {"issues": [22]},
            "list not a list": {"maps": "deanjstone/atto#22"},
            "not a mapping": ["deanjstone/atto#22"],
            "true": True,
        }
        for label, value in cases.items():
            problems = de.entry_problems(entry("budget_lift_scope", value), 2)
            self.assertTrue(any("budget_lift_scope" in p for p in problems), label)
            eff, applied, _ = de.effective(base(overrides=[entry("budget_lift_scope", value)]), NOW)
            self.assertNotIn("budget_lift_scope", eff, label)
            self.assertEqual(applied, [], label)

    def test_field_text_prints_the_budget_lift_scope_as_json(self):
        scope = {"maps": ["deanjstone/atto#22"], "issues": ["deanjstone/atto#30"]}
        self.assertEqual(json.loads(de.field_text({"budget_lift_scope": scope}, "budget_lift_scope")), scope)
        self.assertEqual(de.field_text({}, "budget_lift_scope"), "")

    def test_overrides_not_a_list_is_ignored(self):
        eff, applied, _ = de.effective(base(overrides={"key": "max_slots"}), NOW)
        self.assertEqual(eff, base())
        self.assertEqual(applied, [])

    def test_json_record_until_is_accepted(self):
        entry_ = de.directives_entry({"directives": {"version": 1, "record": {
            "max_slots": 2, "overrides": [entry("max_slots", 1)]}}})
        eff, applied, _ = de.effective(de.entry_data(entry_), NOW)
        self.assertEqual(eff["max_slots"], 1)
        self.assertEqual(len(applied), 1)


class Entry(unittest.TestCase):
    """The record has no `version` key: the tool result carries it (argus#1067)."""

    def test_entry_data_adds_the_version_to_the_record(self):
        got = de.entry_data(de.directives_entry({"directives": {"version": 22, "record": {"max_slots": 2}}}))
        self.assertEqual(got, {"max_slots": 2, "version": 22})

    def test_a_bare_entry_is_read_as_well_as_the_tool_result(self):
        self.assertEqual(de.directives_entry({"version": 3, "record": {"a": 1}})["version"], 3)

    def test_null_directives_is_an_error_naming_the_import(self):
        with self.assertRaisesRegex(ValueError, "no directives yet"):
            de.directives_entry({"directives": None})

    def test_a_malformed_entry_is_an_error(self):
        for bad in ({"directives": {"version": 1}}, {"directives": {"version": 0, "record": {}}},
                    {"directives": {"version": "2", "record": {}}}, {"directives": {"version": True, "record": {}}},
                    [], "x"):
            with self.assertRaises(ValueError, msg=repr(bad)):
                de.directives_entry(bad)

    def test_load_entry_from_a_file_and_its_failures(self):
        with tempfile.TemporaryDirectory() as work:
            good = os.path.join(work, "good.json")
            Path(good).write_text(json.dumps({"directives": {"version": 4, "record": {"max_slots": 1}}}))
            self.assertEqual(de.load_entry(good)["version"], 4)
            bad = os.path.join(work, "bad.json")
            Path(bad).write_text("---\nversion: 4\n---\n")
            with self.assertRaisesRegex(ValueError, "not JSON"):
                de.load_entry(bad)
            with self.assertRaisesRegex(ValueError, "cannot read"):
                de.load_entry(os.path.join(work, "absent.json"))


CURL_STUB = """#!/usr/bin/env bash
printf '%s\\n' "$@" > "$STUB/args"
for a in "$@"; do case "$a" in @*) cp "${a#@}" "$STUB/header" ;; esac; done
prev=""
for a in "$@"; do [ "$prev" = --data-binary ] && printf '%s' "$a" > "$STUB/body"; prev="$a"; done
[ -f "$STUB/curl_fails" ] && { echo "curl: (7) Failed to connect" >&2; exit 7; }
cat "$STUB/response"
printf '\\n%s' "$(cat "$STUB/code")"
"""


class Fetch(unittest.TestCase):
    """fetch_tool_result: a stateless POST <url>/mcp with the afk token, through curl."""

    def setUp(self):
        self.work = tempfile.TemporaryDirectory()
        self.addCleanup(self.work.cleanup)
        self.stub = os.path.join(self.work.name, "stub")
        self.tokens = os.path.join(self.work.name, "tokens")
        os.makedirs(self.stub)
        os.makedirs(self.tokens)
        curl = os.path.join(self.stub, "curl")
        Path(curl).write_text(CURL_STUB)
        os.chmod(curl, os.stat(curl).st_mode | stat.S_IXUSR)
        Path(os.path.join(self.tokens, "afk.token")).write_text("tok-afk-SECRET-0123456789\n")
        self.set_answer(200, {"directives": {"version": 22, "record": {"max_slots": 2}}})
        env = {"PATH": self.stub + os.pathsep + os.environ["PATH"], "STUB": self.stub,
               "LOOP_WAKE_URL": "https://loop-state.test:3791/", "LOOP_WAKE_TOKEN_DIR": self.tokens}
        patcher = unittest.mock.patch.dict(os.environ, env)
        patcher.start()
        self.addCleanup(patcher.stop)

    def set_answer(self, code, payload, error=False):
        text = payload if isinstance(payload, str) else json.dumps(payload)
        result = {"content": [{"type": "text", "text": text}]}
        if error:
            result["isError"] = True
        Path(os.path.join(self.stub, "response")).write_text(json.dumps({"result": result, "jsonrpc": "2.0", "id": 1}))
        Path(os.path.join(self.stub, "code")).write_text(str(code))

    def read(self, name):
        return Path(self.stub, name).read_text()

    def test_calls_directives_read_on_mcp_with_the_token_in_a_header_file(self):
        result = de.fetch_tool_result()
        self.assertEqual(result["directives"]["version"], 22)
        args = self.read("args").split("\n")
        self.assertIn("https://loop-state.test:3791/mcp", args)
        body = json.loads(self.read("body"))
        self.assertEqual((body["method"], body["params"]["name"]), ("tools/call", "directives_read"))
        self.assertEqual(self.read("header").strip(), "Authorization: Bearer tok-afk-SECRET-0123456789")
        self.assertNotIn("SECRET", self.read("args"))
        self.assertIn("Accept: application/json, text/event-stream", args)

    def test_a_missing_or_blank_token_is_an_error(self):
        Path(os.path.join(self.tokens, "afk.token")).write_text("\n")
        with self.assertRaisesRegex(ValueError, "is blank"):
            de.fetch_tool_result()
        os.remove(os.path.join(self.tokens, "afk.token"))
        with self.assertRaisesRegex(ValueError, "no afk token"):
            de.fetch_tool_result()

    def test_an_unreachable_loop_state_is_an_error(self):
        Path(self.stub, "curl_fails").touch()
        with self.assertRaisesRegex(ValueError, "unreachable.*Failed to connect"):
            de.fetch_tool_result()

    def test_a_non_2xx_answer_is_an_error(self):
        self.set_answer(401, {"error": "unauthorized"})
        with self.assertRaisesRegex(ValueError, "HTTP 401"):
            de.fetch_tool_result()

    def test_a_refused_tool_call_is_an_error(self):
        self.set_answer(200, "no such tool", error=True)
        with self.assertRaisesRegex(ValueError, "refused"):
            de.fetch_tool_result()

    def test_an_answer_that_is_not_a_tool_result_is_an_error(self):
        self.set_answer(200, "ignored")
        Path(os.path.join(self.stub, "response")).write_text("<html>proxy error</html>")
        with self.assertRaisesRegex(ValueError, "something other than a tool result"):
            de.fetch_tool_result()

    def test_null_directives_from_loop_state_stops_the_read(self):
        self.set_answer(200, {"directives": None})
        with self.assertRaisesRegex(ValueError, "no directives yet"):
            de.load_entry()

    def test_arguments_go_in_the_tool_call(self):
        de.fetch_tool_result(arguments={"version": 3})
        self.assertEqual(json.loads(self.read("body"))["params"]["arguments"], {"version": 3})
        de.fetch_tool_result(arguments={"history": True})
        self.assertEqual(json.loads(self.read("body"))["params"]["arguments"], {"history": True})
        de.fetch_tool_result()
        self.assertEqual(json.loads(self.read("body"))["params"]["arguments"], {})

    def test_raw_prints_the_tool_result_for_a_version_or_the_history(self):
        self.set_answer(200, {"directives": {"version": 3, "record": {}}, "history": [{"version": 3}]})
        for argv, expected in ((["--raw", "--history"], {"history": True}), (["--raw", "--version", "3"], {"version": 3}),
                               (["--raw"], {})):
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                self.assertEqual(de.main(argv), 0)
            self.assertEqual(json.loads(out.getvalue())["directives"]["version"], 3)
            self.assertEqual(json.loads(self.read("body"))["params"]["arguments"], expected)

    def test_raw_fails_with_a_reason_when_loop_state_does_not_answer(self):
        Path(self.stub, "curl_fails").touch()
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            self.assertEqual(de.main(["--raw", "--history"]), 1)
        self.assertIn("unreachable", err.getvalue())

    def test_raw_cannot_be_combined_with_file_or_save(self):
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(de.main(["--raw", "--file", "x.json"]), 64)
            self.assertEqual(de.main(["--version", "3"]), 64)


class LoopStateUrl(unittest.TestCase):
    """loop_state_url: the one place the loop-state base URL is resolved (example_conf#1492)."""

    def setUp(self):
        home = tempfile.TemporaryDirectory()
        self.addCleanup(home.cleanup)
        self.home = home.name
        env = {"HOME": self.home}
        patcher = unittest.mock.patch.dict(os.environ, env, clear=True)
        patcher.start()
        self.addCleanup(patcher.stop)

    def plant(self, name):
        directory = Path(self.home, ".argus", "private")
        directory.mkdir(parents=True, exist_ok=True)
        (directory / de.EXHOSTA_HOST_KEY).write_text(name + "\n")

    def test_the_url_variable_wins_everywhere(self):
        os.environ["LOOP_WAKE_URL"] = "https://set.test:3791/"
        self.plant("file.test")
        for host in ("exhosta", "hstb"):
            self.assertEqual(de.loop_state_url(host), "https://set.test:3791")

    def test_the_private_value_beats_the_local_fallback(self):
        self.plant("file.test")
        self.assertEqual(de.loop_state_url("exhosta"), "https://file.test:3791")
        os.environ[de.EXHOSTA_HOST_KEY] = "env.test"
        self.assertEqual(de.loop_state_url("exhosta"), "https://env.test:3791")

    def test_exhosta_with_neither_reads_the_local_server(self):
        self.assertEqual(de.loop_state_url("exhosta"), "http://127.0.0.1:3791")

    def test_the_local_address_has_an_override(self):
        os.environ["LOOP_STATE_LOCAL_URL"] = "http://127.0.0.1:4999/"
        self.assertEqual(de.loop_state_url("exhosta"), "http://127.0.0.1:4999")

    def test_hstb_with_neither_has_no_url_and_never_tries_localhost(self):
        os.environ["LOOP_STATE_LOCAL_URL"] = "http://127.0.0.1:4999"
        self.assertEqual(de.loop_state_url("hstb"), "")

    def test_the_host_defaults_to_loop_wake_host_then_the_machine(self):
        os.environ["LOOP_WAKE_HOST"] = "exhosta"
        self.assertEqual(de.loop_state_url(), "http://127.0.0.1:3791")
        os.environ["LOOP_WAKE_HOST"] = "hstb"
        self.assertEqual(de.loop_state_url(), "")
        del os.environ["LOOP_WAKE_HOST"]
        with unittest.mock.patch("socket.gethostname", return_value="exhosta"):
            self.assertEqual(de.loop_state_url(), "http://127.0.0.1:3791")
        with unittest.mock.patch("socket.gethostname", return_value="HOST-HSTC"):
            self.assertEqual(de.loop_state_url(), "")

    def test_the_fetch_says_no_url_on_hstb_and_names_the_local_server_on_exhosta(self):
        os.environ["LOOP_WAKE_HOST"] = "hstb"
        with self.assertRaisesRegex(ValueError, "no loop-state URL"):
            de.fetch_tool_result()

    def test_the_cli_prints_the_url_or_exits_1_with_the_reason(self):
        os.environ["LOOP_WAKE_HOST"] = "exhosta"
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(de.main(["--loop-state-url"]), 0)
        self.assertEqual(out.getvalue().strip(), "http://127.0.0.1:3791")
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            self.assertEqual(de.main(["--loop-state-url", "--host", "hstb"]), 1)
        self.assertEqual(out.getvalue(), "")
        self.assertIn("no loop-state URL", err.getvalue())


GATES = {"max_load": 6, "max_io_pressure": 40, "max_memory_pressure": 20}


def gated(**extra):
    return base(**dict(GATES, host_gates={"exhosta": {"max_load": 10, "max_memory_pressure": 30},
                                          "hstb": {"max_io_pressure": 60}}, **extra))


class HostGates(unittest.TestCase):
    """host_gates (example_conf#1097): a host's entry overrides the top-level gate on that host."""

    def test_host_entry_overrides_the_top_level_value(self):
        eff = de.resolve_host(de.effective(gated(), NOW)[0], "exhosta")
        self.assertEqual((eff["max_load"], eff["max_memory_pressure"]), (10, 30))

    def test_a_gate_the_host_entry_leaves_out_falls_back_to_the_top_level(self):
        eff = de.resolve_host(de.effective(gated(), NOW)[0], "exhosta")
        self.assertEqual(eff["max_io_pressure"], 40)

    def test_a_host_with_no_entry_reads_the_top_level_values(self):
        data = base(**dict(GATES, host_gates={"exhosta": {"max_load": 10}}))
        eff = de.resolve_host(data, "hstb")
        self.assertEqual({k: eff[k] for k in GATES}, GATES)

    def test_no_host_gates_key_changes_nothing(self):
        data = base(**GATES)
        self.assertEqual(de.resolve_host(data, "exhosta"), dict(data, host="exhosta"))

    def test_a_gate_set_only_in_the_host_entry_applies_on_that_host_alone(self):
        data = base(host_gates={"exhosta": {"max_io_pressure": 55}})
        self.assertEqual(de.resolve_host(data, "exhosta")["max_io_pressure"], 55)
        self.assertNotIn("max_io_pressure", de.resolve_host(data, "hstb"))

    def test_resolved_output_drops_host_gates_and_records_the_host(self):
        eff = de.resolve_host(gated(), "exhosta")
        self.assertNotIn("host_gates", eff)
        self.assertEqual(eff["host"], "exhosta")

    def test_resolving_does_not_modify_the_input(self):
        data = gated()
        de.resolve_host(data, "exhosta")
        self.assertEqual(data, gated())

    def test_a_live_override_of_a_gate_wins_over_every_host_entry(self):
        eff, _, _ = de.effective(gated(overrides=[entry("max_load", 3)]), NOW)
        for host in ("exhosta", "hstb"):
            self.assertEqual(de.resolve_host(eff, host)["max_load"], 3)
        self.assertEqual(de.resolve_host(eff, "exhosta")["max_memory_pressure"], 30)

    def test_an_expired_override_leaves_the_host_entry_in_force(self):
        old = entry("max_load", 3, until="2026-11-04T11:00:00+11:00")
        eff, _, _ = de.effective(gated(overrides=[old]), NOW)
        self.assertEqual(de.resolve_host(eff, "exhosta")["max_load"], 10)

    def test_effective_keeps_host_gates_for_the_other_gates(self):
        eff, _, _ = de.effective(gated(overrides=[entry("max_load", 3)]), NOW)
        self.assertEqual(eff["host_gates"], {"exhosta": {"max_memory_pressure": 30},
                                              "hstb": {"max_io_pressure": 60}})

    def test_host_gates_problems(self):
        self.assertEqual(de.host_gates_problems(gated()), [])
        self.assertEqual(de.host_gates_problems(base()), [])
        bad = [
            ("not a mapping", [], "host_gates must be a mapping of hstb and/or exhosta"),
            ("empty", {}, "host_gates must be a mapping of hstb and/or exhosta"),
            ("unknown host", {"mac": {"max_load": 3}}, "host_gates must be a mapping of hstb and/or exhosta"),
            ("empty entry", {"exhosta": {}}, "host_gates.exhosta must be a mapping of max_load"),
            ("unknown gate", {"exhosta": {"max_slots": 1}}, "host_gates.exhosta must be a mapping of max_load"),
            ("load", {"exhosta": {"max_load": 0}}, "host_gates.exhosta.max_load must be a positive number"),
            ("io", {"exhosta": {"max_io_pressure": 101}}, "host_gates.exhosta.max_io_pressure must be a percentage"),
            ("mem", {"hstb": {"max_memory_pressure": True}}, "host_gates.hstb.max_memory_pressure must be a percentage"),
        ]
        for label, value, expect in bad:
            with self.subTest(label):
                found = de.host_gates_problems(base(host_gates=value))
                self.assertTrue(any(expect in p for p in found), found)


class QuietWindow(unittest.TestCase):
    """host_gates.<host>.quiet_window: the Sydney-time window a host starts no new slot in."""

    def minutes(self, hhmm):
        hours, mins = hhmm.split(":")
        return int(hours) * 60 + int(mins)

    def test_the_default_is_00_30_to_05_00(self):
        self.assertEqual(de.DEFAULT_QUIET_WINDOW, "00:30-05:00")
        self.assertEqual(de.parse_quiet_window(de.DEFAULT_QUIET_WINDOW), (30, 300))

    def test_a_same_day_window_includes_its_start_and_excludes_its_end(self):
        window = de.parse_quiet_window("04:00-05:00")
        for hhmm, inside in (("03:59", False), ("04:00", True), ("04:59", True), ("05:00", False), ("12:00", False)):
            with self.subTest(hhmm):
                self.assertEqual(de.in_quiet_window(self.minutes(hhmm), window), inside)

    def test_a_window_spanning_midnight_wraps(self):
        window = de.parse_quiet_window("23:00-05:00")
        for hhmm, inside in (("22:59", False), ("23:00", True), ("23:59", True), ("00:00", True),
                             ("04:59", True), ("05:00", False), ("12:00", False)):
            with self.subTest(hhmm):
                self.assertEqual(de.in_quiet_window(self.minutes(hhmm), window), inside)

    def test_malformed_windows_do_not_parse(self):
        for value in ("", "0430-0500", "4:00-05:00", "04:00-5:00", "04:00", "04:00-05:00-06:00", "24:00-05:00",
                      "04:60-05:00", "04:00-25:00", "04:00–05:00", "04:00-04:00", " 04:00-05:00", 400, True, None, ["04:00-05:00"]):
            with self.subTest(repr(value)):
                self.assertIsNone(de.parse_quiet_window(value))

    def test_effective_window_reads_the_host_entry_else_the_default(self):
        eff = de.resolve_host(base(host_gates={"hstb": {"quiet_window": "04:00-05:00"}}), "hstb")
        self.assertEqual(eff["quiet_window"], "04:00-05:00")
        eff = de.resolve_host(base(host_gates={"hstb": {"quiet_window": "04:00-05:00"}}), "exhosta")
        self.assertNotIn("quiet_window", eff)
        self.assertEqual(de.effective_quiet_window(eff), (30, 300))
        self.assertEqual(de.effective_quiet_window(de.resolve_host(base(host_gates={"hstb": {"quiet_window": "04:00-05:00"}}), "hstb")), (240, 300))

    def test_a_malformed_window_in_the_record_falls_back_to_the_default(self):
        self.assertEqual(de.effective_quiet_window({"quiet_window": "nonsense"}), (30, 300))

    def test_quiet_window_is_a_valid_host_gates_key(self):
        data = base(host_gates={"hstb": {"quiet_window": "04:00-05:00"}, "exhosta": {"max_load": 3}})
        self.assertEqual(de.host_gates_problems(data), [])
        data = base(host_gates={"hstb": {"quiet_window": "23:00-05:00", "max_load": 8}})
        self.assertEqual(de.host_gates_problems(data), [])

    def test_a_malformed_quiet_window_is_a_problem(self):
        for value in ("04:00", "25:00-05:00", "04:00-04:00", 4, "", None):
            with self.subTest(repr(value)):
                found = de.host_gates_problems(base(host_gates={"hstb": {"quiet_window": value}}))
                self.assertTrue(any("host_gates.hstb.quiet_window must be HH:MM-HH:MM" in p for p in found), found)

    def test_quiet_window_is_not_an_override_key(self):
        found = de.entry_problems(entry("quiet_window", "04:00-05:00"), 2)
        self.assertTrue(any("key must be one of" in p for p in found), found)

    def test_a_live_override_of_a_gate_keeps_the_quiet_window(self):
        data = base(host_gates={"hstb": {"quiet_window": "04:00-05:00", "max_load": 8}}, overrides=[entry("max_load", 3)])
        eff, _, _ = de.effective(data, NOW)
        self.assertEqual(eff["host_gates"], {"hstb": {"quiet_window": "04:00-05:00"}})
        self.assertEqual(de.resolve_host(eff, "hstb")["quiet_window"], "04:00-05:00")

    def test_the_cli_prints_the_quiet_window_field(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "d.json"
            path.write_text(json.dumps({"version": 1, "record": base(host_gates={"hstb": {"quiet_window": "04:00-05:00"}})}))
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                self.assertEqual(de.main(["--file", str(path), "--host", "hstb", "--field", "quiet_window", "--now", "2026-11-04T12:00:00+11:00"]), 0)
            self.assertEqual(out.getvalue().strip(), "04:00-05:00")


class Problems(unittest.TestCase):
    def problems(self, overrides, **extra):
        return de.override_problems(base(overrides=overrides, **extra))

    def test_valid_entries_pass(self):
        ovs = [entry("max_slots", 1), entry("host_caps", {"hstb": 0}), entry("max_load", 4.5),
               entry("max_memory_pressure", 10), entry("max_io_pressure", 30),
               entry("repo_holds", ["deanjstone/example_app_1"])]
        self.assertEqual(self.problems(ovs), [])

    def test_absent_key_passes(self):
        self.assertEqual(de.override_problems(base()), [])

    def test_overrides_must_be_a_list(self):
        self.assertTrue(self.problems({"key": "max_slots"}))

    def test_unknown_key_fails(self):
        self.assertTrue(any("key" in p for p in self.problems([entry("cadence_minutes", 10)])))

    def test_until_needs_an_offset(self):
        self.assertTrue(any("until" in p for p in self.problems([entry("max_slots", 1, until="2026-11-04T18:00:00")])))
        self.assertTrue(any("until" in p for p in self.problems([entry("max_slots", 1, until="2026-11-04")])))
        self.assertTrue(any("until" in p for p in self.problems([entry("max_slots", 1, until="soon")])))
        self.assertTrue(any("until" in p for p in self.problems([entry("max_slots", 1, until=None)])))

    def test_reason_must_be_non_empty(self):
        self.assertTrue(any("reason" in p for p in self.problems([entry("max_slots", 1, reason="  ")])))
        self.assertTrue(any("reason" in p for p in self.problems([entry("max_slots", 1, reason=None)])))

    def test_extra_or_missing_fields_fail(self):
        extra = dict(entry("max_slots", 1), note="x")
        self.assertTrue(self.problems([extra]))
        self.assertTrue(self.problems([{"key": "max_slots", "until": "2026-11-04T18:00:00+11:00", "reason": "r"}]))

    def test_values_are_checked_per_key(self):
        for key, value in (("max_slots", 0), ("max_slots", "one"), ("max_load", -1), ("max_memory_pressure", 0),
                           ("max_io_pressure", 101), ("host_caps", {}), ("host_caps", {"hstb": -1}),
                           ("host_caps", {"hstb": 9}), ("host_caps", {"mars": 1}), ("repo_holds", []),
                           ("repo_holds", ["not a repo"]), ("repo_holds", "deanjstone/x")):
            self.assertTrue(self.problems([entry(key, value)]), "{}={!r} should fail".format(key, value))

    def test_expired_entries_are_still_validated(self):
        self.assertTrue(self.problems([entry("max_slots", 0, until="2020-01-01T00:00:00+00:00")]))


class PaceSlotBonus(unittest.TestCase):
    """pace_slot_bonus {below_pace, total_cap} is a top-level key with loop-state's rules (argus#64, example_conf#1649)."""

    def test_valid_mappings_have_no_problem(self):
        for value in ({"below_pace": 1.0, "total_cap": 3}, {"below_pace": 1, "total_cap": 2},
                      {"below_pace": 0.5, "total_cap": 9}):
            self.assertEqual(de.pace_slot_bonus_problems(base(pace_slot_bonus=value)), [], value)

    def test_absent_has_no_problem(self):
        self.assertEqual(de.pace_slot_bonus_problems(base()), [])

    def test_bad_values_fail_naming_the_key(self):
        for value in (None, 3, "3", [], {}, {"below_pace": 1.0}, {"total_cap": 3},
                      {"below_pace": 0, "total_cap": 3}, {"below_pace": -1, "total_cap": 3},
                      {"below_pace": True, "total_cap": 3}, {"below_pace": "1", "total_cap": 3},
                      {"below_pace": float("inf"), "total_cap": 3},
                      {"below_pace": 1.0, "total_cap": 0}, {"below_pace": 1.0, "total_cap": 2.5},
                      {"below_pace": 1.0, "total_cap": True}, {"below_pace": 1.0, "total_cap": "3"},
                      {"below_pace": 1.0, "total_cap": 1},
                      {"below_pace": 1.0, "total_cap": 3, "extra": 1}):
            found = de.pace_slot_bonus_problems(base(pace_slot_bonus=value))
            self.assertTrue(found and all("pace_slot_bonus" in p for p in found), "{!r} should fail".format(value))

    def test_total_cap_must_be_at_least_max_slots(self):
        self.assertEqual(de.pace_slot_bonus_problems(base(max_slots=3, pace_slot_bonus={"below_pace": 1, "total_cap": 3})), [])
        found = de.pace_slot_bonus_problems(base(max_slots=3, pace_slot_bonus={"below_pace": 1, "total_cap": 2}))
        self.assertTrue(any("at least max_slots" in p for p in found), found)

    def test_effective_carries_the_key_unchanged(self):
        bonus = {"below_pace": 1.0, "total_cap": 3}
        eff, applied, _ = de.effective(base(pace_slot_bonus=bonus), NOW)
        self.assertEqual(eff["pace_slot_bonus"], bonus)
        self.assertEqual(applied, [])

    def test_field_prints_it_as_json(self):
        bonus = {"below_pace": 1.0, "total_cap": 3}
        self.assertEqual(json.loads(de.field_text({"pace_slot_bonus": bonus}, "pace_slot_bonus")), bonus)
        self.assertEqual(de.field_text({}, "pace_slot_bonus"), "")


class WorkerModelDefault(unittest.TestCase):
    """worker_model_default {model, until} is a top-level key (example_conf#1835): the default worker model while live."""

    NOW = datetime(2026, 11, 30, 1, 0, tzinfo=timezone.utc)

    def test_valid_mappings_have_no_problem(self):
        for value in ({"model": "haiku", "until": "2026-12-02T21:00:00Z"},
                      {"model": "sonnet", "until": "2026-12-03T08:00:00+11:00"},
                      {"model": "antigravity", "until": "2026-12-28T07:45:00+11:00"}):
            self.assertEqual(de.worker_model_default_problems(base(worker_model_default=value)), [], value)

    def test_live_antigravity_worker_model_default_and_expiry(self):
        data = base(worker_model_default={"model": "antigravity", "until": "2026-12-28T07:45:00+11:00"})
        self.assertEqual(de.live_worker_model_default(data, datetime(2026, 12, 26, 15, 30, tzinfo=AEDT)), "antigravity")
        self.assertIsNone(de.live_worker_model_default(data, datetime(2026, 12, 28, 7, 45, tzinfo=AEDT)))

    def test_live_provider_order_reads_worker_model_default_standing_orders_and_ordering(self):
        live_now = datetime(2026, 12, 26, 15, 30, tzinfo=AEDT)
        expired_now = datetime(2026, 12, 28, 7, 45, tzinfo=AEDT)
        wmd = base(worker_model_default={"model": "antigravity", "until": "2026-12-28T07:45:00+11:00"})
        self.assertEqual(de.live_provider_order(wmd, live_now)["provider"], "antigravity")
        self.assertIsNone(de.live_provider_order(wmd, expired_now))

        so = {
            "order": "Until the Antigravity weekly reset (about Mon 28 Dec 2026 07:45 AEDT), start every new or resumed "
                     "slot worker on antigravity, Gemini pool only, before free OpenCode models, Claude and claude-api. "
                     "Do not use the Antigravity Claude and GPT pool.",
            "owner_quote": "example quote",
            "at": "2026-12-26T14:48:00+11:00",
            "until": "2026-12-28T07:45:00+11:00",
        }
        self.assertEqual(de.live_provider_order(base(standing_orders=[so]), live_now)["provider"], "antigravity")
        self.assertIsNone(de.live_provider_order(base(standing_orders=[so]), expired_now))

        negated = [
            {"order": "Do not start slot workers on antigravity until Monday.", "owner_quote": "no agy",
             "at": "2026-12-26T14:48:00+11:00", "until": "2026-12-28T07:45:00+11:00"},
            {"order": "Never start a Gemini worker or delegate with its folder at or below ~/aquila.",
             "owner_quote": "Written rule", "at": "2026-12-14T12:26:00+11:00"},
        ]
        self.assertIsNone(de.live_provider_order(base(standing_orders=negated), live_now))
        self.assertEqual(de.live_provider_order(base(ordering=["Slots prefer antigravity"]), live_now)["provider"],
                         "antigravity")
        self.assertIsNone(de.live_provider_order(base(ordering=["Slots prefer opencode"]), live_now))

    def test_absent_has_no_problem(self):
        self.assertEqual(de.worker_model_default_problems(base()), [])

    def test_bad_values_fail_naming_the_key(self):
        for value in (None, "haiku", [], {}, {"model": "haiku"}, {"until": "2026-12-02T21:00:00Z"},
                      {"model": "opus", "until": "2026-12-02T21:00:00Z"},
                      {"model": "gpt", "until": "2026-12-02T21:00:00Z"},
                      {"model": "haiku", "until": "2026-12-02T21:00:00"},
                      {"model": "haiku", "until": "tomorrow"},
                      {"model": "haiku", "until": "2026-12-02T21:00:00Z", "reason": "x"}):
            found = de.worker_model_default_problems(base(worker_model_default=value))
            self.assertTrue(found and all("worker_model_default" in p for p in found), "{!r} should fail".format(value))

    def test_live_model_is_returned_before_until(self):
        data = base(worker_model_default={"model": "haiku", "until": "2026-12-02T21:00:00Z"})
        self.assertEqual(de.live_worker_model_default(data, self.NOW), "haiku")

    def test_expired_at_or_after_until_and_absent_are_none(self):
        data = base(worker_model_default={"model": "haiku", "until": "2026-12-02T21:00:00Z"})
        self.assertIsNone(de.live_worker_model_default(data, datetime(2026, 12, 2, 21, 0, tzinfo=timezone.utc)))
        self.assertIsNone(de.live_worker_model_default(base(), self.NOW))

    def test_effective_carries_the_key_unchanged(self):
        value = {"model": "haiku", "until": "2026-12-02T21:00:00Z"}
        result, _, _ = de.effective(base(worker_model_default=value), self.NOW)
        self.assertEqual(result["worker_model_default"], value)


class StandingOrders(unittest.TestCase):
    """standing_orders (argus#72, example_conf#1623): [{order, owner_quote, at, until?}]."""

    NOW = datetime(2026, 11, 24, 0, 0, tzinfo=timezone.utc)

    def test_absent_or_valid_lists_have_no_problem(self):
        self.assertEqual(de.standing_orders_problems(base()), [])
        self.assertEqual(de.standing_orders_problems(base(standing_orders=[])), [])
        valid = [
            {"order": "Keep Haiku on docs", "owner_quote": "Haiku for docs", "at": "2026-11-23T05:33:00+11:00"},
            {"order": "Pause merges", "owner_quote": "Hold merges tonight", "at": "2026-11-23T20:00:00+11:00",
             "until": "2026-11-25T05:00:00+11:00"},
        ]
        self.assertEqual(de.standing_orders_problems(base(standing_orders=valid)), [])

    def test_bad_values_fail_naming_standing_orders(self):
        bad_lists = (
            "not a list",
            ["not a dict"],
            [{"order": "x", "at": "2026-11-23T05:33:00+11:00"}],
            [{"order": "", "owner_quote": "q", "at": "2026-11-23T05:33:00+11:00"}],
            [{"order": "x", "owner_quote": "  ", "at": "2026-11-23T05:33:00+11:00"}],
            [{"order": "x", "owner_quote": "q", "at": "2026-11-23T05:33:00"}],
            [{"order": "x", "owner_quote": "q", "at": "2026-11-23T05:33:00+11:00", "until": "bad"}],
            [{"order": "x", "owner_quote": "q", "at": "2026-11-23T05:33:00+11:00", "until": "2026-11-23T05:33:00+11:00"}],
            [{"order": "x", "owner_quote": "q", "at": "2026-11-23T05:33:00+11:00", "extra": 1}],
        )
        for value in bad_lists:
            found = de.standing_orders_problems(base(standing_orders=value))
            self.assertTrue(found and all("standing_orders" in p for p in found), "{!r} should fail".format(value))

    def test_live_standing_orders_keeps_unexpired_in_order_and_drops_expired_or_malformed(self):
        permanent = {"order": "First", "owner_quote": "q1", "at": "2026-11-23T05:33:00+11:00"}
        expired = {"order": "Old", "owner_quote": "q2", "at": "2026-11-23T05:33:00+11:00", "until": "2026-11-24T00:00:00Z"}
        active = {"order": "Second", "owner_quote": "q3", "at": "2026-11-23T05:33:00+11:00", "until": "2026-11-24T00:00:01Z"}
        malformed = {"order": "Bad", "at": "2026-11-23T05:33:00+11:00"}
        data = base(standing_orders=[permanent, expired, malformed, active])
        self.assertEqual(de.live_standing_orders(data, self.NOW), [permanent, active])
        self.assertEqual(de.live_standing_orders(base(), self.NOW), [])

    def test_card_push_hold_reads_only_a_live_standing_order_that_holds_card_pushes(self):
        hold = {"order": "Keep raising flags, but send no push and no [tick-report] item for a card "
                         "unless it is critical for security or a dependency for further critical-path work.",
                "owner_quote": "hold card pushes", "at": "2026-12-24T08:30:00+11:00"}
        do_not = {"order": "Do not push for a card while the owner holds approvals.",
                  "owner_quote": "no notifications", "at": "2026-12-24T08:30:00+11:00"}
        unrelated = {"order": "The tick sends the owner a brrr-notify push itself when it raises a new or "
                              "replacement promotion card: one push per tick with a summary, never critical "
                              "level, --open-thread the owner chat, none during quiet hours.",
                     "owner_quote": "push cards", "at": "2026-12-21T07:33:00+11:00"}
        expired = {"order": "Send no push for a card until tomorrow.", "owner_quote": "hold card pushes",
                   "at": "2026-12-23T08:30:00+11:00", "until": "2026-12-24T00:00:00Z"}
        self.assertTrue(de.card_push_held(base(standing_orders=[hold]), self.NOW))
        self.assertTrue(de.card_push_held(base(standing_orders=[do_not]), self.NOW))
        self.assertTrue(de.card_push_held(base(standing_orders=[unrelated, hold]), self.NOW))
        self.assertFalse(de.card_push_held(base(standing_orders=[unrelated]), self.NOW))
        self.assertFalse(de.card_push_held(base(standing_orders=[expired]),
                                           datetime(2026, 12, 24, 0, 0, tzinfo=timezone.utc)))
        self.assertFalse(de.card_push_held(base(), self.NOW))

    def test_a_prose_only_pause_exemption_naming_an_issue_is_rejected_naming_priority_issues(self):
        prose = {"order": "deanjstone/argus#7 is exempt from the 17 Dec off-priority pause",
                 "owner_quote": "exempt it", "at": "2026-12-17T13:41:00+11:00"}
        found = de.standing_orders_problems(base(standing_orders=[prose]))
        self.assertEqual(len(found), 1, found)
        self.assertIn("priority.issues", found[0])
        listed = base(standing_orders=[prose], priority={"issues": ["deanjstone/argus#7"], "paused": True})
        self.assertEqual(de.standing_orders_problems(listed), [])
        unrelated = {"order": "Keep Haiku on deanjstone/argus#7", "owner_quote": "Haiku",
                     "at": "2026-12-17T13:41:00+11:00"}
        self.assertEqual(de.standing_orders_problems(base(standing_orders=[unrelated])), [])


class PriorityDirective(unittest.TestCase):
    """config#2616: `priority.issues` is the structured pause exemption."""

    NOW = datetime(2026, 12, 21, 0, 0, tzinfo=timezone.utc)

    def test_valid_priority_with_issue_exemptions_has_no_problem(self):
        value = {"maps": ["acme-org/tracker#1"], "labels": ["efficiency:orchestrator"],
                 "issues": ["deanjstone/argus#7",
                            {"issue": "deanjstone/argus#8", "until": "2026-12-22T00:00:00+11:00"}],
                 "paused": True}
        self.assertEqual(de.priority_problems(base(priority=value)), [])
        self.assertEqual(de.priority_problems(base(priority={"issues": ["deanjstone/argus#7"], "paused": True})), [])

    def test_bad_priority_values_fail_naming_priority(self):
        bad = (
            "not a mapping",
            {"maps": "acme-org/tracker#1"},
            {"extra": 1},
            {"issues": "deanjstone/argus#7"},
            {"issues": ["deanjstone/argus"]},
            {"issues": [{"issue": "deanjstone/argus#7", "until": "soon"}]},
            {"issues": [{"issue": "deanjstone/argus#7", "extra": 1}]},
            {"issues": ["deanjstone/argus#7"], "paused": "yes"},
        )
        for value in bad:
            found = de.priority_problems(base(priority=value))
            self.assertTrue(found and all("priority" in p for p in found), "{!r} should fail: {!r}".format(value, found))

    def test_live_priority_issues_keeps_unexpired_and_drops_expired_or_malformed(self):
        value = {"issues": [
            "deanjstone/argus#1",
            {"issue": "deanjstone/argus#2", "until": "2026-12-22T00:00:00+11:00"},
            {"issue": "deanjstone/argus#3", "until": "2026-12-20T00:00:00+11:00"},
            {"issue": "deanjstone/argus#4", "until": "bad"},
            {"issue": "not a ref"},
        ]}
        self.assertEqual(de.live_priority_issues(base(priority=value), self.NOW),
                         ["deanjstone/argus#1", "deanjstone/argus#2"])
        self.assertEqual(de.live_priority_issues(base(), self.NOW), [])
        self.assertEqual(de.live_priority_issues(base(priority={"paused": True}), self.NOW), [])


class OwnerQuietHours(unittest.TestCase):
    """owner_quiet_hours (argus#72, example_conf#1623): HH:MM-HH:MM Sydney time."""

    def test_valid_and_absent_have_no_problem(self):
        self.assertEqual(de.owner_quiet_hours_problems(base()), [])
        self.assertEqual(de.owner_quiet_hours_problems(base(owner_quiet_hours="22:00-05:00")), [])
        self.assertEqual(de.owner_quiet_hours_problems(base(owner_quiet_hours="11:00-13:00")), [])

    def test_bad_values_fail_naming_owner_quiet_hours(self):
        for value in (None, 22, "", "22:00-22:00", "25:00-05:00", "22:00"):
            found = de.owner_quiet_hours_problems(base(owner_quiet_hours=value))
            self.assertTrue(found and all("owner_quiet_hours" in p for p in found), "{!r} should fail".format(value))

    def test_effective_owner_quiet_hours_uses_valid_directive_else_default(self):
        self.assertEqual(de.effective_owner_quiet_hours(base(owner_quiet_hours="23:00-06:00")), "23:00-06:00")
        self.assertEqual(de.effective_owner_quiet_hours(base(), default="22:00-05:00"), "22:00-05:00")
        self.assertEqual(de.effective_owner_quiet_hours(base(owner_quiet_hours="22:00-22:00"), default="22:00-05:00"), "22:00-05:00")


class exhostaFailoverBarred(unittest.TestCase):
    """config#2179: exhosta loop-wake honours the HSTB-only / no-failover order and fails closed."""

    NOW = datetime(2026, 12, 10, 0, 0, tzinfo=timezone.utc)
    DEC8_ORDERING = (
        'HSTB is the only orchestration env (owner decision, 8 Dec 2026). '
        'Only the HSTB tick holds the direction and afk leases. '
        'The exhosta standby never calls lease_failover and starts no tick, slot, research child or other thread.'
    )

    def test_no_failover_order_in_ordering_or_standing_orders_bars_failover(self):
        self.assertTrue(de.exhosta_failover_barred(base(ordering=[self.DEC8_ORDERING]), self.NOW))
        for text in (
            "HSTB stays the only orchestrator and exhosta starts nothing itself.",
            "exhosta failover is barred until HSTC returns.",
            "No exhosta failover while HSTB is primary.",
            "Do not fail over to exhosta.",
            "No lease_failover on exhosta.",
        ):
            so = {"order": text, "owner_quote": "bar failover", "at": "2026-12-08T06:36:00+11:00"}
            self.assertTrue(de.exhosta_failover_barred(base(standing_orders=[so]), self.NOW), text)
            self.assertTrue(de.exhosta_failover_barred(base(ordering=[text]), self.NOW), text)

    def test_unrelated_or_empty_directives_do_not_bar_failover(self):
        self.assertFalse(de.exhosta_failover_barred(base(), self.NOW))
        self.assertFalse(de.exhosta_failover_barred(
            base(ordering=["exhosta slots are started by the lease holder. Only one tick thread is active."]),
            self.NOW,
        ))
        unrelated = {"order": "Keep Haiku on light exhosta slots.", "owner_quote": "Haiku",
                     "at": "2026-12-08T06:36:00+11:00"}
        self.assertFalse(de.exhosta_failover_barred(base(standing_orders=[unrelated]), self.NOW))

    def test_expired_standing_order_does_not_bar_failover(self):
        expired = {"order": "exhosta failover is barred today.", "owner_quote": "no failover",
                   "at": "2026-12-08T06:36:00+11:00", "until": "2026-12-10T00:00:00Z"}
        active = {"order": "exhosta failover is barred today.", "owner_quote": "no failover",
                  "at": "2026-12-08T06:36:00+11:00", "until": "2026-12-10T00:00:01Z"}
        self.assertFalse(de.exhosta_failover_barred(base(standing_orders=[expired]), self.NOW))
        self.assertTrue(de.exhosta_failover_barred(base(standing_orders=[active]), self.NOW))

    def test_live_allow_lease_failover_override_lifts_the_bar(self):
        live = entry("allow_lease_failover", True, until="2026-12-11T00:00:00+11:00")
        old = entry("allow_lease_failover", True, until="2026-12-09T00:00:00+11:00")
        raw_allowed = base(ordering=[self.DEC8_ORDERING], overrides=[live])
        self.assertFalse(de.exhosta_failover_barred(raw_allowed, self.NOW))
        eff_allowed, _, _ = de.effective(raw_allowed, self.NOW)
        self.assertFalse(de.exhosta_failover_barred(eff_allowed, self.NOW))
        raw_expired = base(ordering=[self.DEC8_ORDERING], overrides=[old])
        self.assertTrue(de.exhosta_failover_barred(raw_expired, self.NOW))

    def test_malformed_or_missing_directives_fail_closed(self):
        for bad in (None, "", [], 123):
            self.assertTrue(de.exhosta_failover_barred(bad, self.NOW), repr(bad))


if __name__ == "__main__":
    unittest.main()
