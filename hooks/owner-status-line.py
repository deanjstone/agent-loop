#!/usr/bin/env python3
"""UserPromptSubmit hook: builds the owner chat's status line (example_conf config#2486).

Until now Aquila built the line on every owner turn by making the reads itself (status_read,
budget-signals, the needs:owner listing). This hook makes the read once, in code, and puts the
finished line in the turn's context, so the model only echoes it.

Scope: the owner's pathway, ~/aquila, and nothing under ~/aquila/opsmgr (the tick thread, which
has its own charter and no owner status line). Any other workspace gets no output.

Contract: stdout is the hook JSON with hookSpecificOutput.additionalContext, or nothing. A failed
read still exits 0 and says in the context that the line is unavailable, with the reason.

Inputs:
  stdin                 the hook payload; its `cwd` decides whether to run
  OWNER_STATUS_FILE     test seam: read status_read's result from this JSON file instead of loop-state
  OWNER_PROMOS_FILE     test seam: read the hub's /promotion-flags answer from this JSON file
  OWNER_NOW_EPOCH       test seam: the clock, as Unix seconds, instead of the real time
  NOTICE_BOARD_URL, NOTICE_BOARD_TOKEN, NOTICE_BOARD_TOKEN_FILE
                        the hub's base URL and device token for /promotion-flags (config#1518)

Fields (status_read's `pressure`, `slots`, `needs_owner`, `errors`):
  Slots used/cap · window % and level · week % and pace · budget rung · needs-you count · errors count
Fields that are absent render as `?`. The context segment is not in this line: the hook cannot see
this thread's token count, so the charter tells Aquila to add nothing.

The same context carries the current Sydney time (config#2494), so the owner chat needs no `date`
call to write a time in AEDT or AEST. It is given even when the status read fails.

The `promos:` segment (config#1518) is built from the hub's GET /promotion-flags `queue` field, read-only
with the device token: one `<repo> <items> <state>` per open flag (`queued`, `promoting`, `released`,
`failed`, `stalled`, `dropped`, or `open` when unapproved), `none` with no open flag, and `unreadable`
when the read fails. It is never empty.
"""

import json
import os
import sys
import urllib.request
from datetime import datetime, timezone
from pathlib import Path
from zoneinfo import ZoneInfo

OWNER_WORKSPACE = "aquila"
TICK_WORKSPACE = "aquila/opsmgr"
UNKNOWN = "?"
SYDNEY = ZoneInfo("Australia/Sydney")


def workspace_roots():
    home = Path.home()
    return home / OWNER_WORKSPACE, home / TICK_WORKSPACE


def is_owner_workspace(cwd):
    """True for ~/aquila itself or a path under it, but not the tick's ~/aquila/opsmgr."""
    if not cwd:
        return False
    owner_root, tick_root = workspace_roots()
    path = Path(cwd).expanduser()
    if not (path == owner_root or owner_root in path.parents):
        return False
    return not (path == tick_root or tick_root in path.parents)


def value_or_unknown(container, key):
    if not isinstance(container, dict):
        return UNKNOWN
    value = container.get(key)
    return UNKNOWN if value is None else value


def format_number(value, digits=0):
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return UNKNOWN
    return f"{value:.{digits}f}"


def format_signed(value):
    """A headroom in points with its sign, one decimal (argus/247): +7.6, -2.2."""
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return UNKNOWN
    return f"{value:+.1f}"


def render_line(status):
    """One line, same order as the charter example. Pure: no I/O."""
    pressure = status.get("pressure") if isinstance(status, dict) else None
    slots = status.get("slots") if isinstance(status, dict) else None
    needs_owner = status.get("needs_owner") if isinstance(status, dict) else None
    errors = status.get("errors") if isinstance(status, dict) else None

    used = value_or_unknown(slots, "used")
    cap = value_or_unknown(slots, "cap")
    window = format_number(value_or_unknown(pressure, "window_used_percent"))
    level = value_or_unknown(pressure, "level")
    week = format_number(value_or_unknown(pressure, "weekly_used_percent"))
    pace = format_number(value_or_unknown(pressure, "weekly_pace"), digits=2)
    headroom = format_signed(value_or_unknown(pressure, "weekly_headroom_points"))
    rung = value_or_unknown(pressure, "budget_rung")
    needs_count = len(needs_owner) if isinstance(needs_owner, list) else UNKNOWN
    error_count = len(errors) if isinstance(errors, list) else UNKNOWN
    error_text = "none" if error_count == 0 else str(error_count)

    return (
        f"Slots {used}/{cap} · window {window}% {level} · week {week}% {pace}× headroom {headroom}pt {rung} · "
        f"{needs_count} needs you · errors {error_text}"
    )


def sydney_time_note():
    """The current Sydney time with its zone label and offset. Reads the clock, nothing else."""
    override = os.environ.get("OWNER_NOW_EPOCH")
    now = datetime.fromtimestamp(float(override), tz=timezone.utc) if override else datetime.now(timezone.utc)
    local = now.astimezone(SYDNEY)
    offset_hours = int(local.utcoffset().total_seconds() // 3600)
    return (
        f"Current Sydney time: {local.strftime('%a %d %b %Y %H:%M %Z')} (UTC+{offset_hours}). "
        f"Use it for any time you show the owner; to convert a UTC time, add {offset_hours} hours. "
        "Run no `date` call for either."
    )


def render_promos(flags):
    """The promos: segment from the hub's open promotion flags (their `queue` field). Pure: no I/O."""
    if not isinstance(flags, list):
        raise ValueError("the hub answer was not a flag list")
    parts = []
    for flag in flags:
        if not isinstance(flag, dict) or not isinstance(flag.get("repo"), str):
            raise ValueError("a hub flag has no repo")
        repo = flag["repo"].rsplit("/", 1)[-1]
        items = flag.get("items")
        count = len(items) if isinstance(items, list) else 0
        queue = flag.get("queue")
        state = queue.get("state") if isinstance(queue, dict) else None
        if not isinstance(state, str) or not state:
            state = "open"
        parts.append(f"{repo} {count} {state}")
    return "promos: " + (", ".join(parts) if parts else "none")


def load_promos():
    """The hub's open promotion flags: the test seam's file, else GET /promotion-flags with the device token."""
    override = os.environ.get("OWNER_PROMOS_FILE")
    if override:
        body = json.loads(Path(override).read_text())
    else:
        hooks_dir = Path(__file__).resolve().parent
        if str(hooks_dir) not in sys.path:
            sys.path.insert(0, str(hooks_dir))
        import directives_effective

        base = (os.environ.get("NOTICE_BOARD_URL") or directives_effective.exhosta_url()).rstrip("/")
        if not base and directives_effective.default_host() == "exhosta":
            base = (os.environ.get("TICK_PREP_LOCAL_BOARD_URL") or "http://127.0.0.1:3790").rstrip("/")
        if not base:
            raise ValueError("no sample_board URL")
        token = (os.environ.get("NOTICE_BOARD_TOKEN") or "").strip()
        if not token:
            token_path = os.environ.get("NOTICE_BOARD_TOKEN_FILE") or str(
                Path.home() / ".argus" / "sample_board" / "token"
            )
            token = Path(token_path).read_text().strip()
        if not token:
            raise ValueError("no sample_board device token")
        request = urllib.request.Request(
            base + "/promotion-flags", headers={"Authorization": "Bearer " + token}
        )
        with urllib.request.urlopen(request, timeout=5) as response:
            body = json.load(response)
    flags = body.get("flags") if isinstance(body, dict) else None
    if not isinstance(flags, list):
        raise ValueError("the hub answer was not a flag list")
    return flags


def promos_segment():
    """The promos: segment; any read failure says unreadable, never an empty segment."""
    try:
        return render_promos(load_promos())
    except (OSError, ValueError, json.JSONDecodeError):
        return "promos: unreadable"


def load_status():
    """status_read as loop-state returns it, from the test seam or the live loop-state call."""
    override = os.environ.get("OWNER_STATUS_FILE")
    if override:
        return json.loads(Path(override).read_text())
    hooks_dir = Path(__file__).resolve().parent
    sys.path.insert(0, str(hooks_dir))
    import directives_effective

    return directives_effective.fetch_tool_result(tool="status_read", role="direction")


def emit_context(text):
    payload = {
        "hookSpecificOutput": {
            "hookEventName": "UserPromptSubmit",
            "additionalContext": text,
        }
    }
    sys.stdout.write(json.dumps(payload))


def main():
    raw = sys.stdin.read()
    try:
        event = json.loads(raw) if raw.strip() else {}
    except json.JSONDecodeError as exc:
        sys.stderr.write(f"owner-status-line: hook input is not JSON: {exc}\n")
        return 0

    if not is_owner_workspace(event.get("cwd")):
        return 0

    promos = promos_segment()
    try:
        status = load_status()
        line = render_line(status)
    except (OSError, ValueError, json.JSONDecodeError) as exc:
        reason = str(exc) or type(exc).__name__
        emit_context(
            "Owner status line unavailable this turn: "
            f"{reason}. Say so in one line, then continue with the owner's message. "
            + promos + "\n" + sydney_time_note()
        )
        return 0

    emit_context(
        "Owner status line for this turn. Print it verbatim as the first line of your reply; "
        "do not re-read the sources for it: " + line + " · " + promos + "\n" + sydney_time_note()
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
