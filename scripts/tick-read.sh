#!/usr/bin/env bash
# The tick's first call (example_conf#1558): one fixed, compact JSON line for what step 1 of the
# orchestrator charter's Tick checklist and the loop-wake files hold, in place of a differently
# shaped ad-hoc jq or `python -c` over each of them every tick.
#
#   bash <deploy copy>/scripts/tick-read.sh [--thread-id <id> | --end | --digest-sent | --gates]
#
# It prints one line, with these top-level keys, always in this order (a value it cannot read is
# null, never a missing key):
#   host          wsl2 or homelab
#   read_at       the time of the read, ISO UTC
#   refreshed     true when direction.json or afk.json was missing, unreadable or older than 15 min
#                 and step 1's reads were re-run here (see below)
#   files         for direction, afk and work_order: present, fresh (gathered_at within 15 min),
#                 gathered_at and age_seconds
#   tick_gate     the tick_gate inputs of both roles (`direction`, `afk`): directives_version,
#                 needs_owner, the window and weekly figures, reserve_percent and errors, plus
#                 slot_cap, host_caps and budget_exempt_repos for afk. A figure that is unset (no
#                 window reading, no weekly pair, no reserve, no host_caps) is left out, as the
#                 tick_gate call wants it. They come from the files when those are fresh and from
#                 the re-run when not. Pass them as they are.
#                 A live `ignore_weekly_budget` override (example_conf#1573) leaves the weekly pair out of
#                 both roles' inputs, whatever the files or budget-signals read.
#                 The afk errors carry the budget lines, one line per blocking host gate (added here
#                 when the file lacks it) and one `override:` line per live override
#   tick_gate_json  each role's tick_gate arguments as one JSON text, the same fields as `tick_gate`, with the
#                 `--thread-id <id>` given first when there is one (example_conf#1683). Copy a role's text as the
#                 whole argument object of its tick_gate call and retype no field: a tick that retyped
#                 `weekly_resets_at` sent `2026-11-24T21:00`, a day early, on 10 of 123 calls on 24 Nov 2026
#   weekly_resets_local  the weekly reset as a finished Sydney string, `Thu 26 Nov 2026, 08:00 AEDT` (minute
#                 floored; AEST outside daylight saving), converted here from tick_gate's `weekly_resets_at`
#                 (example_conf#1589). Quote it in every report and never convert the UTC value by hand: a
#                 value after 13:00Z falls on the next Sydney day. null when the weekly pair is left out
#                 (no reading, or an `ignore_weekly_budget` override) or the time does not parse
#   slot_cap      the effective max_slots (live overrides applied), raised to the pace_slot_bonus total_cap while
#                 the week's pace is below its below_pace (example_conf#1679); also the afk tick_gate's slot_cap
#   host_caps     the effective per-host caps
#   limits        the effective max_load (default 6), max_io_pressure, max_memory_pressure,
#                 max_disk_percent, repo_holds, budget_exempt_repos and awaiting_ci_cap
#   gates         ok, and the load, io, memory, disk and quiet_window verdicts (ok, blocked,
#                 skipped, missing or unread) read live from this host, with `errors`: the charter's
#                 gate lines for status_tick. The same rules as loop-wake's host_gates_ok, the quiet
#                 window being the host's host_gates quiet_window (default 00:30-05:00)
#   owner_thread_id  the owner chat's thread id: this host's `owner_threads` entry in loop-state's `lease_read`
#                 (example_conf#2631), null when the host has none. <dir>/owner.thread is rewritten to it when it
#                 differs (emptied for no entry). When loop-state cannot be read it is owner.thread's trimmed
#                 id (example_conf#1622), null when the file is missing or empty. Copy it verbatim into a send; never retype an id
#   owner_quiet_hours  the owner's quiet window (`HH:MM-HH:MM` Sydney time, wrapping midnight): from the
#                 directives' `owner_quiet_hours` key (argus#72, example_conf#1623), else
#                 TICK_READ_OWNER_QUIET_HOURS, else the default `22:00-05:00`
#   owner_quiet   true when the Sydney time is inside `owner_quiet_hours`
#   morning_digest_due  true when owner_quiet is false, the quiet hours ended earlier today (Sydney), no more
#                 than 6 hours ago (TICK_READ_DIGEST_WINDOW_HOURS; a standby that takes over in the
#                 evening owes no digest, example_conf#1789) and <dir>/digest.last does not hold
#                 today's Sydney date. After sending the digest, call `tick-read.sh --digest-sent`
#   usage_refreshed  the usage self-heal (example_conf#1622): when budget-signals (or a fresh file's errors)
#                 shows the usage endpoint answering 401, or the OAuth token past its expiry, it runs
#                 `claude -p "reply with ok"` once (timeout 60 s) to refresh the token, at most once an
#                 hour (<dir>/usage-refresh.last, epoch), drops budget-signals' backoff and re-runs it once.
#                 true: the re-read no longer shows it; false: it still does, or claude failed (its
#                 `usage-refresh:` line is in both roles' errors); null: not needed, or skipped inside the hour.
#                 On a refresh the re-read's figures replace the first read's
#   order_regenerated  true when the work order was missing or stale and tick-prep.py was run here to
#                 write a fresh one (example_conf#1569); false otherwise, including when tick-prep is
#                 absent or fails, which leaves the order stale as before
#   work_order    present, fresh, gathered_at, age_seconds, needs_model, reasons, errors, `open_items` (one line
#                 for each idle or failed worker, finished awaiting_ci slot, cleared approval and new promotion card
#                 the order lists, a `new: false` row included) and `quiet_exit` (false while `open_items` is not
#                 empty: such a tick is never quiet, config#2474), and `ahead_no_flag_line`: one status-block line
#                 naming every enabled repo whose `main` is ahead of `deploy` with no open flag (`unflagged.ahead_no_flag`),
#                 or null when there is none (config#2609), and
#                 counts: how many items each step holds (null for a step that carries an `error`
#                 or is absent, or was skipped for the gh quota) and rate_limit: the gh core
#                 quota tick-prep saw ({remaining, limit, reset, low, line}; null when unread,
#                 example_conf#1610). A work order that is still missing or stale (tick-prep absent or
#                 failed) is reported: do its steps by hand, as the Tick checklist says
#   order_regenerated  as above, the key before the last two
#   slot_cap_bonus  null with no pace_slot_bonus directive, else {applied, weekly_pace, below_pace, total_cap, max_slots,
#                 suspended_by_override}: a live max_slots override suspends the bonus, no pace (or an
#                 ignore_weekly_budget override) means no bonus
#   owner_relays  the owner chat's queued relays, oldest first: [{at, text}] (example_conf#1682). The queue
#                 (<dir>/owner-relay.queue, written by `tick-webhook-post.sh --relay`) is moved to
#                 owner-relay.handled by this call, so each relay is read once; [] when none. A queued relay
#                 also recorded in <dir>/owner-relay.steered (`tick-webhook-post.sh --steer-sent <text>`, a
#                 relay the chat already delivered by steer into the active run, config#2585) is skipped
#                 once, so it is not read twice; a relay is a hint: check it against the durable state before acting
#   standing_orders  unexpired `standing_orders` entries from the directives record ([{order, owner_quote, at, until?}],
#                 argus#72, example_conf#1623), in the order written; [] when absent or all expired
#   priority_exempt  the live issues from the directives `priority.issues` key (owner/repo#N entries, or
#                 {issue, until}; config#2616) that the priority class applies as reason `exempt` this tick,
#                 in the order written; [] when absent, empty or all expired
#   homelab       on WSL2, homelab's gates read over ssh (`tick-read.sh --gates` there): {read, start_ok, gates, errors}.
#                 A failed read, or a homelab deploy copy that predates --gates, is start_ok false with an
#                 errors line and blocks only the homelab start. null on homelab (example_conf#1679)
#   start_order   the order the tick starts work in (example_conf#1681): {read, entries, new_launches, errors}.
#                 `entries` are the resumes that come before any new launch, numbered `step` 1..n: first every
#                 `ready` slot (kind `ready`: issue, thread_id, host, note, same_thread), in loop-state's order, then every
#                 awaiting_ci slot whose checks have finished (kind `ci_done`: issue, thread_id, ci_ref, result,
#                 failing; from the work order's awaiting_ci.done, a spent wake included). `same_thread` is true when
#                 the slot's worker is still alive (its note starts `checks green`, `checks red`, `approval cleared` or
#                 `worker died: thread`): start it with that thread id, never a new worker. Every entry carries
#                 `priority` (true when the entry is in the directives' priority class, config#2462) and `paused`
#                 (true on a non-priority entry while off-priority work is paused: it is not work to start). With a
#                 `priority` key in the directives, priority entries come first, then today's order, and
#                 `new_launches` is `priority` when priority work waits (a priority entry, a takeable priority row
#                 in the queue, or off-priority work paused): launch priority work only. Otherwise `new_launches` is
#                 `after_entries` when there are entries (start or resume each, or cite the named gate that blocks it,
#                 before any `queue` row) and `open` when there are none. `read` is false when the ready list could not
#                 be read; `errors` says what was not read (the ready list, a stale or errored work order's
#                 awaiting_ci, or the priority class). An unread part is an error line only: it holds nothing back by itself
#   launch_blockers  the per-provider launch verdict computed here (config#2614): {can_start_any, blocking_reasons,
#                 notes, providers, errors}. Each provider (claude, codex, antigravity, opencode, kiro, claude-api, vercel)
#                 is `allowed`, or `blocked (<reason>)` with its `reason_code` (budget_rung only for Claude, headroom,
#                 priority_pause, slot_cap, hold) and every `reasons` row. `blocking_reasons` are the codes every
#                 provider shares. A priority pause stops only non-priority work: while a takeable priority row or
#                 priority entry can start it blocks no provider, and the notes say how many takeable priority
#                 rows can start; with none it blocks every provider and the notes say none can start (config#2625).
#                 `errors` is the status_tick `errors`
#                 text built from this structure by code; the tick passes it through scripts/tick-launch-errors.sh
#                 (the saved structure is also <dir>/launch-blockers.json) and never types the cause itself
#   hygiene       the backlog hygiene child's one decision (config#2618), `hygiene: start`, `hygiene: not due` or
#                 `hygiene: blocked: <code>` with one code from scripts/hygiene_gate.py (its precedence is in that
#                 file's header). The tick starts the child on `start` and does not re-judge it
#   provider_probe  the provider probe's reading from <dir>/provider-probe.json (config#2615): {present,
#                 status (fresh|stale|missing), stale, age_seconds, interval_seconds, stale_after_seconds,
#                 checked_at, providers: {<provider>: {state (ok|unavailable), ok, total, age_seconds,
#                 age, checked_at}}, line}. `line` is the one owner-facing line: `probe: fresh (age 3m):
#                 opencode ok 1/11 (age 3m), ...`, `probe: stale (age 25m; stale after 20m): ...` or
#                 `probe: missing`. The probe runs from provider-probe.timer, not the tick; an age
#                 older than twice PROVIDER_PROBE_INTERVAL_SECONDS (scripts/provider-probe.conf) is
#                 stale. No budget rung or gate is consulted here.
#   budget_rung   the budget rung the loop is on (`normal`, `no_opus`, `no_new_slots`, `gate_only`): loop-state's own
#                 (`status_read` `pressure.budget_rung`, so a rung the projected week end released reads `normal`,
#                 example_conf#1817) when it is readable, else the one the week's headroom puts it on (used% since the
#                 reset minus elapsed% of the week; edges +5, +10, +15 from hour 0, as in loop-state, without its
#                 hysteresis; argus/247); the spent allowance gives `gate_only` either way; null when neither is known
#                 (or an `ignore_weekly_budget` override is live). Also written to <dir>/budget-rung
#                 (removed when null), where hooks/tick-report-guard.py reads it: a report line for an issue whose
#                 `owner answered: ... [rung: <level>]` comment still matches it is denied (example_conf#1635).
#                 Put the same level in the `[rung: ...]` tag of a record you write for a budget block
#                 Under a scoped lift (a live `budget_lift_scope` beside a live budget lift, example_conf#1772) the
#                 rung is read as if the lift were absent, so it is the rung every issue outside the scope waits for
#   budget_item   the stable id of the budget report item, `budget:<rung>:<Sydney date of the week's reset>` (`budget:gate_only:2026-12-03`),
#                 or null when there is no rung or no weekly reset. Also written to <dir>/budget-item (removed when null). A budget or gate
#                 report item has no issue to hold its `owner answered:` record, so put this id in the record's `[item: <id>]` tag
#                 (`owner_answered.py format --item`): hooks/tick-report-guard.py denies a budget line while a comment carrying the id
#                 is found by search, and the week's reset or a rung change gives a new id (example_conf#1794)
#   budget_lift_scope  the live scope of a scoped budget lift, `{maps, issues}` (lists of `owner/repo#N`), or null when no
#                 lift is live or none is scoped. Non-null: read the queue with `--within-lift-scope` while `budget_rung`
#                 is above `normal` (docs/reference/tick-charter/scoped-budget-lift.md)
#   budget_rung_without_override  the rung the week's real headroom and spent allowance put the loop on (`normal`, `no_opus`,
#                 `no_new_slots`, `gate_only`) while an `ignore_weekly_budget` or `lift_budget_rung` override is live,
#                 reading `budget-signals` when `ignore_weekly_budget` stripped the loop-wake files; null when no lift
#                 override is live or the figures are unreadable (config#1965)
#   lift_scope_in_ordering  true when a lift override is live, `budget_lift_scope` is null, and a directives `ordering`
#                 entry names a scoped lift or override restriction; false otherwise (config#1965)
#   unsettled_workers  the sweep's list (example_conf#1687): {read, threads, children, held, errors, settle}. `settle` is the run of
#                 scripts/settle-finished-threads.sh that came first (example_conf#2234): {ran, exit, settled, failed, unread, problems}. `threads` are this host's worker
#                 threads (titled `<repo>/<number> ...`) that T3 still shows unsettled although their issue is
#                 closed: [{thread_id, title, issue, closed_at}], from hooks/t3-unsettled-workers.py. `scripts/close-verify.sh
#                 --post --settle` settles a thread as part of the close, so a thread listed here is one that close
#                 missed (a close done by hand, a thread an earlier worker of the issue died in, a failed settle).
#                 Settle each with `bash scripts/t3-settle-thread.sh <thread_id>`. `read` is false when the T3 state or the
#                 helper could not be read (an `errors` line says why): a failed sweep read never fails the tick. Only
#                 this host's T3 holds these threads, so a homelab worker is swept by homelab's own tick-read or, from
#                 WSL2, by `t3_thread_organize settle` with its `environmentId`.
#                 `children` and `held` (example_conf#1699) are read from loop-state as well: `children` are ledger
#                 children whose thread's last run has ended, `state: finished` (the ledger still has it open and
#                 its run finished cleanly: verify it, `child_close` it and `bash scripts/t3-settle-thread.sh
#                 <thread_id>` in the one step), `paused` (open child whose latest run is `interrupted`/`failed`
#                 or whose thread is snoozed, config#2167: leave open instead of closing as finished), or
#                 `closed_unsettled` (closed in the last 7 days, thread never settled: settle it); `held` are
#                 unsettled worker threads whose issue is still open, whose run ended and that hold no slot (a
#                 held close whose slot went): `bash scripts/settle-held.sh <issue> <thread_id> "<resume note>"`
#                 leaves the note on the issue and settles the thread, or `slot_start`/park it instead. A ledger
#                 or slot list that could not be read leaves its list empty with a line in `errors`
#
# One tick at a time (example_conf#1569). A call marks the tick started: it clears <dir>/tick-queued and
# <dir>/tick-wake.merged and sets <dir>/tick-running (hooks/tick-wake-state.sh), so a wake that arrives
# from then on merges into this tick instead of queueing another run. `tick-read.sh --end`, the last call
# of the tick, clears tick-running and prints {"merged_wakes": N, "rerun": N > 0}: when rerun is true the
# tick runs its checklist once more in the same turn, from `tick-read.sh` again.
#
# `tick-read.sh --gates` prints {host, read_at, slot_cap, host_caps, gates} for this host and nothing else: no tick
# marker, no sync, no budget read, no work order. It is what the other host's tick-read runs over ssh.
#
# `tick-read.sh --digest-sent` writes today's Sydney date (YYYY-MM-DD) to <dir>/digest.last, prints
# {"digest_sent": "<date>"} and exits 0, doing nothing else (not even marking the tick started).
#
# Re-running step 1 (only when direction.json or afk.json is missing or older than 15 min): the
# deploy-copy sync under the shared flock, then budget-signals and the needs:owner listing, with
# the same stop rules as the checklist. The directives are read on every run, for the limits and
# the live gates. On a failure it prints one line and exits 1, and the tick must call no tick_gate:
#   GATE-STOP: deploy copy update failed
#   GATE-STOP: directives read from loop-state failed
#   GATE-STOP: needs:owner listing failed
# A budget-signals that gives nothing readable is not a stop: window and weekly stay unset and
# the errors say `budget-signals: no readable output`, as loop-wake records it.
#
# Env (tests set these; the defaults are the live paths):
#   TICK_READ_DIR              the loop-wake directory (~/.argus/loop-wake)
#   TICK_READ_PROVIDER_PROBE   the probe's JSON file (<dir>/provider-probe.json)
#   TICK_READ_PROVIDER_PROBE_CONFIG  the interval file (<repo>/scripts/provider-probe.conf)
#   TICK_READ_HOOKS            holds directives_effective.py and backlog-labels.py (<repo>/hooks)
#   TICK_READ_SYNC             the deploy-copy sync (<repo>/scripts/sync-deploy-copy.sh)
#   TICK_READ_LOCK             the deploy flock file (/tmp/example_conf-deploy.lock)
#   TICK_READ_BUDGET_BIN       budget-signals (on PATH, else ~/.local/bin, else envs/wsl2/bin)
#   TICK_READ_DIRECTIVES_FILE  a saved directives_read result, passed to directives_effective.py --file
#   TICK_READ_PROC_DIR         /proc
#   TICK_READ_TICK_PREP        the work-order writer (<repo>/hooks/tick-prep.py)
#   TICK_READ_QUOTA            the shared quota gate (<repo>/hooks/gh_quota.py); its `status --line` adds a
#                              `quota:` line to both roles' errors while GitHub calls are held (example_conf#1727)
#   TICK_READ_NOW              ISO UTC time to use as now (also the clock for owner_quiet and the digest)
#   TICK_READ_OWNER_QUIET_HOURS  HH:MM-HH:MM Sydney, the owner's quiet hours (22:00-05:00)
#   TICK_READ_DIGEST_WINDOW_HOURS  hours after the quiet hours end in which the morning digest is due (6)
#   TICK_READ_CLAUDE_BIN       claude for the usage self-heal (on PATH, else ~/.local/share/fnm/aliases/default/bin,
#                              else ~/.local/bin)
#   TICK_READ_SYDNEY_TIME      HH:MM for the quiet window (Sydney time now); TICK_READ_SYDNEY_ZONE its name
#   TICK_READ_HOST             wsl2 or homelab (homelab when `hostname` says so, else wsl2)
#   TICK_READ_DISK_USE         the disk use percent, in place of `df` (empty = unreadable)
#   TICK_READ_STATUS           the status reader, run as `<cmd> --status` (python3 <hooks>/directives_effective.py)
#   TICK_READ_UNSETTLED        the sweep's reader (python3 <hooks>/t3-unsettled-workers.py)
#   TICK_READ_SLOTS            the slot reader, run as `<cmd> --slots all` (python3 <hooks>/directives_effective.py)
#   TICK_READ_PRIORITY         the priority reader, run as `<cmd> priority <issue>...` (python3 <hooks>/backlog-labels.py)
#   TICK_READ_LEASE            the lease reader, run as `<cmd> --lease` (python3 <hooks>/directives_effective.py)
#   TICK_READ_REMOTE_SCRIPT    tick-read.sh as a remote shell sees it on homelab (~/repos/<deploy copy name>/scripts/tick-read.sh)
#   TICK_READ_SSH, TICK_READ_SSH_TIMEOUT  the ssh binary for homelab's gates (ssh) and its limit in seconds (40)
set -uo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/config-root.sh
source "$root/scripts/config-root.sh"
export TICK_READ_REMOTE_SCRIPT="${TICK_READ_REMOTE_SCRIPT:-$(config_remote_path scripts/tick-read.sh)}"

exec python3 - "$root" "$@" <<'PY'
import atexit
import json
import os
import re
import shlex
import shutil
import tempfile
import subprocess
import sys
import time
from datetime import datetime, timezone
from zoneinfo import ZoneInfo

ROOT = sys.argv[1]
ARGS = sys.argv[2:]
# `--thread-id <id>` (the default read only) puts the caller's thread id first in each tick_gate_json.
THREAD_ID = None
if len(ARGS) == 2 and ARGS[0] == "--thread-id" and ARGS[1]:
    THREAD_ID, ARGS = ARGS[1], []
if ARGS not in ([], ["--end"], ["--digest-sent"], ["--gates"]):
    print("usage: tick-read.sh [--end | --digest-sent | --gates | --thread-id <id>]", file=sys.stderr)
    sys.exit(64)
GATES_ONLY = ARGS == ["--gates"]
HOME = os.path.expanduser("~")
FRESH_SECONDS = 15 * 60


def env(name, default=None):
    value = os.environ.get(name)
    return default if value is None else value


DIR = env("TICK_READ_DIR", os.path.join(HOME, ".argus", "loop-wake"))
PROVIDER_PROBE = env("TICK_READ_PROVIDER_PROBE", os.path.join(DIR, "provider-probe.json"))
PROVIDER_PROBE_CONFIG = env("TICK_READ_PROVIDER_PROBE_CONFIG", os.path.join(ROOT, "scripts", "provider-probe.conf"))
HOOKS = env("TICK_READ_HOOKS", os.path.join(ROOT, "hooks"))
sys.path.insert(0, HOOKS)
sys.path.insert(0, os.path.join(ROOT, "scripts"))
import launch_blockers as launch_blockers_lib  # noqa: E402
import hygiene_gate  # noqa: E402
from directives_effective import (  # noqa: E402
    effective_owner_quiet_hours,
    effective_quiet_window,
    in_quiet_window,
    live_priority_issues,
    live_standing_orders,
    parse_quiet_window,
)
from owner_answered import budget_item_id, derive_rung, week_elapsed_seconds  # noqa: E402
SYNC = env("TICK_READ_SYNC", os.path.join(ROOT, "scripts", "sync-deploy-copy.sh"))
LOCK = env("TICK_READ_LOCK", "/tmp/example_conf-deploy.lock")
PROC = env("TICK_READ_PROC_DIR", "/proc")
TICK_PREP = env("TICK_READ_TICK_PREP", os.path.join(HOOKS, "tick-prep.py"))
SYDNEY = ZoneInfo("Australia/Sydney")
OWNER_QUIET_DEFAULT = "22:00-05:00"
DIGEST_WINDOW_DEFAULT_HOURS = 6.0
USAGE_REFRESH_SECONDS = 60 * 60


def remove(name):
    try:
        os.remove(os.path.join(DIR, name))
    except OSError:
        pass


def now_utc():
    given = env("TICK_READ_NOW")
    if given:
        return datetime.fromisoformat(given.replace("Z", "+00:00"))
    return datetime.now(timezone.utc)


# ---- the morning digest was sent (example_conf#1622): record today's Sydney date and stop ----
if ARGS == ["--digest-sent"]:
    today = now_utc().astimezone(SYDNEY).date().isoformat()
    try:
        os.makedirs(DIR, exist_ok=True)
        with open(os.path.join(DIR, "digest.last"), "w") as handle:
            handle.write(today + "\n")
    except OSError as error:
        print("tick-read: could not record the digest: %s" % error, file=sys.stderr)
        sys.exit(1)
    print(json.dumps({"digest_sent": today}, separators=(",", ":")))
    sys.exit(0)

# ---- one tick at a time (example_conf#1569): hooks/tick-wake-state.sh's three markers ----
if ARGS == ["--end"]:
    # The last call of a tick. tick-running goes first, so a wake that arrives after it is not merged
    # (it posts a run of its own) and one that arrived before it is counted here.
    remove("tick-running")
    merged_path = os.path.join(DIR, "tick-wake.merged")
    counted = os.path.join(DIR, "tick-wake.merged.counted")
    try:
        os.replace(merged_path, counted)
        with open(counted) as handle:
            merged = sum(1 for line in handle if line.strip())
    except OSError:
        merged = 0
    remove("tick-wake.merged.counted")
    print(json.dumps({"merged_wakes": merged, "rerun": merged > 0}, separators=(",", ":")))
    sys.exit(0)

# The tick has started: the run that was queued for it is this one, and the wakes merged into it are
# read below. Wakes from here on merge into this run (tick-running) and are reported by --end.
# A --gates read marks nothing: it is the other host's read of this host's gates, not a tick.
if not GATES_ONLY:
    remove("tick-queued")
    remove("tick-wake.merged")
    try:
        os.makedirs(DIR, exist_ok=True)
        with open(os.path.join(DIR, "tick-running"), "w") as handle:
            handle.write("%d\n" % datetime.now(timezone.utc).timestamp())
    except OSError as error:
        print("tick-read: could not mark the tick running: %s" % error, file=sys.stderr)


def take_owner_relays():
    """The relays the owner chat queued (hooks/tick-webhook-post.sh --relay, example_conf#1682), oldest
    first. The queue file is moved to owner-relay.handled (the last batch, overwritten) so the tick reads
    each once; a line that is not a JSON object with a text is skipped. A relay the chat already
    delivered by steer (config#2585) has a line in owner-relay.steered (`tick-webhook-post.sh
    --steer-sent <text>`): its queued copy is skipped once, and the steered record is consumed; an
    unmatched steered record is kept for its queued copy."""
    queue = os.path.join(DIR, "owner-relay.queue")
    handled = os.path.join(DIR, "owner-relay.handled")
    steered_path = os.path.join(DIR, "owner-relay.steered")
    try:
        os.replace(queue, handled)
        with open(handled) as handle:
            lines = handle.read().splitlines()
    except OSError:
        return []
    steered = []
    try:
        with open(steered_path) as handle:
            steered_lines = handle.read().splitlines()
    except OSError:
        steered_lines = []
    for line in steered_lines:
        try:
            entry = json.loads(line)
        except ValueError:
            continue
        if isinstance(entry, dict) and isinstance(entry.get("text"), str):
            steered.append((entry["text"], line))
    matched = []
    relays = []
    for line in lines:
        try:
            entry = json.loads(line)
        except ValueError:
            continue
        if isinstance(entry, dict) and isinstance(entry.get("text"), str):
            hit = next((i for i, (text, _) in enumerate(steered) if text == entry["text"]), None)
            if hit is not None:
                matched.append(steered.pop(hit)[1])
                continue
            relays.append({"at": entry.get("at") if isinstance(entry.get("at"), str) else None, "text": entry["text"]})
    if matched:
        try:
            if steered:
                with open(steered_path, "w") as handle:
                    handle.write("\n".join(line for _, line in steered) + "\n")
            else:
                os.remove(steered_path)
        except OSError:
            pass
    return relays


def host_name():
    named = env("TICK_READ_HOST")
    if named:
        return named
    try:
        out = subprocess.run(["hostname"], capture_output=True, text=True, stdin=subprocess.DEVNULL, check=False).stdout.strip()
    except OSError:
        out = ""
    return "homelab" if out == "homelab" else "wsl2"


def gate_stop(reason):
    print(f"GATE-STOP: {reason}")
    sys.exit(1)


def read_json_file(name):
    try:
        with open(os.path.join(DIR, name)) as handle:
            data = json.load(handle)
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) else None


def describe_file(data, now):
    """present, fresh, gathered_at and age_seconds of one loop-wake file."""
    gathered = data.get("gathered_at") if data else None
    age = None
    if isinstance(gathered, str):
        try:
            age = int((now - datetime.fromisoformat(gathered.replace("Z", "+00:00"))).total_seconds())
        except ValueError:
            gathered = None
    else:
        gathered = None
    fresh = age is not None and 0 <= age <= FRESH_SECONDS
    return {"present": data is not None, "fresh": fresh, "gathered_at": gathered, "age_seconds": age}


def provider_probe_interval():
    """The probe's interval in seconds: TICK_READ_PROVIDER_PROBE_INTERVAL, then scripts/provider-probe.conf, else 600."""
    seconds = 600
    try:
        with open(PROVIDER_PROBE_CONFIG, encoding="utf-8") as handle:
            for line in handle:
                match = re.match(r"\s*PROVIDER_PROBE_INTERVAL_SECONDS\s*=\s*(\d+)\s*$", line)
                if match and int(match.group(1)) > 0:
                    seconds = int(match.group(1))
                    break
    except OSError:
        pass
    override = env("TICK_READ_PROVIDER_PROBE_INTERVAL")
    if override and override.isdigit() and int(override) > 0:
        seconds = int(override)
    return seconds


def human_age(seconds):
    if seconds is None:
        return "unknown"
    if seconds < 60:
        return "%ds" % seconds
    if seconds < 3600:
        return "%dm" % (seconds // 60)
    return "%dh%dm" % (seconds // 3600, (seconds % 3600) // 60)


def describe_provider_probe(now):
    """The probe reading with each provider's age and state, a stale marker past twice the interval, or missing (config#2615)."""
    interval = provider_probe_interval()
    stale_after = 2 * interval
    missing = {"present": False, "status": "missing", "stale": False, "age_seconds": None,
               "interval_seconds": interval, "stale_after_seconds": stale_after, "checked_at": None,
               "providers": {}, "line": "probe: missing"}
    try:
        with open(PROVIDER_PROBE, encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, ValueError):
        return missing
    if not isinstance(data, dict) or not isinstance(data.get("results"), list):
        return missing

    def stamp_of(value):
        if not isinstance(value, str) or not value:
            return None
        try:
            return datetime.fromisoformat(value.replace("Z", "+00:00"))
        except ValueError:
            return None

    rows = [row for row in data["results"] if isinstance(row, dict)]
    checked = stamp_of(data.get("checked_at"))
    if checked is None:
        stamps = [stamp_of(row.get("checked_at")) for row in rows]
        stamps = [stamp for stamp in stamps if stamp is not None]
        checked = max(stamps) if stamps else None
    age = int((now - checked).total_seconds()) if checked is not None else None
    stale = age is not None and age > stale_after

    order = []
    grouped = {}
    for row in rows:
        provider = row.get("provider")
        if not isinstance(provider, str) or not provider:
            continue
        if provider not in grouped:
            order.append(provider)
            grouped[provider] = {"ok": 0, "total": 0, "checked": None}
        entry = grouped[provider]
        entry["total"] += 1
        if row.get("result") == "ok":
            entry["ok"] += 1
        stamp = stamp_of(row.get("checked_at"))
        if stamp is not None and (entry["checked"] is None or stamp > entry["checked"]):
            entry["checked"] = stamp
    providers = {}
    parts = []
    for provider in order:
        entry = grouped[provider]
        provider_age = int((now - entry["checked"]).total_seconds()) if entry["checked"] is not None else age
        state = "ok" if entry["ok"] else "unavailable"
        providers[provider] = {
            "state": state,
            "ok": entry["ok"],
            "total": entry["total"],
            "age_seconds": provider_age,
            "age": human_age(provider_age),
            "checked_at": entry["checked"].astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ") if entry["checked"] is not None else None,
        }
        parts.append("%s %s %d/%d (age %s)" % (provider, state, entry["ok"], entry["total"], human_age(provider_age)))
    detail = ", ".join(parts) if parts else "no readings"
    if stale:
        status = "stale"
        line = "probe: stale (age %s; stale after %s): %s" % (human_age(age), human_age(stale_after), detail)
    else:
        status = "fresh"
        line = "probe: fresh (age %s): %s" % (human_age(age), detail)
    return {
        "present": True,
        "status": status,
        "stale": stale,
        "age_seconds": age,
        "interval_seconds": interval,
        "stale_after_seconds": stale_after,
        "checked_at": checked.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ") if checked is not None else None,
        "providers": providers,
        "line": line,
    }


def number(value):
    return value if isinstance(value, (int, float)) and not isinstance(value, bool) else None


# The whole read must return inside the tick's Bash limit (120 s, #2715). Every step's own timeout is
# clipped to what is left of this budget; a step past it raises TimeoutExpired, which the callers
# already treat as a failed read of that source, so the read reports it and carries on.
READ_BUDGET_SECONDS = float(env("TICK_READ_BUDGET_SECONDS", "90"))
READ_DEADLINE = time.monotonic() + READ_BUDGET_SECONDS


def run(command, **kwargs):
    left = READ_DEADLINE - time.monotonic()
    if left <= 0:
        raise subprocess.TimeoutExpired(command, 0)
    kwargs["timeout"] = min(kwargs.get("timeout", left), left)
    return subprocess.run(command, capture_output=True, text=True, stdin=subprocess.DEVNULL, check=False, **kwargs)


# ---- the live directives: the limits, and the version, always read ----
HOST = host_name()
directives_cmd = [sys.executable, os.path.join(HOOKS, "directives_effective.py"), "--host", HOST]
SAVED_DIRECTIVES = env("TICK_READ_DIRECTIVES_FILE")
SCRATCH = tempfile.mkdtemp(prefix="tick-read-")
atexit.register(shutil.rmtree, SCRATCH, ignore_errors=True)
if SAVED_DIRECTIVES:
    directives_cmd += ["--file", SAVED_DIRECTIVES]
else:
    SAVED_DIRECTIVES = os.path.join(SCRATCH, "directives.json")
    directives_cmd += ["--save", SAVED_DIRECTIVES]

now = now_utc()
direction_file = read_json_file("direction.json")
afk_file = read_json_file("afk.json")
order_file = read_json_file("work-order.json")
files = {
    "direction": describe_file(direction_file, now),
    "afk": describe_file(afk_file, now),
    "work_order": describe_file(order_file, now),
}
refresh = not GATES_ONLY and not (files["direction"]["fresh"] and files["afk"]["fresh"])

# ---- step 1, re-run only when direction.json or afk.json cannot be trusted ----
step1 = None
if refresh:
    synced = run(["flock", "-w", "120", LOCK, "bash", SYNC])
    if synced.returncode != 0:
        gate_stop("deploy copy update failed")

directives = run(directives_cmd)
if directives.returncode != 0:
    gate_stop("directives read from loop-state failed")
try:
    effective = json.loads(directives.stdout)
    if not isinstance(effective, dict):
        raise ValueError("not an object")
except ValueError:
    gate_stop("directives read from loop-state failed")

# ---- the work order: a missing or stale one is regenerated here (example_conf#1569) ----
# loop-wake runs tick-prep on every poll, but a tick must not act on an order older than its limit
# whatever loop-wake did. tick-prep is told what loop-wake tells it. A tick-prep that is absent (a deploy
# copy before the promotion that ships it) or fails leaves the order as it was, reported stale as before.
order_regenerated = False
if not GATES_ONLY and not files["work_order"]["fresh"] and os.path.isfile(TICK_PREP) and os.path.isfile(SAVED_DIRECTIVES):
    temp_order = os.path.join(DIR, "work-order.json.tmp")
    try:
        prepared = run([sys.executable, TICK_PREP, "--state-dir", DIR, "--out", temp_order,
                        "--directives", SAVED_DIRECTIVES, "--host", HOST], timeout=300)
        regenerated = read_json_file("work-order.json.tmp") if prepared.returncode == 0 else None
        if regenerated is not None:
            os.replace(temp_order, os.path.join(DIR, "work-order.json"))
            order_file = regenerated
            files["work_order"] = describe_file(order_file, now)
            order_regenerated = True
    except (OSError, subprocess.SubprocessError):
        pass
    remove("work-order.json.tmp")

def find_budget_bin():
    found = env("TICK_READ_BUDGET_BIN") or shutil.which("budget-signals")
    if not found:
        for candidate in (os.path.join(HOME, ".local", "bin", "budget-signals"),
                          os.path.join(ROOT, "envs", "wsl2", "bin", "budget-signals")):
            if os.access(candidate, os.X_OK):
                return candidate
    return found


def read_budget():
    """budget-signals' reply and its error lines; ({}, [the no-output line]) when it gives nothing readable."""
    budget_bin = find_budget_bin()
    try:
        result = run([budget_bin]) if budget_bin else None
        parsed = json.loads(result.stdout) if result is not None and result.returncode == 0 else None
        if not isinstance(parsed, dict):
            raise ValueError("no output")
        return parsed, [str(line) for line in parsed.get("errors") or []]
    except (OSError, ValueError, AttributeError):
        return {}, ["budget-signals: no readable output"]


def budget_figures(budget, budget_errors):
    window = number(budget.get("window_used_percent"))
    weekly_used = number(budget.get("weekly_used_percent"))
    weekly_resets = budget.get("weekly_resets_at")
    # The server takes the two weekly fields together or not at all (argus#862).
    weekly = (weekly_used, weekly_resets) if weekly_used is not None and isinstance(weekly_resets, str) and weekly_resets else None
    return {"window": window, "weekly": weekly, "errors": budget_errors}


# An owner answer already removed needs:owner on GitHub, but the files carry the set they gathered up to 15
# minutes ago, so the gate saw no change and step 13b never un-parked the slot (example_conf#1838).
# hooks/tick-webhook-post.sh leaves needs-owner.stale on an owner-answered wake or a relay: the marker makes
# this read list needs:owner itself, once, and write the set back into the files it trusts. It is taken
# before the listing, so a marker written during the listing survives, and put back when the listing fails.
STALE_MARKER = "needs-owner.stale"
relist = not GATES_ONLY and os.path.exists(os.path.join(DIR, STALE_MARKER))
relisted_needs = None


def list_needs_owner():
    if relist:
        remove(STALE_MARKER)
    needs = run([sys.executable, os.path.join(HOOKS, "backlog-labels.py"), "needs-owner"])
    try:
        if needs.returncode != 0:
            raise ValueError("listing failed")
        return [item["slot_key"] if item.get("slot_key") else f'{item["repository"]["nameWithOwner"]}#{item["number"]}' for item in json.loads(needs.stdout)]
    except (ValueError, KeyError, TypeError):
        if relist:
            try:
                open(os.path.join(DIR, STALE_MARKER), "w").close()
            except OSError:
                pass
        gate_stop("needs:owner listing failed")


def write_back_needs_owner(name, listed):
    """Put the fresh needs:owner set into a loop-wake file, keeping everything else, its time and its mode."""
    path = os.path.join(DIR, name)
    data = read_json_file(name)
    if data is None:
        return
    data["needs_owner"] = listed
    temp = path + ".tmp"
    try:
        with open(temp, "w") as handle:
            json.dump(data, handle, separators=(",", ":"))
            handle.write("\n")
        shutil.copymode(path, temp)
        os.replace(temp, path)
    except OSError:
        remove(name + ".tmp")


budget = {}
if refresh:
    budget, budget_errors = read_budget()
    step1 = dict(budget_figures(budget, budget_errors), needs_owner=list_needs_owner())
elif relist:
    relisted_needs = list_needs_owner()
    write_back_needs_owner("direction.json", relisted_needs)
    write_back_needs_owner("afk.json", relisted_needs)


# ---- the usage self-heal (example_conf#1622) ----
# budget-signals never refreshes the OAuth token itself (rotating it from there could log a session out);
# a Claude Code run does. A 401, or a token already past its expiry, gets one `claude -p` an hour.
UNAUTHORISED = re.compile(r"HTTPError: 401\b|OAuth token expired")
extra_lines = []


def unauthorised(lines):
    return any(UNAUTHORISED.search(str(line)) for line in lines)


def find_claude():
    given = env("TICK_READ_CLAUDE_BIN")
    if given:
        return given
    found = shutil.which("claude")
    if found:
        return found
    # Not on PATH outside a login shell: the stable fnm alias, then the native installer's path.
    for candidate in (os.path.join(HOME, ".local", "share", "fnm", "aliases", "default", "bin", "claude"),
                      os.path.join(HOME, ".local", "bin", "claude")):
        if os.access(candidate, os.X_OK):
            return candidate
    return None


def refresh_token():
    """Run `claude -p` once; True when it exited 0, else False with a `usage-refresh:` line."""
    claude = find_claude()
    if not claude or not os.access(claude, os.X_OK):
        extra_lines.append(f"usage-refresh: claude not found ({claude or 'not on PATH or in ~/.local'}), token not refreshed")
        return False
    child_env = dict(os.environ)
    child_env["PATH"] = os.pathsep.join([os.path.dirname(os.path.abspath(claude)),
                                         os.path.join(HOME, ".local", "share", "fnm", "aliases", "default", "bin"),
                                         child_env.get("PATH", "")])
    try:
        result = subprocess.run(["timeout", "60", claude, "-p", "reply with ok"], stdin=subprocess.DEVNULL,
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=child_env, check=False)
    except OSError as error:
        extra_lines.append(f"usage-refresh: claude -p could not run ({type(error).__name__}), token not refreshed")
        return False
    if result.returncode == 124:
        extra_lines.append("usage-refresh: claude -p timed out after 60 s, token not refreshed")
        return False
    if result.returncode != 0:
        extra_lines.append(f"usage-refresh: claude -p failed (exit {result.returncode}), token not refreshed")
        return False
    return True


def drop_usage_backoff():
    """Let the re-read ask again: drop the backoff budget-signals set on the 401, keeping the rest of its state."""
    directory = os.environ.get("BUDGET_SIGNALS_STATE_DIR")
    if not directory:
        base = os.environ.get("XDG_STATE_HOME") or os.path.join(HOME, ".local", "state")
        directory = os.path.join(base, "budget-signals")
    path = os.path.join(directory, "usage.json")
    try:
        with open(path, encoding="utf-8") as handle:
            state = json.load(handle)
    except FileNotFoundError:
        return
    except (OSError, ValueError) as error:
        extra_lines.append(f"usage-refresh: budget-signals state unreadable ({type(error).__name__}), backoff left in place")
        return
    if not isinstance(state, dict) or "retry_until" not in state:
        return
    state.pop("retry_until")
    temporary = f"{path}.{os.getpid()}.tmp"
    try:
        descriptor = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
            json.dump(state, handle)
        os.replace(temporary, path)
    except OSError as error:
        extra_lines.append(f"usage-refresh: budget-signals backoff not dropped ({type(error).__name__})")


def read_epoch(name):
    try:
        with open(os.path.join(DIR, name)) as handle:
            return int(handle.read().strip())
    except (OSError, ValueError):
        return None


usage_refreshed = None
if step1 is not None:
    seen_errors = step1["errors"]
else:
    seen_errors = [line for data in (direction_file, afk_file) for line in ((data or {}).get("errors") or [])]
now_epoch = int(now.timestamp())
last_refresh = read_epoch("usage-refresh.last")
if not GATES_ONLY and unauthorised(seen_errors) and (last_refresh is None or now_epoch - last_refresh >= USAGE_REFRESH_SECONDS):
    try:
        os.makedirs(DIR, exist_ok=True)
        with open(os.path.join(DIR, "usage-refresh.last"), "w") as handle:
            handle.write("%d\n" % now_epoch)
    except OSError as error:
        extra_lines.append(f"usage-refresh: marker not written ({type(error).__name__}), the hourly limit may not hold")
    usage_refreshed = False
    if refresh_token():
        drop_usage_backoff()
        budget, budget_errors = read_budget()
        usage_refreshed = not unauthorised(budget_errors)
        if step1 is not None:
            step1.update(budget_figures(budget, budget_errors))


# ---- the host's slot gates, read live (the charter's Load, Memory and Disk gates and quiet window) ----
def psi(name, kind):
    """avg60 of the `kind` line of /proc/pressure/<name> as text, or None when unreadable."""
    try:
        with open(os.path.join(PROC, "pressure", name)) as handle:
            for line in handle:
                fields = line.split()
                if fields and fields[0] == kind:
                    for field in fields[1:]:
                        if field.startswith("avg60="):
                            float(field[6:])
                            return field[6:]
    except (OSError, ValueError):
        pass
    return None


def load5():
    try:
        with open(os.path.join(PROC, "loadavg")) as handle:
            text = handle.read().split()[1]
        float(text)
        return text
    except (OSError, ValueError, IndexError):
        return None


def disk_use(path):
    if "TICK_READ_DISK_USE" in os.environ:
        text = re.sub(r"\D", "", os.environ["TICK_READ_DISK_USE"])
    else:
        try:
            out = run(["df", "--output=pcent", path]).stdout.splitlines()
        except OSError:
            out = []
        text = re.sub(r"\D", "", out[-1]) if out else ""
    return int(text) if text else None


def sydney_clock():
    given = env("TICK_READ_SYDNEY_TIME")
    if given:
        return given, env("TICK_READ_SYDNEY_ZONE", "AEDT")
    local = now.astimezone(ZoneInfo("Australia/Sydney"))
    return local.strftime("%H:%M"), local.strftime("%Z")


max_load = number(effective.get("max_load"))
max_load = 6 if max_load is None else max_load
max_io = number(effective.get("max_io_pressure"))
max_memory = number(effective.get("max_memory_pressure"))
max_disk = number(effective.get("max_disk_percent"))

gate_lines = []
blocked = False
load = load5()
io_value = psi("io", "full") if max_io is not None else None
io_gate = {"max": max_io, "full_avg60": io_value, "verdict": "skipped"}
load_gate = {"load5": load, "max_load": max_load, "verdict": "skipped"}
if max_io is not None and io_value is not None:
    if float(io_value) >= max_io:
        blocked = True
        io_gate["verdict"] = "blocked"
        gate_lines.append(f"io gate: full avg60 {io_value} >= max_io_pressure {max_io}")
    else:
        io_gate["verdict"] = "ok"
else:
    if max_io is not None:
        io_gate["verdict"] = "missing"
        gate_lines.append(f"io gate: /proc/pressure/io missing, falling back to load5 {load or 'unread'} vs max_load {max_load}")
    if load is None:
        load_gate["verdict"] = "unread"
        gate_lines.append("load gate: /proc/loadavg unreadable, not gating")
    elif float(load) >= max_load:
        blocked = True
        load_gate["verdict"] = "blocked"
        gate_lines.append(f"load gate: load5 {load} >= max_load {max_load}")
    else:
        load_gate["verdict"] = "ok"

hhmm, zone = sydney_clock()
quiet_start, quiet_end = effective_quiet_window(effective)
quiet_text = f"{quiet_start // 60:02d}:{quiet_start % 60:02d}-{quiet_end // 60:02d}:{quiet_end % 60:02d}"
quiet_gate = {"sydney_time": hhmm, "zone": zone, "window": quiet_text, "verdict": "ok"}
clock = re.fullmatch(r"(\d\d):(\d\d)", hhmm)
if clock and in_quiet_window(int(clock[1]) * 60 + int(clock[2]), (quiet_start, quiet_end)):
    blocked = True
    quiet_gate["verdict"] = "blocked"
    gate_lines.append(f"load gate: {hhmm} {zone}, quiet window {quiet_text.replace('-', '–')} (load5 {load or 'unread'})")

memory_value = psi("memory", "some") if max_memory is not None else None
memory_gate = {"max": max_memory, "some_avg60": memory_value, "verdict": "skipped"}
if max_memory is not None:
    if memory_value is None:
        memory_gate["verdict"] = "missing"
        gate_lines.append("memory gate: /proc/pressure/memory missing, not gating")
    elif float(memory_value) > max_memory:
        blocked = True
        memory_gate["verdict"] = "blocked"
        gate_lines.append(f"memory gate: some avg60 {memory_value} > max_memory_pressure {max_memory}")
    else:
        memory_gate["verdict"] = "ok"

# On WSL2 the disk that fills is the Windows C: drive, not the distro's own /.
disk_path, disk_label = ("/mnt/c", "C:") if HOST == "wsl2" else ("/", "/")
disk_value = disk_use(disk_path) if max_disk is not None else None
disk_gate = {"path": disk_path, "max": max_disk, "use_percent": disk_value, "verdict": "skipped"}
if max_disk is not None:
    if disk_value is None:
        disk_gate["verdict"] = "unread"
        gate_lines.append(f"disk gate: df {disk_path} unreadable, not gating")
    elif disk_value > max_disk:
        blocked = True
        disk_gate["verdict"] = "blocked"
        gate_lines.append(f"disk gate: {disk_label} {disk_value}% > max_disk_percent {max_disk}")
    else:
        disk_gate["verdict"] = "ok"

gates = {"ok": not blocked, "load": load_gate, "io": io_gate, "memory": memory_gate, "disk": disk_gate,
         "quiet_window": quiet_gate, "errors": gate_lines}

# ---- --gates: this host's gates and nothing else, for the other host's tick to read over ssh ----
if GATES_ONLY:
    print(json.dumps({
        "host": HOST,
        "read_at": now.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "slot_cap": number(effective.get("max_slots")),
        "host_caps": effective.get("host_caps") if isinstance(effective.get("host_caps"), dict) and effective.get("host_caps") else None,
        "gates": gates,
    }, separators=(",", ":"), ensure_ascii=False))
    sys.exit(0)

# ---- the tick_gate inputs ----
slot_cap = effective.get("max_slots") if number(effective.get("max_slots")) is not None else None
# A live ignore_weekly_budget override (example_conf#1573): no role's inputs carry the weekly pair.
ignore_weekly = effective.get("ignore_weekly_budget") is True
# A scoped lift (example_conf#1772): a live budget_lift_scope beside a live lift narrows it to the listed maps' children
# and issues, so the rung is still read as if the lift were absent and the scope is reported for the queue filter.
lift_live = ignore_weekly or isinstance(effective.get("lift_budget_rung"), dict)
lift_scope = effective.get("budget_lift_scope") if lift_live and isinstance(effective.get("budget_lift_scope"), dict) else None


def current_pace(through_lift=False):
    """The week's pace as the read of this tick saw it (budget-signals when step 1 re-ran, else the files), or None.

    A live ignore_weekly_budget override hides it unless `through_lift` (the scoped-lift rung reads it as if absent)."""
    if ignore_weekly and not through_lift:
        return None
    if step1 is not None:
        return number(budget.get("weekly_pace"))
    for data in (afk_file, direction_file):
        pace = number(data.get("weekly_pace")) if data else None
        if pace is not None:
            return pace
    return None


def apply_pace_slot_bonus():
    """The slot cap with the pace_slot_bonus directive applied (argus#64, example_conf#1649, #1679), and what it did.

    The bonus raises the total cap while the week's pace is below `below_pace`. A live max_slots override suspends
    it. loop-state applies the same rule to a cap the tick sends; computing it here sends the right figure and
    shows the reason, so a tick no longer rests the third slot on reading an `ordering` line.
    """
    bonus = effective.get("pace_slot_bonus")
    if not isinstance(bonus, dict):
        return slot_cap, None
    below, total = number(bonus.get("below_pace")), number(bonus.get("total_cap"))
    if below is None or total is None:
        return slot_cap, None
    pace = current_pace()
    suspended = any(isinstance(entry, dict) and entry.get("key") == "max_slots" for entry in effective.get("overrides_applied") or [])
    applied = slot_cap is not None and pace is not None and pace < below and not suspended
    reason = {"applied": applied, "weekly_pace": pace, "below_pace": below, "total_cap": total, "max_slots": slot_cap,
              "suspended_by_override": suspended}
    return (max(slot_cap, total) if applied else slot_cap), reason


slot_cap, slot_cap_bonus = apply_pace_slot_bonus()
host_caps = effective.get("host_caps") if isinstance(effective.get("host_caps"), dict) and effective.get("host_caps") else None
reserve = number(effective.get("reserve_percent"))
exempt = effective.get("budget_exempt_repos") if isinstance(effective.get("budget_exempt_repos"), list) and effective.get("budget_exempt_repos") else None
version = effective.get("version")
version = None if version is None else str(version)
override_lines = []
for entry in effective.get("overrides_applied") or []:
    if isinstance(entry, dict):
        value = json.dumps(entry.get("value"), separators=(",", ":"), ensure_ascii=False)
        override_lines.append(f"override: {entry.get('key')} {value} until {entry.get('until')}")


# ---- the shared gh quota gate (example_conf#1727) ----
# hooks/gh_quota.py holds GitHub calls below its reserve for the workers, subagents and the owner chat. Here the
# tick shows the hold on the status card: a `quota:` line in both roles' errors until the quota is back at its
# reset. A gate that cannot be read adds nothing: it never holds.
QUOTA = env("TICK_READ_QUOTA", os.path.join(HOOKS, "gh_quota.py"))


def quota_line():
    if not os.path.exists(QUOTA):
        return None
    command = [sys.executable, QUOTA] if QUOTA.endswith(".py") else [QUOTA]
    try:
        result = run(command + ["status", "--line"], timeout=20)
    except (OSError, subprocess.SubprocessError):
        return None
    line = result.stdout.strip()
    return line if result.returncode == 0 and line.startswith("quota:") else None


held_quota = quota_line()
if held_quota is not None:
    extra_lines.append(held_quota)


def role_inputs(role):
    if step1 is not None:
        source = {"needs_owner": step1["needs_owner"], "window": step1["window"], "weekly": step1["weekly"], "errors": list(step1["errors"])}
    else:
        data = direction_file if role == "direction" else afk_file
        if relisted_needs is not None:
            data = dict(data, needs_owner=relisted_needs)
        used, resets = number(data.get("weekly_used_percent")), data.get("weekly_resets_at")
        source = {
            "needs_owner": [str(item) for item in data.get("needs_owner") or []],
            "window": number(data.get("window_used_percent")),
            "weekly": (used, resets) if used is not None and isinstance(resets, str) and resets else None,
            "errors": [str(line) for line in data.get("errors") or []],
        }
    source["errors"] += [line for line in extra_lines if line not in source["errors"]]
    out = {"directives_version": version, "needs_owner": source["needs_owner"]}
    if role == "afk":
        if slot_cap is not None:
            out["slot_cap"] = slot_cap
        if host_caps is not None:
            out["host_caps"] = host_caps
    if source["window"] is not None:
        out["window_used_percent"] = source["window"]
    if source["weekly"] is not None and not ignore_weekly:
        out["weekly_used_percent"], out["weekly_resets_at"] = source["weekly"]
    if reserve is not None:
        out["reserve_percent"] = reserve
    if role == "afk":
        if exempt is not None:
            out["budget_exempt_repos"] = exempt
        errors = source["errors"]
        errors += [line for line in gate_lines + override_lines if line not in errors]
        out["errors"] = errors
    else:
        out["errors"] = source["errors"]
    return out


tick_gate = {"direction": role_inputs("direction"), "afk": role_inputs("afk")}


def gate_call_json(inputs):
    """One role's tick_gate arguments as the exact JSON text to pass: the tick copies it and retypes no field (example_conf#1683)."""
    args = dict(inputs) if THREAD_ID is None else {"thread_id": THREAD_ID, **inputs}
    return json.dumps(args, separators=(",", ":"), ensure_ascii=False)


tick_gate_json = {role: gate_call_json(inputs) for role, inputs in tick_gate.items()}


def sydney(value):
    """An ISO instant as `Thu 26 Nov 2026, 08:00 AEDT` (Sydney date and time, minute floored), or None when it is not one."""
    try:
        instant = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except (AttributeError, ValueError):
        return None
    if instant.tzinfo is None:
        return None
    return instant.astimezone(ZoneInfo("Australia/Sydney")).strftime("%a %d %b %Y, %H:%M %Z")


# ---- the owner chat, the owner's quiet hours and the morning digest (example_conf#1622) ----
OWNER_THREAD_FILE = os.path.join(DIR, "owner.thread")


def read_owner_thread_file():
    try:
        with open(OWNER_THREAD_FILE) as handle:
            text = handle.read().strip()
    except OSError:
        return None
    return text or None


def write_owner_thread_file(thread_id):
    temporary = OWNER_THREAD_FILE + ".tmp"
    with open(temporary, "w") as handle:
        handle.write(thread_id + "\n" if thread_id else "")
    os.replace(temporary, OWNER_THREAD_FILE)


def loop_state_owner_thread():
    """This host's registered owner chat per loop-state's lease_read `owner_threads`: (thread id or None, True) when
    it reads, (None, False) when it does not (example_conf#2631)."""
    command = env("TICK_READ_LEASE") or "python3 {}".format(shlex.quote(os.path.join(HOOKS, "directives_effective.py")))
    try:
        read = run(shlex.split(command) + ["--lease"], timeout=60)
        if read.returncode != 0:
            return None, False
        owner_threads = json.loads(read.stdout)["owner_threads"]
    except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError):
        return None, False
    if not isinstance(owner_threads, dict):
        return None, False
    entry = owner_threads.get(HOST)
    return (entry.strip() or None) if isinstance(entry, str) else None, True


def owner_thread_id():
    """The owner chat's thread id: this host's `owner_threads` entry in loop-state, which owner.thread is rewritten to
    when it differs (example_conf#2631). When loop-state cannot be read, owner.thread's own id, left as it is."""
    file_thread = read_owner_thread_file()
    registered, readable = loop_state_owner_thread()
    if not readable:
        return file_thread
    if registered != file_thread:
        try:
            write_owner_thread_file(registered)
        except OSError as error:
            print("owner.thread not rewritten ({}); owner_thread_id is loop-state's".format(error), file=sys.stderr)
    return registered


env_owner_quiet = env("TICK_READ_OWNER_QUIET_HOURS")
owner_quiet_fallback = env_owner_quiet if parse_quiet_window(env_owner_quiet) is not None else OWNER_QUIET_DEFAULT
owner_quiet_hours = effective_owner_quiet_hours(effective, default=owner_quiet_fallback)
owner_window = parse_quiet_window(owner_quiet_hours) or parse_quiet_window(OWNER_QUIET_DEFAULT)
sydney_now = now.astimezone(SYDNEY)
sydney_minutes = sydney_now.hour * 60 + sydney_now.minute
owner_quiet = in_quiet_window(sydney_minutes, owner_window)
try:
    with open(os.path.join(DIR, "digest.last")) as handle:
        digest_last = handle.read().strip()
except OSError:
    digest_last = None
try:
    digest_window_minutes = float(env("TICK_READ_DIGEST_WINDOW_HOURS") or DIGEST_WINDOW_DEFAULT_HOURS) * 60
except ValueError:
    digest_window_minutes = DIGEST_WINDOW_DEFAULT_HOURS * 60
# The quiet hours ended earlier today when their end is at or before now; out of them and past it, the digest is due once,
# and only within the window after that end: a standby taking over in the evening has no digest.last for the day and owes none (example_conf#1789).
morning_digest_due = (not owner_quiet and 0 <= sydney_minutes - owner_window[1] < digest_window_minutes
                      and digest_last != sydney_now.date().isoformat())

# The tick quotes this and never converts the UTC value itself (example_conf#1589).
weekly_resets_local = sydney(tick_gate["afk"].get("weekly_resets_at") or tick_gate["direction"].get("weekly_resets_at"))
# ---- the work order ----
def length(value, key=None):
    """How many items a work-order step holds, or None for a step that is absent or carries an error."""
    if key is not None:
        if not isinstance(value, dict) or "error" in value:
            return None
        value = value.get(key)
    return len(value) if isinstance(value, list) else None


def rate_limit_summary(entry):
    """The gh core quota the work order saw (example_conf#1610), or None when it carries none or could not read it."""
    if not isinstance(entry, dict) or "error" in entry:
        return None
    return {"remaining": entry.get("remaining"), "limit": entry.get("limit"), "reset": entry.get("reset"),
            "low": entry.get("low") is True, "line": entry.get("line")}


def open_items(order):
    """The work-order rows still open for the model, one line each (config#2474), whatever their `new` flag.

    A row handed to an earlier tick (`new: false`) is still the model's until its slot is settled: on 17 Dec 2026
    two ticks ended quiet with two idle workers listed, because the rows read as already handled."""
    items = []
    idle = order.get("worker_idle")
    for row in (idle.get("idle") if isinstance(idle, dict) else None) or []:
        if isinstance(row, dict):
            reason = row.get("actionable")
            items.append("worker_idle {}{}".format(row.get("issue"), " ({})".format(reason) if reason else ""))
    failed = order.get("worker_failed")
    for row in (failed.get("failed") if isinstance(failed, dict) else None) or []:
        if isinstance(row, dict):
            items.append("worker_failed {}".format(row.get("issue")))
    done = order.get("awaiting_ci")
    for row in (done.get("done") if isinstance(done, dict) else None) or []:
        if isinstance(row, dict):
            items.append("awaiting_ci_done {}".format(row.get("issue")))
    cleared = order.get("approval_cleared")
    for row in (cleared.get("cleared") if isinstance(cleared, dict) else None) or []:
        if isinstance(row, dict):
            items.append("approval_cleared {}".format(row.get("issue")))
    flags = order.get("flags")
    for row in (flags.get("open") if isinstance(flags, dict) else None) or []:
        if isinstance(row, dict) and row.get("new") is True:
            items.append("flag_new {} {}".format(row.get("repo"), str(row.get("sha"))[:7]))
    for row in (flags.get("queued") if isinstance(flags, dict) else None) or []:
        if isinstance(row, dict) and row.get("new") is True:
            items.append("promotion_queued {} {}".format(row.get("repo"), str(row.get("sha"))[:7]))
    return items


def ahead_no_flag_line(order):
    """One line naming enabled repos whose main is ahead of deploy with no open flag (config#2609), or None."""
    unflagged = order.get("unflagged")
    rows = unflagged.get("ahead_no_flag") if isinstance(unflagged, dict) else None
    if not isinstance(rows, list) or not rows:
        return None
    parts = []
    for row in rows:
        if not isinstance(row, dict) or not isinstance(row.get("repo"), str):
            continue
        sha = row.get("short_sha") or (row.get("sha")[:7] if isinstance(row.get("sha"), str) else "")
        ahead_by = row.get("ahead_by")
        entry = row["repo"] + ("@" + sha if sha else "")
        if isinstance(ahead_by, int):
            entry += " ({} ahead)".format(ahead_by)
        parts.append(entry)
    return ("Ahead of deploy, no flag: " + ", ".join(parts)) if parts else None


def work_order_summary():
    described = files["work_order"]
    empty = {"present": False, "fresh": False, "gathered_at": None, "age_seconds": None, "needs_model": None,
             "reasons": None, "errors": None, "counts": None, "rate_limit": None, "open_items": None,
             "quiet_exit": None, "ahead_no_flag_line": None}
    if order_file is None:
        return empty
    order = order_file
    flags = order.get("flags")
    trunk = order.get("trunk_health")
    drift = order.get("settings_drift")
    link = order.get("t3_link")
    problem = link.get("problem") if isinstance(link, dict) else None
    counts = {
        "wave_check": length(order.get("wave_check"), "issues"),
        "map_close": length(order.get("map_close"), "candidates"),
        "map_close_held": length(order.get("map_close"), "held"),
        "trunk_health_fail": sum(1 for row in trunk if isinstance(row, dict) and row.get("verdict") == "fail") if isinstance(trunk, list) else None,
        "trunk_health_soft": sum(1 for row in trunk if isinstance(row, dict) and row.get("verdict") == "soft") if isinstance(trunk, list) else None,
        "flags_open": length(flags, "open"),
        "flags_queued": length(flags, "queued"),
        "flags_promoted": length(flags, "promoted"),
        "decision_queue": length(flags, "decision_queue_lines"),
        "awaiting_ci_waiting": number(order["awaiting_ci"].get("waiting")) if isinstance(order.get("awaiting_ci"), dict) and "error" not in order["awaiting_ci"] else None,
        "awaiting_ci_done": length(order.get("awaiting_ci"), "done"),
        "approval_cleared": length(order.get("approval_cleared"), "cleared"),
        "worker_failed": length(order.get("worker_failed"), "failed"),
        "worker_idle": length(order.get("worker_idle"), "idle"),
        "unflagged": length(order.get("unflagged"), "repos"),
        "unflagged_ahead": length(order.get("unflagged"), "ahead_no_flag"),
        "stale_flag": length(order.get("stale_flag"), "repos"),
        "settings_drift": sum(1 for row in drift if isinstance(row, dict) and row.get("verdict") == "drift") if isinstance(drift, list) else None,
        "ghost_unassigned": length(order.get("ghost_assignments"), "unassigned"),
        "hygiene_due": order.get("hygiene_due") if isinstance(order.get("hygiene_due"), bool) else None,
        "t3_link_problem": problem if isinstance(problem, str) else None,
    }
    open_list = open_items(order)
    return {
        "present": True,
        "fresh": described["fresh"],
        "gathered_at": described["gathered_at"],
        "age_seconds": described["age_seconds"],
        "needs_model": order.get("needs_model") if isinstance(order.get("needs_model"), bool) else None,
        "reasons": [str(item) for item in order["reasons"]] if isinstance(order.get("reasons"), list) else None,
        "errors": [str(item) for item in order["errors"]] if isinstance(order.get("errors"), list) else None,
        "counts": counts,
        "rate_limit": rate_limit_summary(order.get("rate_limit")),
        "open_items": open_list,
        "quiet_exit": not open_list,
        "ahead_no_flag_line": ahead_no_flag_line(order),
    }


# ---- homelab's gates, read here (example_conf#1679) ----
# The WSL2 holder of `afk` fills a homelab slot too, and homelab's gates gate it. A tick that had to remember to
# `ssh homelab tick-read.sh` skipped the read for 12 hours on 24 Nov 2026 and left the third slot empty, so the
# read is part of this one. `--gates` reads and marks nothing on homelab. A read that fails says so and blocks
# the homelab start; it never blocks a WSL2 start.
def read_homelab():
    if HOST != "wsl2":
        return None
    command = [env("TICK_READ_SSH", "ssh"), "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "homelab",
               "bash {} --gates".format(env("TICK_READ_REMOTE_SCRIPT"))]
    out = {"read": False, "start_ok": False, "gates": None, "errors": []}
    try:
        result = run(command, timeout=int(env("TICK_READ_SSH_TIMEOUT", "40")))
    except (OSError, subprocess.SubprocessError) as error:
        out["errors"].append(f"homelab gates: ssh read failed ({type(error).__name__}), no homelab start")
        return out
    if result.returncode == 64:
        out["errors"].append("homelab gates: its tick-read.sh predates --gates (deploy copy not promoted), no homelab start")
        return out
    try:
        parsed = json.loads(result.stdout)
        remote = parsed["gates"]
        verdict = remote["ok"]
        lines = [str(line) for line in remote.get("errors") or []]
        if not isinstance(verdict, bool):
            raise ValueError("ok is not a boolean")
    except (ValueError, KeyError, TypeError, AttributeError):
        out["errors"].append(f"homelab gates: ssh read failed (exit {result.returncode}, no readable gates), no homelab start")
        return out
    out.update(read=True, start_ok=verdict, gates=remote)
    out["errors"] = [f"homelab gates: {line}" for line in (lines or ["not ok"])] if not verdict else []
    return out


homelab = read_homelab()

# ---- the start order (example_conf#1681) ----
# The 24 Nov 2026 ticks started atto#18 (21:03 AEDT) and then exhosta#507 and ex_mem_svc#23 (22:23 AEDT) with a
# ready slot and a CI-green slot waiting, because the order rested on the model remembering Order 1 and step 13a.
# The work is listed here in the order it is done: resumes first, then new launches.
SAME_THREAD_NOTES = ("checks green", "checks red", "approval cleared", "worker died: thread")


def read_priority(refs):
    """The priority class read for these issue refs (config#2462): (data, error line).

    Data is {paused, waiting, waiting_count, finished_maps, priority: {ref: bool}}. The class itself comes from
    hooks/backlog-labels.py (config#2461) and is never reimplemented here."""
    command = env("TICK_READ_PRIORITY") or "python3 {}".format(shlex.quote(os.path.join(HOOKS, "backlog-labels.py")))
    child_env = dict(os.environ)
    if SAVED_DIRECTIVES:
        child_env["BACKLOG_DIRECTIVES"] = SAVED_DIRECTIVES
    try:
        listing = run(shlex.split(command) + ["priority"] + list(refs), timeout=120, env=child_env)
        if listing.returncode != 0:
            lines = listing.stderr.strip().splitlines()
            raise ValueError("exited {}: {}".format(listing.returncode, lines[-1] if lines else "no message"))
        data = json.loads(listing.stdout)
        if not isinstance(data, dict) or not isinstance(data.get("priority"), dict):
            raise TypeError("the answer has no priority map")
        waiting = data.get("waiting") is True
        waiting_count = data.get("waiting_count")
        if not isinstance(waiting_count, int) or isinstance(waiting_count, bool) or waiting_count < 0:
            waiting_count = 1 if waiting else 0
        finished = data.get("finished_maps")
        finished_maps = [str(ref) for ref in finished] if isinstance(finished, list) else []
        return {"paused": data.get("paused") is True, "waiting": waiting, "waiting_count": waiting_count,
                "finished_maps": finished_maps,
                "priority": {str(ref): value is True for ref, value in data["priority"].items()}}, None
    except (OSError, subprocess.SubprocessError, ValueError, TypeError) as error:
        return None, f"start order: the priority read failed ({error}), entries are listed non-priority"


SLOTS_CACHE = None
PRIORITY_STATE = {"read": False, "paused": False, "waiting": False, "waiting_count": 0, "finished_maps": [], "error": None}


def read_all_slots():
    """Every slot loop-state lists, cached for start_order and launch_blockers; ([], why) when unreadable."""
    global SLOTS_CACHE
    if SLOTS_CACHE is not None:
        return SLOTS_CACHE
    command = env("TICK_READ_SLOTS") or "python3 {}".format(shlex.quote(os.path.join(HOOKS, "directives_effective.py")))
    try:
        listing = run(shlex.split(command) + ["--slots", "all"], timeout=60)
        if listing.returncode != 0:
            lines = listing.stderr.strip().splitlines()
            raise ValueError("exited {}: {}".format(listing.returncode, lines[-1] if lines else "no message"))
        slots = json.loads(listing.stdout)["slots"]
        if not isinstance(slots, list):
            raise TypeError("slots is not a list")
        SLOTS_CACHE = (slots, None)
    except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError) as error:
        SLOTS_CACHE = ([], "the ready slots were not readable ({error}), read them with slot_list state ready".format(error=error))
    return SLOTS_CACHE


def start_order():
    entries, errors, read = [], [], True
    slots, failure = read_all_slots()
    if failure:
        read = False
        errors.append("start order: {}".format(failure))
    for slot in slots:
        if not isinstance(slot, dict) or not isinstance(slot.get("issue"), str):
            continue
        if slot.get("state") not in (None, "ready"):
            continue
        note = slot.get("note") if isinstance(slot.get("note"), str) else ""
        entries.append({"kind": "ready", "issue": slot["issue"], "thread_id": slot.get("thread_id"), "host": slot.get("host"),
                        "note": note, "same_thread": note.startswith(SAME_THREAD_NOTES)})
    awaiting = order_file.get("awaiting_ci") if order_file else None
    if not files["work_order"]["fresh"] or not isinstance(awaiting, dict) or "error" in awaiting or not isinstance(awaiting.get("done"), list):
        errors.append("start order: the work order's awaiting_ci is stale or unread, read the awaiting_ci slots by hand (step 13a)")
    else:
        for done in awaiting["done"]:
            if isinstance(done, dict) and isinstance(done.get("issue"), str):
                entries.append({"kind": "ci_done", "issue": done["issue"], "thread_id": done.get("thread_id"),
                                "ci_ref": done.get("ci_ref"), "result": done.get("result"), "failing": done.get("failing") or []})
    new_launches = "after_entries" if entries else "open"
    for entry in entries:
        entry["priority"] = False
        entry["paused"] = False
    if isinstance(effective.get("priority"), dict):
        refs = []
        for entry in entries:
            if entry["issue"] not in refs:
                refs.append(entry["issue"])
        priority, failure = read_priority(refs)
        if failure:
            errors.append(failure)
            PRIORITY_STATE["error"] = failure
        else:
            PRIORITY_STATE.update(read=True, paused=priority["paused"], waiting=priority["waiting"],
                                  waiting_count=priority.get("waiting_count", 1 if priority["waiting"] else 0),
                                  finished_maps=priority.get("finished_maps", []))
            for entry in entries:
                entry["priority"] = priority["priority"].get(entry["issue"], False)
                if priority["paused"] and not entry["priority"]:
                    entry["paused"] = True
            entries.sort(key=lambda entry: 0 if entry["priority"] else 1)
            if any(entry["priority"] for entry in entries) or priority["waiting"] or priority["paused"]:
                new_launches = "priority"
    for number_, entry in enumerate(entries, 1):
        entry["step"] = number_
    return {"read": read, "entries": entries, "new_launches": new_launches, "errors": errors}


limits = {
    "max_load": max_load,
    "max_io_pressure": max_io,
    "max_memory_pressure": max_memory,
    "max_disk_percent": max_disk,
    "repo_holds": effective.get("repo_holds") if isinstance(effective.get("repo_holds"), list) else [],
    "budget_exempt_repos": effective.get("budget_exempt_repos") if isinstance(effective.get("budget_exempt_repos"), list) else [],
    "awaiting_ci_cap": number(effective.get("awaiting_ci_cap")),
}

owner_relays = take_owner_relays()
standing_orders = live_standing_orders(effective, now)
priority_exempt = live_priority_issues(effective, now)


LADDER_RUNGS = ("normal", "no_opus", "no_new_slots", "gate_only")
SCOPED_LIFT_ORDERING = re.compile(
    r"\bscoped\b.{0,40}\b(budget|lift|override)\b"
    r"|\b(budget|lift|override)\b.{0,40}\bscoped\b"
    r"|\bbudget[\s_-]*lift\b"
    r"|\bbudget_lift_scope\b"
    r"|\blift(?:s|ed|ing)?\s+(?:the\s+)?budget\s+rung\b"
    r"|\bstart\s+(?:new\s+)?slots?\s+only\s+for\b"
    r"|\bunder\s+(?:this|the)\s+(?:budget\s+)?(?:override|lift)\b",
    re.IGNORECASE,
)


def ordering_names_scoped_lift(entries):
    """True when any `ordering` entry names a scoped budget lift or override restriction (config#1965)."""
    if not isinstance(entries, list):
        return False
    return any(isinstance(line, str) and SCOPED_LIFT_ORDERING.search(line) for line in entries)


def raw_weekly_figures():
    """Real (used, resets) ignoring ignore_weekly_budget; reads budget-signals when loop-wake stripped the files."""
    used, resets = None, None
    if step1 is not None and step1.get("weekly"):
        used, resets = number(step1["weekly"][0]), step1["weekly"][1]
    else:
        for data in (afk_file, direction_file):
            used = number(data.get("weekly_used_percent")) if data else None
            if used is not None:
                resets = data.get("weekly_resets_at")
                break
    if used is None and step1 is None:
        live_budget, _ = read_budget()
        used = number(live_budget.get("weekly_used_percent"))
        raw_resets = live_budget.get("weekly_resets_at")
        if isinstance(raw_resets, str) and raw_resets:
            resets = raw_resets
    return used, resets


SERVER_PRESSURE = None


def read_server_pressure():
    """loop-state's status_read pressure object (budget rung, level, providers), or None when unreadable."""
    command = env("TICK_READ_STATUS") or "python3 {}".format(shlex.quote(os.path.join(HOOKS, "directives_effective.py")))
    try:
        read = run(shlex.split(command) + ["--status"], timeout=60)
        if read.returncode != 0:
            return None
        pressure = json.loads(read.stdout)["pressure"]
    except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError):
        return None
    return pressure if isinstance(pressure, dict) else None


def read_budget_rung():
    """The budget rung the loop is on, written to <dir>/budget-rung for the report guard, or None (file removed).

    loop-state's rung when it reads (it holds the projected-week-end release the headroom alone cannot see, example_conf#1817),
    else the one the week's headroom puts the loop on (argus/247). A live ignore_weekly_budget override with no scope leaves it None.
    Also returns budget_rung_without_override (the real rung while a lift override is live, else None; config#1965)."""
    global SERVER_PRESSURE
    used = None
    resets = None
    if step1 is not None and step1.get("weekly"):
        used, resets = number(step1["weekly"][0]), step1["weekly"][1]
    else:
        for data in (afk_file, direction_file):
            used = number(data.get("weekly_used_percent")) if data else None
            if used is not None:
                resets = data.get("weekly_resets_at")
                break
    rung_without_override = None
    if lift_live:
        used_raw, resets_raw = raw_weekly_figures()
        rung_without_override = derive_rung(used_raw, reserve, week_elapsed_seconds(resets_raw, now))
        if resets is None:
            resets = resets_raw
    SERVER_PRESSURE = read_server_pressure()
    rung = None
    if not ignore_weekly or lift_scope is not None:
        candidate = SERVER_PRESSURE.get("budget_rung") if SERVER_PRESSURE else None
        rung = candidate if candidate in LADDER_RUNGS else None
    if rung is None and (not ignore_weekly or lift_scope is not None):
        if lift_scope is not None and lift_live:
            rung = rung_without_override
        else:
            rung = derive_rung(used, reserve, week_elapsed_seconds(resets, now))
    item = budget_item_id(rung, resets)
    for name, value in (("budget-rung", rung), ("budget-item", item)):
        if value is None:
            remove(name)
            continue
        try:
            with open(os.path.join(DIR, name), "w") as handle:
                handle.write(value + "\n")
        except OSError:
            pass
    return rung, item, rung_without_override


budget_rung, budget_item, budget_rung_without_override = read_budget_rung()
lift_scope_in_ordering = lift_live and lift_scope is None and ordering_names_scoped_lift(effective.get("ordering"))


def claude_budget_rung():
    """The rung that stops a Claude start: loop-state's pressure level if it is a blocking rung, else our budget_rung."""
    candidates = [budget_rung]
    if isinstance(SERVER_PRESSURE, dict) and isinstance(SERVER_PRESSURE.get("level"), str):
        candidates.append(SERVER_PRESSURE.get("level"))
    best = None
    for candidate in candidates:
        if candidate in LADDER_RUNGS and (best is None or LADDER_RUNGS.index(candidate) > LADDER_RUNGS.index(best)):
            best = candidate
    return best


def launch_provider_map():
    if isinstance(SERVER_PRESSURE, dict) and isinstance(SERVER_PRESSURE.get("providers"), dict):
        return SERVER_PRESSURE["providers"]
    if isinstance(budget, dict) and isinstance(budget.get("providers"), dict):
        return budget["providers"]
    return None


def placed_capped_slots():
    """Slots that hold a place under the caps: running or holds_place, not budget-exempt or in an exempt repo."""
    slots, _ = read_all_slots()
    exempt = {str(repo).lower() for repo in (effective.get("budget_exempt_repos") or []) if isinstance(repo, str)}
    count = 0
    for slot in slots:
        if not isinstance(slot, dict):
            continue
        if slot.get("state") != "running" and slot.get("holds_place") is not True:
            continue
        if slot.get("budget_exempt") is True:
            continue
        issue = slot.get("issue") if isinstance(slot.get("issue"), str) else ""
        repo = issue.rsplit("#", 1)[0].lower() if "#" in issue else ""
        if repo and repo in exempt:
            continue
        count += 1
    return count


def gate_holds():
    """The host gate lines that hold every new start on this host."""
    holds = []
    gate_errors = gates.get("errors") if isinstance(gates, dict) and isinstance(gates.get("errors"), list) else []

    def first_line(match, fallback):
        for line in gate_errors:
            if isinstance(line, str) and match(line):
                return line
        return fallback

    for key, label in (("load", "load gate"), ("io", "io gate"), ("memory", "memory gate"), ("disk", "disk gate")):
        gate = gates.get(key) if isinstance(gates, dict) else None
        if isinstance(gate, dict) and gate.get("verdict") == "blocked":
            if key == "load":
                holds.append(first_line(lambda line: line.startswith("load gate:") and "quiet window" not in line, "load gate: blocked"))
            else:
                prefix = label + ":"
                holds.append(first_line(lambda line, prefix=prefix: line.startswith(prefix), label + ": blocked"))
    quiet = gates.get("quiet_window") if isinstance(gates, dict) else None
    if isinstance(quiet, dict) and quiet.get("verdict") == "blocked":
        holds.append(first_line(lambda line: "quiet window" in line, "load gate: quiet window"))
    return holds


def launch_blocker_structure():
    priority_paused = isinstance(effective.get("priority"), dict) and effective["priority"].get("paused") is True
    notes = []
    priority_waiting = 0
    if priority_paused:
        waiting_count = PRIORITY_STATE.get("waiting_count")
        if isinstance(waiting_count, int) and not isinstance(waiting_count, bool) and waiting_count > 0:
            priority_waiting = waiting_count
        elif PRIORITY_STATE.get("waiting"):
            priority_waiting = 1
        priority_entries = sum(1 for entry in order.get("entries", [])
                               if isinstance(entry, dict) and entry.get("priority") is True)
        if priority_entries > priority_waiting:
            priority_waiting = priority_entries
        notes.append("non-priority queue paused")
        if priority_waiting > 0:
            notes.append("priority pause: {} takeable priority row(s) can start".format(priority_waiting))
        else:
            notes.append("priority pause: no takeable priority row")
            finished_maps = PRIORITY_STATE.get("finished_maps") or []
            if finished_maps:
                held = {}
                map_close = order_file.get("map_close") if isinstance(order_file, dict) and isinstance(order_file.get("map_close"), dict) else {}
                for item in map_close.get("held") or []:
                    if isinstance(item, dict) and item.get("ref") and isinstance(item.get("open"), list):
                        held[str(item["ref"])] = [str(ref) for ref in item["open"]]
                described = []
                for map_ref in finished_maps:
                    open_refs = held.get(map_ref) or []
                    suffix = " (held: open {})".format(", ".join(open_refs)) if open_refs else ""
                    described.append("{}{}".format(map_ref, suffix))
                notes.append("finished map(s) blocking priority work: {}".format("; ".join(described)))
    cap = int(slot_cap) if isinstance(slot_cap, (int, float)) and not isinstance(slot_cap, bool) else None
    return launch_blockers_lib.build(
        claude_rung=claude_budget_rung(),
        providers=launch_provider_map(),
        priority_paused=priority_paused,
        priority_waiting=priority_waiting,
        slot_used=placed_capped_slots(),
        slot_cap=cap,
        gate_holds=gate_holds(),
        notes=notes,
        probe=provider_probe.get("providers") if isinstance(provider_probe, dict) else None,
    )


def settle_finished_threads():
    """Settle the closed-issue worker threads (example_conf#2234) before the sweep is read: the script's summary, or ran false with why."""
    command = env("TICK_READ_SETTLE") or "bash {}".format(shlex.quote(os.path.join(ROOT, "scripts", "settle-finished-threads.sh")))
    try:
        settling = run(shlex.split(command), timeout=900)
    except (OSError, subprocess.SubprocessError) as error:
        return {"ran": False, "exit": None, "settled": 0, "failed": 0, "unread": 0, "problems": ["settle: the script did not run ({})".format(error)]}
    summary = re.search(r"(\d+) listed, (\d+) settled, (\d+) failed, (\d+) unread", settling.stdout)
    problems = [line for line in settling.stdout.splitlines() if line.startswith(("FAILED ", "unread: "))]
    if summary is None and settling.returncode != 0:
        stderr_lines = settling.stderr.strip().splitlines()
        problems.append(stderr_lines[-1] if stderr_lines else "exited {} with no summary".format(settling.returncode))
    counts = [int(value) for value in summary.groups()] if summary else [0, 0, 0, 0]
    return {"ran": True, "exit": settling.returncode, "settled": counts[1], "failed": counts[2], "unread": counts[3], "problems": problems}


def unsettled_workers():
    """The closed-but-unsettled worker threads of this host's T3 (example_conf#1687), or read false with why. The settle runs first, so the list is what it left (example_conf#2234)."""
    settle = settle_finished_threads()
    command = env("TICK_READ_UNSETTLED") or "python3 {} --loop".format(shlex.quote(os.path.join(HOOKS, "t3-unsettled-workers.py")))
    try:
        listing = run(shlex.split(command), timeout=120)
        if listing.returncode != 0:
            lines = listing.stderr.strip().splitlines()
            raise ValueError("exited {}: {}".format(listing.returncode, lines[-1] if lines else "no message"))
        found = json.loads(listing.stdout)
        if not isinstance(found, dict) or not isinstance(found.get("threads"), list):
            raise TypeError("the answer has no threads list")
        errors = [e for e in found.get("errors", []) if isinstance(e, str)] if isinstance(found.get("errors"), list) else []
        lists = {key: [t for t in found.get(key) or [] if isinstance(t, dict)] for key in ("children", "held")}
        return {"read": found.get("read") is not False, "threads": [t for t in found["threads"] if isinstance(t, dict)],
                "children": lists["children"], "held": lists["held"], "errors": errors, "settle": settle}
    except (OSError, subprocess.SubprocessError, ValueError, TypeError) as error:
        return {"read": False, "threads": [], "children": [], "held": [], "errors": [f"unsettled workers: the sweep was not readable ({error}), list them with t3_thread_list"], "settle": settle}


order = start_order()
provider_probe = describe_provider_probe(now)
launch_blockers = launch_blocker_structure()
try:
    with open(os.path.join(DIR, "launch-blockers.json"), "w") as handle:
        json.dump(launch_blockers, handle, separators=(",", ":"), ensure_ascii=False)
        handle.write("\n")
except OSError:
    pass



def read_probe_results():
    """The probe's per-model rows, or [] when the file is missing or unreadable (config#2617)."""
    try:
        with open(PROVIDER_PROBE) as handle:
            probe = json.load(handle)
    except (OSError, ValueError):
        return []
    results = probe.get("results") if isinstance(probe, dict) else None
    return results if isinstance(results, list) else []


def capped_slot_listing():
    """Capped-out running slots with the next allowed provider or the blocking reason (config#2617)."""
    sys.path.insert(0, os.path.join(ROOT, "scripts"))
    from switch_provider import capped_slots
    slots, _ = read_all_slots()
    headroom = budget.get("headroom") if isinstance(budget, dict) else None
    return capped_slots(slots, read_probe_results(), budget_rung, headroom)


def hygiene_decision():
    """The `hygiene` line from the work order's hygiene_due and hygiene_pass and the gates read above (config#2618)."""
    try:
        with open(os.path.join(DIR, "work-order.json")) as handle:
            work = json.load(handle)
    except (OSError, ValueError):
        work = {}
    if not isinstance(work, dict):
        work = {}
    due = work.get("hygiene_due") if isinstance(work.get("hygiene_due"), bool) else None
    batch = work.get("hygiene_pass")
    # An open batch names an issue; an unreadable one (`error`) counts as open, so a pass is not started over it.
    open_batch = isinstance(batch, dict) and ("issue" in batch or "error" in batch)
    priority = effective.get("priority") if isinstance(effective, dict) else None
    priority_paused = isinstance(priority, dict) and priority.get("paused") is True
    cap = int(slot_cap) if isinstance(slot_cap, (int, float)) and not isinstance(slot_cap, bool) else None
    # The owner exempted hygiene from the off-priority pause (config#2766). The directives key switches it off.
    priority_exempt = effective.get("hygiene_priority_exempt") is not False
    return hygiene_gate.hygiene_line(due, open_batch, gate_holds(), priority_paused, budget_rung,
                                     placed_capped_slots(), cap, priority_exempt)


# ---- the Claude API grant for the morning digest: one line, and the warning 5 days before it lapses (config#2432) ----
CREDIT_WARNING_DAYS = 5


def claude_api_credit(at):
    """budget-signals --check-credits claude-api, read into the digest's grant line and its warning."""
    budget_bin = find_budget_bin()
    try:
        result = run([budget_bin, "--check-credits", "claude-api"]) if budget_bin else None
        parsed = json.loads(result.stdout) if result is not None else None
    except (OSError, ValueError):
        parsed = None
    empty = {"line": None, "warning_line": None, "remaining_usd": None, "cap_usd": None,
             "expires": None, "expired": None, "days_to_expiry": None}
    if not isinstance(parsed, dict):
        return dict(empty, errors=["claude-api credit: no readable output from budget-signals --check-credits"])
    if parsed.get("error"):
        return dict(empty, errors=[f"claude-api credit: {parsed['error']}"])
    expires_text = parsed.get("grant_expires") if isinstance(parsed.get("grant_expires"), str) else parsed.get("resets_at")
    if not isinstance(expires_text, str):
        return dict(empty, errors=["claude-api credit: no grant recorded (budget-signals --record-credits claude-api --grant-start <ISO 8601>)"])

    expires = datetime.fromisoformat(expires_text.replace("Z", "+00:00")).astimezone(timezone.utc)
    expires_local = expires.astimezone(ZoneInfo("Australia/Sydney")).strftime("%-d %b %Y %H:%M %Z")
    used = number(parsed.get("used_usd"))
    cap = number(parsed.get("cap_usd"))
    remaining = round(cap - used, 2) if used is not None and cap is not None else None
    seconds_left = (expires - at).total_seconds()
    expired = seconds_left <= 0
    days_left = max(seconds_left, 0) / 86400
    age_days = number(parsed.get("age_seconds")) / 86400 if number(parsed.get("age_seconds")) is not None else None
    stale_note = f" (reading {age_days:.1f} days old)" if parsed.get("stale") is True and age_days is not None else ""

    if expired:
        line = f"Claude API credit: grant expired {expires_local}; record the next grant with budget-signals --record-credits claude-api --grant-start <ISO 8601>."
    elif remaining is not None:
        line = f"Claude API credit: ${remaining:.2f} of ${cap:.2f} left, expires {expires_local}{stale_note}."
    else:
        line = f"Claude API credit: expires {expires_local}{stale_note}."
    warning_line = None
    if not expired and days_left <= CREDIT_WARNING_DAYS and remaining is not None and remaining > 0:
        warning_line = f"Claude API credit warning: {days_left:.0f} days to expiry on {expires_local} with ${remaining:.2f} unused{stale_note}."
    return {
        "line": line,
        "warning_line": warning_line,
        "remaining_usd": remaining,
        "cap_usd": cap,
        "expires": expires.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "expired": expired,
        "days_to_expiry": round(days_left, 2),
        "errors": [],
    }


print(json.dumps({
    "host": HOST,
    "read_at": now.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "refreshed": refresh,
    "files": files,
    "tick_gate": tick_gate,
    "tick_gate_json": tick_gate_json,
    "weekly_resets_local": weekly_resets_local,
    "slot_cap": slot_cap,
    "host_caps": host_caps,
    "limits": limits,
    "gates": gates,
    "owner_thread_id": owner_thread_id(),
    "owner_quiet_hours": owner_quiet_hours,
    "owner_quiet": owner_quiet,
    "morning_digest_due": morning_digest_due,
    "claude_api_credit": claude_api_credit(now),
    "usage_refreshed": usage_refreshed,
    "work_order": work_order_summary(),
    "order_regenerated": order_regenerated,
    "slot_cap_bonus": slot_cap_bonus,
    "homelab": homelab,
    "start_order": order,
    "launch_blockers": launch_blockers,
    "owner_relays": owner_relays,
    "standing_orders": standing_orders,
    "priority_exempt": priority_exempt,
    "budget_rung": budget_rung,
    "budget_item": budget_item,
    "budget_lift_scope": lift_scope,
    "budget_rung_without_override": budget_rung_without_override,
    "lift_scope_in_ordering": lift_scope_in_ordering,
    "unsettled_workers": unsettled_workers(),
    "provider_probe": provider_probe,
    "capped_slots": capped_slot_listing(),
    "hygiene": hygiene_decision(),
}, separators=(",", ":"), ensure_ascii=False))
PY
