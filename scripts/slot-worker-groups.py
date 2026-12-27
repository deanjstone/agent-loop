#!/usr/bin/env python3
"""Map slot worker threads to their T3 thread group from the live slot state (config#2882).

The tick, not this module, makes the T3 calls. `plan` reads the slot list and the threads' current groups and
prints the moves that change a thread's group. A thread already in its target group gets no move.

  printf '%s' "$SLOT_LIST_JSON" | slot-worker-groups.py plan --current <current.json> \
      [--ids <group-ids.json>] [--exhosta-environment <environmentId>]

SLOT_LIST_JSON: the raw `slot_list` result, {"slots": [...]}, or a bare array of rows. A row carries thread_id,
issue, state, host (hstb or exhosta) and optionally environmentId, note and wait. A row with no `wait` gets it the
way tick-prep does (tick-prep.py snooze_wait): from its state and note.
`current.json`: {thread_id: group key or null}.
`group-ids.json`: {group key: T3 group id or null}, the ids the tick saved on earlier ticks (default
~/.argus/slot-worker-groups.json, outside the repo). The repo's scripts/slot-workers-group.json keeps the names,
icons and the Workers id; a group id set there wins over the saved one.
Output: {"targets": {thread_id: group key}, "moves": [...], "group_ids": {key: id or null}, "create": [keys]}.
A group in `create` has no id yet: the tick creates it, then saves its id in the group-ids file.
A move passes on the slot's environmentId: a exhosta row takes --exhosta-environment, a hstb row null.
Exit 1 on an unknown state or host, or a exhosta row with no environment id, never a guessed group.
"""

import json
import os
import sys

WORKERS = "workers"
WAITING = "waiting"
NEEDS_YOU = "needs_you"
GROUP_KEYS = (WORKERS, WAITING, NEEDS_YOU)

RUNNING_STATES = {"running", "merged"}
WAITING_STATES = {"awaiting_ci", "ready"}
PARKED = "parked"
OWNER_WAITS = {"needs_owner", "none"}
HOSTS = {"hstb", "exhosta"}
EXHOSTA = "exhosta"

REPO_GROUP_FILE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "slot-workers-group.json")
DEFAULT_IDS_FILE = os.path.join(os.path.expanduser("~"), ".argus", "slot-worker-groups.json")


def fail(message):
    print("slot-worker-groups.py: {}".format(message), file=sys.stderr)
    sys.exit(1)


def wait_for(slot):
    """The wait reason of a row: its own `wait` when it carries one, else derived as tick-prep's snooze_wait does."""
    if "wait" in slot:
        return slot["wait"]
    state = slot["state"]
    note = str(slot.get("note") or "")
    if state == "awaiting_ci":
        return "awaiting_ci"
    if state == PARKED and not note.startswith("approval waiting"):
        return "blocked" if note.startswith("blocked") else "needs_owner"
    return "none"


def group_for(state, wait):
    """The group key a slot's state maps to. Only `parked` depends on the wait reason."""
    if state in RUNNING_STATES:
        return WORKERS
    if state in WAITING_STATES:
        return WAITING
    if state == PARKED:
        return NEEDS_YOU if wait in OWNER_WAITS else WAITING
    fail("unknown slot state: {!r}".format(state))


def environment_for(slot, exhosta_environment):
    """The environmentId a move passes on: the row's own, else the exhosta id for a exhosta row, else null."""
    if slot.get("environmentId"):
        return slot["environmentId"]
    if slot["host"] == EXHOSTA:
        if not exhosta_environment:
            fail("exhosta slot {} has no environmentId and no --exhosta-environment was given".format(slot["thread_id"]))
        return exhosta_environment
    return None


def plan(slots, current, group_ids, exhosta_environment):
    targets = {}
    moves = []
    for slot in slots:
        thread_id = slot["thread_id"]
        target = group_for(slot["state"], wait_for(slot))
        targets[thread_id] = target
        now_in = current.get(thread_id)
        if now_in == target:
            continue
        environment_id = environment_for(slot, exhosta_environment)
        if now_in is not None:
            moves.append({"thread_id": thread_id, "environmentId": environment_id, "action": "ungroup", "group": now_in})
        moves.append({"thread_id": thread_id, "environmentId": environment_id, "action": "group", "group": target})
    # A thread that left the slot list (T3 settled it itself, config#2911) still sits in Waiting or
    # Needs you: take it out. Its environment is not in the current file, so a exhosta one fails
    # its move and is retried on the next tick.
    for thread_id, now_in in current.items():
        if thread_id not in targets and now_in in (WAITING, NEEDS_YOU):
            moves.append({"thread_id": thread_id, "environmentId": None, "action": "ungroup", "group": now_in})
    used ={move["group"] for move in moves if move["action"] == "group"}
    create = [key for key in GROUP_KEYS if key in used and group_ids.get(key) is None]
    return {"targets": targets, "moves": moves, "group_ids": group_ids, "create": create}


def load_json_object(path, label):
    try:
        with open(path, encoding="utf-8") as handle:
            value = json.load(handle)
    except (OSError, json.JSONDecodeError) as error:
        fail("cannot read {}: {}".format(label, error))
    if not isinstance(value, dict):
        fail("{} is not a JSON object".format(label))
    return value


def load_group_ids(ids_path):
    """The id of each group key: the repo file's id when it has one, else the saved id, else null."""
    group_ids = {key: None for key in GROUP_KEYS}
    repo_groups = load_json_object(REPO_GROUP_FILE, REPO_GROUP_FILE).get("groups", {})
    for key in GROUP_KEYS:
        repo_id = (repo_groups.get(key) or {}).get("id")
        if repo_id:
            group_ids[key] = repo_id
    if os.path.exists(ids_path):
        saved = load_json_object(ids_path, ids_path)
        for key in GROUP_KEYS:
            if group_ids[key] is None and saved.get(key):
                group_ids[key] = saved[key]
    return group_ids


def load_slots():
    try:
        document = json.load(sys.stdin)
    except json.JSONDecodeError as error:
        fail("stdin is not JSON: {}".format(error))
    if isinstance(document, dict) and isinstance(document.get("slots"), list):
        slots = document["slots"]
    elif isinstance(document, list):
        slots = document
    else:
        fail("stdin is neither a slot_list result ({\"slots\": [...]}) nor a JSON array of slots")
    for slot in slots:
        if not isinstance(slot, dict) or not all(isinstance(slot.get(key), str) for key in ("thread_id", "state", "host")):
            fail("a slot lacks thread_id, state or host")
        if slot["host"] not in HOSTS:
            fail("unknown host {!r} on slot {}".format(slot["host"], slot["thread_id"]))
    return slots


def parse_args(argv):
    options = {"current": None, "ids": DEFAULT_IDS_FILE, "exhosta_environment": None}
    usage = "usage: slot-worker-groups.py plan --current <current.json> [--ids <file>] [--exhosta-environment <id>]"
    if len(argv) < 4 or argv[1] != "plan" or argv[2] != "--current":
        fail(usage)
    options["current"] = argv[3]
    rest = argv[4:]
    while rest:
        flag, value = rest[0], rest[1:2]
        if flag not in ("--ids", "--exhosta-environment") or not value:
            fail(usage)
        key = "ids" if flag == "--ids" else "exhosta_environment"
        options[key] = value[0]
        rest = rest[2:]
    return options


def main(argv):
    options = parse_args(argv)
    slots = load_slots()
    current = load_json_object(options["current"], options["current"])
    group_ids = load_group_ids(options["ids"])
    json.dump(plan(slots, current, group_ids, options["exhosta_environment"]), sys.stdout)
    sys.stdout.write("\n")


if __name__ == "__main__":
    main(sys.argv)
