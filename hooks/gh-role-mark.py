#!/usr/bin/env python3
"""UserPromptSubmit hook: mark a slot worker's session so its `gh` calls can be told from the owner chat's.

    gh-role-mark.py            (the hook's JSON on stdin: session_id, prompt, transcript_path)

hooks/gh-caller.sh, the `gh` on PATH, needs to know who is calling (example_conf#1700). No shell in a T3 thread
carries a role variable, but every Claude Code shell has CLAUDE_CODE_SESSION_ID, the session id this hook is also
given. A slot worker's first prompt is the brief scripts/launch-slot.sh renders: it has a line
`# Brief: specialist-slot-worker` in its first 1500 characters. When this prompt has it, or (a resumed session with
no file yet) one of the first prompts in the session's transcript does, this writes the one word `worker` to
~/.argus/loop-wake/roles/<session id> (GH_CALLER_ROLE_DIR moves the directory; mode 700, files 600). A role file is
never rewritten and files older than three days are removed, so the directory stays small.

It prints nothing (a UserPromptSubmit hook's stdout becomes context) and always exits 0: a hook that fails must
never fail a prompt.
"""
import json
import os
import re
import sys
import time
from pathlib import Path

MARKER = re.compile(r"^[ \t]*# Brief: specialist-slot-worker[ \t]*$", re.MULTILINE)
HEAD_CHARS = 1500
TRANSCRIPT_BYTES = 262144
TRANSCRIPT_PROMPTS = 5
KEEP_SECONDS = 3 * 24 * 3600
SESSION_ID = re.compile(r"[A-Za-z0-9_-]{1,128}")


def roles_dir():
    override = os.environ.get("GH_CALLER_ROLE_DIR")
    if override:
        return Path(override)
    return Path.home() / ".argus" / "loop-wake" / "roles"


def is_brief(text):
    return isinstance(text, str) and MARKER.search(text[:HEAD_CHARS]) is not None


def entry_texts(entry):
    content = (entry.get("message") or {}).get("content")
    if isinstance(content, str):
        yield content
    elif isinstance(content, list):
        for block in content:
            if isinstance(block, dict) and isinstance(block.get("text"), str):
                yield block["text"]


def transcript_has_brief(path):
    try:
        with open(path, "rb") as handle:
            head = handle.read(TRANSCRIPT_BYTES)
    except (OSError, TypeError, ValueError):
        return False
    seen = 0
    for raw in head.splitlines():
        try:
            entry = json.loads(raw)
        except ValueError:
            continue
        if not isinstance(entry, dict) or entry.get("type") != "user":
            continue
        seen += 1
        if any(is_brief(text) for text in entry_texts(entry)):
            return True
        if seen >= TRANSCRIPT_PROMPTS:
            break
    return False


def prune(directory):
    cutoff = time.time() - KEEP_SECONDS
    for entry in directory.iterdir():
        try:
            if entry.is_file() and entry.stat().st_mtime < cutoff:
                entry.unlink()
        except OSError:
            continue


def mark(directory, session):
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    directory.chmod(0o700)
    target = directory / session
    if target.exists():
        return
    descriptor = os.open(target, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(descriptor, "w") as handle:
        handle.write("worker\n")


def run(payload):
    if not isinstance(payload, dict):
        return
    session = payload.get("session_id")
    if not isinstance(session, str) or not SESSION_ID.fullmatch(session):
        return
    directory = roles_dir()
    if (directory / session).exists():
        return
    if is_brief(payload.get("prompt")) or transcript_has_brief(payload.get("transcript_path")):
        mark(directory, session)
        prune(directory)


def main():
    try:
        run(json.loads(sys.stdin.read() or "null"))
    except Exception:  # a hook must never fail a prompt
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
