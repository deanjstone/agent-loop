#!/usr/bin/env python3
"""Start loop-wake as soon as an awaiting_ci slot's CI has newly finished or a worker has died (example_conf#1588,
example_conf#1655).

    ci-watch.py direction

Run by tick-ci-watch.timer every 2 minutes. The full poll, loop-wake@direction.timer,
runs every 10 minutes, and until this watch it was the only thing that turned a finished slot
into a wake, so a green or red slot could sit for up to half an hour (the owner ruled that wait a
bug, 21 Nov 2026).

One run:
  1. Does nothing unless loop-wake@<role>.timer is enabled on this host: the watch only speeds
     up a poll the owner switched on.
  2. Reads the awaiting_ci slots and their checks with tick-prep's own step (`awaiting_ci`), so
     the hosts (TICK_PREP_SLOT_HOSTS), the ci_ref forms and the verdicts match the full poll.
     No slot awaiting CI means one loop-state read and no gh call.
  3. Also reads the running slots' worker threads with tick-prep's `worker_failed` step: a worker killed by an
     OOM kill sends no wake, so its slot sat `running` until the next full poll (two homelab workers on
     23 Nov 2026). A thread whose latest turn failed, and whose `<issue> <thread> <failed-at>` key is not in
     wake.seen `worker_failed`, starts loop-wake@<role>.service like a finished slot does. One running slot
     means a T3 state read here, plus one ssh to the other host for its slots.
  3b. Likewise `worker_idle` (example_conf#1910): a running slot whose worker's last turn ended more than 10
     minutes ago with no report and nothing pending (a resume sends no message, so the worker sat idle), when
     its `<issue> <thread> <last-turn-end>` key is not in wake.seen `worker_idle`. It starts the same wake.
  4. When a slot has newly finished (its `<issue> <ci_ref>` key is not in wake.seen
     `awaiting_ci_done`), starts loop-wake@<role>.service, which gathers the order, dedupes,
     merges into a queued tick or wakes the thread as usual. systemd never runs two instances of
     the oneshot at once, so a start during a running poll joins it.
  5. Remembers what it triggered in <state>/ci-watch.last and does not start loop-wake again for
     the same keys within 10 minutes: a poll that skips its tick (one queued) records no key.

Its gh calls use the loop's GitHub App installation token for the repo's owner when the host has the App
(example_conf#1704), else the loop's second token (ARGUS_CONFIG_GH_LOOP_TOKEN, example_conf#1698), and a
pass that made any gh call appends a line to <state>/gh-quota.log, as tick-prep does.

Env: LOOP_WAKE_STATE_DIR (~/.argus/loop-wake), LOOP_WAKE_HOST (wsl2), TICK_PREP_SLOTS,
     TICK_PREP_GH, TICK_PREP_SLOT_HOSTS (as tick-prep), CI_WATCH_SYSTEMCTL (systemctl).
     CI_WATCH_DEBUG (any value): log every slot the read saw, with its host, ci_ref and verdict, or
     why it was skipped (example_conf#1613).
Exit 0 on every outcome but a usage error (64): a watch that fails waits for the full poll.
"""

import importlib.util
import json
import re
import os
import shlex
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

HERE = Path(__file__).resolve().parent
RETRIGGER_SECONDS = 600


def load_tick_prep():
    spec = importlib.util.spec_from_file_location("tick_prep", HERE / "tick-prep.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def log(message):
    print("ci-watch: {}".format(message), flush=True)


MERGE_TRIES = 3
MERGE_OFF_FILE = "ci-watch.merge-off"


def merge_enabled(state_dir):
    """Merge-on-green is on unless CI_WATCH_MERGE=off or the owner's off switch file exists: off is today's behaviour."""
    return os.environ.get("CI_WATCH_MERGE", "on") != "off" and not (state_dir / MERGE_OFF_FILE).exists()


LEASE_MAX_AGE_SECONDS = 900
NON_HOLDER_REASONS = ("primary_alive", "not_holder")


def lease_holder_host(command, state_dir, now, errors):
    """The host that holds the direction lease, or None (no write, no merge). CI_WATCH_LEASE_COMMAND, when set, must
    print {"holder_host": "..."} (tests). Otherwise the answer loop-wake last saved for the direction role
    (<state>/direction.json, example_conf#1355) is the source: it names the host that asked, and proves the lease is
    held there when the answer is not a non-holder reason and was gathered within LEASE_MAX_AGE_SECONDS. A missing,
    unreadable, stale or non-direction record fails closed. No token is read."""
    if command:
        try:
            proc = subprocess.run(shlex.split(command), capture_output=True, text=True, timeout=60)
            holder = json.loads(proc.stdout)["holder_host"] if proc.returncode == 0 else None
        except (OSError, ValueError, KeyError, TypeError, subprocess.TimeoutExpired):
            holder = None
        if isinstance(holder, str) and holder:
            return holder
        errors.append("merge: the lease command did not name a holder; no merge")
        return None
    record = read_merge_tries(state_dir / "direction.json")
    answer = record.get("answer") if isinstance(record.get("answer"), dict) else {}
    try:
        gathered = datetime.strptime(record["gathered_at"], "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
        age = now.timestamp() - gathered.timestamp()
    except (KeyError, TypeError, ValueError):
        age = None
    host = record.get("host")
    if record.get("role") != "direction" or not isinstance(host, str) or not host:
        errors.append("merge: direction.json names no host; the lease cannot be read; no merge")
        return None
    if age is None or age < 0 or age > LEASE_MAX_AGE_SECONDS:
        errors.append("merge: direction.json is missing or stale ({}); the lease cannot be read; no merge".format(
            "no gathered_at" if age is None else "{} s old".format(int(age))))
        return None
    if answer.get("reason") in NON_HOLDER_REASONS or not answer:
        errors.append("merge: the last direction answer says this thread holds no lease; no merge")
        return None
    return host


def is_opencode_slot(slot):
    """An opencode slot: provider `opencode` (the live slot row, config#2285), or a model id `opencode/...`."""
    model = slot.get("model")
    return slot.get("provider") == "opencode" or (isinstance(model, str) and model.startswith("opencode/"))


def opencode_guard_refusal(slot, guard_command, errors):
    """None when the opencode guard passes the slot's PR, else its one-line reason. config#2291 step 5."""
    proc = subprocess.run([guard_command, slot["pr"], slot["issue"]], capture_output=True, text=True)
    if proc.returncode == 0:
        return None
    if proc.returncode != 1:
        errors.append("opencode guard {}: exit {}; no merge".format(slot["issue"], proc.returncode))
    return (proc.stderr.strip().splitlines() or ["no reason given"])[-1]


def pr_state(prep, gh, url):
    """OPEN, MERGED or CLOSED for a PR URL, read through gh. Raises prep.StepError when it cannot be read."""
    return json.loads(prep.run(gh, ["pr", "view", url, "--json", "state"]))["state"]


def hand_over_refusal(prep, gh, slot):
    """None when the PR may be merged for this slot, else why not. A worker names the PR it hands over, so the PR
    must be a trusted author's and its body must ref the slot's issue: `Refs owner/repo#N`, or `Refs #N` when the
    PR is in the issue's own repo. Raises prep.StepError when the PR cannot be read."""
    pr = json.loads(prep.run(gh, ["pr", "view", slot["pr"], "--json", "body,author"]))
    login = str((pr.get("author") or {}).get("login") or "").lower()
    if login not in prep.trusted_logins():
        return "the PR author is not trusted"
    repo, number = slot["issue"].rsplit("#", 1)
    pr_repo = "/".join(slot["pr"].split("/")[3:5])
    prefix = "(?:{})".format(re.escape(repo)) + ("?" if pr_repo.lower() == repo.lower() else "")
    if not re.search(r"\bRefs\s+{}#{}(?!\d)".format(prefix, int(number)), pr.get("body") or "", re.IGNORECASE):
        return "the PR body has no Refs line for {}".format(slot["issue"])
    return None


def read_merge_tries(path):
    try:
        tries = json.loads(path.read_text())
    except (OSError, ValueError):
        return {}
    return tries if isinstance(tries, dict) else {}


MERGED_LOG = "ci-watch.merged"


def record_script_merge(state_dir, pr_url, errors):
    """Append the PR URL to <state>/ci-watch.merged: close-verify.sh reads it to say the PR was merged by script."""
    try:
        state_dir.mkdir(parents=True, exist_ok=True)
        with (state_dir / MERGED_LOG).open("a") as handle:
            handle.write(pr_url + "\n")
    except OSError as exc:
        errors.append("could not record the script merge of {}: {}".format(pr_url, exc))


def merge_handed_over(prep, handover, gh, merge_command, guard_command, host, lease_command, state_dir, dry_run, errors):
    """Merge each green handed-over slot's PR once. Returns (lines, to_wake): lines to log, and keys that need a tick.
    Writes nothing to loop-state. Only WSL2 merges, and only while the direction lease is read as held here."""
    lines, to_wake = [], []
    if not handover:
        return lines, to_wake
    if host != "wsl2":
        lines.append("{} handed-over slot(s) left for WSL2: this host ({}) merges nothing".format(len(handover), host))
        return lines, to_wake
    holder = lease_holder_host(lease_command, state_dir, datetime.now(timezone.utc), errors)
    if holder is None:
        return lines, to_wake
    if holder != host:
        lines.append("{} handed-over slot(s) left: the direction lease is held on {}".format(len(handover), holder))
        return lines, to_wake
    tries_file = state_dir / "ci-watch.merge.json"
    tries = read_merge_tries(tries_file)
    for slot in handover:
        key = slot["key"]
        if dry_run:
            lines.append("dry-run: would check and merge {} ({})".format(slot["issue"], slot["pr"]))
            continue
        try:
            state = pr_state(prep, gh, slot["pr"])
        except prep.StepError as exc:
            errors.append("merge {}: {}".format(slot["issue"], exc))
            continue
        if state == "MERGED":
            to_wake.append(key)
            lines.append("{} already merged: moving it on".format(slot["issue"]))
            continue
        if state != "OPEN":
            lines.append("{} is {}: not merged".format(slot["issue"], state))
            continue
        try:
            refusal = hand_over_refusal(prep, gh, slot)
        except (prep.StepError, OSError, ValueError, KeyError) as exc:
            errors.append("merge {}: {}".format(slot["issue"], exc))
            continue
        if refusal is not None:
            to_wake.append(key)
            lines.append("{}: not merged: {}".format(slot["issue"], refusal))
            continue
        if is_opencode_slot(slot):
            refusal = opencode_guard_refusal(slot, guard_command, errors)
            if refusal is not None:
                to_wake.append(key)
                lines.append("{}: opencode guard refused, not merged: {}".format(slot["issue"], refusal))
                continue
        attempts = tries.get(key, 0)
        if attempts >= MERGE_TRIES:
            to_wake.append(key)
            lines.append("{}: merge refused {} times, handed to the tick".format(slot["issue"], attempts))
            continue
        # Mark our own merge.sh call so it is allowed (config#2601); a bare worker
        # call has no marker and is refused with the hand-over call.
        proc = subprocess.run(shlex.split(merge_command) + ["-R", slot["issue"].rsplit("#", 1)[0], slot["pr"]],
                              capture_output=True, text=True,
                              env=dict(os.environ, ARGUS_MERGE_CALLER="ci-watch"))
        if proc.returncode == 0:
            to_wake.append(key)
            tries.pop(key, None)
            record_script_merge(state_dir, slot["pr"], errors)
            lines.append("{}: merged by script".format(slot["issue"]))
            continue
        tries[key] = attempts + 1
        reason = (proc.stderr.strip().splitlines() or ["no message"])[-1]
        lines.append("{}: merge refused (exit {}): {}".format(slot["issue"], proc.returncode, reason))
        if tries[key] >= MERGE_TRIES:
            to_wake.append(key)
    if not dry_run:
        try:
            state_dir.mkdir(parents=True, exist_ok=True)
            tries_file.write_text(json.dumps(tries) + "\n")
        except OSError as exc:
            errors.append("could not record merge tries: {}".format(exc))
    return lines, to_wake


def recently_triggered(last_file, keys, now):
    try:
        last = json.loads(last_file.read_text())
    except (OSError, ValueError):
        return False
    if not isinstance(last, dict) or not isinstance(last.get("keys"), list):
        return False
    fresh = isinstance(last.get("at"), (int, float)) and now - last["at"] < RETRIGGER_SECONDS
    return fresh and set(keys) <= set(last["keys"])


def main(argv):
    dry_run = "--dry-run" in argv[1:]
    arguments = [a for a in argv[1:] if a != "--dry-run"]
    if len(arguments) != 1 or arguments[0] != "direction":
        print("usage: ci-watch.py direction [--dry-run]", file=sys.stderr)
        return 64
    role = arguments[0]
    systemctl = os.environ.get("CI_WATCH_SYSTEMCTL") or "systemctl"
    enabled = subprocess.run([systemctl, "--user", "is-enabled", "--quiet", "loop-wake@{}.timer".format(role)])
    if enabled.returncode != 0:
        log("loop-wake@{}.timer is not enabled on this host; nothing to do".format(role))
        return 0

    state_dir = Path(os.environ.get("LOOP_WAKE_STATE_DIR") or Path.home() / ".argus" / "loop-wake")
    host = os.environ.get("LOOP_WAKE_HOST") or "wsl2"
    prep = load_tick_prep()
    prep.apply_loop_token()
    gh = os.environ.get("TICK_PREP_GH") or "gh"
    slots_command = os.environ.get("TICK_PREP_SLOTS") or "python3 {}".format(
        shlex.quote(str(HERE / "directives_effective.py")))
    errors = []
    trace = []
    seen = prep.read_json_file(state_dir / "wake.seen")
    result = prep.awaiting_ci(slots_command, gh, host, seen, errors, trace)
    workers = prep.worker_failed(slots_command, host, seen, errors)
    idle = prep.worker_idle(slots_command, host, seen, errors, datetime.now(timezone.utc), gh)
    if prep.CALLS:
        try:
            prep.record_ledger(state_dir, "ci-watch", datetime.now(timezone.utc), prep.rate_limit(gh))
        except OSError as exc:
            log("could not record the gh quota ledger: {}".format(exc))
    if os.environ.get("CI_WATCH_DEBUG"):
        for line in trace:
            log("debug: {}".format(line))
    if "error" in result:
        log("could not read the awaiting_ci slots; the full poll picks them up")
    finished = [d for d in result.get("done", []) if d.get("new")]
    died = [d for d in workers.get("failed", []) if d.get("new")]
    idled = [d for d in idle.get("idle", []) if d.get("new")]
    merge_lines, merged_keys = [], []
    if merge_enabled(state_dir):
        merge_lines, merged_keys = merge_handed_over(
            prep, result.get("handover", []), gh, os.environ.get("CI_WATCH_MERGE_COMMAND") or str(HERE.parent / "scripts" / "worker" / "merge.sh"),
            os.environ.get("CI_WATCH_OPENCODE_GUARD") or str(HERE.parent / "scripts" / "worker" / "opencode-pr-guard.sh"),
            host, os.environ.get("CI_WATCH_LEASE_COMMAND"), state_dir, dry_run, errors)
    elif result.get("handover"):
        merge_lines.append("merge-on-green is off: {} handed-over slot(s) left alone".format(len(result["handover"])))
    for line in merge_lines:
        log(line)
    for error in errors:
        log(error)
    if dry_run:
        log("dry-run: nothing merged, no loop-state write, no loop-wake start")
        return 0
    if not finished and not died and not idled and not merged_keys:
        if "error" not in result:
            handed = len(result.get("done", []))
            log("{} slot(s) still waiting on CI, none newly finished{}".format(
                result.get("waiting", 0),
                " ({} finished, already handed to a tick)".format(handed) if handed else ""))
        return 0

    keys = sorted([d["key"] for d in finished] + [d["key"] for d in died] + [d["key"] for d in idled] + merged_keys)
    now = time.time()
    last_file = state_dir / "ci-watch.last"
    if recently_triggered(last_file, keys, now):
        log("already started loop-wake for {} in the last 10 minutes".format(", ".join(keys)))
        return 0
    summary = ", ".join(["{} {}".format(d["issue"], d["result"]) for d in finished]
                        + ["{} worker failed".format(d["issue"]) for d in died]
                        + ["{} worker idle {} min".format(d["issue"], d["idle_minutes"]) for d in idled]
                        + ["{} ready to move on".format(key.split(" ", 1)[0]) for key in merged_keys])
    log("{}; starting loop-wake@{}.service".format(
        ("CI finished for " if finished else "") + summary, role))
    started = subprocess.run([systemctl, "--user", "start", "--no-block", "loop-wake@{}.service".format(role)])
    if started.returncode != 0:
        log("could not start loop-wake@{}.service (exit {}); the full poll picks it up".format(
            role, started.returncode))
        return 0
    try:
        state_dir.mkdir(parents=True, exist_ok=True)
        last_file.write_text(json.dumps({"at": now, "keys": keys}) + "\n")
    except OSError as exc:
        log("could not record {}: {}".format(last_file, exc))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
