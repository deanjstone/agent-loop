#!/usr/bin/env python3
"""Who spent the gh core quota, and did the floor fire (example_conf#1698).

    gh-quota-report.py [--hours N] [--log FILE] [--calls-log FILE] [--now ISO]

Reads the ledger tick-prep.py and ci-watch.py append to (<state>/gh-quota.log, default
~/.argus/loop-wake/gh-quota.log) and prints, for the last N hours (default 1):

  * how many samples, and the lowest quota seen;
  * the quota spent in the window by everyone (the rises in `used`, a reset counted from 0);
  * whose quota the passes spent (`auth`: app, loop-token or login; example_conf#1704), when the ledger says;
  * the loop's own gh calls the ledger recorded, by caller and by kind, the cached `gh api` reads (requests
    sent, and requests a 304 answered for free, example_conf#1726), and the remainder the ledger
    cannot attribute (workers, the owner chat, the hub, any gh run by hand);
  * every gh call by caller (worker, tick, owner, script) from the shim's own log, <state>/gh-calls.log
    (hooks/gh-caller.sh, example_conf#1700), with the quota each ran with and the commonest commands;
  * the floor: how many tick-prep passes were below it (and skipped their deferrable reads), whether the
    quota reached 0, and the last pass before that, which says whether the floor had a chance to fire.

A pass reads the quota first and spends after it, so a sample's calls fall between its own reading and the
next one: the last sample's calls are not set against the window's spend.
Times are Sydney times. The ledger is private (mode 600) and holds no token.
"""
import argparse
import json
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path
from zoneinfo import ZoneInfo

SYDNEY = ZoneInfo("Australia/Sydney")


def parse_time(text):
    value = datetime.fromisoformat(str(text).strip().replace("Z", "+00:00"))
    return value if value.tzinfo else value.replace(tzinfo=timezone.utc)


def local(value):
    return value.astimezone(SYDNEY).strftime("%H:%M %Z")


def read_samples(path, since, now):
    samples = []
    try:
        lines = Path(path).read_text().splitlines()
    except OSError:
        return samples
    for text in lines:
        try:
            entry = json.loads(text)
            at = parse_time(entry["at"])
        except (ValueError, KeyError, TypeError):
            continue
        if isinstance(entry, dict) and since <= at <= now:
            entry["_at"] = at
            samples.append(entry)
    samples.sort(key=lambda e: e["_at"])
    return samples


def spent(samples):
    """The rises in `used` between consecutive samples; a drop is a reset, so the new figure is all spent since."""
    total, last = 0, None
    for entry in samples:
        used = entry.get("used")
        if not isinstance(used, int):
            continue
        if last is not None:
            total += used - last if used >= last else used
        last = used
    return total


def report(samples, hours):
    out = []
    plural = "sample" if len(samples) == 1 else "samples"
    out.append("gh core quota, last {} h: {} {}".format(hours, len(samples), plural))
    if not samples:
        return ["gh core quota, last {} h: no samples in the ledger".format(hours)]
    read = [e for e in samples if isinstance(e.get("remaining"), int)]
    if read:
        low = min(read, key=lambda e: e["remaining"])
        out.append("lowest remaining: {} at {}".format(low["remaining"], local(low["_at"])))
    window_spent = spent(samples)
    out.append("spent in the window: {} (everyone, from the rises in `used`)".format(window_spent))

    counted = samples[:-1]
    by_caller, by_kind = {}, {}
    for entry in counted:
        by_caller[entry.get("caller", "?")] = by_caller.get(entry.get("caller", "?"), 0) + int(entry.get("gh_calls", 0))
        for kind, count in (entry.get("calls") or {}).items():
            by_kind[kind] = by_kind.get(kind, 0) + int(count)
    for caller, count in sorted(by_caller.items(), key=lambda item: -item[1]):
        out.append("  {}: {} gh calls".format(caller, count))
    for kind, count in sorted(by_kind.items(), key=lambda item: -item[1])[:8]:
        out.append("    {}: {}".format(kind, count))
    cached = {}
    for entry in samples:
        for status, count in (entry.get("http") or {}).items():
            cached[status] = cached.get(status, 0) + int(count)
    if cached:
        out.append("cached reads: {} sent, {} answered 304 (free)".format(
            sum(count for status, count in cached.items() if status != "304"), cached.get("304", 0)))
    by_auth = {}
    for entry in samples:
        by_auth[entry.get("auth") or "unrecorded"] = by_auth.get(entry.get("auth") or "unrecorded", 0) + 1
    if set(by_auth) != {"unrecorded"}:
        out.append("quota of: " + ", ".join("{} {} {}".format(name, count, "pass" if count == 1 else "passes")
                                           for name, count in sorted(by_auth.items(), key=lambda item: (item[0] == "unrecorded", item[0]))))
    out.append("not in the ledger: {} (workers, the owner chat, the hub, anything run by hand; the backlog reader's "
               "own calls are not counted either)".format(max(0, window_spent - sum(by_caller.values()))))

    passes = [e for e in samples if e.get("caller") == "tick-prep" and isinstance(e.get("remaining"), int)]
    fired = [e for e in passes if e.get("low")]
    out.append("floor fired: {} of {} passes".format(len(fired), len(passes)))
    zero = next((e for e in read if e["remaining"] == 0), None)
    if zero is not None:
        out.append("quota reached 0 at {}".format(local(zero["_at"])))
        before = [e for e in passes if e["_at"] < zero["_at"]]
        if before:
            prior = before[-1]
            if prior.get("low"):
                out.append("floor fired before 0: {} left at {}".format(prior["remaining"], local(prior["_at"])))
            else:
                gap = int((zero["_at"] - prior["_at"]).total_seconds() // 60)
                out.append("last pass before 0 saw {} left at {}, above the floor, and the next reading was {} min "
                           "later: the floor had no chance to fire".format(prior["remaining"], local(prior["_at"]), gap))
    return out


def read_calls(path, since, now):
    calls = []
    try:
        lines = Path(path).read_text().splitlines()
    except OSError:
        return None
    for text in lines:
        try:
            entry = json.loads(text)
            at = parse_time(entry["at"])
        except (ValueError, KeyError, TypeError):
            continue
        if isinstance(entry, dict) and since <= at <= now:
            calls.append(entry)
    return calls


def calls_report(calls, hours):
    """The shim's own count of gh invocations by caller. Invocations, not HTTP requests: --paginate and
    `gh run watch` send several each, and a conditional read that gets a 304 costs none."""
    if calls is None:
        return ["gh calls by caller: none recorded (hooks/gh-caller.sh is not on this host's PATH, or no gh ran)"]
    out = ["gh calls by caller, last {} h (hooks/gh-caller.sh; invocations, not HTTP requests):".format(hours)]
    if not calls:
        return ["gh calls by caller: none recorded in the last {} h".format(hours)]
    by_caller, by_auth, by_cmd = {}, {}, {}
    for entry in calls:
        caller = str(entry.get("caller") or "?")
        auth = str(entry.get("auth") or "?")
        by_caller[caller] = by_caller.get(caller, 0) + 1
        by_auth.setdefault(caller, {})
        by_auth[caller][auth] = by_auth[caller].get(auth, 0) + 1
        by_cmd.setdefault(caller, {})
        cmd = str(entry.get("cmd") or "?")
        by_cmd[caller][cmd] = by_cmd[caller].get(cmd, 0) + 1
    for caller, count in sorted(by_caller.items(), key=lambda item: (-item[1], item[0])):
        auths = ", ".join("{} {}".format(name, n) for name, n in sorted(by_auth[caller].items(), key=lambda item: (-item[1], item[0])))
        out.append("  {}: {} ({})".format(caller, count, auths))
        for cmd, n in sorted(by_cmd[caller].items(), key=lambda item: (-item[1], item[0]))[:3]:
            out.append("    {}: {}".format(cmd, n))
    return out


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--hours", type=float, default=1.0)
    parser.add_argument("--log", default=str(Path.home() / ".argus" / "loop-wake" / "gh-quota.log"))
    parser.add_argument("--calls-log", help="the shim's call log; default gh-calls.log beside --log")
    parser.add_argument("--now", help="ISO date-time; default the current time")
    args = parser.parse_args(argv)
    now = parse_time(args.now) if args.now else datetime.now(timezone.utc)
    samples = read_samples(args.log, now - timedelta(hours=args.hours), now)
    hours = "{:g}".format(args.hours)
    calls_path = args.calls_log or str(Path(args.log).with_name("gh-calls.log"))
    since = now - timedelta(hours=args.hours)
    print("\n".join(report(samples, hours) + calls_report(read_calls(calls_path, since, now), hours)))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
