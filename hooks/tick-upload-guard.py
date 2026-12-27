#!/usr/bin/env python3
"""Refuse worker-brief uploads from the tick thread (config#2182 order, config#2219).

PreToolUse hook on Bash and the T3 attachment upload tool. Reads the hook's JSON
on stdin; exit 2 with the reason on stderr denies the call.

The owner's order (config#2182) says the tick never uploads a worker brief: it
goes inline in the launch message or as an absolute file path. On 10 Dec 2026
the tick ran `curl` against the T3 attachment endpoint anyway, and nothing
stopped it.

Acts only when the session is the tick (its T3CODE_THREAD_ID matches
<state>/direction.thread, or its cwd is in ~/aquila/opsmgr); every other session
is allowed silently. Fails closed (exit 2) on malformed JSON or an internal
error, matching the other PreToolUse guards.
"""

import json
import os
import re
import sys
from pathlib import Path

TICK_WORKSPACE = ("aquila", "opsmgr")
UPLOAD_TOOL = "mcp__t3-code__t3_attachment_prepare_upload"
TRANSFER_PATTERN = re.compile(r"(?<![\w-])(curl|wget)(?![\w-])", re.IGNORECASE)
ATTACHMENT_PATTERN = re.compile(r"attachment", re.IGNORECASE)


def deny(reason):
    print(f"Blocked by tick-upload-guard: {reason}", file=sys.stderr)
    return 2


def state_dir():
    return (
        os.environ.get("TICK_GUARD_STATE_DIR")
        or os.environ.get("LOOP_WAKE_STATE_DIR")
        or str(Path.home() / ".argus" / "loop-wake")
    )


def in_tick_workspace(directory):
    if not directory:
        return False
    root = Path(os.path.realpath(Path.home().joinpath(*TICK_WORKSPACE)))
    candidate = Path(os.path.realpath(os.path.expanduser(str(directory))))
    return candidate == root or root in candidate.parents


def is_tick_thread():
    """The session is the tick when its T3 thread is the direction lease holder."""
    thread = os.environ.get("T3CODE_THREAD_ID", "").strip()
    if not thread:
        return False
    try:
        holder = (Path(state_dir()) / "direction.thread").read_text(encoding="utf-8").strip()
    except FileNotFoundError:
        return False
    return bool(holder) and thread == holder


def is_attachment_upload(command):
    """A curl or wget call that names an attachment endpoint."""
    return bool(TRANSFER_PATTERN.search(command)) and bool(ATTACHMENT_PATTERN.search(command))


def main():
    try:
        payload = json.load(sys.stdin)
    except (json.JSONDecodeError, ValueError) as error:
        return deny(f"could not parse hook input ({error})")
    if not isinstance(payload, dict):
        return deny("hook input must be a JSON object")

    tool_name = payload.get("tool_name")
    if tool_name != UPLOAD_TOOL and tool_name != "Bash":
        return 0

    if not (in_tick_workspace(payload.get("cwd")) or is_tick_thread()):
        return 0

    if tool_name == UPLOAD_TOOL:
        return deny(
            "the T3 attachment upload tool is not allowed from the tick thread (config#2182): "
            "pass the worker brief inline in the launch message, or as an absolute file path "
            "the worker reads."
        )

    tool_input = payload.get("tool_input")
    command = tool_input.get("command", "") if isinstance(tool_input, dict) else ""
    if not isinstance(command, str):
        return deny("Bash command is not a string")
    if is_attachment_upload(command):
        return deny(
            "curl or wget to the T3 attachment endpoint is not allowed from the tick thread "
            "(config#2182, config#2219): worker briefs go inline in the launch message or as "
            "an absolute file path, never uploaded."
        )

    return 0


def guarded_main():
    """main(), with any internal error blocking the call (exit 2)."""
    try:
        return main()
    except Exception as error:
        return deny(f"internal error ({type(error).__name__}: {error})")


if __name__ == "__main__":
    sys.exit(guarded_main())
