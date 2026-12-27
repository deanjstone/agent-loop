#!/usr/bin/env python3
"""Prints the `Usage:` line a slot's close comment carries (example_conf#2099).

    slot-usage.py [--db PATH] <worker-thread-id>

Reads this host's T3 state database read-only and prints one line for the slot's worker thread:

    Usage: provider <provider>, model <model>, tokens <n>, elapsed <duration>

- provider: the provider of the thread's latest run.
- model: the latest provider session's model (`unknown` when T3 recorded none).
- tokens: input plus output tokens summed over every provider turn of the thread (the turnTokenUsage
  fields; cache reads and cache creation are not added). A turn whose status is `partial` makes the total
  `(partial)` (any turn whose usageStatus is not `complete`). When no turn exposes a count, the field is `tokens: n/a (<provider>)`. Never estimated.
- elapsed: the first run's request to the last run's completion.

Display only: it changes no tick decision. Exit 0 with the line; 1 when the thread has no runs
(reason on stderr); 2 on a usage error.

Env: T3CODE_HOME (default ~/.t3): the state is <T3CODE_HOME>/userdata/statev2.sqlite unless --db names it.
"""

import json
import os
import sqlite3
import sys
from datetime import datetime
from pathlib import Path


def default_db_path():
    home = Path(os.environ.get("T3CODE_HOME") or Path.home() / ".t3")
    return str(home / "userdata" / "statev2.sqlite")


def parse_time(text):
    return datetime.fromisoformat(text.replace("Z", "+00:00"))


def format_elapsed(seconds):
    total = int(round(seconds))
    hours, rest = divmod(total, 3600)
    minutes, secs = divmod(rest, 60)
    if hours:
        return f"{hours}h{minutes:02d}m{secs:02d}s"
    if minutes:
        return f"{minutes}m{secs}s"
    return f"{secs}s"


def read_runs(db, thread_id):
    return db.execute(
        "SELECT ordinal, provider, requested_at, completed_at FROM orchestration_v2_projection_runs "
        "WHERE thread_id = ? ORDER BY ordinal",
        (thread_id,),
    ).fetchall()


def read_turn_usage(db, thread_id):
    """Yields the turnTokenUsage object of each provider turn that carries one."""
    rows = db.execute(
        "SELECT payload_json FROM orchestration_v2_projection_provider_turns WHERE thread_id = ? ORDER BY ordinal",
        (thread_id,),
    ).fetchall()
    for (payload_json,) in rows:
        usage = json.loads(payload_json).get("turnTokenUsage")
        if isinstance(usage, dict):
            yield usage


def read_model(db, thread_id):
    """The model the thread was launched with, else the latest provider session's model, else `unknown`."""
    row = db.execute(
        "SELECT payload_json FROM orchestration_v2_projection_threads WHERE thread_id = ?",
        (thread_id,),
    ).fetchone()
    if row:
        selection = json.loads(row[0]).get("modelSelection")
        if isinstance(selection, dict) and isinstance(selection.get("model"), str) and selection["model"]:
            return selection["model"]
    session = db.execute(
        "SELECT model FROM orchestration_v2_projection_provider_sessions WHERE thread_id = ? "
        "AND model IS NOT NULL ORDER BY updated_at DESC LIMIT 1",
        (thread_id,),
    ).fetchone()
    return session[0] if session else "unknown"


def token_field(provider, usages):
    counted = [u for u in usages if isinstance(u.get("inputTokens"), int) and isinstance(u.get("outputTokens"), int)]
    if not counted:
        return f"tokens: n/a ({provider})"
    total = sum(u["inputTokens"] + u["outputTokens"] for u in counted)
    partial = any(u.get("usageStatus") != "complete" for u in usages)
    return f"tokens {total}" + (" (partial)" if partial else "")


def usage_line(db, thread_id):
    runs = read_runs(db, thread_id)
    if not runs:
        raise LookupError(f"thread {thread_id} has no runs in this state database")
    provider = runs[-1][1]
    starts = [parse_time(requested) for _, _, requested, _ in runs]
    ends = [parse_time(completed) for _, _, _, completed in runs if completed]
    if not ends:
        raise LookupError(f"thread {thread_id} has no completed run, so no elapsed time")
    elapsed = format_elapsed((max(ends) - min(starts)).total_seconds())
    tokens = token_field(provider, list(read_turn_usage(db, thread_id)))
    return f"Usage: provider {provider}, model {read_model(db, thread_id)}, {tokens}, elapsed {elapsed}"


def main(argv):
    db_path = default_db_path()
    args = list(argv)
    if len(args) >= 2 and args[0] == "--db":
        db_path = args[1]
        args = args[2:]
    if len(args) != 1 or not args[0]:
        print("usage: slot-usage.py [--db PATH] <worker-thread-id>", file=sys.stderr)
        return 2
    try:
        db = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=10)
        try:
            line = usage_line(db, args[0])
        finally:
            db.close()
    except (sqlite3.Error, LookupError, ValueError) as error:
        print(f"slot-usage: {error}", file=sys.stderr)
        return 1
    print(line)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
