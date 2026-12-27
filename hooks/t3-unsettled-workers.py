#!/usr/bin/env python3
"""Worker threads whose issue is closed but that T3 still shows unsettled (example_conf#1687).

    t3-unsettled-workers.py [--db PATH] [--limit N] [--loop | --ledger FILE --slots FILE]

The orchestrator settles a worker's thread when it closes the issue (scripts/close-verify.sh
--settle does it as part of the close), and on 25 Nov 2026 twelve closed workers' threads were
still in the owner's list. This is the sweep's read: tick-read.sh prints its answer as
`unsettled_workers`, and each listed thread is stopped and settled with
scripts/t3-settle-thread.sh.

A worker thread is one whose title starts `<repo>/<number> ` (how a slot's thread is named); it
counts when it is not deleted, not archived and not settled (`settledOverride` is `settled`, or
T3's own `settledAt` with no `active` override: the test t3-open-thread.sh uses), and was not
updated in the last 5 minutes (a close that is still settling its own thread). Its issue is read
with `gh issue view <number> -R <owner>/<repo> --json state,closedAt` under each owner of
T3_UNSETTLED_OWNERS in turn (a repo can have moved owner), or `gh api repos/<owner>/<repo>/issues/<number>`
when that GraphQL read fails (example_conf#2062: a rate limit skipped a closed issue). `CLOSED` lists the
thread; an issue no read answers is an `unknown` error line, not a silent skip. At most
--limit issues are read (default 40), newest thread first, one `gh` call per issue.

Children and held closes (example_conf#1699). With --loop (or saved results: --ledger a `ledger_read`
result, --slots a `slot_list` result) it also reads loop-state: the ledger with the direction token
(`include_closed`, so a close that skipped its settle shows) and the slots with the afk token. Then:

  children  [{thread_id, state, issue, purpose, started_at, closed_at, settled}]: a research child
            (a ledger child, whatever its thread's title) whose last run has ended and whose thread
            is not fresh. `finished`: the ledger still has it open and its run finished cleanly:
            verify it, `child_close` it and settle its thread in the one step. `paused`: the ledger
            still has it open and its latest run is `interrupted` or `failed`, or its thread is
            snoozed (config#2167) — leave it open instead of closing it as finished.
            `closed_unsettled`: the ledger closed it within the last 7 days but its thread is still
            unsettled: settle it. A child whose run is still going, and one closed longer ago, are
            left alone.
  held      [{thread_id, title, issue}]: an unsettled worker thread whose issue is still OPEN, whose
            last run has ended, that holds no slot in any state and is no ledger child: a close the
            tick held whose slot was then released (example_app_4-discovery/13). Park it with a slot or
            settle it with scripts/settle-held.sh, which leaves the resume note on the issue. A thread
            whose T3 snooze is still ahead is waiting on purpose (example_conf#1770) and is not held.

A ledger or slot list that cannot be read leaves its list empty and puts the reason in `errors`.
Without those inputs `children` and `held` are empty and loop-state is not touched.

Prints {"read", "threads": [{thread_id, title, issue, closed_at}], "children": [], "held": [], "errors": []} and exits 0.
`read` is false when the T3 state could not be read (the reason is in `errors`); an issue gh
could not find is an error line and the other threads are still checked. The state is opened
read-only and only this host's own threads are in it.

A child whose thread still awaits a background task (`pendingBackgroundTasks` with `awaited: true` in
`t3 thread list --json`) is waiting, not finished, and is left out of `children` (example_conf/2145). That
state is live server state, not in the database, so the list is read through the t3 CLI for each project
id in the threads table; if it cannot be read, no child is listed and `errors` says so.

Env: T3CODE_HOME (~/.t3): the state is <T3CODE_HOME>/userdata/statev2.sqlite unless --db names
it. GH_BIN (gh). T3_BIN (~/.local/bin/t3). T3_UNSETTLED_LIVE: a saved `t3 thread list --json` result
to use instead of the CLI (tests). T3_UNSETTLED_OWNERS (`deanjstone acme-org`). T3_UNSETTLED_NOW:
ISO UTC time to use as now (tests).
"""

import argparse
import json
import os
import re
import sqlite3
import subprocess
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path

WORKER_TITLE = re.compile(r"^([A-Za-z0-9_.-]+)/([0-9]+) ")
FRESH = timedelta(minutes=5)
CLOSED_CHILD_WINDOW = timedelta(days=7)
ACTIVE_RUNS = ("queued", "preparing", "starting", "running", "waiting")
PAUSED_RUNS = ("interrupted", "failed")


def default_db():
    return str(Path(os.environ.get("T3CODE_HOME") or Path.home() / ".t3") / "userdata" / "statev2.sqlite")


def parse_time(text):
    return datetime.fromisoformat(str(text).replace("Z", "+00:00"))


def is_settled(payload):
    return payload.get("settledOverride") == "settled" or (
        payload.get("settledOverride") != "active" and bool(payload.get("settledAt")))


def is_snoozed(thread, now):
    """True while the thread's T3 snooze is still ahead of `now` (example_conf#1770): a thread that waits on
    purpose is not a held close (so it is neither parked with a slot nor settled by `held`), and an open
    ledger child whose thread is snoozed is `paused`, not `finished` (config#2167)."""
    try:
        return parse_time(thread["payload"].get("snoozedUntil")) > now
    except (ValueError, TypeError, AttributeError):
        return False


def read_threads(db_path):
    """Every live thread of this host's T3 as {thread_id: {title, updated, payload, running, latest_run_status}} (read-only)."""
    db = sqlite3.connect("file:{}?mode=ro".format(db_path), uri=True, timeout=10)
    try:
        rows = db.execute(
            "SELECT thread_id, title, updated_at, payload_json FROM orchestration_v2_projection_threads "
            "WHERE deleted_at IS NULL AND archived_at IS NULL ORDER BY updated_at DESC").fetchall()
        try:
            running = {row[0] for row in db.execute(
                "SELECT DISTINCT thread_id FROM orchestration_v2_projection_runs WHERE status IN ({})".format(
                    ",".join("?" * len(ACTIVE_RUNS))), ACTIVE_RUNS)}
            latest_run = dict(db.execute(
                "SELECT r.thread_id, r.status FROM orchestration_v2_projection_runs r "
                "JOIN (SELECT thread_id, MAX(ordinal) AS max_ordinal FROM orchestration_v2_projection_runs "
                "GROUP BY thread_id) latest ON r.thread_id = latest.thread_id AND r.ordinal = latest.max_ordinal"))
        except sqlite3.Error:
            running = set()
            latest_run = {}
    finally:
        db.close()
    threads = {}
    for thread_id, title, updated_at, payload_json in rows:
        try:
            payload = json.loads(payload_json)
            updated = parse_time(updated_at)
        except (ValueError, TypeError):
            continue
        if payload.get("deletedAt") or payload.get("archivedAt"):
            continue
        threads[thread_id] = {"title": title, "updated": updated, "payload": payload,
                              "running": thread_id in running, "latest_run_status": latest_run.get(thread_id)}
    return threads


def candidates(threads, now):
    """Unsettled worker threads, newest first: [(thread_id, title, repo, number, running)]."""
    found = []
    for thread_id, thread in sorted(threads.items(), key=lambda pair: pair[1]["updated"], reverse=True):
        match = WORKER_TITLE.match(thread["title"])
        if not match or is_settled(thread["payload"]) or now - thread["updated"] < FRESH:
            continue
        found.append((thread_id, thread["title"], match.group(1), int(match.group(2)), thread["running"]))
    return found


def read_live_threads(db_path):
    """{thread_id: pendingBackgroundTasks} from the live thread list (`t3 thread list --json --project <id>` for each
    project of this host's T3). pendingBackgroundTasks is live server state, not in the state database, so the list is
    the only source (example_conf/2145). T3_UNSETTLED_LIVE names a saved list instead (tests). ValueError when unreadable."""
    override = os.environ.get("T3_UNSETTLED_LIVE")
    if override:
        try:
            listing = json.loads(Path(override).read_text())
        except (OSError, ValueError) as exc:
            raise ValueError("cannot read {}: {}".format(override, exc))
    else:
        db = sqlite3.connect("file:{}?mode=ro".format(db_path), uri=True, timeout=10)
        try:
            project_ids = [row[0] for row in db.execute(
                "SELECT DISTINCT project_id FROM orchestration_v2_projection_threads")]
        finally:
            db.close()
        t3_bin = os.environ.get("T3_BIN") or str(Path.home() / ".local" / "bin" / "t3")
        listing = []
        for project_id in project_ids:
            try:
                proc = subprocess.run([t3_bin, "thread", "list", "--json", "--project", project_id],
                                      capture_output=True, text=True, timeout=120, stdin=subprocess.DEVNULL)
            except (OSError, subprocess.SubprocessError) as exc:
                raise ValueError("t3 thread list failed: {}".format(exc))
            if proc.returncode != 0:
                if "No T3 Code project matches" in proc.stderr:
                    continue  # the threads table still holds a project id T3 no longer has: no live threads there
                raise ValueError("t3 thread list exited {}".format(proc.returncode))
            try:
                listing.extend(json.loads(proc.stdout))
            except ValueError as exc:
                raise ValueError("t3 thread list printed no JSON: {}".format(exc))
    if not isinstance(listing, list):
        raise ValueError("the thread list is not a list")
    return {entry["threadId"]: entry.get("pendingBackgroundTasks") or []
            for entry in listing if isinstance(entry, dict) and isinstance(entry.get("threadId"), str)}


def awaits_background_work(tasks):
    return any(isinstance(task, dict) and task.get("awaited") is True for task in tasks)


def child_entries(ledger, threads, now, live):
    """The children to close or settle (see the docstring), from a `ledger_read` result. `live` is read_live_threads:
    a child whose thread still awaits a background task is waiting, not finished or closed-unsettled (example_conf/2145)."""
    out = []
    for child in ledger.get("children") or []:
        if not isinstance(child, dict) or not isinstance(child.get("thread_id"), str):
            continue
        thread = threads.get(child["thread_id"])
        if thread is None or thread["running"] or now - thread["updated"] < FRESH:
            continue
        if awaits_background_work(live.get(child["thread_id"], [])):
            continue
        settled = is_settled(thread["payload"])
        closed = child.get("closed_at")
        if closed:
            try:
                recent = now - parse_time(closed) <= CLOSED_CHILD_WINDOW
            except ValueError:
                recent = False
            if settled or not recent:
                continue
            state = "closed_unsettled"
        elif thread.get("latest_run_status") in PAUSED_RUNS or is_snoozed(thread, now):
            state = "paused"
        else:
            state = "finished"
        out.append({"thread_id": child["thread_id"], "state": state, "issue": child.get("issue"),
                    "purpose": child.get("purpose"), "started_at": child.get("started_at"),
                    "closed_at": closed, "settled": settled})
    return out


def slot_keys(listing):
    """({(repo, number)}, {thread_id}) of every slot, whatever its state. The issue key ignores the owner;
    the thread id is the stronger match, since a repo renamed or moved owner keeps its thread (example_conf#2014)."""
    keys = set()
    thread_ids = set()
    for slot in listing["slots"]:
        if not isinstance(slot, dict):
            continue
        if isinstance(slot.get("thread_id"), str):
            thread_ids.add(slot["thread_id"])
        match = re.match(r"^[^/]+/([^#]+)#(\d+)$", slot.get("issue") or "")
        if match:
            keys.add((match.group(1), int(match.group(2))))
    return keys, thread_ids


WAITING_SLOT_STATES = ("parked", "awaiting_ci")


def waiting_thread_ids(listing):
    """Thread ids of the slots that wait by slot state (parked on the owner, or awaiting CI). A waiting
    worker is paused on purpose: its closed issue is not listed to settle (example_conf/2888)."""
    return {
        slot["thread_id"] for slot in listing["slots"]
        if isinstance(slot, dict) and slot.get("state") in WAITING_SLOT_STATES and isinstance(slot.get("thread_id"), str)
    }


def load_loop_result(path, tool, role, errors, label):
    """A saved result from `path`, else the tool's result from loop-state with the `role` token; None (and a line in `errors`) when unreadable."""
    try:
        if path:
            try:
                return json.loads(Path(path).read_text())
            except OSError as exc:
                raise ValueError("cannot read {}: {}".format(path, exc.strerror or exc))
        sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
        import directives_effective
        arguments = {"include_closed": True} if tool == "ledger_read" else None
        return directives_effective.fetch_tool_result(tool=tool, role=role, arguments=arguments)
    except ValueError as exc:
        errors.append("{}: {} could not be read ({})".format(label, tool, exc))
        return None


def read_issue(gh, owner, repo, number):
    """(state, closedAt) of owner/repo#number: `gh issue view` (GraphQL) first, then the REST issue read when GraphQL fails (example_conf#2062). None when neither answers."""
    view = subprocess.run([gh, "issue", "view", str(number), "-R", "{}/{}".format(owner, repo),
                           "--json", "state,closedAt"], capture_output=True, text=True, timeout=60)
    if view.returncode == 0:
        try:
            data = json.loads(view.stdout)
            return (str(data.get("state") or "").upper(), data.get("closedAt") or "")
        except ValueError:
            pass
    rest = subprocess.run([gh, "api", "repos/{}/{}/issues/{}".format(owner, repo, number),
                           "--jq", "[.state, (.closed_at // \"\")] | @tsv"],
                          capture_output=True, text=True, timeout=60)
    if rest.returncode != 0:
        return None
    state, _, closed = rest.stdout.strip().partition("\t")
    if not state:
        return None
    return (state.upper(), closed)


def read_issue_retried(gh, owner, repo, number, attempts=2):
    """read_issue, tried again once when both GitHub reads fail or time out (example_conf#2234). None when every attempt got no answer."""
    for attempt in range(1, attempts + 1):
        try:
            issue = read_issue(gh, owner, repo, number)
        except (OSError, subprocess.SubprocessError):
            if attempt == attempts:
                raise
            continue
        if issue is not None:
            return issue
    return None


def closed_at(gh, owners, repo, number):
    """(owner, close time or None) of `repo#number`: the time is '' when GitHub gave none for a closed issue and None when it is open. False when no owner's read answered (the issue is unknown, not open)."""
    for owner in owners:
        issue = read_issue_retried(gh, owner, repo, number)
        if issue is None:
            continue
        state, closed = issue
        if state == "CLOSED":
            return (owner, closed)
        return (owner, None)
    return False


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--db", default=None)
    parser.add_argument("--limit", type=int, default=40)
    parser.add_argument("--loop", action="store_true")
    parser.add_argument("--ledger", default=None)
    parser.add_argument("--slots", default=None)
    try:
        args = parser.parse_args(argv)
    except SystemExit as exc:
        return 64 if exc.code else 0
    path = args.db or default_db()
    now = parse_time(os.environ.get("T3_UNSETTLED_NOW") or datetime.now(timezone.utc).isoformat())
    gh = os.environ.get("GH_BIN", "gh")
    owners = (os.environ.get("T3_UNSETTLED_OWNERS") or "deanjstone acme-org").split()
    result = {"read": True, "threads": [], "children": [], "held": [], "errors": []}
    if not Path(path).is_file():
        result.update(read=False, errors=["the T3 state {} does not exist".format(path)])
        print(json.dumps(result, separators=(",", ":")))
        return 0
    try:
        threads = read_threads(path)
    except (sqlite3.Error, OSError) as exc:
        result.update(read=False, errors=["the T3 state could not be read: {}".format(exc)])
        print(json.dumps(result, separators=(",", ":")))
        return 0
    use_loop = args.loop or bool(args.ledger) or bool(args.slots)
    ledger = load_loop_result(args.ledger, "ledger_read", "direction", result["errors"], "children") if use_loop else None
    slots = None
    slot_thread_ids = set()
    waiting_ids = set()
    if use_loop:
        listing = load_loop_result(args.slots, "slot_list", "afk", result["errors"], "held")
        try:
            if listing is not None:
                slots, slot_thread_ids = slot_keys(listing)
                waiting_ids = waiting_thread_ids(listing)
        except (KeyError, TypeError) as exc:
            result["errors"].append("held: slot_list could not be read (not a slots list: {})".format(exc))
    if ledger is not None:
        try:
            live = read_live_threads(path)
        except ValueError as exc:
            result["errors"].append("children: live thread state could not be read ({}); no child is listed".format(exc))
            live = None
        try:
            result["children"] = child_entries(ledger, threads, now, live) if live is not None else []
        except (AttributeError, TypeError) as exc:
            result["errors"].append("children: ledger_read could not be read (not a ledger: {})".format(exc))
    child_ids = {child["thread_id"] for child in (ledger.get("children") or [] if isinstance(ledger, dict) else [])
                 if isinstance(child, dict) and isinstance(child.get("thread_id"), str)}
    asked = {}
    for thread_id, title, repo, number, running in candidates(threads, now):
        if thread_id in child_ids or thread_id in waiting_ids:
            continue
        key = (repo, number)
        if key not in asked:
            if len(asked) >= args.limit:
                result["errors"].append("more than {} issues to read: the rest wait for the next sweep".format(args.limit))
                break
            try:
                asked[key] = closed_at(gh, owners, repo, number)
            except (OSError, subprocess.SubprocessError) as exc:
                asked[key] = False
                result["errors"].append("{}#{}: gh failed: {}".format(repo, number, exc))
            if asked[key] is False and not any(e.startswith("{}#{}:".format(repo, number)) for e in result["errors"]):
                result["errors"].append(
                    "{}#{}: unknown, not settled this sweep: no read of it answered under {} (gh issue view and the REST read both failed)".format(
                        repo, number, ", ".join(owners)))
        state = asked[key]
        if not state:
            continue
        owner, closed = state
        issue = "{}/{}#{}".format(owner, repo, number)
        if closed is not None:
            result["threads"].append({"thread_id": thread_id, "title": title, "issue": issue, "closed_at": closed})
        elif (slots is not None and not running and thread_id not in slot_thread_ids and key not in slots
              and not is_snoozed(threads[thread_id], now)):
            result["held"].append({"thread_id": thread_id, "title": title, "issue": issue})
    print(json.dumps(result, separators=(",", ":"), ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
