#!/usr/bin/env python3
"""Refuse worker-brief uploads to T3's attachment endpoint (config#2182).

PreToolUse hook on Bash and the T3 attachment-upload tool. Reads the hook's JSON on
stdin; exit 2 with the reason on stderr denies the call.

A `curl` upload of a brief to T3's local attachment endpoint carries a token in its
URL, so the permission classifier raised an approval prompt that held the tick run
for 2.5 hours and stalled every queued relay. A brief goes to a worker inline in the
launch message, or as an absolute file path the worker reads. Nothing uploads it.

Denies on every session: a worker has no reason to upload either. Fails closed
(exit 2) on malformed JSON or an internal error, matching the other PreToolUse guards.
"""

import json
import re
import sys

UPLOAD_TOOLS = {"mcp__t3-code__t3_attachment_prepare_upload"}
UPLOAD_PATH = re.compile(r"/api/attachments/upload\b")


def deny(reason):
    print(f"Blocked by brief-upload-guard: {reason}", file=sys.stderr)
    return 2


def main():
    try:
        payload = json.load(sys.stdin)
    except (json.JSONDecodeError, ValueError) as error:
        return deny(f"could not parse hook input ({error})")
    if not isinstance(payload, dict):
        return deny("hook input must be a JSON object")

    tool_name = payload.get("tool_name")
    if tool_name in UPLOAD_TOOLS:
        return deny(
            "uploading a brief to T3 is not allowed (config#2182). Put the brief inline in the "
            "t3_thread_launch message, or save it to ~/.argus/loop-wake/briefs/ and name the "
            "absolute path in the message."
        )

    if tool_name != "Bash":
        return 0

    tool_input = payload.get("tool_input")
    command = tool_input.get("command", "") if isinstance(tool_input, dict) else ""
    if isinstance(command, str) and UPLOAD_PATH.search(command):
        return deny(
            "a curl upload to the T3 attachment endpoint is not allowed (config#2182): it "
            "raises an approval prompt that stalls the tick. Save the brief to "
            "~/.argus/loop-wake/briefs/ and name the absolute path in the launch message."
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
