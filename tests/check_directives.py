#!/usr/bin/env python3
"""The AFK loop's directives: the pointer file, and a record exported from loop-state.

The directives are loop-state's `directives` record (argus#1067, example_conf#1154), set
only through Aquila's `directives_set` and read through `directives_read`. Two checks:

  python3 tests/check_directives.py            (default; CI runs it)
    envs/wsl2/afk/directives.md must stay a pointer: no YAML front matter (a value in the
    file would be a second store that drifts from loop-state), a mention of
    `directives_read` and `directives_set`, and a `## Keys` table with a row for every key
    below and none for a key this checker does not know, so the table cannot drift from
    what the charter reads (example_conf#1097). Also compares KEYS + OPTIONAL_KEYS,
    HOST_GATE_KEYS and OVERRIDE_KEYS against the vendored loop-state
    `vendor/loop-state/directive-keys.json` (config#1651).

  python3 tests/check_directives.py --keys [PATH]
    Compares example_conf's record, host_gates and overrides key lists against loop-state's
    vendored directive-keys.json (default vendor/loop-state/directive-keys.json) and fails
    naming any differing key and the side that lacks it.

  python3 tests/check_directives.py --record PATH [--print]
    PATH is a JSON export of loop-state's record: a `directives_read` result, its
    `directives` entry ({version, record, ...}) or a bare record. The record must hold:
      - every required key below, and no key beyond the required and optional ones
      - version (from the entry; a bare record has none, and loop-state refuses a
        `version` key in a record), cadence_minutes, max_slots: positive integers
      - repo_holds: a list of {repo: owner/name, reason: non-empty string}
      - take_next: a list of owner/repo#N strings
      - ordering: a list of strings (empty = the backlog queue order)
      - order_groups (optional, absent = queue order): a list of unique group names from
        bug, security, homelab, map_child, rest. `backlog-labels.py queue --takeable --ranked` takes
        the groups in this order (example_conf#1057, config#1947)
      - map_order (optional, absent = empty): a list of unique owner/repo#N, the maps whose
        children rank first within map_child, in this order; any other map ranks after
        them (example_conf#1057)
      - max_load (optional, default 6): a positive finite number, the 5-minute load
        average at or above which the AFK thread starts no new slot (example_conf#809)
      - max_io_pressure (optional, default unset = ignored): a number above 0 and at
        most 100, the percentage of /proc/pressure/io `full avg60` at or above which
        the AFK thread starts no new slot; the load gate falls back to max_load where
        that file is missing (example_conf#886)
      - reserve_percent (optional, default unset = loop-state's 10): a number from 0
        to below 100, the share of the week the budget ladder holds back; the AFK
        thread passes it to loop-state's tick_gate and status_tick (example_conf#871)
      - awaiting_ci_cap (optional, default unset = loop-state's 3): a non-negative whole
        number, how many slots may await CI at once; 0 turns the awaiting_ci state off
        (example_conf#1169)
      - w1_cap (optional, absent = no cap): a positive whole number, the most actionable
        issues W1 holds; the wave check moves a new W1 filing past it to W2 and proposes
        W2 issues to fill the room (example_conf#1398)
      - pace_slot_bonus (optional, absent = no bonus): {below_pace, total_cap}, below_pace a
        positive number, total_cap a positive whole number at least max_slots: while the
        week's pace is below below_pace, loop-state counts slots against total_cap
        (argus#64, example_conf#1649)
      - host_caps (optional): {wsl2, homelab}, at least one, each a non-negative
        integer <= max_slots. Per-host slot caps the AFK thread passes to
        loop-state, which refuses a slot_start past the starting host's cap as
        well as the total
      - max_memory_pressure (optional, default unset = ignored): a number above 0 and
        at most 100, the percentage of /proc/pressure/memory `some avg60` above which
        the AFK thread starts no new slot on the starting host (example_conf#871)
      - max_disk_percent (optional, default unset = ignored): a number above 0 and at
        most 100, the percentage of the starting host's `/` in use above which the AFK
        thread starts no new slot (exhosta#390). Its `## Keys` row may be absent until
        the directives change that introduces the key adds it
      - host_gates (optional, absent = empty): {wsl2, homelab}, at least one, each a non-empty
        mapping of max_load, max_io_pressure, max_memory_pressure, max_disk_percent and quiet_window. The first
        four take the values they take at the top level; quiet_window is `HH:MM-HH:MM` Sydney time (start
        and end differ, start after end spans midnight, default 00:30-05:00) and exists only here. A host's value beats the top-level one on that host; a
        gate left out keeps the top-level value. `hooks/directives_effective.py --host`
        resolves it (example_conf#1097)
      - pr_flow_repos (optional, absent = none): a list of owner/repo strings. Every repo is
        branch + PR since example_conf#1763, so no reader acts on it any more (example_conf#1778);
        it stays valid only so a record that still carries it passes
      - budget_exempt_repos (optional, absent = empty): a list of owner/repo strings, the
        trunk repos whose slots skip only the budget ladder's cut of the slot cap to
        1; the AFK thread passes it to loop-state's tick_gate and status_tick
        (example_conf#1026, argus#1012)
      - budget_exempt_issues (optional, absent = empty): a list of owner/repo#N strings,
        owner-named issues whose slots are budget-exempt in loop-state (argus#60, config#1651)
      - budget_exempt_slots (optional, absent = loop-state's 2): a positive integer, the
        most budget-exempt slots loop-state allows at once (argus#316, config#1651)
      - overrides (optional, absent = empty): a list of time-boxed owner orders, each
        {key, value, until, reason}. key is one of max_slots, host_caps, max_load,
        max_memory_pressure, max_io_pressure, max_disk_percent, repo_holds, ignore_weekly_budget,
        allow_lease_failover, lift_budget_rung, budget_lift_scope, lane_holds;
        value is valid for that key (true for ignore_weekly_budget and allow_lease_failover; {slots, models,
        weekly_ceiling_percent} for lift_budget_rung, example_conf#1648; {maps, issues} lists of
        owner/repo#N for budget_lift_scope, example_conf#1772);
        until is an ISO date-time with an offset; reason is non-empty. The tick applies an
        entry only while now < until (hooks/directives_effective.py; example_conf#1096).
        Expired entries still validate, so a stale entry cannot hide a typo
      - weekly_pace_cap (optional, version 9 and below only): {above: positive number,
        max_slots: positive integer <= max_slots}. Retired in version 10, when
        loop-state's budget ladder replaced weekly pace; a record at version 10 or above
        that still carries it fails

Exit 0 = clean.
"""
import json
import math
import re
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO / "hooks"))
from directives_effective import (  # noqa: E402
    HOST_GATE_KEYS,
    OVERRIDE_KEYS,
    host_gates_problems,
    override_problems,
    owner_quiet_hours_problems,
    pace_slot_bonus_problems,
    priority_problems,
    standing_orders_problems,
    worker_model_default_problems,
)
RELATIVE = "envs/wsl2/afk/directives.md"
VENDORED_KEYS_RELATIVE = "vendor/loop-state/directive-keys.json"
KEY_PLACES = ("record", "host_gate", "override")
KEYS = ("cadence_minutes", "max_slots", "repo_holds", "take_next", "ordering")
# `version` is the tool result's, not the record's: it is documented in the Keys table and
# checked when an export carries it, but loop-state refuses it inside a record.
OPTIONAL_KEYS = ("version", "max_load", "max_io_pressure", "max_memory_pressure", "max_disk_percent", "reserve_percent",
                 "host_caps", "pr_flow_repos", "budget_exempt_repos", "budget_exempt_issues", "budget_exempt_slots",
                 "order_groups", "map_order",
                 "weekly_pace_cap", "overrides", "host_gates", "awaiting_ci_cap", "pace_slot_bonus", "w1_cap",
                 "worker_model_default", "standing_orders", "owner_quiet_hours", "priority")
# Keys the checker accepts whose `## Keys` row is not required yet: the orchestrator adds the
# row with the key, in a directives change an agent does not make. Drop the key from here then.
ROW_NOT_REQUIRED = ("max_disk_percent",)
# Keys known to differ from vendored loop-state directive-keys.json while the other repo catches up.
# Both sets are checked for staleness: once a key matches again, keeping it here fails the check.
KNOWN_LOOP_STATE_ONLY = frozenset({
    # Retired in example_conf#1423; loop-state still accepts old records/fixtures carrying it.
    ("record", "trunk_repos"),
})
KNOWN_CONFIG_ONLY = frozenset({
    # Landed in config#2192; loop-state schema still lacks it (open: acme-org/argus#242).
})
ORDER_GROUPS = ("bug", "security", "homelab", "map_child", "rest")
HOSTS = ("wsl2", "homelab")
PACE_CAP_RETIRED_IN = 10
REPO_NAME = re.compile(r"^[\w.-]+/[\w.-]+$")
ISSUE_REF = re.compile(r"^[\w.-]+/[\w.-]+#[1-9]\d*$")


def is_positive_int(value):
    return isinstance(value, int) and not isinstance(value, bool) and value > 0


def is_positive_number(value):
    return (isinstance(value, (int, float)) and not isinstance(value, bool)
            and math.isfinite(value) and value > 0)


def record_from_export(payload):
    """(data, error): the record with its version, from a `directives_read` result, its
    `directives` entry or a bare record."""
    if isinstance(payload, dict) and "directives" in payload:
        payload = payload["directives"]
    if payload is None:
        return None, "loop-state holds no directives (directives: null)"
    if not isinstance(payload, dict):
        return None, "the export is not a JSON object"
    if isinstance(payload.get("record"), dict):
        data = dict(payload["record"])
        if "version" in payload:
            data["version"] = payload["version"]
        return data, None
    if "version" in payload:
        return None, "version is assigned by the server: a bare record leaves it out"
    return dict(payload), None


def weekly_pace_cap_problems(data):
    if "weekly_pace_cap" not in data:
        return []
    version = data.get("version")
    if is_positive_int(version) and version >= PACE_CAP_RETIRED_IN:
        return ["weekly_pace_cap was retired in version {}: loop-state's budget ladder replaced it".format(PACE_CAP_RETIRED_IN)]
    cap = data["weekly_pace_cap"]
    if not isinstance(cap, dict) or set(cap) != {"above", "max_slots"}:
        return ["weekly_pace_cap must be a mapping of above and max_slots"]
    found = []
    if not is_positive_number(cap["above"]):
        found.append("weekly_pace_cap.above must be a positive number")
    ceiling = data.get("max_slots")
    if not is_positive_int(cap["max_slots"]) or (is_positive_int(ceiling) and cap["max_slots"] > ceiling):
        found.append("weekly_pace_cap.max_slots must be a positive integer, at most max_slots")
    return found


def host_caps_problems(data):
    if "host_caps" not in data:
        return []
    caps = data["host_caps"]
    if not isinstance(caps, dict) or not caps or not set(caps) <= set(HOSTS):
        return ["host_caps must be a mapping of wsl2 and/or homelab"]
    ceiling = data.get("max_slots")
    found = []
    for host, cap in caps.items():
        if (not isinstance(cap, int) or isinstance(cap, bool) or cap < 0
                or (is_positive_int(ceiling) and cap > ceiling)):
            found.append("host_caps.{} must be a non-negative integer, at most max_slots".format(host))
    return found


def repo_list_problems(data, key):
    if key not in data:
        return []
    repos = data[key]
    if not isinstance(repos, list):
        return [key + " must be a list"]
    return ["{}[{}]: must be owner/repo".format(key, i)
            for i, repo in enumerate(repos)
            if not isinstance(repo, str) or not REPO_NAME.match(repo)]


def issue_list_problems(data, key):
    if key not in data:
        return []
    issues = data[key]
    if not isinstance(issues, list):
        return [key + " must be a list"]
    return ["{}[{}]: must be owner/repo#N".format(key, i)
            for i, ref in enumerate(issues)
            if not isinstance(ref, str) or not ISSUE_REF.match(ref)]


def order_groups_problems(data):
    if "order_groups" not in data:
        return []
    groups = data["order_groups"]
    if not isinstance(groups, list):
        return ["order_groups must be a list"]
    found = ["order_groups[{}]: must be one of {}".format(i, ", ".join(ORDER_GROUPS))
             for i, group in enumerate(groups) if group not in ORDER_GROUPS]
    if len(set(map(str, groups))) != len(groups):
        found.append("order_groups must not repeat a group")
    return found


def map_order_problems(data):
    if "map_order" not in data:
        return []
    maps = data["map_order"]
    if not isinstance(maps, list):
        return ["map_order must be a list"]
    found = ["map_order[{}]: must be owner/repo#N".format(i)
             for i, ref in enumerate(maps) if not ISSUE_REF.match(str(ref))]
    if len(set(map(str, maps))) != len(maps):
        found.append("map_order must not repeat a map")
    return found


def problems(data):
    found = []
    found += ["missing key: " + key for key in KEYS if key not in data]
    found += ["unknown key: " + str(key) for key in data if key not in KEYS + OPTIONAL_KEYS]
    for key in ("version", "cadence_minutes", "max_slots"):
        if key in data and not is_positive_int(data[key]):
            found.append(key + " must be a positive integer")
    if "max_load" in data and not is_positive_number(data["max_load"]):
        found.append("max_load must be a positive number")
    if "max_io_pressure" in data:
        pressure = data["max_io_pressure"]
        if not is_positive_number(pressure) or pressure > 100:
            found.append("max_io_pressure must be a percentage above 0 and at most 100")
    if "max_memory_pressure" in data:
        pressure = data["max_memory_pressure"]
        if not is_positive_number(pressure) or pressure > 100:
            found.append("max_memory_pressure must be a percentage above 0 and at most 100")
    if "max_disk_percent" in data:
        percent = data["max_disk_percent"]
        if not is_positive_number(percent) or percent > 100:
            found.append("max_disk_percent must be a percentage above 0 and at most 100")
    if "reserve_percent" in data:
        reserve = data["reserve_percent"]
        if not (isinstance(reserve, (int, float)) and not isinstance(reserve, bool)
                and math.isfinite(reserve) and 0 <= reserve < 100):
            found.append("reserve_percent must be a percentage from 0 to below 100")
    if "awaiting_ci_cap" in data:
        cap = data["awaiting_ci_cap"]
        if not (isinstance(cap, int) and not isinstance(cap, bool) and cap >= 0):
            found.append("awaiting_ci_cap must be a non-negative whole number")
    if "w1_cap" in data:
        cap = data["w1_cap"]
        if not (isinstance(cap, int) and not isinstance(cap, bool) and cap >= 1):
            found.append("w1_cap must be a positive whole number")
    if "budget_exempt_slots" in data and not is_positive_int(data["budget_exempt_slots"]):
        found.append("budget_exempt_slots must be a positive integer")
    found += host_caps_problems(data)
    found += repo_list_problems(data, "pr_flow_repos")
    found += repo_list_problems(data, "budget_exempt_repos")
    found += issue_list_problems(data, "budget_exempt_issues")
    found += order_groups_problems(data)
    found += map_order_problems(data)
    found += weekly_pace_cap_problems(data)
    found += override_problems(data)
    found += host_gates_problems(data)
    found += pace_slot_bonus_problems(data)
    found += worker_model_default_problems(data)
    found += priority_problems(data)
    found += standing_orders_problems(data)
    found += owner_quiet_hours_problems(data)
    holds = data.get("repo_holds", [])
    if not isinstance(holds, list):
        found.append("repo_holds must be a list")
    else:
        for i, hold in enumerate(holds):
            hold = hold if isinstance(hold, dict) else {}
            if not REPO_NAME.match(str(hold.get("repo", ""))):
                found.append("repo_holds[{}]: repo must be owner/name".format(i))
            if not isinstance(hold.get("reason"), str) or not hold["reason"].strip():
                found.append("repo_holds[{}]: reason must be a non-empty string".format(i))
    take_next = data.get("take_next", [])
    if not isinstance(take_next, list):
        found.append("take_next must be a list")
    else:
        found += ["take_next[{}]: must be owner/repo#N".format(i)
                  for i, ref in enumerate(take_next) if not ISSUE_REF.match(str(ref))]
    ordering = data.get("ordering", [])
    if not isinstance(ordering, list) or not all(isinstance(o, str) and o.strip() for o in ordering):
        found.append("ordering must be a list of strings")
    return found


def keys_table_problems(text):
    """The `## Keys` table must name exactly the keys this checker accepts."""
    match = re.search(r"^## Keys\s*$(.*?)(?=^## |\Z)", text, re.MULTILINE | re.DOTALL)
    if not match:
        return []
    rows = re.findall(r"^\|\s*`([^`]+)`\s*\|", match.group(1), re.MULTILINE)
    known = [key for key in KEYS + OPTIONAL_KEYS if key != "weekly_pace_cap"]
    found = ["Keys table has no row for " + key
             for key in known if key not in rows and key not in ROW_NOT_REQUIRED]
    found += ["Keys table row {} is not a directives key".format(key) for key in rows if key not in known]
    return found


def pointer_problems(text):
    """Why the pointer file is not one: front matter, no mention of the tools, or a bad Keys table."""
    found = []
    lines = text.splitlines()
    if lines and lines[0].strip() == "---":
        found.append("the file carries front matter: the values live in loop-state's directives record, "
                     "set only through directives_set (example_conf#1154)")
    for tool in ("directives_read", "directives_set"):
        if tool not in text:
            found.append("the pointer never names " + tool)
    if not re.search(r"^## Keys\s*$", text, re.MULTILINE):
        found.append("no `## Keys` table")
    return found + keys_table_problems(text)


def key_list_problems(keys_data, known_loop_state_only=KNOWN_LOOP_STATE_ONLY, known_config_only=KNOWN_CONFIG_ONLY):
    """Compare example_conf's key lists against vendored loop-state directive-keys.json (config#1651)."""
    if not isinstance(keys_data, dict) or not keys_data:
        return ["directive-keys.json must be a non-empty JSON object"]
    for key, places in keys_data.items():
        if not isinstance(key, str) or not key.strip():
            return ["directive-keys.json has an invalid key: {!r}".format(key)]
        if (not isinstance(places, list) or not places
                or any(not isinstance(place, str) or place not in KEY_PLACES for place in places)):
            return ["directive-keys.json has invalid places for {}: {!r}".format(key, places)]

    def at(place):
        return {key for key, places in keys_data.items() if place in places}

    comparisons = [
        ("record", [k for k in KEYS + OPTIONAL_KEYS if k not in ("version", "weekly_pace_cap")], at("record")),
        ("host_gates", HOST_GATE_KEYS, at("host_gate")),
        ("overrides", OVERRIDE_KEYS, at("override")),
    ]
    found = []
    loop_state_only_actual = set()
    config_only_actual = set()
    for label, config_keys, loop_state_keys in comparisons:
        config_set = set(config_keys)
        loop_state_set = set(loop_state_keys)
        for key in sorted(loop_state_set - config_set):
            loop_state_only_actual.add((label, key))
            if (label, key) not in known_loop_state_only:
                found.append("{}: {} is in loop-state directive-keys.json but lacking in example_conf".format(label, key))
        for key in sorted(config_set - loop_state_set):
            config_only_actual.add((label, key))
            if (label, key) not in known_config_only:
                found.append("{}: {} is in example_conf but lacking in loop-state directive-keys.json".format(label, key))
    for label, key in sorted(known_loop_state_only - loop_state_only_actual):
        found.append("{}: {} in KNOWN_LOOP_STATE_ONLY no longer differs from loop-state; remove it".format(label, key))
    for label, key in sorted(known_config_only - config_only_actual):
        found.append("{}: {} in KNOWN_CONFIG_ONLY no longer differs from loop-state; remove it".format(label, key))
    return found


def check_keys(path=None):
    target = Path(path) if path else REPO / VENDORED_KEYS_RELATIVE
    label = str(path) if path else VENDORED_KEYS_RELATIVE
    try:
        keys_data = json.loads(target.read_text())
    except OSError as exc:
        print("FAIL: {}: cannot read: {}".format(label, exc.strerror or exc))
        return 1
    except json.JSONDecodeError as exc:
        print("FAIL: {}: not JSON: {}".format(label, exc))
        return 1
    found = key_list_problems(keys_data)
    for problem in found:
        print("FAIL: {}: {}".format(label, problem))
    if found:
        return 1
    print("OK: directive key lists match {}".format(label))
    return 0


def check_pointer():
    path = REPO / RELATIVE
    if not path.is_file():
        print("FAIL: {}: missing".format(RELATIVE))
        return 1
    found = pointer_problems(path.read_text())
    for problem in found:
        print("FAIL: {}: {}".format(RELATIVE, problem))
    if found:
        return 1
    print("OK: {} is a pointer to loop-state's directives record".format(RELATIVE))
    return 0


def check_record(path, print_it):
    label = str(path)
    try:
        payload = json.loads(Path(path).read_text())
    except OSError as exc:
        print("FAIL: {}: cannot read: {}".format(label, exc.strerror or exc))
        return 1
    except json.JSONDecodeError as exc:
        print("FAIL: {}: not JSON: {}".format(label, exc))
        return 1
    data, error = record_from_export(payload)
    found = [error] if error else problems(data)
    if found:
        for problem in found:
            print("FAIL: {}: {}".format(label, problem))
        return 1
    if print_it:
        print(json.dumps(data, indent=2))
    print("OK: {} version {}".format(label, data.get("version", "(none: a bare record)")))
    return 0


def main(argv):
    if "--record" in argv:
        index = argv.index("--record")
        if index + 1 >= len(argv):
            print("usage: check_directives.py [--record PATH [--print]] [--keys [PATH]]")
            return 64
        return check_record(argv[index + 1], "--print" in argv)
    if "--keys" in argv:
        index = argv.index("--keys")
        keys_path = argv[index + 1] if index + 1 < len(argv) and not argv[index + 1].startswith("-") else None
        return check_keys(keys_path)
    pointer_rc = check_pointer()
    keys_rc = check_keys()
    return 0 if pointer_rc == 0 and keys_rc == 0 else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
