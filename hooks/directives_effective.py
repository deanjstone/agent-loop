#!/usr/bin/env python3
"""The AFK directives with their time-boxed owner overrides applied (example_conf#1096).

The directives are loop-state's `directives` record (argus#1067, example_conf#1154): the
owner sets it through Aquila's `directives_set`, and every reader gets it from
`directives_read`. This script reads it the way loop-wake already talks to loop-state: a
stateless `POST <url>/mcp` (a JSON-RPC `tools/call`) with the afk role token, `curl` doing
the request with the token in a mode-600 header file, never on a command line. The record
has no `version` key; the version is the tool result's, and it is added to the data here.
No file holds the values, so a reader cannot see an older copy.

The record may carry an optional `overrides` list of
{key, value, until, reason}: a spoken standing order that expires the same day, so
it needs no second PR to undo. An entry applies only while now < until. An expired
or malformed entry is ignored (tests/check_directives.py rejects a malformed one at
merge). An absent `overrides` key is empty.

  key      one of max_slots, host_caps, max_load, max_memory_pressure,
           max_io_pressure, max_disk_percent, repo_holds, ignore_weekly_budget,
           allow_lease_failover, lift_budget_rung, budget_lift_scope, lane_holds
  value    what the base key takes: a positive integer for max_slots, a number for
           max_load, a percentage for the pressures, {hstb, exhosta} for host_caps
           (merged per host over the base), a list of owner/repo for repo_holds
           (appended to the base holds, each with the entry's reason), a non-empty list
           of lanes (slot or child) for lane_holds (example_conf#2192: while live, the
           ranked queue leaves out every row of a held lane, so the tick starts none),
           true for ignore_weekly_budget or allow_lease_failover (argus#228: lets
           exhosta's lease_failover take the lease while live): for ignore_weekly_budget,
           the weekly budget ladder is ignored, so a tick sends no
           weekly_used_percent or weekly_resets_at to tick_gate or status_tick. `effective`
           then carries `ignore_weekly_budget: true`, and loop-wake.sh and tick-read.sh drop
           the weekly figures (example_conf#1573). For lift_budget_rung the value is
           {slots, models, weekly_ceiling_percent}: slots a positive integer at most max_slots,
           weekly_ceiling_percent above 0 and at most 100, models a non-empty list of sonnet and
           haiku (both when absent), no other field. loop-state applies it (argus#73) and `effective`
           carries it as `lift_budget_rung`, so a tick may pass its `slots` as the total cap while it
           is live and reads it without rejecting the record (example_conf#1648). For budget_lift_scope
           (example_conf#1772) the value is {maps, issues}: lists of `owner/repo#N`, at least one
           non-empty, no other field. While it is live beside an `ignore_weekly_budget` or
           `lift_budget_rung` override, the lift covers only the children of the listed maps and the
           listed issues; every other issue waits for the budget rung as if the lift were absent.
           `backlog-labels.py queue --takeable --ranked` marks each row `lift-scope=in|out` and
           `--within-lift-scope` keeps the `in` rows; `effective` carries the key unchanged
  until    ISO date-time with an offset, e.g. 2026-11-04T18:00:00+11:00; exclusive
  reason   quotes the owner with an AEDT time

An override applies as written, tighter or looser: the reason is the owner's word.
Where several live entries set the same scalar key, the later one in the list wins.

pace_slot_bonus (argus#64, example_conf#1649) is an optional top-level {below_pace, total_cap}
mapping that loop-state applies itself: `effective` carries it unchanged, `--field pace_slot_bonus`
prints it as JSON, and pace_slot_bonus_problems() holds the rules the checker enforces
(below_pace a positive number, total_cap a positive integer at least max_slots).

host_gates (example_conf#1097) is an optional {hstb, exhosta} mapping of per-host
max_load, max_io_pressure, max_memory_pressure and max_disk_percent. `--host` resolves it: a host's entry
beats the top-level value on that host, and a gate the entry leaves out keeps the
top-level value. A live override of a gate is the owner's word for every host, so it
beats the host entries too.

A host entry may also carry quiet_window, a string `HH:MM-HH:MM` in Sydney time (AEDT or
AEST by the date): the window in which that host starts no new slot. Start is inclusive, end
exclusive, and start after end spans midnight. Absent, it is 00:30-05:00 (DEFAULT_QUIET_WINDOW).
It is a host_gates key only, never an override, and it is not a numeric gate: no top-level
value, so a host with no entry keeps the default. It does not touch T3_UPDATE_WINDOW.

Where it reads (loop-state is the default; --file reads a saved result instead):
  LOOP_WAKE_URL        the loop-state base URL (https://<exhosta tailnet name>:3791, see exhosta_url);
                       on exhosta with neither it nor the private name set, http://127.0.0.1:3791, or
                       LOOP_STATE_LOCAL_URL (loop_state_url, the one resolver every reader uses)
  LOOP_WAKE_HOST       hstb or exhosta: the host loop_state_url resolves for (default exhosta when
                       the machine's hostname is exhosta, else hstb)
  LOOP_WAKE_TOKEN_DIR  holds afk.token (~/.argus/loop-state)
  --file PATH          a JSON file holding a `directives_read` result, or its `directives`
                       entry ({version, record, ...}); tests and offline use
  --save PATH          also write the fetched result to PATH (mode 600), so a caller that
                       needs several fields makes one request and reads the rest with --file
  --raw                print the `directives_read` result as loop-state returns it, with no
                       overrides applied; --version N asks for an older version and --history
                       adds the summary of every version (version, set_at, set_by, source, reason),
                       newest first. it is the history view of the record.

  --slots STATE        print loop-state's `slot_list` result for the slots in STATE (running, parked,
                       ready, awaiting_ci, or `all` for every slot); tick-prep.py reads awaiting_ci with it
                       (example_conf#1379) and `all` for its ghost_assignments step (example_conf#1530).

  --status             print loop-state's `status_read` result for the afk role; tick-read.sh takes the budget rung
                       from its `pressure.budget_rung`, which carries the projected-week-end release
                       (example_conf#1817).

  --lease              print loop-state's `lease_read` result, whose `owner_threads` names each host's registered
                       owner chat; tick-read.sh takes owner_thread_id from it and rewrites owner.thread (config#2631).

Usage: python3 hooks/directives_effective.py [--file PATH | --save PATH] [--now ISO]
                                             [--host HOST] [--field NAME]
       python3 hooks/directives_effective.py --raw [--version N] [--history]
       python3 hooks/directives_effective.py --slots STATE
       python3 hooks/directives_effective.py --status
       python3 hooks/directives_effective.py --lease
       python3 hooks/directives_effective.py --loop-state-url [--host HOST]
  --loop-state-url  print the loop-state base URL the readers would use, or exit 1 with the reason
                    (loop-wake.sh and t3-auto-update.sh call it, example_conf#1492)
  no --field   print the effective record and its version as JSON, plus overrides_applied and
               overrides_expired
  --host HOST  resolve host_gates for hstb or exhosta: the gates carry that host's
               values, host_gates is dropped and `host` names the host
  --field NAME print one effective value: a scalar as is, host_caps as host=N,host=N,
               repo_holds as comma-joined owner/repo; empty when the key is absent
"""
import argparse
import json
import math
import os
import re
import socket
import subprocess
import sys
import tempfile
from datetime import date, datetime, timezone
from pathlib import Path

EXHOSTA_HOST_KEY = "EXAMPLE_REPO_TAILNET_HOST_EXHOSTA"
DEFAULT_TOKEN_DIR = "~/.argus/loop-state"
LOCAL_LOOP_STATE_URL = "http://127.0.0.1:3791"
TOKEN_ROLE = "afk"
FETCH_TIMEOUT_SECONDS = 30
OVERRIDE_KEYS = ("max_slots", "host_caps", "max_load", "max_memory_pressure", "max_io_pressure",
                 "max_disk_percent", "repo_holds", "ignore_weekly_budget", "allow_lease_failover",
                 "lift_budget_rung", "budget_lift_scope", "lane_holds")
LANES = ("slot", "child")
LIFT_SCOPE_FIELDS = ("maps", "issues")
ISSUE_REF = re.compile(r"^[\w.-]+/[\w.-]+#[1-9]\d*$")
LIFT_FIELDS = ("slots", "models", "weekly_ceiling_percent")
LIFT_MODELS = ("sonnet", "haiku")
PACE_BONUS_FIELDS = ("below_pace", "total_cap")
WORKER_MODEL_FIELDS = ("model", "until")
WORKER_MODELS = ("sonnet", "haiku", "opencode", "claude-api", "antigravity")
STANDING_ORDER_FIELDS = {"order", "owner_quote", "at", "until"}
STANDING_ORDER_REQUIRED = {"order", "owner_quote", "at"}
ISSUE_REF_PATTERN = re.compile(r"^[\w.-]+/[\w.-]+#[1-9]\d*$")
ISSUE_REF_IN_TEXT = re.compile(r"[\w.-]+/[\w.-]+#[1-9]\d*")
PAUSE_EXEMPTION_TEXT = re.compile(r"\b(?:exempt|exempted|exemption|pause|paused)\b", re.IGNORECASE)
CARD_PUSH_HOLD_TEXT = re.compile(
    r"(?:\bno\s+(?:brrr[- ]notify\s+)?push\b|"
    r"\b(?:do\s+not|don'?t|never|stop|suppress|withhold)\s+(?:send(?:ing)?\s+)?(?:any\s+)?(?:brrr[- ]notify\s+)?push(?:es|ing)?\b)"
    r"[^.]*\bcards?\b|"
    r"\bcards?\b[^.]*(?:\bno\s+(?:brrr[- ]notify\s+)?push\b|"
    r"\b(?:do\s+not|don'?t|never|stop|suppress|withhold)\s+(?:send(?:ing)?\s+)?(?:any\s+)?(?:brrr[- ]notify\s+)?push(?:es|ing)?\b)",
    re.IGNORECASE)
EXHOSTA_FAILOVER_BAR_TEXT = re.compile(
    r"(?:"
    r"\bhstb\s+(?:is|stays|remains)\s+the\s+only\b[^.;\n]*\borchestrat(?:ion|or)\b"
    r"|\bonly\s+(?:the\s+)?hstb\s+tick\s+holds\b"
    r"|\bexhosta\s+standby\s+(?:never|does\s+not|doesn'?t)\s+calls?\s+lease_failover\b"
    r"|\b(?:bars?|forbids?|prohibits?|disables?|no)\s+exhosta\s+(?:lease\s+|tick\s+|standby\s+)?failover\b"
    r"|\bexhosta\s+(?:lease\s+|tick\s+|standby\s+)?failover\s+(?:is\s+)?(?:barred|forbidden|prohibited|disabled)\b"
    r"|\b(?:do\s+not|don'?t|never)\s+fail\s*over\s+to\s+exhosta\b"
    r"|\bno\s+lease_failover\b"
    r")",
    re.IGNORECASE,
)
ANTIGRAVITY_ORDER_NEGATED = re.compile(
    r"\b(?:do\s+not|don'?t|never|stop|no)\s+(?:start|launch|run|use|prefer|put)\b[^.;\n]*\b(?:antigravity|gemini)\b",
    re.IGNORECASE,
)
ANTIGRAVITY_ORDER_TEXT = re.compile(
    r"(?:"
    r"\b(?:start|launch|run|put)\b[^.;\n]*\b(?:slot|worker)s?\b[^.;\n]*\bon\s+(?:antigravity|gemini)\b"
    r"|\b(?:slots?|workers?)\s+(?:prefer|use|start\s+on)\s+(?:antigravity|gemini)\b"
    r"|\b(?:provider\s+order|prefer\s+provider)\b[^.;\n]*\b(?:antigravity|gemini)\b"
    r"|\bon\s+(?:antigravity|gemini)\s+first\b"
    r"|\b(?:antigravity|gemini)\s+first\b"
    r")",
    re.IGNORECASE,
)
ANTIGRAVITY_FALLBACK_TEXT = re.compile(
    r"(?:"
    r"\bfall\s*back\s+to\s+(?:antigravity|gemini)\b"
    r"|\bafter\s+(?:free\s+)?opencode\b[^.;\n]*\b(?:antigravity|gemini)\b"
    r")",
    re.IGNORECASE,
)
PRIORITY_FIELDS = ("maps", "labels", "issues", "paused")
PRIORITY_ISSUE_FIELDS = ("issue", "until")
DEFAULT_OWNER_QUIET_HOURS = "22:00-05:00"
ENTRY_FIELDS = {"key", "value", "until", "reason"}
HOSTS = ("hstb", "exhosta")
SLOT_STATES = ("running", "parked", "ready", "awaiting_ci")
GATE_KEYS = ("max_load", "max_io_pressure", "max_memory_pressure", "max_disk_percent")
HOST_GATE_KEYS = GATE_KEYS + ("quiet_window",)
DEFAULT_QUIET_WINDOW = "00:30-05:00"
QUIET_WINDOW = re.compile(r"^([01]\d|2[0-3]):([0-5]\d)-([01]\d|2[0-3]):([0-5]\d)$")
REPO_NAME = re.compile(r"^[\w.-]+/[\w.-]+$")


def exhosta_url(port=""):
    """https://<exhosta tailnet name>[:port], or "" when the name is not set. The name is a
    private value (example_conf#1430): the environment, else ~/.argus/private/<key>, which
    scripts/private-value.sh --sync writes from Secrets Manager."""
    host = os.environ.get(EXHOSTA_HOST_KEY, "").strip()
    if not host:
        try:
            host = (Path.home() / ".argus" / "private" / EXHOSTA_HOST_KEY).read_text().strip()
        except OSError:
            host = ""
    if not host:
        return ""
    return "https://" + host + (":" + port if port else "")


def default_host():
    """The host this process resolves for: LOOP_WAKE_HOST, else exhosta when the machine's hostname is
    exhosta, else hstb (as loop-wake.sh decides it)."""
    host = os.environ.get("LOOP_WAKE_HOST", "").strip()
    if host:
        return host
    return "exhosta" if socket.gethostname() == "exhosta" else "hstb"


def loop_state_url(host=None):
    """The loop-state base URL, or "" when there is none for `host`: LOOP_WAKE_URL, else the private
    exhosta tailnet name (exhosta_url). On exhosta, where loop-state listens locally, a host with
    neither reads http://127.0.0.1:3791 (LOOP_STATE_LOCAL_URL overrides it) instead of failing when
    the private-value file is missing (example_conf#1492). HSTB has no local loop-state and gets ""."""
    url = os.environ.get("LOOP_WAKE_URL") or exhosta_url("3791")
    if not url and (host or default_host()) == "exhosta":
        url = os.environ.get("LOOP_STATE_LOCAL_URL") or LOCAL_LOOP_STATE_URL
    return url.rstrip("/")


def no_url_message():
    return "no loop-state URL: set LOOP_WAKE_URL or {} (scripts/private-value.sh --sync)".format(EXHOSTA_HOST_KEY)


def _is_int(value):
    return isinstance(value, int) and not isinstance(value, bool)


def _is_positive_number(value):
    return (isinstance(value, (int, float)) and not isinstance(value, bool)
            and math.isfinite(value) and value > 0)


def directives_entry(payload):
    """The `directives` entry ({version, record, ...}) in a `directives_read` result or in
    the entry itself. Raises ValueError when there is none or it is malformed."""
    if isinstance(payload, dict) and "directives" in payload:
        payload = payload["directives"]
    if payload is None:
        raise ValueError("loop-state holds no directives yet (directives: null): the import or the owner's first directives_set is missing")
    if not isinstance(payload, dict) or not isinstance(payload.get("record"), dict):
        raise ValueError("not a directives entry: expected {version, record}")
    version = payload.get("version")
    if not isinstance(version, int) or isinstance(version, bool) or version < 1:
        raise ValueError("the directives entry has no positive integer version")
    return payload


def entry_data(entry):
    """The record with the entry's version added: the shape `effective` and the checks read."""
    return dict(entry["record"], version=entry["version"])


def fetch_tool_result(url=None, token_dir=None, arguments=None, tool="directives_read", host=None, role=None):
    """The `directives_read` result (or another tool's, named by `tool`, called with the afk token unless `role` names another) as loop-state returns it, as parsed JSON.

    `arguments` are the tool's own: {"version": N} for an older version, {"history": True}
    for the list of every version.

    Raises ValueError with the reason when loop-state cannot be reached, refuses the call
    or answers something else."""
    url = (url or loop_state_url(host)).rstrip("/")
    if not url:
        raise ValueError(no_url_message())
    token_dir = Path(os.path.expanduser(token_dir or os.environ.get("LOOP_WAKE_TOKEN_DIR") or DEFAULT_TOKEN_DIR))
    role = role or TOKEN_ROLE
    token_file = token_dir / (role + ".token")
    try:
        lines = token_file.read_text().split()
    except OSError as exc:
        raise ValueError("no {} token at {}: {}".format(role, token_file, exc.strerror or exc))
    if not lines:
        raise ValueError("{} is blank".format(token_file))
    request = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                          "params": {"name": tool, "arguments": arguments or {}}})
    # The token goes in a header file, never on the command line or in the output.
    with tempfile.TemporaryDirectory() as work:
        header = Path(work) / "auth.hdr"
        fd = os.open(header, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "w") as handle:
            handle.write("Authorization: Bearer {}\n".format(lines[0]))
        try:
            done = subprocess.run(
                ["curl", "-sS", "--max-time", str(FETCH_TIMEOUT_SECONDS), "-X", "POST", url + "/mcp",
                 "-H", "@" + str(header), "-H", "Content-Type: application/json",
                 "-H", "Accept: application/json, text/event-stream", "--data-binary", request,
                 "-w", "\n%{http_code}"],
                capture_output=True, text=True, check=False)
        except OSError as exc:
            raise ValueError("cannot run curl: {}".format(exc))
    if done.returncode != 0:
        detail = (done.stderr.strip().splitlines() or ["curl exit {}".format(done.returncode)])[-1]
        raise ValueError("loop-state unreachable at {}: {}".format(url, detail))
    body, _, code = done.stdout.rpartition("\n")
    if not code.startswith("2"):
        raise ValueError("loop-state answered HTTP {}: {}".format(code, body[:200].strip()))
    try:
        result = json.loads(body)["result"]
        text = result["content"][0]["text"]
    except (ValueError, KeyError, IndexError, TypeError):
        raise ValueError("loop-state answered something other than a tool result: {}".format(body[:200].strip()))
    if result.get("isError"):
        raise ValueError("{} was refused: {}".format(tool, text[:200].strip()))
    try:
        return json.loads(text)
    except ValueError:
        raise ValueError("{} returned text that is not JSON: {}".format(tool, text[:200].strip()))


def load_entry(file=None):
    """The current directives entry: from `file` (a saved result) when given, else loop-state.

    Raises ValueError with the reason on any failure; nothing falls back to an older copy."""
    if file is None:
        return directives_entry(fetch_tool_result())
    try:
        return directives_entry(json.loads(Path(file).read_text()))
    except OSError as exc:
        raise ValueError("cannot read {}: {}".format(file, exc.strerror or exc))
    except json.JSONDecodeError as exc:
        raise ValueError("{} is not JSON: {}".format(file, exc))


def parse_until(value):
    """An aware datetime, or None when `value` is not an ISO date-time with an offset."""
    if isinstance(value, datetime):
        parsed = value
    elif isinstance(value, str):
        try:
            parsed = datetime.fromisoformat(value.strip())
        except ValueError:
            return None
    else:
        return None
    return parsed if parsed.tzinfo is not None and parsed.utcoffset() is not None else None


def parse_quiet_window(value):
    """(start, end) in minutes after midnight for an `HH:MM-HH:MM` string, or None when malformed.

    Start is inclusive and end exclusive. Start after end spans midnight; start equal to end is malformed."""
    if not isinstance(value, str):
        return None
    match = QUIET_WINDOW.match(value)
    if not match:
        return None
    start = int(match[1]) * 60 + int(match[2])
    end = int(match[3]) * 60 + int(match[4])
    return None if start == end else (start, end)


def in_quiet_window(minutes, window):
    """True when `minutes` after midnight (Sydney time) falls inside `window` from parse_quiet_window."""
    start, end = window
    if start < end:
        return start <= minutes < end
    return minutes >= start or minutes < end


def effective_quiet_window(resolved):
    """The (start, end) a host starts no new slot in: its `quiet_window`, else the default.

    `resolved` is a resolve_host result. A malformed value falls back to the default
    (tests/check_directives.py rejects one at merge)."""
    return parse_quiet_window(resolved.get("quiet_window")) or parse_quiet_window(DEFAULT_QUIET_WINDOW)


def lift_budget_rung_problem(value, max_slots):
    """Why `value` is not a valid lift_budget_rung mapping (the rules of loop-state, argus#73), or None."""
    if not isinstance(value, dict):
        return "lift_budget_rung must be a mapping of slots, models and weekly_ceiling_percent"
    extra = sorted(str(field) for field in value if field not in LIFT_FIELDS)
    if extra:
        return "lift_budget_rung has unknown field: " + ", ".join(extra)
    if "slots" not in value:
        return "lift_budget_rung needs slots"
    if "weekly_ceiling_percent" not in value:
        return "lift_budget_rung needs weekly_ceiling_percent"
    slots = value["slots"]
    if not _is_int(slots) or slots <= 0:
        return "lift_budget_rung slots must be a positive integer"
    if _is_int(max_slots) and max_slots > 0 and slots > max_slots:
        return "lift_budget_rung slots must be at most max_slots"
    ceiling = value["weekly_ceiling_percent"]
    if not (_is_positive_number(ceiling) and ceiling <= 100):
        return "lift_budget_rung weekly_ceiling_percent must be above 0 and at most 100"
    if "models" in value:
        models = value["models"]
        if not isinstance(models, list) or not models or not all(m in LIFT_MODELS for m in models):
            return "lift_budget_rung models must be a non-empty list of sonnet and/or haiku"
    return None


def lift_scope_problem(value):
    """Why `value` is not a valid budget_lift_scope mapping (example_conf#1772), or None."""
    if not isinstance(value, dict) or not value:
        return "budget_lift_scope must be a mapping of maps and/or issues"
    extra = sorted(str(field) for field in value if field not in LIFT_SCOPE_FIELDS)
    if extra:
        return "budget_lift_scope has unknown field: " + ", ".join(extra)
    for field, refs in value.items():
        if not isinstance(refs, list) or not refs or not all(isinstance(r, str) and ISSUE_REF.match(r) for r in refs):
            return "budget_lift_scope {} must be a non-empty list of owner/repo#N".format(field)
    return None


def value_problem(key, value, max_slots):
    """Why `value` is not valid for `key`, or None."""
    if key == "quiet_window":
        ok = parse_quiet_window(value) is not None
        return None if ok else "quiet_window must be HH:MM-HH:MM (Sydney time, start and end differ), e.g. 04:00-05:00"
    if key == "max_slots":
        return None if _is_int(value) and value > 0 else "max_slots must be a positive integer"
    if key == "max_load":
        return None if _is_positive_number(value) else "max_load must be a positive number"
    if key in ("max_memory_pressure", "max_io_pressure", "max_disk_percent"):
        ok = _is_positive_number(value) and value <= 100
        return None if ok else key + " must be a percentage above 0 and at most 100"
    if key == "host_caps":
        if not isinstance(value, dict) or not value or not set(value) <= set(HOSTS):
            return "host_caps must be a mapping of hstb and/or exhosta"
        for cap in value.values():
            if not _is_int(cap) or cap < 0 or (_is_int(max_slots) and cap > max_slots):
                return "host_caps values must be non-negative integers, at most max_slots"
        return None
    if key == "ignore_weekly_budget":
        return None if value is True else "ignore_weekly_budget must be true"
    if key == "allow_lease_failover":
        return None if value is True else "allow_lease_failover must be true"
    if key == "lift_budget_rung":
        return lift_budget_rung_problem(value, max_slots)
    if key == "budget_lift_scope":
        return lift_scope_problem(value)
    if key == "repo_holds":
        if (not isinstance(value, list) or not value
                or not all(isinstance(r, str) and REPO_NAME.match(r) for r in value)):
            return "repo_holds must be a non-empty list of owner/repo"
        return None
    if key == "lane_holds":
        if not isinstance(value, list) or not value or not all(lane in LANES for lane in value):
            return "lane_holds must be a non-empty list of slot and/or child"
        return None
    return "unknown key"


def entry_problems(entry, max_slots):
    """Every reason one `overrides` entry is invalid; empty when valid."""
    if not isinstance(entry, dict):
        return ["must be a mapping of key, value, until and reason"]
    found = []
    missing = ENTRY_FIELDS - set(entry)
    extra = set(entry) - ENTRY_FIELDS
    if missing:
        found.append("missing field: " + ", ".join(sorted(missing)))
    if extra:
        found.append("unknown field: " + ", ".join(sorted(map(str, extra))))
    if missing:
        return found
    if entry["key"] not in OVERRIDE_KEYS:
        found.append("key must be one of " + ", ".join(OVERRIDE_KEYS))
    else:
        problem = value_problem(entry["key"], entry["value"], max_slots)
        if problem:
            found.append(problem)
    if parse_until(entry["until"]) is None:
        found.append("until must be an ISO date-time with an offset, e.g. 2026-11-04T18:00:00+11:00")
    if not isinstance(entry["reason"], str) or not entry["reason"].strip():
        found.append("reason must be a non-empty string")
    return found


def override_problems(data):
    """Every problem in `data["overrides"]`; empty when absent or valid."""
    if "overrides" not in data or data["overrides"] is None:
        return []
    overrides = data["overrides"]
    if not isinstance(overrides, list):
        return ["overrides must be a list"]
    found = []
    for i, entry in enumerate(overrides):
        found += ["overrides[{}]: {}".format(i, p) for p in entry_problems(entry, data.get("max_slots"))]
    return found


def pace_slot_bonus_problems(data):
    """Every problem in `data["pace_slot_bonus"]` (the rules of loop-state, argus#64); empty when absent or valid."""
    if "pace_slot_bonus" not in data:
        return []
    value = data["pace_slot_bonus"]
    if not isinstance(value, dict):
        return ["pace_slot_bonus must be a mapping of below_pace and total_cap"]
    extra = sorted(str(field) for field in value if field not in PACE_BONUS_FIELDS)
    if extra:
        return ["pace_slot_bonus has unknown field: " + ", ".join(extra)]
    missing = ["pace_slot_bonus needs " + field for field in PACE_BONUS_FIELDS if field not in value]
    if missing:
        return missing
    found = []
    if not _is_positive_number(value["below_pace"]):
        found.append("pace_slot_bonus below_pace must be a positive number")
    total_cap = value["total_cap"]
    if not _is_int(total_cap) or total_cap <= 0:
        found.append("pace_slot_bonus total_cap must be a positive integer")
    elif _is_int(data.get("max_slots")) and data["max_slots"] > 0 and total_cap < data["max_slots"]:
        found.append("pace_slot_bonus total_cap must be at least max_slots")
    return found


def host_gates_problems(data):
    """Every problem in `data["host_gates"]`; empty when absent or valid."""
    if "host_gates" not in data:
        return []
    gates = data["host_gates"]
    if not isinstance(gates, dict) or not gates or not set(gates) <= set(HOSTS):
        return ["host_gates must be a mapping of hstb and/or exhosta"]
    found = []
    for host, entry in gates.items():
        if not isinstance(entry, dict) or not entry or not set(entry) <= set(HOST_GATE_KEYS):
            found.append("host_gates.{} must be a mapping of {}".format(host, ", ".join(HOST_GATE_KEYS)))
            continue
        for key, value in entry.items():
            problem = value_problem(key, value, data.get("max_slots"))
            if problem:
                found.append("host_gates.{}.{}".format(host, problem))
    return found


def resolve_host(data, host):
    """`data` with the gates `host` reads: its host_gates entry over the top-level values.

    host_gates is dropped from the result and `host` is added. `data` is not modified."""
    result = {k: v for k, v in data.items() if k != "host_gates"}
    gates = data.get("host_gates")
    if isinstance(gates, dict) and isinstance(gates.get(host), dict):
        result.update({k: v for k, v in gates[host].items() if k in HOST_GATE_KEYS})
    result["host"] = host
    return result


def worker_model_default_problems(data):
    """Every problem in `data["worker_model_default"]` (example_conf#1835); empty when absent or valid.

    {model, until}: model sonnet or haiku (opus is never a default: the charter's model rubric), until an
    ISO date-time with an offset, exclusive, as an override's until is."""
    if "worker_model_default" not in data:
        return []
    value = data["worker_model_default"]
    if not isinstance(value, dict):
        return ["worker_model_default must be a mapping of model and until"]
    extra = sorted(str(field) for field in value if field not in WORKER_MODEL_FIELDS)
    if extra:
        return ["worker_model_default has unknown field: " + ", ".join(extra)]
    missing = ["worker_model_default needs " + field for field in WORKER_MODEL_FIELDS if field not in value]
    if missing:
        return missing
    found = []
    if value["model"] not in WORKER_MODELS:
        found.append("worker_model_default model must be sonnet, haiku, opencode, claude-api or antigravity")
    if parse_until(value["until"]) is None:
        found.append("worker_model_default until must be an ISO date-time with an offset")
    return found


def live_worker_model_default(data, now):
    """The model `worker_model_default` names at `now` (an aware datetime), or None when the key is absent,
    its until has passed, or it is invalid. Callers check worker_model_default_problems first."""
    if "worker_model_default" not in data or worker_model_default_problems(data):
        return None
    value = data["worker_model_default"]
    if now >= parse_until(value["until"]):
        return None
    return value["model"]


def _matches_positive_sentence(text, pattern, negated):
    for sentence in re.split(r"[.;\n]+", text):
        if pattern.search(sentence) and not negated.search(sentence):
            return True
    return False


def live_provider_order(data, now):
    """The live owner provider order at `now` (an aware datetime), or None when none stands (config#2784).

    Checks `worker_model_default` first (structured), then unexpired `standing_orders` entries that
    order new/resumed slot workers onto `antigravity`, then `ordering` entries ("Slots prefer antigravity").
    Returns `{"provider": "antigravity", "source": ..., ...}` or None.
    """
    if not isinstance(data, dict):
        return None
    wmd = live_worker_model_default(data, now)
    if wmd == "antigravity":
        return {
            "provider": "antigravity",
            "source": "worker_model_default",
            "until": data["worker_model_default"]["until"],
        }
    if wmd is not None:
        return None
    matched = None
    for entry in live_standing_orders(data, now):
        if _matches_positive_sentence(entry["order"], ANTIGRAVITY_ORDER_TEXT, ANTIGRAVITY_ORDER_NEGATED):
            matched = {
                "provider": "antigravity",
                "source": "standing_orders",
                "order": entry["order"],
                "until": entry.get("until"),
            }
    if matched is not None:
        return matched
    for entry in data.get("ordering") or []:
        if isinstance(entry, str) and "slots prefer antigravity" in entry.lower():
            return {"provider": "antigravity", "source": "ordering", "order": entry}
    return None


def live_antigravity_fallback(data, now):
    """True when a live directive orders Antigravity as fallback after OpenCode (config#2784)."""
    if not isinstance(data, dict):
        return False
    for entry in live_standing_orders(data, now):
        if _matches_positive_sentence(entry["order"], ANTIGRAVITY_FALLBACK_TEXT, ANTIGRAVITY_ORDER_NEGATED):
            return True
    for entry in data.get("ordering") or []:
        if isinstance(entry, str) and _matches_positive_sentence(entry, ANTIGRAVITY_FALLBACK_TEXT, ANTIGRAVITY_ORDER_NEGATED):
            return True
    return False


def priority_issue_entry_problems(entry):
    """Every reason one `priority.issues` entry is invalid (config#2616); empty when valid."""
    if isinstance(entry, str):
        return [] if ISSUE_REF_PATTERN.match(entry) else ["must be owner/repo#N"]
    if not isinstance(entry, dict):
        return ["must be owner/repo#N or {issue, until}"]
    found = []
    if "issue" not in entry:
        found.append("missing field: issue")
    extra = set(entry) - set(PRIORITY_ISSUE_FIELDS)
    if extra:
        found.append("unknown field: " + ", ".join(sorted(map(str, extra))))
    if "issue" in entry and (not isinstance(entry["issue"], str) or not ISSUE_REF_PATTERN.match(entry["issue"])):
        found.append("issue must be owner/repo#N")
    if "until" in entry and parse_until(entry["until"]) is None:
        found.append("until must be an ISO date-time with an offset, e.g. 2026-12-22T00:00:00+11:00")
    return found


def priority_problems(data):
    """Every problem in `data["priority"]` (config#2461, config#2616); empty when absent or valid."""
    if "priority" not in data:
        return []
    priority = data["priority"]
    if not isinstance(priority, dict):
        return ["priority must be a mapping of maps, labels, issues and paused"]
    extra = set(priority) - set(PRIORITY_FIELDS)
    if extra:
        return ["priority has unknown field: " + ", ".join(sorted(map(str, extra)))]
    maps = priority.get("maps", [])
    labels = priority.get("labels", [])
    issues = priority.get("issues", [])
    paused = priority.get("paused", False)
    found = []
    if not isinstance(maps, list) or not all(isinstance(ref, str) and ISSUE_REF_PATTERN.match(ref) for ref in maps):
        found.append("priority.maps must be a list of owner/repo#N")
    if not isinstance(labels, list) or not all(isinstance(name, str) and name for name in labels):
        found.append("priority.labels must be a list of label names")
    if not isinstance(issues, list):
        found.append("priority.issues must be a list of owner/repo#N or {issue, until}")
    else:
        found += ["priority.issues[{}]: {}".format(i, p) for i, entry in enumerate(issues)
                  for p in priority_issue_entry_problems(entry)]
    if not isinstance(paused, bool):
        found.append("priority.paused must be true or false")
    elif paused and not maps and not labels and not issues:
        found.append("priority.paused needs at least one map, label or exempt issue, or it would leave nothing to pick")
    return found


def live_priority_issues(data, now):
    """The `priority.issues` refs still live at `now` (an aware datetime), in order: a string never expires,
    a {issue, until} mapping expires at `until` (exclusive). Malformed entries are ignored."""
    priority = data.get("priority") if isinstance(data, dict) else None
    issues = priority.get("issues") if isinstance(priority, dict) else None
    if not isinstance(issues, list):
        return []
    live = []
    for entry in issues:
        if isinstance(entry, str):
            ref = entry
        elif isinstance(entry, dict):
            ref = entry.get("issue")
            if not isinstance(ref, str):
                continue
            if "until" in entry:
                until = parse_until(entry["until"])
                if until is None or now >= until:
                    continue
        else:
            continue
        if ISSUE_REF_PATTERN.match(ref):
            live.append(ref)
    return live


def standing_order_entry_problems(entry):
    """Every reason one `standing_orders` entry is invalid (argus#72); empty when valid."""
    if not isinstance(entry, dict):
        return ["must be a mapping of order, owner_quote, at and until"]
    found = []
    missing = STANDING_ORDER_REQUIRED - set(entry)
    extra = set(entry) - STANDING_ORDER_FIELDS
    if missing:
        found.append("missing field: " + ", ".join(sorted(missing)))
    if extra:
        found.append("unknown field: " + ", ".join(sorted(map(str, extra))))
    if missing:
        return found
    if not isinstance(entry["order"], str) or not entry["order"].strip():
        found.append("order must be a non-empty string")
    if not isinstance(entry["owner_quote"], str) or not entry["owner_quote"].strip():
        found.append("owner_quote must be a non-empty string")
    at = parse_until(entry["at"])
    if at is None:
        found.append("at must be an ISO date-time with an offset, e.g. 2026-11-23T05:33:00+11:00")
    if "until" in entry:
        until = parse_until(entry["until"])
        if until is None:
            found.append("until must be an ISO date-time with an offset, e.g. 2026-11-23T05:33:00+11:00")
        elif at is not None and until <= at:
            found.append("until must be after at")
    return found


def _priority_listed_refs(data):
    priority = data.get("priority") if isinstance(data, dict) else None
    issues = priority.get("issues") if isinstance(priority, dict) else None
    refs = set()
    if isinstance(issues, list):
        for entry in issues:
            if isinstance(entry, str):
                refs.add(entry)
            elif isinstance(entry, dict) and isinstance(entry.get("issue"), str):
                refs.add(entry["issue"])
    return refs


def standing_orders_problems(data):
    """Every problem in `data["standing_orders"]` (argus#72, example_conf#1623); empty when absent or valid.
    A pause exemption naming an issue that is not in `priority.issues` is rejected: it has no effect as
    `standing_orders` prose (config#2616)."""
    if "standing_orders" not in data:
        return []
    orders = data["standing_orders"]
    if not isinstance(orders, list):
        return ["standing_orders must be a list"]
    listed = _priority_listed_refs(data)
    found = []
    for i, entry in enumerate(orders):
        problems = standing_order_entry_problems(entry)
        found += ["standing_orders[{}]: {}".format(i, p) for p in problems]
        if problems:
            continue
        if PAUSE_EXEMPTION_TEXT.search(entry["order"]):
            named = ISSUE_REF_IN_TEXT.findall(entry["order"])
            missing = list(dict.fromkeys(ref for ref in named if ref not in listed))
            if missing:
                found.append("standing_orders[{}]: a pause exemption must be recorded in priority.issues "
                             "(list the issue there, with an optional until), not standing_orders prose; "
                             "missing from priority.issues: {}".format(i, ", ".join(missing)))
    return found


def live_standing_orders(data, now):
    """Unexpired `standing_orders` entries at `now` (an aware datetime), in the order written.

    Entries whose `until` has passed (at `until` itself too) or that are malformed are ignored."""
    orders = data.get("standing_orders") if isinstance(data, dict) else None
    if not isinstance(orders, list):
        return []
    live = []
    for entry in orders:
        if standing_order_entry_problems(entry):
            continue
        if "until" in entry and now >= parse_until(entry["until"]):
            continue
        live.append(entry)
    return live


def card_push_held(data, now):
    """True when a live `standing_orders` entry holds promotion-card pushes (config#2719).

    A hold order tells the tick to send no push for a card (e.g. the 24 Dec 2026 08:30 AEDT
    promotion hold, which mutes pushes and report items for cards). Matched on the live
    entry's order text: an order that negates a push within the same sentence as a card."""
    for entry in live_standing_orders(data, now):
        if CARD_PUSH_HOLD_TEXT.search(entry["order"]):
            return True
    return False


def exhosta_failover_barred(data, now):
    """True when directives bar exhosta failover, or cannot be read (fail closed, config#2179).

    A live `allow_lease_failover: true` override opts in and lifts the bar. Otherwise any
    unexpired `standing_orders` entry or `ordering` entry stating HSTB-only orchestration or
    no exhosta failover bars failover. Non-mapping input fails closed (True)."""
    if not isinstance(data, dict):
        return True
    eff = effective(data, now)[0] if "overrides" in data else data
    if eff.get("allow_lease_failover") is True:
        return False
    for entry in live_standing_orders(eff, now):
        if EXHOSTA_FAILOVER_BAR_TEXT.search(entry["order"]):
            return True
    for entry in eff.get("ordering") or []:
        if isinstance(entry, str) and EXHOSTA_FAILOVER_BAR_TEXT.search(entry):
            return True
    return False


def owner_quiet_hours_problems(data):
    """Every problem in `data["owner_quiet_hours"]` (argus#72, example_conf#1623); empty when absent or valid."""
    if "owner_quiet_hours" not in data:
        return []
    if parse_quiet_window(data["owner_quiet_hours"]) is None:
        return ["owner_quiet_hours must be HH:MM-HH:MM (Sydney time, start and end differ), e.g. " + DEFAULT_OWNER_QUIET_HOURS]
    return []


def effective_owner_quiet_hours(data, default=DEFAULT_OWNER_QUIET_HOURS):
    """The `owner_quiet_hours` window from `data` when valid, else `default`."""
    value = data.get("owner_quiet_hours") if isinstance(data, dict) else None
    return value if parse_quiet_window(value) is not None else default


def effective(data, now):
    """(effective data, applied entries, expired entries) at `now`, an aware datetime.

    The result has no `overrides` key. `data` is not modified."""
    result = {k: v for k, v in data.items() if k != "overrides"}
    overrides = data.get("overrides")
    if not isinstance(overrides, list):
        return result, [], []
    max_slots = data.get("max_slots")
    applied, expired = [], []
    for entry in overrides:
        if entry_problems(entry, max_slots):
            continue
        if now >= parse_until(entry["until"]):
            expired.append(entry)
            continue
        applied.append(entry)
        key, value = entry["key"], entry["value"]
        if key == "host_caps":
            result["host_caps"] = dict(result.get("host_caps") or {}, **value)
        elif key == "repo_holds":
            held = {h["repo"] if isinstance(h, dict) else h for h in result.get("repo_holds") or []}
            additions = [{"repo": r, "reason": entry["reason"]} for r in value if r not in held]
            result["repo_holds"] = list(result.get("repo_holds") or []) + additions
        elif key == "lane_holds":
            result["lane_holds"] = list(dict.fromkeys(list(result.get("lane_holds") or []) + value))
        else:
            result[key] = value
            if key in GATE_KEYS and isinstance(result.get("host_gates"), dict):
                trimmed = {host: {k: v for k, v in gates.items() if k != key}
                           for host, gates in result["host_gates"].items() if isinstance(gates, dict)}
                trimmed = {host: gates for host, gates in trimmed.items() if gates}
                if trimmed:
                    result["host_gates"] = trimmed
                else:
                    del result["host_gates"]
    return result, applied, expired


def _json_default(value):
    if isinstance(value, (datetime, date)):
        return value.isoformat()
    raise TypeError(type(value).__name__)


def field_text(data, name):
    value = data.get(name)
    if value is None:
        return ""
    if name == "host_caps":
        return ",".join("{}={}".format(host, cap) for host, cap in value.items())
    if name == "repo_holds":
        return ",".join(h["repo"] if isinstance(h, dict) else h for h in value)
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, dict):
        return json.dumps(value)
    return str(value)


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--file", help="a saved directives_read result (JSON) instead of loop-state")
    parser.add_argument("--save", help="also write the fetched result here, mode 600")
    parser.add_argument("--now", help="ISO date-time with an offset; default the current time")
    parser.add_argument("--host", choices=HOSTS, help="resolve host_gates for this host")
    parser.add_argument("--field")
    parser.add_argument("--raw", action="store_true", help="print the directives_read result as is")
    parser.add_argument("--version", type=int, help="with --raw: an older version")
    parser.add_argument("--history", action="store_true", help="with --raw: also list every version")
    parser.add_argument("--slots", metavar="STATE", choices=SLOT_STATES + ("all",),
                        help="print loop-state's slot_list result for the slots in STATE (example_conf#1379)")
    parser.add_argument("--status", action="store_true",
                        help="print loop-state's status_read result for the afk role (example_conf#1817)")
    parser.add_argument("--lease", action="store_true",
                        help="print loop-state's lease_read result, its owner_threads included (config#2631)")
    parser.add_argument("--loop-state-url", action="store_true",
                        help="print the loop-state base URL for --host (default: this host), or exit 1 (example_conf#1492)")
    args = parser.parse_args(argv)
    if args.loop_state_url:
        if args.raw or args.file or args.save or args.field or args.version is not None or args.history or args.slots or args.status or args.lease:
            print("--loop-state-url takes only --host", file=sys.stderr)
            return 64
        url = loop_state_url(args.host)
        if not url:
            print(no_url_message(), file=sys.stderr)
            return 1
        print(url)
        return 0
    if args.slots:
        if args.raw or args.file or args.save or args.host or args.field or args.version is not None or args.history:
            print("--slots cannot be combined with any other option", file=sys.stderr)
            return 64
        try:
            print(json.dumps(fetch_tool_result(arguments={} if args.slots == "all" else {"state": args.slots},
                                              tool="slot_list")))
        except ValueError as exc:
            print("cannot read the slots: {}".format(exc), file=sys.stderr)
            return 1
        return 0
    if args.status:
        if args.raw or args.file or args.save or args.host or args.field or args.version is not None or args.history:
            print("--status cannot be combined with any other option", file=sys.stderr)
            return 64
        try:
            print(json.dumps(fetch_tool_result(arguments={"role": "afk"}, tool="status_read")))
        except ValueError as exc:
            print("cannot read the status: {}".format(exc), file=sys.stderr)
            return 1
        return 0
    if args.lease:
        if args.raw or args.file or args.save or args.host or args.field or args.version is not None or args.history:
            print("--lease cannot be combined with any other option", file=sys.stderr)
            return 64
        try:
            print(json.dumps(fetch_tool_result(arguments={}, tool="lease_read")))
        except ValueError as exc:
            print("cannot read the leases: {}".format(exc), file=sys.stderr)
            return 1
        return 0
    if (args.version is not None or args.history) and not args.raw:
        print("--version and --history need --raw", file=sys.stderr)
        return 64
    if args.raw and (args.file or args.save or args.host or args.field):
        print("--raw cannot be combined with --file, --save, --host or --field", file=sys.stderr)
        return 64
    if args.raw:
        arguments = {}
        if args.version is not None:
            arguments["version"] = args.version
        if args.history:
            arguments["history"] = True
        try:
            print(json.dumps(fetch_tool_result(arguments=arguments)))
        except ValueError as exc:
            print("cannot read the directives: {}".format(exc), file=sys.stderr)
            return 1
        return 0
    if args.file and args.save:
        print("--save needs a fetch: it cannot be combined with --file", file=sys.stderr)
        return 64
    if args.now:
        now = parse_until(args.now)
        if now is None:
            print("--now must be an ISO date-time with an offset", file=sys.stderr)
            return 64
    else:
        now = datetime.now(timezone.utc)
    try:
        if args.file:
            entry = load_entry(args.file)
        else:
            result = fetch_tool_result(host=args.host)
            entry = directives_entry(result)
            if args.save:
                fd = os.open(args.save, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
                with os.fdopen(fd, "w") as handle:
                    json.dump(result, handle)
    except (OSError, ValueError) as exc:
        print("cannot read the directives: {}".format(exc), file=sys.stderr)
        return 1
    eff, applied, expired = effective(entry_data(entry), now)
    if args.host:
        eff = resolve_host(eff, args.host)
    if args.field:
        print(field_text(eff, args.field))
        return 0
    out = dict(eff, overrides_applied=applied, overrides_expired=expired)
    print(json.dumps(out, indent=2, default=_json_default))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
