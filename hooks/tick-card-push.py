#!/usr/bin/env python3
"""Push the owner's phone for a new or replaced promotion card (config#2584).

The tick's only push. `hooks/tick-prep.py` runs this helper on every real poll, handing it the
open promotion flags as JSON on stdin. It sends at most one `brrr-notify` summary per pass for
the new and replacement cards not already pushed, with `--open-thread <owner chat thread id>`
from the state directory's `owner.thread`, never a `critical` level, no push during the
directives' `owner_quiet_hours`, and no push while a live `standing_orders` entry holds card
pushes (config#2719; those cards stay pending and push once the order is lifted). A quiet-hours
card is marked handled so it is not pushed late.

Usage: tick-card-push.py --state-dir DIR --now ISO-UTC [--directives FILE]
                           [--cards FILE]   (default stdin: JSON list of open flag objects)
Env:
  TICK_CARD_PUSH_NOTIFY  brrr-notify path (default: envs/wsl2/bin/brrr-notify beside this repo)
"""
import argparse
import json
import os
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path
from zoneinfo import ZoneInfo

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import directives_effective  # noqa: E402

SYDNEY = ZoneInfo("Australia/Sydney")
PUSHED_FILE = "cards-pushed.json"
OWNER_FILE = "owner.thread"
PUSH_KINDS = ("new", "replacement")
NOTIFY_TIMEOUT_SECONDS = 20


def parse_now(text):
    value = datetime.fromisoformat(text.replace("Z", "+00:00"))
    return value if value.tzinfo is not None else value.replace(tzinfo=timezone.utc)


def load_json(path, default):
    try:
        return json.loads(Path(path).read_text(encoding="utf-8"))
    except FileNotFoundError:
        return default
    except (OSError, ValueError):
        return default


def save_pushed(path, pushed):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_suffix(".json.tmp")
    temporary.write_text(json.dumps(pushed, indent=1, sort_keys=True) + "\n", encoding="utf-8")
    os.chmod(temporary, 0o600)
    temporary.replace(path)


def owner_thread(state_dir):
    try:
        return (Path(state_dir) / OWNER_FILE).read_text(encoding="utf-8").strip()
    except OSError:
        return ""


def card_key(card):
    return "{} {} {}".format(card.get("repo", ""), card.get("sha", ""), card.get("raised_at", ""))


def effective_directives(directives_file, now):
    if not directives_file:
        return {}
    try:
        entry = directives_effective.load_entry(directives_file)
        data, _, _ = directives_effective.effective(directives_effective.entry_data(entry), now)
        return data
    except Exception:
        return {}


def in_owner_quiet_hours(directives_file, now):
    data = effective_directives(directives_file, now)
    spec = directives_effective.effective_owner_quiet_hours(data)
    window = (directives_effective.parse_quiet_window(spec)
              or directives_effective.parse_quiet_window(directives_effective.DEFAULT_OWNER_QUIET_HOURS))
    local = now.astimezone(SYDNEY)
    return directives_effective.in_quiet_window(local.hour * 60 + local.minute, window)


def card_push_held(directives_file, now):
    return directives_effective.card_push_held(effective_directives(directives_file, now), now)


def describe(card, kind):
    repo = str(card.get("repo") or "")
    short = str(card.get("short_sha") or str(card.get("sha") or "")[:7])
    parts = [kind, repo, short]
    issue = card.get("issue")
    if issue:
        parts.append("({})".format(issue))
    card_url = card.get("card")
    if card_url:
        parts.append(str(card_url))
    return " ".join(part for part in parts if part)


def main(argv):
    parser = argparse.ArgumentParser(description="push one summary for a tick's new or replaced promotion cards")
    parser.add_argument("--state-dir", default=os.path.join(os.path.expanduser("~"), ".argus", "loop-wake"))
    parser.add_argument("--now", required=True, help="ISO UTC time of this pass")
    parser.add_argument("--directives", help="saved directives_read result for owner_quiet_hours")
    parser.add_argument("--cards", help="JSON file of open flag objects (default stdin)")
    args = parser.parse_args(argv)
    now = parse_now(args.now)
    try:
        raw = Path(args.cards).read_text(encoding="utf-8") if args.cards else sys.stdin.read()
        cards = json.loads(raw) if raw.strip() else []
    except (OSError, ValueError) as error:
        print("tick-card-push: could not read the cards ({})".format(error), file=sys.stderr)
        return 1
    if not isinstance(cards, list):
        print("tick-card-push: the cards are not a list", file=sys.stderr)
        return 1
    cards = [card for card in cards if isinstance(card, dict)]

    state_dir = Path(args.state_dir)
    pushed_path = state_dir / PUSHED_FILE
    pushed = load_json(pushed_path, {})
    if not isinstance(pushed, dict):
        pushed = {}
    selected = [card for card in cards
                if card.get("card_kind") in PUSH_KINDS and card_key(card) not in pushed]
    if not selected:
        return 0

    stamp = now.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    if in_owner_quiet_hours(args.directives, now):
        for card in selected:
            pushed[card_key(card)] = {"at": stamp, "suppressed": "quiet_hours"}
        save_pushed(pushed_path, pushed)
        return 0
    if card_push_held(args.directives, now):
        return 0

    owner = owner_thread(state_dir)
    if not owner:
        print("tick-card-push: no registered owner chat (owner.thread); not pushed", file=sys.stderr)
        return 0

    title = "Promotion card" if len(selected) == 1 else "Promotion cards"
    lines = ["Promotion card:" if len(selected) == 1 else "Promotion cards:"]
    for card in selected:
        kind = "replaced" if card.get("card_kind") == "replacement" else "new"
        lines.append("- " + describe(card, kind))
    message = "\n".join(lines)
    notify = os.environ.get("TICK_CARD_PUSH_NOTIFY") or str(HERE.parent / "envs" / "wsl2" / "bin" / "brrr-notify")
    command = [notify, message, "--title", title, "--level", "active", "--open-thread", owner]
    try:
        result = subprocess.run(command, capture_output=True, text=True, timeout=NOTIFY_TIMEOUT_SECONDS, check=False)
    except (OSError, subprocess.SubprocessError) as error:
        print("tick-card-push: brrr-notify failed: {}".format(error), file=sys.stderr)
        return 1
    if result.returncode != 0:
        detail = (result.stderr or "").strip().splitlines()
        print("tick-card-push: brrr-notify failed: {}".format(detail[-1] if detail else "exit {}".format(result.returncode)),
              file=sys.stderr)
        return 1
    for card in selected:
        pushed[card_key(card)] = {"at": stamp}
    save_pushed(pushed_path, pushed)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
