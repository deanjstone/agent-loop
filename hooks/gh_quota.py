#!/usr/bin/env python3
"""The shared GitHub quota gate (example_conf#1727).

One 5,000-an-hour REST core quota is spent by the tick, slot workers, subagents and the owner chat
(they share one `deanjstone` token). Only the homelab jit-dispatcher held back at a reserve
(homelab#505, homelab#506); everything else kept calling at 0 and failed every call until the hourly
reset (29 Nov 2026 07:40 AEDT, 0 of 5,000). This module is the one reserve check they all read:

  check    exit 0 when GitHub calls may go ahead; exit 75 (EX_TEMPFAIL) with the hold line on stderr when
           the core quota is under the reserve. An unreadable quota never holds: a gate that cannot read
           must not stop work.
  status   one JSON line: {held, remaining, limit, reset, reserve, line, read}; always exit 0
           (`--line` prints only the hold line, nothing when not held). The tick-read.sh status card
           carries the line as a `quota:` error while it holds.
  wait     while held, sleep once until the reset (+1 s), read again, and exit 0 when released, 75 when
           still held or when the reset is beyond --max seconds (default 3700). It never spins.

The reserve is GH_QUOTA_RESERVE (default 500): the same figure the homelab dispatcher keeps for the
account's other clients, and the floor tick-prep.py uses to skip its optional reads.

`gh api rate_limit` costs no core quota, so the read is free. The answer is kept in one state file so
every caller shares one read: a hold is trusted until the reset (the quota cannot come back sooner, so no
call is made while held); a free quota is trusted for GH_QUOTA_TTL seconds. State is keyed by the
token's identity (a hash of GH_TOKEN, else `login`), because the loop's App installation tokens have
their own quota (example_conf#1704).

The gate does nothing on a GitHub Actions runner (the deploy runner path stays exempt, as homelab#506
decided) or with GH_QUOTA_GATE=off.

Env: GH_QUOTA_RESERVE, GH_QUOTA_TTL (default 20), GH_QUOTA_STATE (default ~/.argus/gh-quota.json),
GH_QUOTA_GH_BIN (default gh), GH_QUOTA_GATE=off; test seams GH_QUOTA_NOW (epoch seconds) and
GH_QUOTA_SLEEP (the sleep command, default sleep).
"""

import hashlib
import json
import os
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timezone
from pathlib import Path

try:
    from zoneinfo import ZoneInfo

    SYDNEY = ZoneInfo("Australia/Sydney")
except Exception:  # no tz database: show UTC rather than fail
    SYDNEY = timezone.utc

DEFAULT_RESERVE = 500
DEFAULT_TTL = 20
DEFAULT_MAX_WAIT = 3700
READ_TIMEOUT_SECONDS = 8
HELD_EXIT = 75


def env_int(name, default):
    try:
        return int(os.environ.get(name, default))
    except ValueError:
        return default


def reserve():
    return env_int("GH_QUOTA_RESERVE", DEFAULT_RESERVE)


def now():
    given = os.environ.get("GH_QUOTA_NOW")
    try:
        return float(given) if given else time.time()
    except ValueError:
        return time.time()


def gate_off():
    return os.environ.get("GH_QUOTA_GATE", "").lower() == "off" or bool(os.environ.get("GITHUB_ACTIONS"))


def state_path():
    given = os.environ.get("GH_QUOTA_STATE")
    return Path(given) if given else Path.home() / ".argus" / "gh-quota.json"


def identity():
    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
    if not token:
        return "login"
    return "token:" + hashlib.sha256(token.encode()).hexdigest()[:12]


def load_state():
    try:
        data = json.loads(state_path().read_text())
    except (OSError, ValueError):
        return {}
    return data if isinstance(data, dict) else {}


def save_state(state):
    path = state_path()
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        handle, temporary = tempfile.mkstemp(dir=str(path.parent), prefix=".gh-quota.")
        with os.fdopen(handle, "w") as out:
            json.dump(state, out, separators=(",", ":"))
        os.replace(temporary, path)
    except OSError:
        pass  # an unwritable state file only costs the next caller one free read


def fetch():
    """The core quota from `gh api rate_limit` (no core quota spent), or None when it cannot be read."""
    try:
        result = subprocess.run(
            [os.environ.get("GH_QUOTA_GH_BIN", "gh"), "api", "rate_limit"],
            capture_output=True, text=True, timeout=READ_TIMEOUT_SECONDS, check=False,
        )
        core = json.loads(result.stdout)["resources"]["core"]
        return {"remaining": int(core["remaining"]), "limit": int(core["limit"]), "reset": int(core["reset"])}
    except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError):
        return None


def quota(at):
    """The quota to judge by: the shared reading while it is still good, else a fresh one."""
    key = identity()
    state = load_state()
    cached = state.get(key)
    if isinstance(cached, dict):
        try:
            remaining, reset, read_at = int(cached["remaining"]), int(cached["reset"]), float(cached["read_at"])
        except (KeyError, TypeError, ValueError):
            remaining = None
        else:
            below = remaining < reserve()
            if (below and at < reset) or (not below and 0 <= at - read_at < env_int("GH_QUOTA_TTL", DEFAULT_TTL) and at < reset):
                return dict(cached, remaining=remaining, reset=reset)
    fresh = fetch()
    if fresh is None:
        return None
    fresh["read_at"] = at
    state[key] = fresh
    save_state(state)
    return fresh


def reset_text(reset):
    return datetime.fromtimestamp(reset, timezone.utc).astimezone(SYDNEY).strftime("%H:%M %Z")


def decide(at=None):
    """{held, remaining, limit, reset, reserve, line, read}. An unreadable quota is not held."""
    at = now() if at is None else at
    limit_floor = reserve()
    if gate_off():
        return {"held": False, "remaining": None, "limit": None, "reset": None, "reserve": limit_floor, "line": None, "read": False}
    found = quota(at)
    if found is None:
        return {"held": False, "remaining": None, "limit": None, "reset": None, "reserve": limit_floor, "line": None, "read": False}
    held = found["remaining"] < limit_floor
    line = None
    if held:
        line = "quota: GitHub core quota held: {} of {} left, under the reserve of {}; hold GitHub calls until {}".format(
            found["remaining"], found["limit"], limit_floor, reset_text(found["reset"]))
    return {"held": held, "remaining": found["remaining"], "limit": found["limit"], "reset": found["reset"],
            "reserve": limit_floor, "line": line, "read": True}


def command_check(_args):
    verdict = decide()
    if verdict["held"]:
        print(verdict["line"], file=sys.stderr)
        return HELD_EXIT
    return 0


def command_status(args):
    verdict = decide()
    if "--line" in args:
        if verdict["line"]:
            print(verdict["line"])
    else:
        print(json.dumps(verdict, separators=(",", ":")))
    return 0


def command_wait(args):
    max_wait = DEFAULT_MAX_WAIT
    if "--max" in args:
        try:
            max_wait = int(args[args.index("--max") + 1])
        except (IndexError, ValueError):
            print("gh_quota: --max needs a number of seconds", file=sys.stderr)
            return 2
    verdict = decide()
    if not verdict["held"]:
        return 0
    pause = verdict["reset"] - int(now()) + 1
    if pause > max_wait:
        print("{} (that is {}s away, over --max {}, not waiting)".format(verdict["line"], pause, max_wait), file=sys.stderr)
        return HELD_EXIT
    print("gh_quota: held, waiting {}s until {}".format(max(pause, 1), reset_text(verdict["reset"])), file=sys.stderr)
    subprocess.run([os.environ.get("GH_QUOTA_SLEEP", "sleep"), str(max(pause, 1))], check=False)
    again = decide(verdict["reset"] + 1 if "GH_QUOTA_NOW" in os.environ else None)
    if again["held"]:
        print(again["line"], file=sys.stderr)
        return HELD_EXIT
    return 0


def main(argv):
    commands = {"check": command_check, "status": command_status, "wait": command_wait}
    if not argv or argv[0] not in commands:
        print("usage: gh_quota.py check | status [--line] | wait [--max SECONDS]", file=sys.stderr)
        return 2
    return commands[argv[0]](argv[1:])


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
