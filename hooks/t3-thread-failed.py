#!/usr/bin/env python3
"""Which worker threads ended on a failed turn, from this host's T3 state (example_conf#1655).

    t3-thread-failed.py [--db PATH] [--opencode-log PATH] [--opencode-db PATH] THREAD...

A worker killed by an OOM kill sends no wake: its T3 thread goes `failed` with a "Killed: out of
memory." item, and its loop-state slot stays `running` until a model tick happens to look (two workers
on 23 Nov 2026). tick-prep runs this to find such a thread, locally for a slot on its own host and over
ssh for a exhosta slot, since each host's T3 state holds only its own threads.

A thread is failed when its latest provider turn (highest ordinal) has status `failed`: a completed
or interrupted latest turn is not, and neither is a thread the state does not know. A `running` free
OpenCode turn is also failed when OpenCode's log (`~/.local/share/opencode/log/opencode.log`) or
database (`~/.local/share/opencode/opencode.db`) records a free-usage-limit refusal for that session
or worktree since the turn started with no later progress in T3 (config#2163). In both cases a free
OpenCode refusal carries `provider_refusal` (`{provider, reason, refused_at, retry_after_ms, source}`)
so tick-prep can mark `opencode` out until its retry time. The error text is the latest `error` turn
item of that turn with status `failed` (a `completed` one is a recovered retry), first line, at most
200 characters; `no error text recorded` when there is none.

Each thread also carries the activity worker_idle needs (example_conf#1910): `status` of its latest provider
turn (null for an unknown thread), `last_turn_end` (that turn's completed_at, null while it runs) and
`pending_requests` (runtime requests still pending on the thread). `snoozed_until` is the thread's T3 snooze
(`payload_json.snoozedUntil`, example_conf#1770), null when it is not snoozed, so the tick can tell a thread
that waits on purpose from one that has died. `queued_runs` counts runs queued behind the thread's active run,
and `last_item_at` is the newest thread item or provider-turn time (null when none), for worker_stalled.

Prints {"threads": {<id>: {failed, error, failed_at, status, last_turn_end, pending_requests, snoozed_until, queued_runs, last_item_at}}}
(error and failed_at null when not failed; provider_refusal present when a free OpenCode refusal was seen)
and exits 0. The database is opened read-only. Exit 1 with the reason on stderr when it cannot be read,
64 on a usage error.

Env: T3CODE_HOME (~/.t3): the state is <T3CODE_HOME>/userdata/statev2.sqlite unless --db names it.
     OPENCODE_LOG_PATH, OPENCODE_DB_PATH: override OpenCode's log and database paths.
"""

import argparse
import json
import os
import re
import sqlite3
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path

ERROR_CAP = 200
NO_TEXT = "no error text recorded"
# config#2596: a failed turn shorter than this is a launch failure (e.g. an unsupported
# model variant), not a worker that ran and failed. The tick frees and relaunches it on
# another provider instead of resuming the same dead model.
SHORT_RUN_SECONDS = 60

OPENCODE_ISOLATED_INSTANCES = frozenset(("claude-api", "opencode-claude-api", "opencode-token-pass"))
OPENCODE_FREE_LIMIT_RE = re.compile(r"free usage limit|FreeUsageLimitError|provider\.free-limit", re.IGNORECASE)
TURN_SESSION_RE = re.compile(r":opencode:native-turn:(ses_[A-Za-z0-9]+)")
LOG_SESSION_RE = re.compile(r"\b(?:session(?:ID|Id|_id)[=:\s\"]*)?(ses_[A-Za-z0-9]+)\b")
ISO_TS_RE = re.compile(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})")
RUN_ID_RE = re.compile(r"\brun=([A-Za-z0-9_-]+)")
DIR_RE = re.compile(r"(?:^|\s)(?:event\.location\.)?directory=(\"[^\"]+\"|\S+)")
RETRY_AFTER_MS_RE = re.compile(r"\b(?:retryAfterMs|retry_after_ms)[\"=:\s]+(\d+)", re.IGNORECASE)
RETRY_AFTER_S_RE = re.compile(r"\bretry[-_]after[\"=:\s]+(\d+)", re.IGNORECASE)
ERROR_START_RE = re.compile(r"AI_APICallError:|AI\.Error(?:\.QuotaExceeded)?:|Free usage limit", re.IGNORECASE)

LOG_TAIL_MAX_BYTES = 4 * 1024 * 1024
LOG_CHUNK_BYTES = 256 * 1024
LOG_LOOKBACK_GRACE = timedelta(minutes=10)
CLOCK_SKEW_GRACE = timedelta(seconds=5)
PROGRESS_GRACE = timedelta(seconds=5)


def default_db():
    return str(Path(os.environ.get("T3CODE_HOME") or Path.home() / ".t3") / "userdata" / "statev2.sqlite")


def default_opencode_log():
    override = os.environ.get("OPENCODE_LOG_PATH")
    if override:
        return override
    xdg = os.environ.get("XDG_DATA_HOME")
    base = Path(xdg) if xdg else Path.home() / ".local" / "share"
    return str(base / "opencode" / "log" / "opencode.log")


def default_opencode_db():
    override = os.environ.get("OPENCODE_DB_PATH")
    if override:
        return override
    xdg = os.environ.get("XDG_DATA_HOME")
    base = Path(xdg) if xdg else Path.home() / ".local" / "share"
    return str(base / "opencode" / "opencode.db")


def _norm_dir(path):
    if not isinstance(path, str):
        return None
    cleaned = path.strip().strip('"').rstrip("/")
    return cleaned or None


def _parse_retry_after_ms(text):
    if not isinstance(text, str):
        return None
    match = RETRY_AFTER_MS_RE.search(text)
    if match:
        value = int(match.group(1))
        return value if value > 0 else None
    match = RETRY_AFTER_S_RE.search(text)
    if match:
        value = int(match.group(1)) * 1000
        return value if value > 0 else None
    return None


def _extract_log_error(line):
    match = ERROR_START_RE.search(line)
    snippet = line[match.start():] if match else "Free usage limit reached"
    # Stop at literal \n inside logfmt cause="...\n    at ...", a real newline, or closing quote.
    for sep in ("\\n", "\n", '" ', '"\t'):
        pos = snippet.find(sep)
        if pos != -1:
            snippet = snippet[:pos]
    snippet = " ".join(snippet.strip().strip('"').split())
    return snippet[:ERROR_CAP] if snippet else "Free usage limit reached"


def error_text(db, thread_id, turn_id):
    """The failure message of the failed error item on the turn `turn_id`, or NO_TEXT."""
    rows = db.execute(
        "SELECT payload_json FROM orchestration_v2_projection_turn_items "
        "WHERE thread_id = ? AND type = 'error' AND status = 'failed' AND provider_turn_id = ? "
        "ORDER BY ordinal DESC", (thread_id, turn_id)).fetchall()
    for (payload,) in rows:
        try:
            message = json.loads(payload)["failure"]["message"]
        except (ValueError, KeyError, TypeError):
            continue
        if isinstance(message, str) and message.strip():
            return message.strip().splitlines()[0][:ERROR_CAP]
    return NO_TEXT


def pending_requests(db, thread_id):
    """Runtime requests (tool approvals, user input) still pending on the thread; 0 when the state has no such table."""
    has_table = db.execute(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'orchestration_v2_projection_runtime_requests'"
    ).fetchone()
    if has_table is None:
        return 0
    return db.execute(
        "SELECT COUNT(*) FROM orchestration_v2_projection_runtime_requests "
        "WHERE thread_id = ? AND status = 'pending'", (thread_id,)).fetchone()[0]


def thread_meta(db, thread_id):
    """Thread metadata from orchestration_v2_projection_threads, or empty defaults when absent."""
    empty = {"default_provider": None, "provider_instance_id": None, "snoozed_until": None, "worktree_path": None}
    has_table = db.execute(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'orchestration_v2_projection_threads'"
    ).fetchone()
    if has_table is None:
        return empty
    cols = {row[1] for row in db.execute("PRAGMA table_info(orchestration_v2_projection_threads)").fetchall()}
    has_instance = "provider_instance_id" in cols
    select_cols = "default_provider, provider_instance_id, payload_json" if has_instance else "default_provider, NULL, payload_json"
    row = db.execute(
        "SELECT {} FROM orchestration_v2_projection_threads WHERE thread_id = ?".format(select_cols),
        (thread_id,)).fetchone()
    if row is None:
        return empty
    snoozed = None
    worktree = None
    try:
        payload = json.loads(row[2]) if isinstance(row[2], str) else {}
        if isinstance(payload, dict):
            val = payload.get("snoozedUntil")
            if isinstance(val, str) and val:
                snoozed = val
            worktree = _norm_dir(payload.get("worktreePath"))
    except (ValueError, TypeError):
        pass
    return {
        "default_provider": row[0] if isinstance(row[0], str) else None,
        "provider_instance_id": row[1] if isinstance(row[1], str) else None,
        "snoozed_until": snoozed,
        "worktree_path": worktree,
    }


def _run_seconds(started_at, completed_at):
    """Whole seconds between two ISO instants, or None when either is missing or unreadable."""
    if not isinstance(started_at, str) or not isinstance(completed_at, str):
        return None
    start = _instant(started_at)
    end = _instant(completed_at)
    if start is None or end is None:
        return None
    return max(0, int((end - start).total_seconds()))


def queued_runs(db, thread_id):
    """Runs queued behind the thread's active run (status `queued`); 0 when the state has no runs table."""
    has_table = db.execute(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'orchestration_v2_projection_runs'"
    ).fetchone()
    if has_table is None:
        return 0
    return db.execute(
        "SELECT COUNT(*) FROM orchestration_v2_projection_runs WHERE thread_id = ? AND status = 'queued'",
        (thread_id,)).fetchone()[0]


def running_opencode_run(db, thread_id):
    """Latest run row for a thread when it is currently `running` on free `opencode`, else None."""
    has_table = db.execute(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'orchestration_v2_projection_runs'"
    ).fetchone()
    if has_table is None:
        return None
    cols = {row[1] for row in db.execute("PRAGMA table_info(orchestration_v2_projection_runs)").fetchall()}
    has_instance = "provider_instance_id" in cols
    select_cols = "provider, provider_instance_id, status, requested_at" if has_instance else "provider, NULL, status, requested_at"
    row = db.execute(
        "SELECT {} FROM orchestration_v2_projection_runs WHERE thread_id = ? ORDER BY ordinal DESC LIMIT 1".format(select_cols),
        (thread_id,)).fetchone()
    if row is None or row[2] != "running":
        return None
    if row[1] in OPENCODE_ISOLATED_INSTANCES or row[0] != "opencode":
        return None
    return {"started_at": row[3]}


def _instant(text):
    """An ISO instant as an aware datetime, or None when it is missing or unreadable."""
    if not isinstance(text, str):
        return None
    try:
        value = datetime.fromisoformat(text.replace("Z", "+00:00"))
    except ValueError:
        return None
    return value if value.tzinfo else value.replace(tzinfo=timezone.utc)


def _iso_utc(dt):
    return dt.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"


def last_item_at(db, thread_id, turn_times):
    """When the thread last produced anything: its newest turn item or the latest provider turn's start or end,
    as the text the state holds. None when there is none."""
    has_table = db.execute(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'orchestration_v2_projection_turn_items'"
    ).fetchone()
    newest_item = None
    if has_table is not None:
        newest_item = db.execute(
            "SELECT MAX(updated_at) FROM orchestration_v2_projection_turn_items WHERE thread_id = ?",
            (thread_id,)).fetchone()[0]
    candidates = [(_instant(text), text) for text in (newest_item, *turn_times)]
    readable = [pair for pair in candidates if pair[0] is not None]
    return max(readable, key=lambda pair: pair[0])[1] if readable else None


def is_free_opencode_turn(turn_id, meta):
    """True when the turn belongs to the free `opencode` instance (not claude-api or opencode-token-pass)."""
    if meta["provider_instance_id"] in OPENCODE_ISOLATED_INSTANCES or meta["default_provider"] in OPENCODE_ISOLATED_INSTANCES:
        return False
    if isinstance(turn_id, str) and ":opencode:" in turn_id:
        return True
    if meta["provider_instance_id"] == "opencode" or meta["default_provider"] == "opencode":
        if isinstance(turn_id, str) and ":provider:" in turn_id and ":opencode:" not in turn_id:
            return False
        return True
    return False


def turn_session_id(turn_id):
    if not isinstance(turn_id, str):
        return None
    match = TURN_SESSION_RE.search(turn_id)
    return match.group(1) if match else None


def has_progress_after(db, thread_id, turn_id, refusal_dt):
    """True when T3 recorded a non-error, non-user_message item on `turn_id` after `refusal_dt`."""
    if not turn_id or refusal_dt is None:
        return False
    has_table = db.execute(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'orchestration_v2_projection_turn_items'"
    ).fetchone()
    if has_table is None:
        return False
    rows = db.execute(
        "SELECT updated_at FROM orchestration_v2_projection_turn_items "
        "WHERE thread_id = ? AND provider_turn_id = ? AND type NOT IN ('error', 'user_message')",
        (thread_id, turn_id)).fetchall()
    cutoff = refusal_dt + PROGRESS_GRACE
    for (updated_at,) in rows:
        stamp = _instant(updated_at)
        if stamp is not None and stamp > cutoff:
            return True
    return False


def read_opencode_log_tail(log_path, min_started_dt):
    """Read tail lines of opencode.log backwards in bounded chunks, stopping before `min_started_dt`."""
    if not log_path or not Path(log_path).is_file():
        return []
    try:
        size = Path(log_path).stat().st_size
    except OSError:
        return []
    if size <= 0:
        return []
    cutoff = (min_started_dt - LOG_LOOKBACK_GRACE) if min_started_dt is not None else None
    chunks = []
    pos = size
    read_bytes = 0
    try:
        with open(log_path, "rb") as handle:
            while pos > 0 and read_bytes < LOG_TAIL_MAX_BYTES:
                step = min(LOG_CHUNK_BYTES, pos, LOG_TAIL_MAX_BYTES - read_bytes)
                pos -= step
                handle.seek(pos)
                data = handle.read(step)
                chunks.append(data)
                read_bytes += len(data)
                if cutoff is not None and pos > 0:
                    text = data.decode("utf-8", errors="replace")
                    newest_in_chunk = None
                    for match in ISO_TS_RE.finditer(text):
                        stamp = _instant(match.group(0))
                        if stamp is not None and (newest_in_chunk is None or stamp > newest_in_chunk):
                            newest_in_chunk = stamp
                    if newest_in_chunk is not None and newest_in_chunk < cutoff:
                        break
    except OSError:
        return []
    chunks.reverse()
    joined = b"".join(chunks).decode("utf-8", errors="replace")
    lines = joined.splitlines()
    # Drop partial leading line when we started mid-file.
    if pos > 0 and lines:
        lines = lines[1:]
    return lines


def parse_opencode_log_refusals(log_path, min_started_dt):
    """Parse free-usage-limit refusals from the tail of opencode.log."""
    lines = read_opencode_log_tail(log_path, min_started_dt)
    if not lines:
        return []
    run_dirs = {}
    for line in lines:
        run_match = RUN_ID_RE.search(line)
        if not run_match:
            continue
        dir_match = DIR_RE.search(line)
        if dir_match:
            norm = _norm_dir(dir_match.group(1))
            if norm:
                run_dirs[run_match.group(1)] = norm
    refusals = []
    for line in lines:
        if not OPENCODE_FREE_LIMIT_RE.search(line):
            continue
        ts_match = ISO_TS_RE.search(line)
        if not ts_match:
            continue
        ts_str = ts_match.group(0)
        ts_dt = _instant(ts_str)
        if ts_dt is None:
            continue
        sess_match = LOG_SESSION_RE.search(line)
        session_id = sess_match.group(1) if sess_match else None
        run_match = RUN_ID_RE.search(line)
        run_id = run_match.group(1) if run_match else None
        dir_match = DIR_RE.search(line)
        directory = _norm_dir(dir_match.group(1)) if dir_match else (run_dirs.get(run_id) if run_id else None)
        refusals.append({
            "timestamp": ts_str,
            "dt": ts_dt,
            "session_id": session_id,
            "directory": directory,
            "retry_after_ms": _parse_retry_after_ms(line),
            "error": _extract_log_error(line),
            "source": "opencode.log",
        })
    return refusals


def read_opencode_db_refusal(opencode_db_path, session_id, started_dt):
    """Latest free-usage-limit error for `session_id` in opencode.db since `started_dt`, or None."""
    if not opencode_db_path or not session_id or not Path(opencode_db_path).is_file():
        return None
    try:
        conn = sqlite3.connect("file:{}?mode=ro".format(opencode_db_path), uri=True, timeout=5)
    except sqlite3.Error:
        return None
    try:
        has_table = conn.execute(
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'session_message'"
        ).fetchone()
        if has_table is None:
            return None
        row = conn.execute(
            "SELECT time_created, data FROM session_message "
            "WHERE session_id = ? "
            "  AND (json_extract(data, '$.error.type') = 'provider.free-limit' "
            "       OR lower(coalesce(json_extract(data, '$.error.message'), '')) LIKE '%free usage limit%') "
            "ORDER BY time_created DESC LIMIT 1",
            (session_id,)).fetchone()
    except sqlite3.Error:
        return None
    finally:
        conn.close()
    if row is None:
        return None
    raw_ts, raw_data = row
    if not isinstance(raw_ts, (int, float)):
        return None
    epoch_s = raw_ts / 1000.0 if raw_ts >= 100000000000 else float(raw_ts)
    ts_dt = datetime.fromtimestamp(epoch_s, tz=timezone.utc)
    if started_dt is not None and ts_dt < started_dt - CLOCK_SKEW_GRACE:
        return None
    message = "Free usage limit reached"
    retry_after_ms = None
    try:
        parsed = json.loads(raw_data) if isinstance(raw_data, str) else {}
        err = parsed.get("error") if isinstance(parsed, dict) else None
        if isinstance(err, dict):
            msg = err.get("message")
            if isinstance(msg, str) and msg.strip():
                message = " ".join(msg.strip().splitlines()[0].split())[:ERROR_CAP]
            raw_retry = err.get("retryAfterMs") if err.get("retryAfterMs") is not None else err.get("retry_after_ms")
            if isinstance(raw_retry, int) and raw_retry > 0:
                retry_after_ms = raw_retry
            elif isinstance(err.get("response"), dict) and isinstance(err["response"].get("headers"), dict):
                for k, v in err["response"]["headers"].items():
                    if str(k).lower() == "retry-after" and str(v).isdigit():
                        val = int(v) * 1000
                        if val > 0:
                            retry_after_ms = val
                        break
    except (ValueError, TypeError):
        pass
    return {
        "timestamp": _iso_utc(ts_dt),
        "dt": ts_dt,
        "session_id": session_id,
        "directory": None,
        "retry_after_ms": retry_after_ms,
        "error": message,
        "source": "opencode.db",
    }


def match_opencode_refusal(log_refusals, opencode_db_path, session_id, worktree_path, started_at):
    """Best matching free-usage-limit refusal for a running OpenCode turn since `started_at`, or None."""
    started_dt = _instant(started_at)
    cutoff = (started_dt - CLOCK_SKEW_GRACE) if started_dt is not None else None
    candidates = []
    for ref in log_refusals:
        if cutoff is not None and ref["dt"] < cutoff:
            continue
        if session_id and ref["session_id"]:
            if ref["session_id"] == session_id:
                candidates.append(ref)
        elif worktree_path and ref["directory"]:
            if ref["directory"] == worktree_path:
                candidates.append(ref)
    db_ref = read_opencode_db_refusal(opencode_db_path, session_id, started_dt)
    if db_ref is not None:
        candidates.append(db_ref)
    if not candidates:
        return None
    # Prefer the newest refusal; on ties prefer opencode.log.
    return max(candidates, key=lambda r: (r["dt"], 1 if r["source"] == "opencode.log" else 0))


def _refusal_payload(refusal):
    return {
        "provider": "opencode",
        "reason": "free_usage_limit",
        "refused_at": refusal["timestamp"],
        "retry_after_ms": refusal["retry_after_ms"],
        "source": refusal["source"],
    }


def thread_state(db, thread_id, log_refusals=None, opencode_db_path=None):
    row = db.execute(
        "SELECT provider_turn_id, status, completed_at, started_at FROM orchestration_v2_projection_provider_turns "
        "WHERE thread_id = ? ORDER BY ordinal DESC LIMIT 1", (thread_id,)).fetchone()
    meta = thread_meta(db, thread_id)
    status = row[1] if row else None
    last_turn_end = row[2] if row and row[1] != "running" else None
    turn_times = (row[3], row[2]) if row else ()
    activity = {"status": status, "last_turn_end": last_turn_end, "pending_requests": pending_requests(db, thread_id),
                "snoozed_until": meta["snoozed_until"], "queued_runs": queued_runs(db, thread_id),
                "last_item_at": last_item_at(db, thread_id, turn_times)}
    if row is not None and row[1] == "failed":
        run_seconds = _run_seconds(row[3], row[2])
        short_run = run_seconds is not None and run_seconds < SHORT_RUN_SECONDS
        err = error_text(db, thread_id, row[0])
        result = {"failed": True, "error": err, "failed_at": row[2],
                  "run_seconds": run_seconds, "short_run": short_run, **activity}
        if is_free_opencode_turn(row[0], meta) and OPENCODE_FREE_LIMIT_RE.search(err):
            result["provider_refusal"] = {
                "provider": "opencode",
                "reason": "free_usage_limit",
                "refused_at": row[2],
                "retry_after_ms": _parse_retry_after_ms(err),
                "source": "t3",
            }
        return result

    # config#2163: T3 can leave a refused free-OpenCode run at `running` with no error item.
    if row is not None and row[1] == "running" and is_free_opencode_turn(row[0], meta):
        sess = turn_session_id(row[0])
        refusal = match_opencode_refusal(log_refusals or [], opencode_db_path, sess, meta["worktree_path"], row[3])
        if refusal is not None and not has_progress_after(db, thread_id, row[0], refusal["dt"]):
            run_seconds = _run_seconds(row[3], refusal["timestamp"])
            short_run = run_seconds is not None and run_seconds < SHORT_RUN_SECONDS
            return {
                "failed": True,
                "error": refusal["error"],
                "failed_at": refusal["timestamp"],
                "run_seconds": run_seconds,
                "short_run": short_run,
                "provider_refusal": _refusal_payload(refusal),
                **activity,
            }
    elif row is None:
        run_info = running_opencode_run(db, thread_id)
        if run_info is not None and meta["worktree_path"]:
            refusal = match_opencode_refusal(log_refusals or [], opencode_db_path, None, meta["worktree_path"], run_info["started_at"])
            if refusal is not None:
                run_seconds = _run_seconds(run_info["started_at"], refusal["timestamp"])
                short_run = run_seconds is not None and run_seconds < SHORT_RUN_SECONDS
                return {
                    "failed": True,
                    "error": refusal["error"],
                    "failed_at": refusal["timestamp"],
                    "run_seconds": run_seconds,
                    "short_run": short_run,
                    "provider_refusal": _refusal_payload(refusal),
                    **{**activity, "status": "running"},
                }

    return {"failed": False, "error": None, "failed_at": None, "run_seconds": None, "short_run": False, **activity}


def _running_opencode_window(db, thread_ids):
    """(any_running_opencode, min_started_dt) across `thread_ids` so opencode.log is read only when needed."""
    starts = []
    found = False
    for thread_id in thread_ids:
        row = db.execute(
            "SELECT provider_turn_id, status, started_at FROM orchestration_v2_projection_provider_turns "
            "WHERE thread_id = ? ORDER BY ordinal DESC LIMIT 1", (thread_id,)).fetchone()
        meta = thread_meta(db, thread_id)
        if row is not None and row[1] == "running" and is_free_opencode_turn(row[0], meta):
            found = True
            stamp = _instant(row[2])
            if stamp is not None:
                starts.append(stamp)
        elif row is None:
            run_info = running_opencode_run(db, thread_id)
            if run_info is not None and meta["worktree_path"]:
                found = True
                stamp = _instant(run_info["started_at"])
                if stamp is not None:
                    starts.append(stamp)
    return found, (min(starts) if starts else None)


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--db", default=None, help="the T3 state database (default: under T3CODE_HOME)")
    parser.add_argument("--opencode-log", default=None, help="OpenCode log path (default: OPENCODE_LOG_PATH or ~/.local/share/opencode/log/opencode.log)")
    parser.add_argument("--opencode-db", default=None, help="OpenCode DB path (default: OPENCODE_DB_PATH or ~/.local/share/opencode/opencode.db)")
    parser.add_argument("threads", nargs="+", metavar="THREAD")
    try:
        args = parser.parse_args(argv)
    except SystemExit as exc:
        return 64 if exc.code else 0
    path = args.db or default_db()
    if not Path(path).is_file():
        print("the T3 state {} does not exist".format(path), file=sys.stderr)
        return 1
    opencode_log = args.opencode_log or default_opencode_log()
    opencode_db = args.opencode_db or default_opencode_db()
    try:
        db = sqlite3.connect("file:{}?mode=ro".format(path), uri=True, timeout=10)
        try:
            need_log, min_started = _running_opencode_window(db, args.threads)
            log_refusals = parse_opencode_log_refusals(opencode_log, min_started) if need_log else []
            threads = {t: thread_state(db, t, log_refusals, opencode_db) for t in args.threads}
        finally:
            db.close()
    except sqlite3.Error as exc:
        print("the T3 state could not be read: {}".format(exc), file=sys.stderr)
        return 1
    print(json.dumps({"threads": threads}))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
