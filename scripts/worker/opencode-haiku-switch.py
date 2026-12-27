#!/usr/bin/env python3
"""Plan the in-place switch of an opencode slot to Haiku at its usage limit (config#2291 step 4).

    echo '{"slot": {...}, "latest_error": "..."}' | python3 -I scripts/worker/opencode-haiku-switch.py

Reads one JSON object on stdin: `slot` is the slot's row from loop-state (issue, thread_id, provider, model) and
`latest_error` is the text of the worker thread's latest failed turn, or "" when there is none.

Prints one JSON object on stdout:
  {"action": "none", "reason": "..."}                 nothing to do
  {"action": "switch", "steps": [{"tool", "args"}...]} the calls the tick makes, in order

The steps, in order: t3_thread_configure (same thread, Haiku in place), slot_start recording provider claude (start
first, send second: example_conf/1999), and t3_thread_send "continue" (queued, short: owner decision 13 Dec 2026
05:36 AEDT, no full re-brief unless a live test shows the context is lost). This script calls nothing: the tick runs
the steps.

Exit 0 on a plan, 2 on a malformed request.
"""

import json
import re
import sys

HAIKU_INSTANCE = "claudeAgent"
HAIKU_MODEL = "claude-haiku-5-5"
# The same usage-limit wording scripts/opencode-preflight.sh reads as `capped`.
CAP_PATTERN = re.compile(
    r"free usage limit|usage limit|limit reached|quota|rate.?limit|too many requests|requests per (day|minute)"
    r"|\b429\b|daily limit|exceeded.*(limit|quota)",
    re.IGNORECASE,
)


def is_opencode_slot(slot):
    model = slot.get("model")
    return slot.get("provider") == "opencode" or (isinstance(model, str) and model.startswith("opencode/"))


def plan(request):
    slot = request["slot"]
    latest_error = request.get("latest_error") or ""
    if not isinstance(slot, dict):
        raise ValueError("slot is not an object")
    if not is_opencode_slot(slot):
        return {"action": "none", "reason": "not an opencode slot"}
    if not CAP_PATTERN.search(latest_error):
        return {"action": "none", "reason": "no usage-limit error in the latest turn"}
    thread_id = slot["thread_id"]
    issue = slot["issue"]
    return {
        "action": "switch",
        "steps": [
            {
                "tool": "t3_thread_configure",
                "args": {
                    "threadId": thread_id,
                    "modelSelection": {"instanceId": HAIKU_INSTANCE, "model": HAIKU_MODEL},
                },
            },
            {
                "tool": "slot_start",
                "args": {"issue": issue, "thread_id": thread_id, "provider": "claude", "model": HAIKU_MODEL},
            },
            {
                "tool": "t3_thread_send",
                "args": {"threadId": thread_id, "message": "continue", "mode": "queue"},
            },
        ],
    }


def main():
    try:
        request = json.load(sys.stdin)
        result = plan(request)
    except (ValueError, KeyError, TypeError) as exc:
        print("opencode-haiku-switch: bad request: {}".format(exc), file=sys.stderr)
        return 2
    json.dump(result, sys.stdout, indent=2)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
