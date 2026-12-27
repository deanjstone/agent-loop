#!/usr/bin/env python3
"""The durable record of an owner's answer to a report item (example_conf#1635).

Each tick is a fresh session, so an `[owner-relay]` that changes no directives leaves nothing the next
tick can read: it rebuilt the same item from state and raised it again (23 Nov 2026: the budget
exemption the owner deferred came back in the next `[tick-report]`; 24 Nov 2026: a ruling the
owner had already made on example_conf#1672 was asked for again). The record is one issue comment whose
first line is

    owner answered: "<verbatim>", <time AEDT>; re-raise only if <condition>. [rung: <level>]

The trailing `[rung: <level>]` is present on a budget block and is the machine-checkable condition: the
record holds while the budget rung read now still equals it and its condition names the budget (config#2035:
a rung tag on an event-based condition does not hold). A record with no `[rung: ...]` carries a
free-text condition only the tick can judge, so nothing here drops its item.

A budget or gate report item has no issue of its own to hang the record on (example_conf#1794: the answer
"the gate answer" sat on the map issue and the next tick raised the block again). Its record also
carries a stable item id, `[item: budget:<rung>:<Sydney date of the week's reset>]`, which tick-read.sh
writes to <state>/budget-item. The record is found by searching issue comments for that id, so it works
from any host and any session, and the next week's reset gives a new id.

Library (imported by tick-report-guard.py): parse_record, latest_record, holds, derive_rung, headroom_points, week_elapsed_seconds,
budget_item_id, current_item, holding_item_record.
CLI:
  owner_answered.py format (--verbatim <text> | --paraphrase <text>) [--public] --at <time> --condition <text> [--rung <level>] [--item <id>]
      prints the comment text to post. --verbatim quotes the owner; --public refuses it (a public repo takes
      --paraphrase: public-private-filing, no verbatim owner quotes; acme-org/config#2412).
  owner_answered.py check --item <id>
      exit 0 and a line naming the record when a comment carrying `[item: <id>]` is found; exit 1 when
      there is none; exit 2 when the search or an issue could not be read. The id defaults to
      <state>/budget-item.
  owner_answered.py check <owner/repo#N> [--rung <level>]
      exit 0 and a line naming the record when the issue's latest `owner answered:` comment still
      holds (drop the item); exit 1 when there is none or it no longer holds; exit 2 when the issue
      could not be read. The rung defaults to <state>/budget-rung (OWNER_ANSWERED_STATE_DIR,
      default ~/.argus/loop-wake), which tick-read.sh writes.

gh is `OWNER_ANSWERED_GH` (default `gh`). `OWNER_ANSWERED_OWNERS` (default `deanjstone acme-org`) names the
owners an item search covers.
"""

import argparse
import json
import os
import re
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path
from zoneinfo import ZoneInfo

RECORD = re.compile(r"^\s*owner answered:\s*(.+?)\s*$", re.IGNORECASE)
RUNG_TAG = re.compile(r"\[rung:\s*([a-z_]+)\s*\]", re.IGNORECASE)
ITEM_TAG = re.compile(r"\[item:\s*([\w:.-]+)\s*\]", re.IGNORECASE)
CONDITION_PREFIX = re.compile(r"re-raise only if\s+(.+)$", re.IGNORECASE)
BUDGET_CONDITION = re.compile(
    r"\bbudget\b|\brung\b|\bgate_only\b|\bno_new_slots\b|\bno_opus\b|\blift_budget_rung\b", re.IGNORECASE
)
ISSUE_REF = re.compile(r"^([\w.-]+/[\w.-]+)#(\d+)$")
GH_TIMEOUT_SECONDS = 15
MAX_ITEM_SEARCH_HITS = 5
DEFAULT_SEARCH_OWNERS = "deanjstone acme-org"
OWNER_ZONE = ZoneInfo("Australia/Sydney")

# The headroom edges of the budget ladder (argus/247): used% since the reset minus elapsed% of the week, in
# points, from hour 0. A rung engages strictly over its line. loop-state's rung adds hysteresis (a rung
# releases 2 points under its line), which a read of the headroom alone cannot see.
LADDER = ((15, "gate_only"), (10, "no_new_slots"), (5, "no_opus"))
DEFAULT_RESERVE = 10
WEEK_SECONDS = 7 * 24 * 3600


def parse_record(body):
    """The record in a comment body: {"line", "rung"}, or None when its first line is not one."""
    if not isinstance(body, str):
        return None
    first = body.strip().split("\n", 1)[0]
    match = RECORD.match(first)
    if not match:
        return None
    tag = RUNG_TAG.search(first)
    item = ITEM_TAG.search(first)
    return {"line": match.group(1), "rung": tag.group(1).lower() if tag else None, "item": item.group(1) if item else None}


def latest_record(comments):
    """The newest comment that is a record, as (record, comment), or None. `comments` is oldest first."""
    for comment in reversed(comments or []):
        record = parse_record(comment.get("body")) if isinstance(comment, dict) else None
        if record:
            return record, comment
    return None


def budget_condition(line):
    """True when the record's free-text condition is about the budget ladder (config#2035).

    The charter puts `--rung` on budget blocks only. A rung tag on a record whose condition is event-based
    (a check result, a reply) must not hold the item: nothing machine-checks that condition, so the tick
    judges it and the item is raised again once the event fires.
    """
    text = ITEM_TAG.sub("", RUNG_TAG.sub("", line))
    condition = CONDITION_PREFIX.search(text)
    return bool(BUDGET_CONDITION.search(condition.group(1) if condition else text))


def holds(record, rung):
    """True while the record's rung still equals the rung read now and its condition is about the budget."""
    if not (record and rung and record["rung"] and record["rung"] == rung.strip().lower()):
        return False
    return budget_condition(record["line"])


def week_elapsed_seconds(resets_at, now):
    """Seconds since the week began (the 7 days ending at `resets_at`), or None when `resets_at` is not a readable time."""
    if not isinstance(resets_at, str) or not resets_at:
        return None
    try:
        resets = datetime.fromisoformat(resets_at.replace("Z", "+00:00"))
    except ValueError:
        return None
    if resets.tzinfo is None:
        resets = resets.replace(tzinfo=timezone.utc)
    return (now - resets).total_seconds() + WEEK_SECONDS


def headroom_points(weekly_used, elapsed_seconds):
    """The week's headroom in points: used% since the reset minus elapsed% of the week, or None when either is unknown.

    The elapsed hours are clamped to [0, the week], as loop-state clamps them (argus/247).
    """
    if not isinstance(weekly_used, (int, float)) or isinstance(weekly_used, bool):
        return None
    if not isinstance(elapsed_seconds, (int, float)) or isinstance(elapsed_seconds, bool):
        return None
    elapsed_share = min(WEEK_SECONDS, max(0, elapsed_seconds)) / WEEK_SECONDS * 100
    return weekly_used - elapsed_share


def derive_rung(weekly_used, reserve, elapsed_seconds=None):
    """The budget rung the week's headroom puts the loop on, or None when the weekly used % is unknown.

    The spent allowance (used at 100 - reserve) gives `gate_only` whatever the headroom. Otherwise the headroom
    against LADDER gives the rung, from hour 0: no first-day exemption (argus/247). An unknown `elapsed_seconds`
    leaves the headroom unread, so the rung is `normal` unless the allowance is spent.
    """
    if not isinstance(weekly_used, (int, float)) or isinstance(weekly_used, bool):
        return None
    spent_at = 100 - (reserve if isinstance(reserve, (int, float)) and not isinstance(reserve, bool) else DEFAULT_RESERVE)
    if weekly_used >= spent_at:
        return "gate_only"
    headroom = headroom_points(weekly_used, elapsed_seconds)
    if headroom is None:
        return "normal"
    for edge, name in LADDER:
        if headroom > edge:
            return name
    return "normal"


def budget_item_id(rung, resets_at):
    """The stable id of a budget report item, `budget:<rung>:<Sydney date of the week's reset>`, or None.

    The reset's Sydney date, not its instant, so a few minutes of drift in the reading keep the id, and the
    next week's reset gives a new one (the answer stops holding when the week resets).
    """
    if not isinstance(rung, str) or not rung.strip() or not isinstance(resets_at, str) or not resets_at:
        return None
    try:
        resets = datetime.fromisoformat(resets_at.replace("Z", "+00:00"))
    except ValueError:
        return None
    if resets.tzinfo is None:
        resets = resets.replace(tzinfo=timezone.utc)
    return f"budget:{rung.strip().lower()}:{resets.astimezone(OWNER_ZONE).date().isoformat()}"


def format_record(owner_words, at, condition, rung=None, item=None, paraphrased=False):
    quoted = owner_words if paraphrased else f'"{owner_words}"'
    text = f"owner answered: {quoted}, {at}; re-raise only if {condition}."
    if rung:
        text += f" [rung: {rung}]"
    if item:
        text += f" [item: {item}]"
    return text


def state_dir():
    return os.environ.get("OWNER_ANSWERED_STATE_DIR") or os.environ.get("TICK_GUARD_STATE_DIR") or str(
        Path.home() / ".argus" / "loop-wake"
    )


def current_rung():
    """The rung tick-read.sh last wrote, or None when there is none."""
    try:
        return (Path(state_dir()) / "budget-rung").read_text(encoding="utf-8").strip() or None
    except OSError:
        return None


def current_item():
    """The budget item id tick-read.sh last wrote, or None when there is none."""
    try:
        return (Path(state_dir()) / "budget-item").read_text(encoding="utf-8").strip() or None
    except OSError:
        return None


def run_gh(arguments):
    command = [os.environ.get("OWNER_ANSWERED_GH") or "gh", *arguments]
    result = subprocess.run(command, capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=GH_TIMEOUT_SECONDS, check=False)
    if result.returncode != 0:
        raise ValueError(f"gh exited {result.returncode}: {result.stderr.strip()[:200]}")
    return result.stdout


TRUSTED_AUTHORS_FILE = os.path.join(os.path.dirname(os.path.realpath(__file__)), "trusted-issue-authors.json")


def trusted_logins(path=TRUSTED_AUTHORS_FILE):
    """The lower-cased logins in the trusted-authors file. Raises ValueError or OSError when it is unreadable."""
    with open(path, encoding="utf-8") as handle:
        data = json.load(handle)
    logins = data.get("trusted_authors") if isinstance(data, dict) else None
    if not isinstance(logins, list) or not all(isinstance(login, str) for login in logins):
        raise ValueError(f"{path} has no trusted_authors list of strings")
    return {login.lower() for login in logins}


def is_trusted(comment, logins):
    """True when the comment's author is a trusted login. A deleted author has no login and is not trusted."""
    author = comment.get("author") if isinstance(comment, dict) else None
    login = author.get("login") if isinstance(author, dict) else None
    return isinstance(login, str) and login.lower() in logins


def issue_comments(repo, number):
    """The issue's comments by trusted authors, oldest first. A record posted by anyone else is not read, so a
    forged `owner answered:` line cannot drop an item (audit, agent-loop). Raises OSError, ValueError or
    subprocess errors when unreadable."""
    comments = json.loads(run_gh(["issue", "view", str(number), "-R", repo, "--json", "comments"])).get("comments")
    if not isinstance(comments, list):
        raise ValueError("no comments list")
    logins = trusted_logins()
    return [comment for comment in comments if is_trusted(comment, logins)]


def holding_record(repo, number, rung):
    """The (record, comment) that drops this issue's report item now, or None. Unreadable issues raise."""
    found = latest_record(issue_comments(repo, number))
    if found and holds(found[0], rung):
        return found
    return None


def search_terms(item):
    """The bare words of an item id. gh rejects a quoted phrase holding a colon (5 Dec 2026), so the words go
    unquoted and AND together; holding_item_record then matches the exact id on each hit."""
    return re.findall(r"[A-Za-z0-9_-]+", item)


def item_hits(item):
    """The (repo, number) of the issues whose comments mention the item id, newest first. Raises when the search fails."""
    hits = []
    for owner in (os.environ.get("OWNER_ANSWERED_OWNERS") or DEFAULT_SEARCH_OWNERS).split():
        found = json.loads(run_gh(["search", "issues", "--owner", owner, "--match", "comments", "--sort", "updated",
                                   "--limit", str(MAX_ITEM_SEARCH_HITS), "--json", "number,repository", "--", *search_terms(item)]))
        if not isinstance(found, list):
            raise ValueError("no search result list")
        for entry in found:
            repo = (entry.get("repository") or {}).get("nameWithOwner") if isinstance(entry, dict) else None
            if repo and isinstance(entry.get("number"), int):
                hits.append((repo, entry["number"]))
    return hits


def holding_item_record(item):
    """The (record, comment) whose `[item: <id>]` matches, or None. Search or issue failures raise."""
    for repo, number in item_hits(item)[: MAX_ITEM_SEARCH_HITS * 2]:
        for comment in reversed(issue_comments(repo, number)):
            record = parse_record(comment.get("body")) if isinstance(comment, dict) else None
            if record and record["item"] and record["item"].lower() == item.lower():
                return record, comment
    return None


def main(argv):
    parser = argparse.ArgumentParser(prog="owner_answered.py")
    sub = parser.add_subparsers(dest="command", required=True)
    fmt = sub.add_parser("format")
    source = fmt.add_mutually_exclusive_group(required=True)
    source.add_argument("--verbatim")
    source.add_argument("--paraphrase")
    fmt.add_argument("--public", action="store_true")
    fmt.add_argument("--at", required=True)
    fmt.add_argument("--condition", required=True)
    fmt.add_argument("--rung")
    fmt.add_argument("--item")
    chk = sub.add_parser("check")
    chk.add_argument("issue", nargs="?")
    chk.add_argument("--rung")
    chk.add_argument("--item")
    args = parser.parse_args(argv)

    if args.command == "format":
        if args.public and args.verbatim is not None:
            print("owner_answered: a public repo takes --paraphrase, not a verbatim owner quote (public-private-filing)", file=sys.stderr)
            return 2
        paraphrased = args.paraphrase is not None
        owner_words = args.paraphrase if paraphrased else args.verbatim
        print(format_record(owner_words, args.at, args.condition, args.rung, args.item, paraphrased))
        return 0

    if args.item or not args.issue:
        item = args.item or current_item()
        if not item:
            print("owner_answered: no item id (pass --item, or tick-read.sh writes <state>/budget-item)", file=sys.stderr)
            return 2
        try:
            found = holding_item_record(item)
        except (OSError, ValueError, subprocess.SubprocessError) as error:
            print(f"owner_answered: could not search for {item} ({error})", file=sys.stderr)
            return 2
        if not found:
            return 1
        record, comment = found
        print(f"drop: owner answered {record['line']} ({comment.get('url', 'no url')}); item still {item}")
        return 0

    match = ISSUE_REF.match(args.issue)
    if not match:
        print(f"owner_answered: {args.issue!r} is not owner/repo#N", file=sys.stderr)
        return 2
    rung = args.rung or current_rung()
    try:
        found = holding_record(match.group(1), int(match.group(2)), rung)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        print(f"owner_answered: could not read {args.issue} ({error})", file=sys.stderr)
        return 2
    if not found:
        return 1
    record, comment = found
    print(f"drop: owner answered {record['line']} ({comment.get('url', 'no url')}); rung still {rung}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
