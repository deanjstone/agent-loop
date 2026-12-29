#!/usr/bin/env python3
"""Hold GitHub calls while the shared core quota is under its reserve (example_conf#1727).

PreToolUse hook on Bash and Monitor. Reads the hook's JSON on stdin and exits 2 with the reason on
stderr to block the call, when the command runs `gh` (or the loop's `gh-loop.sh` / `gh-backoff.sh`
wrappers) and hooks/gh_quota.py says the core quota is held. It blocks the call, not the work: git,
file edits and tests go on. The reason gives the reset time and says to end the turn or schedule a wake
for it, never to retry in a loop.

Not blocked: `gh api rate_limit` (it costs no core quota and is how the gate reads), `gh auth|config|
version|help|completion` and `gh --version|--help`, a command with GH_QUOTA_GATE=off, and anything on
a GitHub Actions runner (the deploy runner path stays exempt, as homelab#506 decided).

Fail open: a quota that cannot be read, input that is not JSON, a command this cannot parse, or any
error here allows the call. This guard exists to save quota, not to stop work, and it is registered with
onFailure block, so it catches everything itself and only ever exits 0 or 2.
"""

import json
import os
import re
import shlex
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
GH_PROGRAMS = {"gh", "gh-loop.sh", "gh-backoff.sh"}
LOCAL_SUBCOMMANDS = {"auth", "config", "version", "help", "completion", "--version", "--help", "-h"}
SEGMENT_BREAKS = re.compile(r"&&|\|\||[;|&\n(){}]")
ASSIGNMENT = re.compile(r"^[A-Za-z_]\w*=")
WRAPPERS = {"command", "exec", "time", "nohup", "env", "builtin", "do", "then", "else", "elif", "if", "while", "until", "!"}

REASON = (
    "gh-quota-guard: the shared GitHub core quota is under its reserve (example_conf#1727). {line}. "
    "Every `gh` call fails at 0 until then, so this one is held, not run. Do not retry it in a loop. "
    "Local git, file edits and tests are not held: do those. When only GitHub calls are left, end the "
    "turn with a note (or ScheduleWakeup for the reset time), or run "
    "`python3 ~/.argus/hooks/gh_quota.py wait` once, which sleeps to the reset and then exits 0."
)


def load_quota():
    import importlib.util

    spec = importlib.util.spec_from_file_location("gh_quota", HERE / "gh_quota.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def gh_commands(command):
    """The gh invocations in a shell command line, each as the tokens after the program name."""
    found = []
    for segment in SEGMENT_BREAKS.split(command):
        try:
            tokens = shlex.split(segment, comments=True)
        except ValueError:
            continue
        gate_off = False
        while tokens and (ASSIGNMENT.match(tokens[0]) or tokens[0] in WRAPPERS):
            if tokens[0].lower() == "gh_quota_gate=off":
                gate_off = True
            tokens = tokens[1:]
        if tokens and os.path.basename(tokens[0]) in {"bash", "sh"} and len(tokens) > 1:
            tokens = tokens[1:]  # `bash scripts/gh-loop.sh ...`
        if tokens and os.path.basename(tokens[0]) in GH_PROGRAMS and not gate_off:
            found.append(tokens[1:])
    return found


def spends_quota(arguments):
    """False for a gh call that costs no core quota or never reaches GitHub."""
    words = [word for word in arguments if not word.startswith("-")] or arguments[:1]
    if not words:
        return False
    if words[0] in LOCAL_SUBCOMMANDS or (arguments and arguments[0] in LOCAL_SUBCOMMANDS):
        return False
    if words[0] == "api" and "rate_limit" in [word.lstrip("/") for word in words[1:]]:
        return False
    return True


def command_of(payload):
    tool_input = payload.get("tool_input") if isinstance(payload, dict) else None
    command = tool_input.get("command") if isinstance(tool_input, dict) else None
    return command if isinstance(command, str) else ""


def main():
    try:
        payload = json.loads(sys.stdin.read())
        command = command_of(payload)
        if not command or not any(spends_quota(arguments) for arguments in gh_commands(command)):
            return 0
        verdict = load_quota().decide()
        if not verdict.get("held"):
            return 0
        sys.stderr.write(REASON.format(line=verdict["line"]) + "\n")
        return 2
    except Exception:  # fail open: see the module docstring
        return 0


if __name__ == "__main__":
    sys.exit(main())
