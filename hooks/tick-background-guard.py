#!/usr/bin/env python3
"""Refuse background tasks, Monitor and in-tick waits from the tick thread.

PreToolUse hook on Bash, Agent and Monitor. Reads the hook's JSON on stdin;
exit 2 with the reason on stderr denies the call.

A background Bash or Agent call, or a Monitor, keeps the tick's provider
process alive after its turn ends. When the background task finishes, the old
session wakes and runs a second tick while a newer webhook tick is active.

A Bash command with a sleep of 20 s or more, or a timeout above 120 s, waits
inside the tick run and holds every relay, report and slot behind it
(config#2588): the tick parks the slot with slot_await_ci and ends the step,
and the next wake finishes the close (charter step 13a).

Acts only when the session is the tick (its T3CODE_THREAD_ID matches
<state>/direction.thread, or its cwd is in ~/aquila/opsmgr); every other session
is allowed silently. Fails closed (exit 2) on malformed JSON or an internal
error, matching the other PreToolUse guards.
"""

import json
import os
import re
import shlex
import sys
from pathlib import Path

TICK_WORKSPACE = ("aquila", "opsmgr")
BACKGROUND_TOOLS = {"Bash", "Agent"}
SLEEP_LIMIT_SECONDS = 20
BASH_TIMEOUT_LIMIT_MS = 120_000
SHELL_SEPARATORS = {"&&", "||", ";", "|", "&", "(", ")", ";;"}
COMMAND_PREFIXES = {"then", "do", "else", "time", "!", "{", "exec", "nohup"}
REDIRECTION = re.compile(r"^\d*[<>]")
DURATION = re.compile(r"^(\d+(?:\.\d+)?|\.\d+)([smhd]?)$")
UNIT_SECONDS = {"": 1.0, "s": 1.0, "m": 60.0, "h": 3600.0, "d": 86400.0}


def deny(reason):
    print(f"Blocked by tick-background-guard: {reason}", file=sys.stderr)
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


def is_background_enabled(tool_input):
    val = tool_input.get("run_in_background")
    if isinstance(val, bool):
        return val
    if isinstance(val, str):
        return val.strip().lower() == "true"
    return False


def shell_tokens(command):
    lexer = shlex.shlex(command.replace("\n", " ; "), posix=True, punctuation_chars=";&|()")
    lexer.whitespace_split = True
    lexer.commenters = ""
    try:
        return list(lexer)
    except ValueError:
        return command.replace("\n", " ; ").split()


def sleep_seconds(args):
    """Sum GNU sleep durations, or None when an argument is not a duration."""
    total = 0.0
    for arg in args:
        if arg == "infinity":
            return float("inf")
        match = DURATION.match(arg)
        if not match:
            return None
        total += float(match.group(1)) * UNIT_SECONDS[match.group(2)]
    return total


def longest_sleep_seconds(command):
    """Longest sleep run in a shell command at command position, or None."""
    tokens = shell_tokens(command)
    longest = None
    for index, token in enumerate(tokens):
        if token != "sleep":
            continue
        if index > 0 and tokens[index - 1] not in SHELL_SEPARATORS and tokens[index - 1] not in COMMAND_PREFIXES:
            continue
        args = []
        for arg in tokens[index + 1 :]:
            if arg in SHELL_SEPARATORS or REDIRECTION.match(arg):
                break
            args.append(arg)
        if not args:
            continue
        seconds = sleep_seconds(args)
        if seconds is None:
            seconds = float("inf")
        longest = seconds if longest is None else max(longest, seconds)
    return longest


def bash_timeout_ms(tool_input):
    value = tool_input.get("timeout")
    if isinstance(value, bool) or not isinstance(value, (int, float, str)):
        return None
    try:
        return float(value)
    except ValueError:
        return None


def deny_wait(what):
    return deny(
        f"{what} is not allowed from the tick thread (config#2588): the tick never waits "
        "inside its run; a wait holds every relay, report and slot behind it. Park the "
        "slot with slot_await_ci and end the step; the next wake finishes the close "
        "(charter step 13a)."
    )


def main():
    try:
        payload = json.load(sys.stdin)
    except (json.JSONDecodeError, ValueError) as error:
        return deny(f"could not parse hook input ({error})")
    if not isinstance(payload, dict):
        return deny("hook input must be a JSON object")

    tool_name = payload.get("tool_name")
    if tool_name != "Monitor" and tool_name not in BACKGROUND_TOOLS:
        return 0

    if not (in_tick_workspace(payload.get("cwd")) or is_tick_thread()):
        return 0

    if tool_name == "Monitor":
        return deny(
            "Monitor is not allowed from the tick thread (config#1967): a background watch "
            "keeps the tick session alive after its turn and causes overlapping tick runs. "
            "Leave CI or external results to the next wake."
        )

    tool_input = payload.get("tool_input")
    if isinstance(tool_input, dict) and is_background_enabled(tool_input):
        return deny(
            f"{tool_name} with run_in_background is not allowed from the tick thread "
            "(config#1967): a background task keeps the tick session alive after its turn "
            "and wakes it mid-tick, causing overlapping tick runs. Run foreground calls "
            "only, and leave CI or external waits to the next wake."
        )

    if tool_name == "Bash" and isinstance(tool_input, dict):
        command = tool_input.get("command")
        if isinstance(command, str):
            seconds = longest_sleep_seconds(command)
            if seconds is not None and seconds >= SLEEP_LIMIT_SECONDS:
                return deny_wait(f"sleep of {seconds:g} s")
        timeout = bash_timeout_ms(tool_input)
        if timeout is not None and timeout > BASH_TIMEOUT_LIMIT_MS:
            return deny_wait(f"a Bash timeout of {timeout / 1000:g} s")

    return 0


def guarded_main():
    """main(), with any internal error blocking the call (exit 2)."""
    try:
        return main()
    except Exception as error:
        return deny(f"internal error ({type(error).__name__}: {error})")


if __name__ == "__main__":
    sys.exit(guarded_main())
