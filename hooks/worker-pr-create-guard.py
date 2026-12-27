#!/usr/bin/env python3
"""PreToolUse hook: refuse a slot worker's plain PR creation (config#2316).

    worker-pr-create-guard.py   (the hook's JSON on stdin: session_id, tool_name, tool_input)

A slot worker must open its PR with scripts/worker/open-pr.sh, which writes the receipt the close check reads
(example_conf#2215). Two paths bypassed it on 13 Dec 2026: a plain `gh pr create` in Bash, and T3's
`pull_request_create` tool. This hook denies both when the session is a worker. A session is a worker when
hooks/gh-role-mark.py wrote `worker` to ~/.argus/loop-wake/roles/<session id> (GH_CALLER_ROLE_DIR moves it).

It prints a deny decision only for a worker's `gh pr create` or `pull_request_create`, and prints nothing otherwise.
It always exits 0: a hook that cannot read its input allows the call, so it never blocks an owner or a tick.
Scope: Claude Code sessions only. Non-Claude providers do not run PreToolUse hooks, so they are not covered here.
"""
import json
import os
import re
import sys
from pathlib import Path

WORKER_ROLE = "worker"
SESSION_ID = re.compile(r"[A-Za-z0-9_-]{1,128}")
GH_PR_CREATE = re.compile(r"(?:^|[\s;&|(])gh\s+pr\s+create\b")
T3_PR_CREATE_TOOL = "mcp__t3-code__pull_request_create"
REASON = (
    "Slot workers open PRs with scripts/worker/open-pr.sh so the receipt is written (config#2316). "
    "Run: bash ~/repos/agent-loop/scripts/worker/open-pr.sh --issue <owner/repo#N> --title <t> --body-file <f>"
)


def roles_dir():
    override = os.environ.get("GH_CALLER_ROLE_DIR")
    if override:
        return Path(override)
    return Path.home() / ".argus" / "loop-wake" / "roles"


def is_worker_session(session_id):
    if not isinstance(session_id, str) or not SESSION_ID.fullmatch(session_id):
        return False
    role_file = roles_dir() / session_id
    try:
        return role_file.read_text(encoding="utf-8").strip() == WORKER_ROLE
    except OSError:
        return False


def is_refused_call(tool_name, tool_input):
    if tool_name == T3_PR_CREATE_TOOL:
        return True
    if tool_name == "Bash" and isinstance(tool_input, dict):
        command = tool_input.get("command")
        return isinstance(command, str) and GH_PR_CREATE.search(command) is not None
    return False


def main():
    try:
        payload = json.load(sys.stdin)
    except (json.JSONDecodeError, ValueError):
        return 0
    if not isinstance(payload, dict):
        return 0
    tool_name = payload.get("tool_name")
    if not is_refused_call(tool_name, payload.get("tool_input")):
        return 0
    if not is_worker_session(payload.get("session_id")):
        return 0
    decision = {
        "hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": "deny",
            "permissionDecisionReason": REASON,
        }
    }
    print(json.dumps(decision))
    return 0


if __name__ == "__main__":
    sys.exit(main())
