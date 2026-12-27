#!/usr/bin/env python3
"""Decide which SHA of a deploy range gets its promotion flag (config#2641).

  promo_range.py decide < range.json

range.json:
  commits: oldest first; each {sha, ci, summary, date (ISO), files (list, or null when unreadable),
           tickets: ["owner/repo#N", ...]}
           ci is the commit's own push-run verdict: "green" only when every push run on it passed
           (or an owner waiver covers it); "red", "pending" or "none" otherwise, and any other
           value counts as not green.
  tickets: {"owner/repo#N": {closed_completed: bool, verified_at: ISO or null}}
           verified_at is the newest comment starting with `Verified:` (not `Verified: pending`).
  failures: optional [{sha, kind: "substantive" | "paperwork"}]

A ticket is verified when it is closed as completed, has a Verified comment, and that comment is
newer than the date of every range commit that references it. A commit is verified when it has
at least one ticket and all of them are verified. A commit with unreadable files, or with
risky files (promo-risky-paths.txt), is risky.

The flag SHA is the newest commit at or below the first risky-unverified commit whose own CI is
green. A commit that is not green is never flagged, even when it is the head.

Output (stdout, JSON):
  sha: the SHA to flag, or null
  held: null, "risky-unverified" when a risky commit is unverified and no commit below it can be
        flagged, or "no-green-commit" when no commit up to the cut-off is green
  held_sha, held_tickets: with risky-unverified, the held commit and the tickets it names (none
        when neither its message nor its pull request names one)
  unverified: [{issue, sha}] for every commit up to the flag SHA that is not verified
  risky_kinds: sorted kinds present up to the flag SHA
  withdraw: true when a substantive failure sits on a commit up to the flag SHA

Exit 0 on a decision, 2 on a usage or input error.
"""

import json
import os
import sys
from datetime import datetime

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from promo_risky import classify, load_rules, RULES_FILE  # noqa: E402


def parse_time(text):
    return datetime.fromisoformat(text.replace("Z", "+00:00"))


def commit_risk(commit, rules):
    files = commit.get("files")
    if files is None:
        return {"unreadable"}
    kinds = set()
    for path in files:
        kind = classify(path, rules)
        if kind:
            kinds.add(kind)
    return kinds


def ticket_verified(ticket_state, latest_commit_date):
    if not ticket_state or not ticket_state.get("closed_completed"):
        return False
    verified_at = ticket_state.get("verified_at")
    if not verified_at:
        return False
    return parse_time(verified_at) > latest_commit_date


def decide(data):
    commits = data["commits"]
    tickets = data.get("tickets", {})
    failures = data.get("failures", [])
    rules = load_rules(RULES_FILE)

    latest_date = {}
    for commit in commits:
        for ticket in commit.get("tickets", []):
            when = parse_time(commit["date"])
            if ticket not in latest_date or when > latest_date[ticket]:
                latest_date[ticket] = when

    def verified_commit(commit):
        refs = commit.get("tickets", [])
        if not refs:
            return False
        return all(
            ticket_verified(tickets.get(ref), latest_date[ref]) for ref in refs
        )

    hold_index = None
    for index, commit in enumerate(commits):
        kinds = commit_risk(commit, rules)
        if "unreadable" in kinds or (kinds and not verified_commit(commit)):
            hold_index = index
            break

    end = (hold_index - 1) if hold_index is not None else len(commits) - 1
    if end < 0:
        return {
            "sha": None,
            "held": "risky-unverified",
            "held_sha": commits[hold_index]["sha"],
            "held_tickets": commits[hold_index].get("tickets", []),
            "unverified": [],
            "risky_kinds": sorted(commit_risk(commits[hold_index], rules)),
            "withdraw": False,
        }

    flag_index = next(
        (index for index in range(end, -1, -1) if commits[index].get("ci") == "green"),
        None,
    )
    if flag_index is None:
        kinds_up_to_cut = set()
        for commit in commits[: end + 1]:
            kinds_up_to_cut |= commit_risk(commit, rules)
        return {
            "sha": None,
            "held": "no-green-commit",
            "unverified": [],
            "risky_kinds": sorted(kinds_up_to_cut),
            "withdraw": False,
        }

    in_range = commits[: flag_index + 1]
    unverified = []
    kinds = set()
    for commit in in_range:
        kinds |= commit_risk(commit, rules)
        refs = commit.get("tickets", [])
        if not refs:
            unverified.append({"issue": None, "sha": commit["sha"]})
        for ref in refs:
            if not ticket_verified(tickets.get(ref), latest_date[ref]):
                unverified.append({"issue": ref, "sha": commit["sha"]})

    in_range_shas = {commit["sha"] for commit in in_range}
    withdraw = any(
        failure.get("kind") == "substantive" and failure.get("sha") in in_range_shas
        for failure in failures
    )
    return {
        "sha": commits[flag_index]["sha"],
        "held": None,
        "unverified": unverified,
        "risky_kinds": sorted(kinds),
        "withdraw": withdraw,
    }


def main(argv):
    if len(argv) != 2 or argv[1] != "decide":
        print("usage: promo_range.py decide < range.json", file=sys.stderr)
        return 2
    try:
        data = json.load(sys.stdin)
        result = decide(data)
    except (ValueError, KeyError, TypeError) as error:
        print(f"promo_range: bad input: {error}", file=sys.stderr)
        return 2
    print(json.dumps(result, sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
