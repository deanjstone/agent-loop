#!/usr/bin/env python3
"""Gate a wayfinder:research child's close on its adopt or adapt verdict (config#2602).

An adopt or adapt verdict is the owner's build decision, so it must sit in the owner's queue as
`needs:owner` with the recommended build as the question. Before the tick closes a research child, it
runs this gate on the child's issue. The gate exits 1 when the issue's latest verdict is adopt or adapt
and nothing has put it in the queue: no `needs:owner` label, and no `owner answered:` record newer than
that verdict. A pass verdict is never flagged, and nor is an issue without the wayfinder:research label
or without a verdict.

CLI:
  research-verdict-gate.py check <owner/repo#N>
      exit 0 and a line on stdout when the close may go ahead (no verdict, a pass, not a research issue,
      needs:owner on the issue, or an owner answer newer than the verdict); exit 1 and the line naming the
      verdict when it is flagged; exit 2 when the issue could not be read (reason on stderr); exit 64 on a
      usage error.

Reads only: `gh issue view <N> -R <repo> --json labels,comments`. gh is `RESEARCH_VERDICT_GH` (default `gh`).
"""

import json
import os
import re
import subprocess
import sys
from datetime import datetime

USAGE = "usage: research-verdict-gate.py check <owner/repo#N>"
ISSUE_REF = re.compile(r"^([\w.-]+/[\w.-]+)#(\d+)$")
VERDICT_LINE = re.compile(r"^\W{0,4}verdict:\s*(adopt|adapt|pass)\b", re.IGNORECASE | re.MULTILINE)
OWNER_RECORD = re.compile(r"^\s*owner answered:", re.IGNORECASE)
RESEARCH_LABEL = "wayfinder:research"
NEEDS_OWNER_LABEL = "needs:owner"
FLAGGED_VERDICTS = ("adopt", "adapt")
GH_TIMEOUT_SECONDS = 15
TRUSTED_AUTHORS_FILE = os.path.join(os.path.dirname(os.path.realpath(__file__)), "trusted-issue-authors.json")
EXIT_HOLDS = 0
EXIT_FLAGGED = 1
EXIT_UNREADABLE = 2
EXIT_USAGE = 64


class ReadError(Exception):
    """The issue could not be read from GitHub."""


def parse_time(value):
    """An ISO-8601 timestamp from gh (`...Z`) as an aware datetime."""
    return datetime.fromisoformat(value.replace("Z", "+00:00"))


def verdict_in(body):
    """The verdict named by the last `Verdict: adopt|adapt|pass` line that starts a line, lower-cased, or None."""
    found = VERDICT_LINE.findall(body or "")
    return found[-1].lower() if found else None


def first_line(body):
    return next((line for line in (body or "").splitlines() if line.strip()), "")


def trusted_logins(path=TRUSTED_AUTHORS_FILE):
    """The lower-cased logins in the trusted-authors file. Raises ReadError when the file cannot be read."""
    try:
        with open(path, encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, ValueError) as error:
        raise ReadError(f"cannot read trusted authors {path}: {error}")
    logins = data.get("trusted_authors") if isinstance(data, dict) else None
    if not isinstance(logins, list) or not all(isinstance(login, str) for login in logins):
        raise ReadError(f"{path} has no trusted_authors list of strings")
    return {login.lower() for login in logins}


def is_trusted(comment, logins):
    """True when the comment's author is a trusted login. A deleted author has no login and is not trusted."""
    author = (comment.get("author") or {}).get("login") if isinstance(comment.get("author"), dict) else None
    return isinstance(author, str) and author.lower() in logins


def latest_verdict(comments, logins):
    """(created time, verdict) of the newest trusted comment that carries a verdict line, or None.

    An untrusted commenter's verdict line is not read: anyone can post one on a public issue.
    """
    found = []
    for comment in comments:
        if not is_trusted(comment, logins):
            continue
        verdict = verdict_in(comment.get("body"))
        if verdict:
            found.append((parse_time(comment["createdAt"]), verdict))
    return max(found) if found else None


def owner_answered_after(comments, moment, logins):
    """True when a trusted `owner answered:` record was posted after `moment`."""
    return any(
        is_trusted(comment, logins)
        and OWNER_RECORD.search(first_line(comment.get("body")))
        and parse_time(comment["createdAt"]) > moment
        for comment in comments
    )


def fetch_issue(ref, number, repo):
    """The issue's labels and comments, read with gh. Raises ReadError on any failure."""
    gh_bin = os.environ.get("RESEARCH_VERDICT_GH", "gh")
    command = [gh_bin, "issue", "view", number, "-R", repo, "--json", "labels,comments"]
    try:
        result = subprocess.run(command, capture_output=True, text=True, timeout=GH_TIMEOUT_SECONDS, check=False)
    except (OSError, subprocess.TimeoutExpired) as error:
        raise ReadError(f"cannot read {ref}: {error}")
    if result.returncode != 0:
        raise ReadError(f"cannot read {ref}: {result.stderr.strip() or 'gh exited ' + str(result.returncode)}")
    try:
        return json.loads(result.stdout)
    except ValueError as error:
        raise ReadError(f"cannot read {ref}: gh did not return JSON ({error})")


def judge(ref, issue):
    """(exit code, line) for a research issue read from gh."""
    labels = {label.get("name") for label in issue.get("labels", [])}
    if RESEARCH_LABEL not in labels:
        return EXIT_HOLDS, f"{ref}: not a research issue (no {RESEARCH_LABEL}); nothing to gate"
    comments = issue.get("comments", [])
    logins = trusted_logins()
    latest = latest_verdict(comments, logins)
    if latest is None:
        return EXIT_HOLDS, f"{ref}: no verdict comment; nothing to gate"
    created, verdict = latest
    if verdict not in FLAGGED_VERDICTS:
        return EXIT_HOLDS, f"{ref}: latest verdict is {verdict}; not gated"
    if NEEDS_OWNER_LABEL in labels:
        return EXIT_HOLDS, f"{ref}: {verdict} verdict has {NEEDS_OWNER_LABEL}"
    if owner_answered_after(comments, created, logins):
        return EXIT_HOLDS, f"{ref}: {verdict} verdict was answered by the owner after it ({created.isoformat()})"
    return EXIT_FLAGGED, (
        f"research-verdict-gate: {ref} has an {verdict} verdict ({created.isoformat()}) with no "
        f"{NEEDS_OWNER_LABEL} and no owner answer after it. Add {NEEDS_OWNER_LABEL} with the recommended "
        "build as the question, then check again before closing the child."
    )


def main(argv):
    if len(argv) != 2 or argv[0] != "check":
        print(USAGE, file=sys.stderr)
        return EXIT_USAGE
    match = ISSUE_REF.match(argv[1])
    if not match:
        print(f"research-verdict-gate: not an issue reference: {argv[1]}", file=sys.stderr)
        print(USAGE, file=sys.stderr)
        return EXIT_USAGE
    repo, number = match.group(1), match.group(2)
    ref = argv[1]
    try:
        issue = fetch_issue(ref, number, repo)
        code, line = judge(ref, issue)
    except ReadError as error:
        print(f"research-verdict-gate: {error}", file=sys.stderr)
        return EXIT_UNREADABLE
    print(line)
    return code


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
