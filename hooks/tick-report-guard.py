#!/usr/bin/env python3
"""Guard tick reports and acknowledgements sent to the registered owner chat.

PreToolUse hook on mcp__t3-code__t3_thread_send. Reads the hook's JSON on stdin; exit 2 with
the reason on stderr denies the call. Its PostToolUse pass (same tool, `tool_response` present)
records the report's items as sent only when the send succeeded, so a failed send (thread_not_sendable)
is retried rather than denied as already sent (config#2533). It acts only when the session is the tick (its T3
thread is the direction lease holder, example_conf#1812, or its cwd is in ~/aquila/opsmgr) and
tool_input.message starts with `[tick-report]` or `[tick-ack]`; anything else is allowed
silently. Both messages must go to the registered owner chat. A `[tick-ack]` is allowed after
that check. A `[tick-report]` is also denied when:

  (a) tool_input.threadId is not the registered owner chat: the trimmed contents of
      <state>/owner.thread (state: TICK_GUARD_STATE_DIR, default ~/.argus/loop-wake).
      A missing or empty file denies too: the tick records it in errors and sends nothing.
  (b) any item line (the non-empty lines after the first, and any item text on the header line
      after its label: `[tick-report] 12:00 <item>`, example_conf#1748) is an ack, a no-op, a
      flag replace or recommends no action, or there is no item line at all. The reason names the offending
      lines, so the tick resends with only the actionable ones. A line starting `CRITICAL:` is
      always actionable; a line containing `refused` is actionable unless it recommends no
      action.
  (c) it is the owner's quiet hours (Sydney 22:00-05:00; TICK_GUARD_QUIET_HOURS=HH:MM-HH:MM,
      clock TICK_GUARD_NOW as epoch seconds) and the report has no line starting `CRITICAL:`
      and is not the morning digest (a first line starting `[tick-report] digest`).

  (d) an item line's first issue link (https://github.com/<owner>/<repo>/issues/<N>) names an issue
      whose latest `owner answered:` comment (hooks/owner_answered.py, example_conf#1635) carries a
      `[rung: <level>]` equal to the budget rung now (<state>/budget-rung, written by tick-read.sh).
      The owner already answered that item and nothing has changed, so it is not raised again. With
      no rung, no tag or an unreadable issue (gh is OWNER_ANSWERED_GH, default gh) the line passes.
      A budget or gate line has no issue of its own (example_conf#1794), so it is matched by item id
      instead: while <state>/budget-item (`budget:<rung>:<reset date>`, written by tick-read.sh) is
      carried by an `owner answered: ... [item: <id>]` comment found by search, the line is denied
      whether or not it starts `CRITICAL:`. The weekly reset or a rung change gives a new id.

  (e) it is a digest (a first line starting `[tick-report] digest`) with no line starting `CRITICAL:`
      and it is not the morning one (example_conf#1789): the digest goes only from the quiet
      hours' end for DIGEST_WINDOW_HOURS (default 6; TICK_GUARD_DIGEST_WINDOW_HOURS), and not
      again once <state>/digest.last holds today's Sydney date. A exhosta standby that took over
      at 17:48 AEDT had no digest.last for the day and sent a digest of status lines.
  (f) an item line's first issue was already sent to the owner chat and that issue has not changed
      since (its updatedAt equals the one recorded in <state>/reported.json when it was sent). Every
      allowed report records its item issues there. A digest is exempt: the morning digest may repeat
      an item. An issue that cannot be read is allowed (example_conf/1906).
  (g) an item line recommends Approve (`recommend: approve`) on a SHA that <state>/flags-blocked.json
      lists: tick-prep writes it for each open promotion flag whose checks are red, and the hub will not
      promote that card (example_conf/2010). The line must say the card is blocked and name the fix.
  (h) an item line is already in this tick run's sent list (<state>/reported-run.json, keyed to the
      epoch in <state>/tick-running, written by tick-read.sh at the tick's start and cleared by --end;
      config#2589), even when its issue changed since. The tick sends each item right after it arises,
      one item per report; an item with no issue or ticket link is keyed by its text. With no
      tick-running marker this check does not apply.
  (i) a promotion card line's short SHA is already in the owner chat's sent record (config#2701): a repeat
      under another issue or wording is denied. A CRITICAL:, replaced or withdrawn card line is never keyed.

A report whose first line starts with one of ANY_HOUR_PREFIXES (the self-handover's
`registered:` confirmation and a give's `safe to shut down` / `NOT safe to shut down`, which the
owner needs at once, example_conf#1637) skips (b) and (c); (a) still applies.

Unlike the other PreToolUse guards, an internal error allows (exit 0, with a note on stderr):
this shapes the tick's reporting and must never stop it on a bug. A hook that cannot start or
hangs still blocks through its settings entry's onFailure, like every guard (example_conf#1549).
"""

import json
import os
import re
import subprocess
import sys
import time
from datetime import datetime
from pathlib import Path
from zoneinfo import ZoneInfo

sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import owner_answered  # noqa: E402

TOOL = "mcp__t3-code__t3_thread_send"
PREFIX = "[tick-report]"
ACK_PREFIX = "[tick-ack]"
DIGEST_PREFIX = "[tick-report] digest"
ANY_HOUR_PREFIXES = (
    "[tick-report] registered:",
    "[tick-report] safe to shut down",
    "[tick-report] NOT safe to shut down",
)
TICK_WORKSPACE = ("aquila", "opsmgr")
OWNER_ZONE = ZoneInfo("Australia/Sydney")
DEFAULT_QUIET_HOURS = "22:00-05:00"
DEFAULT_DIGEST_WINDOW_HOURS = 6

NON_ACTIONABLE = [
    re.compile(r"directives v\d+ (written|applied|set)", re.IGNORECASE),
    re.compile(r"nothing (for you|to action|needs your)", re.IGNORECASE),
    re.compile(r"no action (needed|required)", re.IGNORECASE),
    re.compile(r"flag replaced", re.IGNORECASE),
    re.compile(r"replaces? [0-9a-f]{7}", re.IGNORECASE),
]
RECOMMENDS_NOTHING = re.compile(r"recommend(ed|s)?:?\s+(no action|nothing)\b", re.IGNORECASE)
APPROVE_RECOMMENDED = re.compile(r"recommend(ed|s)?:?\s+approve\b", re.IGNORECASE)
SHORT_SHA = re.compile(r"\b[0-9a-f]{7,40}\b", re.IGNORECASE)
BLOCKED_FILE = "flags-blocked.json"
# Status notes the owner has on the status card or in the briefing (example_conf#1789).
NON_ACTIONABLE.extend([
    re.compile(r"expected,? not degraded", re.IGNORECASE),
    re.compile(r"open needs:owner \(\d+\)", re.IGNORECASE),
    re.compile(r"\bunchanged\W*$", re.IGNORECASE),
    re.compile(r"filed in (today's|the day's|the) briefing", re.IGNORECASE),
])
HEADER_LABEL = re.compile(
    r"(?:\s|[.:,;\u2013\u2014-]|digest\b|\d{1,2}:\d{2}(?:\s*AE[SD]T)?|\d+\s+items?\b)*",
    re.IGNORECASE,
)
ARROW_SHA = re.compile(r"→ [0-9a-f]{7}", re.IGNORECASE)
ISSUE_LINK = re.compile(r"https://github\.com/([\w.-]+/[\w.-]+)/issues/(\d+)")
TICKET_LINK = re.compile(r"\b(ticket:[a-z0-9][a-z0-9-]*)\b")
CARD_LINE = re.compile(r"promotion cards?\b|\bcard (flagged|open)\b|/promotions/", re.IGNORECASE)
PROMOTION_LINK = re.compile(r"/promotions/[\w.-]+/([\w.-]+)", re.IGNORECASE)
REPO_BEFORE_SHA = re.compile(r"\b([a-z][\w.-]*)[\s\[(]+([0-9a-f]{7,40})\b", re.IGNORECASE)
CARD_EXEMPT = re.compile(r"replac|withdr", re.IGNORECASE)
MAX_ISSUE_LOOKUPS = 8
REPORTED_FILE = "reported.json"
RUN_FILE = "tick-running"
RUN_REPORTED_FILE = "reported-run.json"
BUDGET_LINE = re.compile(
    r"\bgate_only\b|\bno_new_slots\b|\bno_opus\b|\bbudget (gate|rung|ladder|block)\b|\blift_budget_rung\b|\bweekly budget\b",
    re.IGNORECASE,
)
QUIET_RANGE = re.compile(r"^(\d{1,2}):(\d{2})-(\d{1,2}):(\d{2})$")


def deny(reason):
    print(f"Blocked by tick-report-guard: {reason}", file=sys.stderr)
    return 2


def in_tick_workspace(directory):
    if not directory:
        return False
    root = Path(os.path.realpath(Path.home().joinpath(*TICK_WORKSPACE)))
    candidate = Path(os.path.realpath(os.path.expanduser(str(directory))))
    return candidate == root or root in candidate.parents


def state_dir():
    return os.environ.get("TICK_GUARD_STATE_DIR") or str(Path.home() / ".argus" / "loop-wake")


def owner_thread():
    try:
        return (Path(state_dir()) / "owner.thread").read_text(encoding="utf-8").strip()
    except FileNotFoundError:
        return ""


def is_tick_thread():
    """The session is the tick when its T3 thread is the direction lease holder (example_conf#1812)."""
    thread = os.environ.get("T3CODE_THREAD_ID", "").strip()
    if not thread:
        return False
    try:
        return thread == (Path(state_dir()) / "direction.thread").read_text(encoding="utf-8").strip()
    except FileNotFoundError:
        return False


def is_actionable(line):
    if line.startswith("CRITICAL:"):
        return True
    if RECOMMENDS_NOTHING.search(line):
        return False
    if "refused" in line.lower():
        return True
    if any(pattern.search(line) for pattern in NON_ACTIONABLE):
        return False
    if ARROW_SHA.search(line) and "replac" in line.lower():
        return False
    return True


def blocked_flags():
    """The open promotion flags whose checks are red (tick-prep writes flags-blocked.json, config#2010). An
    unreadable or missing file blocks nothing."""
    try:
        text = (Path(state_dir()) / BLOCKED_FILE).read_text(encoding="utf-8")
        entries = json.loads(text)
    except (OSError, ValueError):
        return []
    if not isinstance(entries, list):
        return []
    return [e for e in entries if isinstance(e, dict) and isinstance(e.get("sha"), str) and isinstance(e.get("short_sha"), str)]


def blocked_approvals(items, blocked):
    """(item, entry) for each item that recommends Approve on a SHA the hub will not promote (config#2010)."""
    found = []
    for item in items:
        if not APPROVE_RECOMMENDED.search(item):
            continue
        shas = [token.lower() for token in SHORT_SHA.findall(item)]
        for entry in blocked:
            if any(entry["sha"].lower().startswith(sha) for sha in shas if len(sha) >= 7):
                found.append((item.strip(), entry))
                break
    return found


def blocked_denial(found):
    listed = "".join(
        f"\n  - {item} (blocked: {', '.join(entry.get('checks') or []) or 'checks red'}"
        f"; fix {entry.get('issue') or 'the failing check'})"
        for item, entry in found
    )
    return (
        "a promotion card the hub blocks cannot be recommended for Approve: CI is red on that SHA, so the hub "
        "refuses it until the check is fixed on main (config#2010). Say the card is blocked and name the fix, "
        "never `Recommend: Approve`. Resend with that wording:" + listed
    )


def header_item(header):
    """Item text on the header line, after `[tick-report]` and its label (time, count, digest); '' if none."""
    rest = header[len(PREFIX):]
    return rest[HEADER_LABEL.match(rest).end():].strip()


def answered_items(lines):
    """The item lines whose issue the owner already answered with the rung unchanged, as 'line (record)' texts."""
    rung = owner_answered.current_rung()
    if not rung:
        return []
    found, lookups = [], 0
    for line in lines:
        match = ISSUE_LINK.search(line)
        if not match or lookups >= MAX_ISSUE_LOOKUPS:
            continue
        lookups += 1
        try:
            hit = owner_answered.holding_record(match.group(1), int(match.group(2)), rung)
        except (OSError, ValueError, subprocess.SubprocessError) as error:
            print(f"tick-report-guard: could not read {match.group(1)}#{match.group(2)} ({error}); allowing its line", file=sys.stderr)
            continue
        if hit:
            found.append(f"{line.strip()} (owner answered {hit[0]['line']}; rung still {rung}; {hit[1].get('url', 'no url')})")
    return found


def answered_budget_items(lines):
    """The budget lines whose item id the owner already answered (example_conf#1794), as 'line (record)' texts."""
    budget_lines = [line for line in lines if BUDGET_LINE.search(line)]
    item = owner_answered.current_item()
    if not budget_lines or not item:
        return []
    try:
        hit = owner_answered.holding_item_record(item)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        print(f"tick-report-guard: could not search for {item} ({error}); allowing its lines", file=sys.stderr)
        return []
    if not hit:
        return []
    return [f"{line.strip()} (owner answered {hit[0]['line']}; item still {item}; {hit[1].get('url', 'no url')})" for line in budget_lines]


def minutes(hours, mins):
    hours, mins = int(hours), int(mins)
    if hours > 23 or mins > 59:
        raise ValueError(f"bad time {hours}:{mins:02d}")
    return hours * 60 + mins


def quiet_range():
    spec = os.environ.get("TICK_GUARD_QUIET_HOURS") or DEFAULT_QUIET_HOURS
    match = QUIET_RANGE.match(spec.strip())
    if not match:
        raise ValueError(f"TICK_GUARD_QUIET_HOURS={spec!r} is not HH:MM-HH:MM")
    return minutes(match.group(1), match.group(2)), minutes(match.group(3), match.group(4))


def owner_now():
    now_env = os.environ.get("TICK_GUARD_NOW")
    epoch = float(now_env) if now_env else time.time()
    return datetime.fromtimestamp(epoch, OWNER_ZONE)


def in_quiet_hours():
    start, end = quiet_range()
    local = owner_now()
    now = local.hour * 60 + local.minute
    if start <= end:
        return start <= now < end
    return now >= start or now < end


def digest_denial():
    """Why a digest is not the morning one now (example_conf#1789), or '' when it is."""
    _, end = quiet_range()
    window = float(os.environ.get("TICK_GUARD_DIGEST_WINDOW_HOURS") or DEFAULT_DIGEST_WINDOW_HOURS)
    local = owner_now()
    since_end = local.hour * 60 + local.minute - end
    if not 0 <= since_end < window * 60:
        return (
            "a digest is the morning digest only: it goes from the quiet hours' end for "
            f"{window:g} hours, and this is not that window. Send only the decision items "
            "as an ordinary report, or a line starting `CRITICAL:` if it is critical, and "
            "keep status lines (a failover, a queue count, a briefing pointer) in your own turn text."
        )
    state = os.environ.get("TICK_GUARD_STATE_DIR") or str(Path.home() / ".argus" / "loop-wake")
    try:
        last = (Path(state) / "digest.last").read_text(encoding="utf-8").strip()
    except FileNotFoundError:
        last = ""
    if last == local.date().isoformat():
        return f"the morning digest was already sent for {last} (digest.last): send no second one."
    return ""


def reported_path():
    return Path(state_dir()) / REPORTED_FILE


def load_reported():
    """What was sent to the owner chat: 'owner/repo#N' -> {fingerprint, at} (example_conf/1906)."""
    try:
        data = json.loads(reported_path().read_text(encoding="utf-8"))
    except FileNotFoundError:
        return {}
    except (OSError, json.JSONDecodeError) as error:
        print(f"tick-report-guard: could not read {REPORTED_FILE} ({error}); treating it as empty", file=sys.stderr)
        return {}
    return data if isinstance(data, dict) else {}


def save_reported(reported):
    path = reported_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_suffix(".json.tmp")
    temporary.write_text(json.dumps(reported, indent=1, sort_keys=True), encoding="utf-8")
    temporary.replace(path)


def issue_fingerprint(repo, number):
    """The issue's updatedAt, which moves on any comment, label or edit. Raises when unreadable."""
    updated = json.loads(owner_answered.run_gh(["issue", "view", str(number), "-R", repo, "--json", "updatedAt"])).get("updatedAt")
    if not isinstance(updated, str) or not updated:
        raise ValueError("no updatedAt")
    return updated


def ticket_fingerprint(key):
    """The store ticket's content sha256, which moves on any comment or edit. Raises when unreadable."""
    import ticket_store
    return ticket_store.read_ticket(key)["fingerprint"]


def item_issues(lines):
    """Each item line's first issue or store-only ticket as (key 'owner/repo#N' or 'ticket:<id>', line), at most MAX_ISSUE_LOOKUPS."""
    found = []
    for line in lines:
        if len(found) >= MAX_ISSUE_LOOKUPS:
            break
        match = ISSUE_LINK.search(line)
        if match:
            found.append((f"{match.group(1)}#{match.group(2)}", line))
            continue
        tmatch = TICKET_LINK.search(line)
        if tmatch:
            found.append((tmatch.group(1), line))
    return found


def card_keys(line):
    """'card:<repo>:<short sha>' for each SHA on a promotion card line (config#2701), else []. The repo comes from
    the word before the SHA (`exhosta 907d0a1`, `[exhosta 907d0a1]`) or from a /promotions/<owner>/<repo> link on
    the line; with neither, the key is 'card:<short sha>'. A CRITICAL:, replaced or withdrawn card line is never
    a repeat, so it is not keyed."""
    text = line.strip()
    if text.startswith("CRITICAL:") or not CARD_LINE.search(text) or CARD_EXEMPT.search(text):
        return []
    repo_by_sha = {sha.lower(): repo.lower() for repo, sha in REPO_BEFORE_SHA.findall(text)}
    link = PROMOTION_LINK.search(text)
    keys = []
    for sha in SHORT_SHA.findall(text):
        short = sha[:7].lower()
        repo = repo_by_sha.get(sha.lower()) or (link.group(1).lower() if link else "")
        keys.append(f"card:{repo}:{short}" if repo else f"card:{short}")
    return list(dict.fromkeys(keys))


def repeated_cards(lines, reported):
    """Promotion card lines whose repo and SHA the owner chat already has, as 'line (record)' texts (config#2701)."""
    found = []
    for line in lines:
        hits = [key for key in card_keys(line) if key in reported]
        if hits:
            found.append(f"{line.strip()} (promotion card {hits[0][5:]} already sent; not raised again)")
    return found


def repeated_items(lines, reported):
    """Item lines already sent whose issue or store ticket has not changed since, as 'line (record)' texts."""
    found = repeated_cards(lines, reported)
    card_lines = {line.strip() for line in lines if any(key in reported for key in card_keys(line))}
    for key, line in item_issues(lines):
        if line.strip() in card_lines:
            continue
        record = reported.get(key)
        if not isinstance(record, dict):
            continue
        try:
            if key.startswith("ticket:"):
                fingerprint = ticket_fingerprint(key)
            else:
                repo, number = key.split("#")
                fingerprint = issue_fingerprint(repo, int(number))
        except Exception as error:
            print(f"tick-report-guard: could not read {key} ({error}); allowing its line", file=sys.stderr)
            continue
        if fingerprint == record.get("fingerprint"):
            found.append(f"{line.strip()} (already sent {record.get('at', 'earlier')}; issue unchanged)")
    return found


def current_run():
    """This tick run's id: the epoch held in <state>/tick-running, or '' with no tick running."""
    try:
        return (Path(state_dir()) / RUN_FILE).read_text(encoding="utf-8").strip()
    except OSError:
        return ""


def run_sent_path():
    return Path(state_dir()) / RUN_REPORTED_FILE


def load_run_sent(run_id):
    """The item keys already sent this tick run (config#2589); {} for none or another run."""
    try:
        data = json.loads(run_sent_path().read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}
    if not isinstance(data, dict) or data.get("run") != run_id or not isinstance(data.get("items"), dict):
        return {}
    return data["items"]


def save_run_sent(run_id, items):
    path = run_sent_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_suffix(".json.tmp")
    temporary.write_text(json.dumps({"run": run_id, "items": items}, indent=1, sort_keys=True), encoding="utf-8")
    temporary.replace(path)


def item_keys(lines):
    """A stable key for each item line: its promotion card SHA, else its first issue or ticket link, else its text."""
    keys = []
    for line in lines:
        text = line.strip()
        cards = card_keys(text)
        if cards:
            keys.append(cards[0])
            continue
        match = ISSUE_LINK.search(text)
        if match:
            keys.append(f"{match.group(1)}#{match.group(2)}")
            continue
        tmatch = TICKET_LINK.search(text)
        if tmatch:
            keys.append(tmatch.group(1))
            continue
        keys.append("line:" + text)
    return keys


def run_duplicates(lines, run_id):
    if not run_id:
        return []
    sent = load_run_sent(run_id)
    return [line.strip() for line, key in zip(lines, item_keys(lines)) if key in sent]


def record_run_sent(lines, run_id):
    if not run_id:
        return
    sent = load_run_sent(run_id)
    for key in item_keys(lines):
        sent[key] = True
    save_run_sent(run_id, sent)


def record_sent(lines, reported):
    """Record the item lines this report sends, with each issue or store ticket's fingerprint now."""
    changed = False
    for key, _ in item_issues(lines):
        try:
            if key.startswith("ticket:"):
                fingerprint = ticket_fingerprint(key)
            else:
                repo, number = key.split("#")
                fingerprint = issue_fingerprint(repo, int(number))
        except Exception as error:
            print(f"tick-report-guard: could not record {key} ({error}); it may be sent again", file=sys.stderr)
            continue
        reported[key] = {"fingerprint": fingerprint, "at": owner_now().isoformat(timespec="minutes")}
        changed = True
    for line in lines:
        for key in card_keys(line):
            reported[key] = {"fingerprint": "card", "at": owner_now().isoformat(timespec="minutes")}
            changed = True
    if changed:
        save_reported(reported)


def main():
    try:
        payload = json.load(sys.stdin)
    except (json.JSONDecodeError, ValueError) as error:
        print(f"tick-report-guard: could not parse hook input ({error}); allowing", file=sys.stderr)
        return 0
    if not isinstance(payload, dict):
        return 0
    if is_post_tool_use(payload):
        return record_after_send(payload)
    if payload.get("tool_name") != TOOL:
        return 0
    tool_input = payload.get("tool_input")
    if not isinstance(tool_input, dict):
        return 0
    message = tool_input.get("message")
    if not isinstance(message, str) or not message.startswith((PREFIX, ACK_PREFIX)):
        return 0
    if not (in_tick_workspace(payload.get("cwd")) or is_tick_thread()):
        return 0

    owner = owner_thread()
    if not owner:
        return deny("owner chat not registered: put it in errors, send nothing.")
    if tool_input.get("threadId") != owner:
        label = ACK_PREFIX if message.startswith(ACK_PREFIX) else PREFIX
        return deny(
            f"a {label} goes only to the registered owner chat ({owner}), "
            f"not {tool_input.get('threadId')!r}. Send it there or put it in errors."
        )

    if message.startswith(ACK_PREFIX):
        return 0

    lines = message.split("\n")
    if lines[0].startswith(ANY_HOUR_PREFIXES):
        return 0
    items = report_items(lines)
    no_ops = [line.strip() for line in items if not is_actionable(line)]
    if not items or no_ops:
        listed = "".join(f"\n  - {line}" for line in no_ops)
        return deny(
            "a [tick-report] carries only items the owner must act on: acks, no-ops, flag "
            "replaces and items that recommend no action (directives written, nothing for you, "
            "no action needed, flag replaced) stay in your own turn text. "
            + (f"Resend without these lines:{listed}" if no_ops else "No item line: put each item on its own line after the [tick-report] header, or send nothing this tick.")
        )

    answered = answered_items(items) + answered_budget_items(items)
    if answered:
        listed = "".join(f"\n  - {line}" for line in answered)
        return deny(
            "the owner already answered these items and the budget rung (or, for a budget line, its item id) "
            "is unchanged, so they are not raised again (example_conf#1635, example_conf#1794). Resend without these lines:" + listed
        )

    blocked_found = blocked_approvals(items, blocked_flags())
    if blocked_found:
        return deny(blocked_denial(blocked_found))

    critical = any(line.startswith("CRITICAL:") for line in items)
    digest = lines[0].startswith(DIGEST_PREFIX)
    if digest and not critical:
        reason = digest_denial()
        if reason:
            return deny(reason)
    if not critical and not digest and in_quiet_hours():
        return deny(
            "it is the owner's quiet hours. Hold these items for the morning digest "
            "(a report whose first line starts `[tick-report] digest`); only a line starting "
            "`CRITICAL:` goes out now."
        )

    run_id = current_run()
    run_repeats = [] if digest else run_duplicates(items, run_id)
    if run_repeats:
        listed = "".join(f"\n  - {line}" for line in run_repeats)
        return deny(
            "these items were already sent this tick run (config#2589), so they are not sent again. "
            "Send nothing already sent this run:" + listed
        )
    reported = load_reported()
    repeats = [] if digest else repeated_items(items, reported)
    if repeats:
        listed = "".join(f"\n  - {line}" for line in repeats)
        return deny(
            "the owner chat already has these items and their issue has not changed since, so they are "
            "not sent again (example_conf/1906). Resend without these lines:" + listed
        )
    return 0


def is_post_tool_use(payload):
    return payload.get("hook_event_name") == "PostToolUse" or "tool_response" in payload


def send_failed(response):
    """True when the send did not go through: an error flag, an `error` key, an error-prefixed text, or no response.
    Any other response counts as sent, so a dict with no error marker is recorded (config#2533)."""
    if isinstance(response, str):
        return response.lstrip().lower().startswith("error")
    if isinstance(response, list):
        return any(send_failed(block) for block in response)
    if isinstance(response, dict):
        if response.get("isError") or response.get("is_error") or response.get("error"):
            return True
        return any(send_failed(response[key]) for key in ("text", "content") if key in response)
    return not response


def record_after_send(payload):
    """PostToolUse on the same tool: record a report's items as sent only when the send succeeded (config#2533).
    A failed send is not recorded, so the retry the pre-check allows is not denied as already sent."""
    tool_input = payload.get("tool_input")
    if payload.get("tool_name") != TOOL or not isinstance(tool_input, dict):
        return 0
    message = tool_input.get("message")
    if not isinstance(message, str) or not message.startswith(PREFIX):
        return 0
    if not (in_tick_workspace(payload.get("cwd")) or is_tick_thread()):
        return 0
    if tool_input.get("threadId") != owner_thread():
        return 0
    lines = message.split("\n")
    if lines[0].startswith(ANY_HOUR_PREFIXES):
        return 0
    if send_failed(payload.get("tool_response")):
        print("tick-report-guard: the send failed, so its items are not recorded as sent (config#2533)", file=sys.stderr)
        return 0
    items = report_items(lines)
    reported = load_reported()
    record_sent(items, reported)
    record_run_sent(items, current_run())
    return 0


def report_items(lines):
    """The item lines of a report: the header's inline item, then each non-empty line after the header."""
    inline = header_item(lines[0])
    return ([inline] if inline else []) + [line for line in lines[1:] if line.strip()]


def guarded_main():
    """main(), with any internal error allowing the call: never block on a bug."""
    try:
        return main()
    except Exception as error:  # a guard bug must not stop the tick reporting
        print(f"tick-report-guard: internal error ({type(error).__name__}: {error}); allowing", file=sys.stderr)
        return 0


if __name__ == "__main__":
    sys.exit(guarded_main())
