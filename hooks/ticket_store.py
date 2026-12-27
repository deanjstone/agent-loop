#!/usr/bin/env python3
"""Ticket store helpers and CLI for the AFK loop (config#2439, acme-org/tracker#66).

Standard-library only. Bridges the tick's Python/bash scripts with `apps/ticket-store` in argus
(`ticket refresh --json`, `ticket rank --json`) and provides surgical read/update/verify operations
on store-only markdown ticket files (`ticket:<id>`).

Env:
  TICKET_DIR             Directory holding `<id>.md` ticket files. Empty string disables the store.
                         Unset defaults to `~/repos/tracker/tickets` when that directory exists.
  TICKET_STORE_CMD       Override command prefix for the `apps/ticket-store` CLI (tests/custom).
  TICKET_STORE_APP_DIR   Override path to `apps/ticket-store` (default `~/repos/agent-loop/apps/ticket-store`).
  TICKET_STORE_NO_GIT    When `1`, never auto-commit or push ticket-file writes.
  TICKET_STORE_NO_PUSH   When `1`, commit locally (when in `acme-org/tracker` on `main`) without pushing.
"""

import argparse
import datetime
import hashlib
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

TICKET_REF_RE = re.compile(r"^ticket:([a-z0-9][a-z0-9-]*)$")
TICKET_ID_RE = re.compile(r"^[a-z0-9][a-z0-9-]*$")
ISSUE_URL_RE = re.compile(r"^https?://github\.com/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/issues/([1-9][0-9]*)/?$")
PR_URL_RE = re.compile(r"^https?://github\.com/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/pull/([1-9][0-9]*)(?:/.*)?$")
FRONT_MATTER_RE = re.compile(r"^---\r?\n([\s\S]*?)\r?\n---\r?\n?([\s\S]*)$")
RESOLUTION_RE = re.compile(r"(^|\n)\s*(#+\s*|\*\*)?Resolution\b", re.IGNORECASE)
TICKET_STORE_REMOTE_RE = re.compile(r"(?:github\.com[:/])acme-org/tracker(?:\.git)?$", re.IGNORECASE)
RECEIPT_RESOLUTION = "<!-- t3-worker-receipt: resolution.sh -->"
MAX_RECORD_BYTES = 128 * 1024
FNM_BIN = Path.home() / ".local" / "share" / "fnm" / "aliases" / "default" / "bin"


class TicketStoreError(Exception):
    """Raised when the ticket store cannot be located, read, refreshed, ranked or written."""


def is_ticket_ref(ref):
    return isinstance(ref, str) and bool(TICKET_REF_RE.match(ref.strip()))


def ticket_id_from_ref(ref):
    if not isinstance(ref, str):
        return None
    match = TICKET_REF_RE.match(ref.strip())
    return match.group(1) if match else None


def normalise_ticket_id(ref_or_id):
    if not isinstance(ref_or_id, str):
        raise TicketStoreError("ticket id must be a string")
    raw = ref_or_id.strip()
    tid = ticket_id_from_ref(raw)
    if tid:
        return tid
    if TICKET_ID_RE.match(raw):
        return raw
    raise TicketStoreError("invalid ticket reference: {!r} (expected ticket:<id>)".format(ref_or_id))


def issue_ref_from_url(url):
    if not isinstance(url, str):
        return None
    match = ISSUE_URL_RE.match(url.strip())
    if not match:
        return None
    return "{}#{}".format(match.group(1), match.group(2))


def repo_from_pr_url(url):
    if not isinstance(url, str):
        return None
    match = PR_URL_RE.match(url.strip())
    return match.group(1) if match else None


def resolve_ticket_dir(explicit=None):
    """Resolve the ticket directory, or None when unset and the default checkout is absent."""
    if explicit is not None:
        path = Path(os.path.expanduser(str(explicit)))
        if not path.is_dir():
            raise TicketStoreError("ticket directory not found: {}".format(path))
        return path
    if "TICKET_DIR" in os.environ:
        raw = os.environ["TICKET_DIR"].strip()
        if not raw:
            return None
        path = Path(os.path.expanduser(raw))
        if not path.is_dir():
            raise TicketStoreError("TICKET_DIR not found: {}".format(path))
        return path
    default = Path.home() / "repos" / "private" / "tickets"
    return default if default.is_dir() else None


def _node_bin():
    found = shutil.which("node")
    if found:
        return found
    candidate = FNM_BIN / "node"
    if candidate.is_file() and os.access(candidate, os.X_OK):
        return str(candidate)
    return None


def _cli_env():
    env = dict(os.environ)
    extra = []
    node = _node_bin()
    if node:
        extra.append(str(Path(node).parent))
    if FNM_BIN.is_dir():
        extra.append(str(FNM_BIN))
    if extra:
        env["PATH"] = os.pathsep.join(extra + [env.get("PATH", "")])
    return env


def find_cli():
    """Command prefix for `apps/ticket-store` CLI (`ticket refresh`, `ticket rank`)."""
    override = os.environ.get("TICKET_STORE_CMD", "").strip()
    if override:
        return shlex.split(override)
    app_dir = Path(
        os.path.expanduser(
            os.environ.get("TICKET_STORE_APP_DIR") or str(Path.home() / "repos" / "argus" / "apps" / "ticket-store")
        )
    )
    dist_cli = app_dir / "dist" / "cli.js"
    src_cli = app_dir / "src" / "cli.ts"
    tsx_bin = app_dir / "node_modules" / ".bin" / "tsx"
    node = _node_bin()
    if dist_cli.is_file() and node:
        if not src_cli.is_file() or dist_cli.stat().st_mtime >= src_cli.stat().st_mtime:
            return [node, str(dist_cli)]
    if tsx_bin.is_file() and src_cli.is_file():
        return [str(tsx_bin), str(src_cli)]
    if dist_cli.is_file() and node:
        return [node, str(dist_cli)]
    raise TicketStoreError(
        "apps/ticket-store CLI not found under {} (set TICKET_STORE_CMD or build apps/ticket-store)".format(app_dir)
    )


def _parse_scalar(raw):
    text = raw.strip()
    if text == "" or text in ("null", "~"):
        return None
    if text == "true":
        return True
    if text == "false":
        return False
    if text.startswith('"') and text.endswith('"') and len(text) >= 2:
        try:
            return json.loads(text)
        except ValueError:
            return text[1:-1]
    if text.startswith("'") and text.endswith("'") and len(text) >= 2:
        return text[1:-1].replace("''", "'")
    if text.startswith("[") and text.endswith("]"):
        try:
            parsed = json.loads(text)
            if isinstance(parsed, list):
                return parsed
        except ValueError:
            inner = text[1:-1].strip()
            if not inner:
                return []
            return [_parse_scalar(part) for part in inner.split(",")]
    if re.fullmatch(r"-?[0-9]+", text):
        return int(text)
    if re.fullmatch(r"-?[0-9]+\.[0-9]+", text):
        return float(text)
    return text


def _parse_front_matter(fm_text):
    """Parse the flat + 1-level nested YAML front matter used by apps/ticket-store."""
    data = {}
    lines = fm_text.splitlines()
    idx = 0
    while idx < len(lines):
        line = lines[idx]
        if not line.strip() or line.lstrip().startswith("#"):
            idx += 1
            continue
        if line[0].isspace():
            idx += 1
            continue
        key, sep, rest = line.partition(":")
        if not sep:
            idx += 1
            continue
        key = key.strip()
        val_str = rest.strip()
        if val_str:
            data[key] = _parse_scalar(val_str)
            idx += 1
            continue
        # Block list or 1-level nested mapping.
        idx += 1
        items = []
        mapping = {}
        is_list = False
        is_map = False
        while idx < len(lines):
            sub = lines[idx]
            if not sub.strip() or sub.lstrip().startswith("#"):
                idx += 1
                continue
            if not sub[0].isspace():
                break
            stripped = sub.lstrip()
            if stripped.startswith("- "):
                is_list = True
                items.append(_parse_scalar(stripped[2:]))
            elif stripped == "-":
                is_list = True
                items.append(None)
            elif ":" in stripped:
                is_map = True
                sk, _, sv = stripped.partition(":")
                mapping[sk.strip()] = _parse_scalar(sv)
            idx += 1
        if is_list:
            data[key] = items
        elif is_map:
            data[key] = mapping
        else:
            data[key] = None
    return data


def budget_exempt_is_live(value, now=None):
    """True when a ticket's budget_exempt block exists and its optional `until` date has not passed."""
    if not isinstance(value, dict):
        return False
    until = value.get("until")
    if not until:
        return True
    if not isinstance(until, str):
        return False
    now = now or datetime.datetime.now(datetime.timezone.utc)
    raw = until.strip()
    try:
        if re.fullmatch(r"\d{4}-\d{2}-\d{2}", raw):
            end = datetime.datetime.fromisoformat(raw + "T23:59:59+00:00")
        else:
            end = datetime.datetime.fromisoformat(raw.replace("Z", "+00:00"))
            if end.tzinfo is None:
                end = end.replace(tzinfo=datetime.timezone.utc)
        return now <= end
    except ValueError:
        return False


def parse_ticket_text(text, path=None):
    match = FRONT_MATTER_RE.match(text)
    if not match:
        raise TicketStoreError("ticket file has no YAML front matter{}".format(f": {path}" if path else ""))
    fm_text, body = match.group(1), match.group(2)
    fm = _parse_front_matter(fm_text)
    tid = fm.get("id")
    title = fm.get("title")
    repo = fm.get("repo")
    ttype = fm.get("type")
    if not isinstance(tid, str) or not tid.strip():
        raise TicketStoreError("ticket front matter missing id{}".format(f": {path}" if path else ""))
    if not isinstance(title, str) or not title.strip():
        raise TicketStoreError("ticket front matter missing title{}".format(f": {path}" if path else ""))
    if not isinstance(repo, str) or not repo.strip():
        raise TicketStoreError("ticket front matter missing repo{}".format(f": {path}" if path else ""))
    if not isinstance(ttype, str) or not ttype.strip():
        raise TicketStoreError("ticket front matter missing type{}".format(f": {path}" if path else ""))
    state = str(fm.get("state") or "open").strip()
    issue = fm.get("issue") if isinstance(fm.get("issue"), str) and fm.get("issue").strip() else None
    issue_ref = issue_ref_from_url(issue) if issue else None
    slot_key = issue_ref if issue_ref else "ticket:{}".format(tid)
    raw_labels = fm.get("labels")
    labels = [str(item) for item in raw_labels if isinstance(item, str)] if isinstance(raw_labels, list) else []
    lower_labels = {item.lower() for item in labels}
    needs_owner = bool(fm.get("needs_owner") is True or fm.get("needs:owner") is True or "needs:owner" in lower_labels)
    if "mode:hitl" in lower_labels or str(fm.get("mode") or "").strip().lower() == "hitl":
        mode = "HITL"
    elif "mode:afk" in lower_labels or str(fm.get("mode") or "").strip().lower() == "afk":
        mode = "AFK"
    else:
        mode = "AFK"
    budget_exempt = (
        "efficiency:orchestrator" in lower_labels
        or budget_exempt_is_live(fm.get("budget_exempt"))
    )
    fingerprint = hashlib.sha256(text.encode("utf-8")).hexdigest()
    return {
        "id": tid,
        "slot_key": slot_key,
        "title": title,
        "repo": repo,
        "type": ttype,
        "state": state,
        "created": str(fm.get("created") or ""),
        "pinned": bool(fm.get("pinned") is True),
        "held": bool(fm.get("held") is True),
        "unblocks": list(fm.get("unblocks") or []) if isinstance(fm.get("unblocks"), list) else [],
        "blocked_by": list(fm.get("blocked_by") or []) if isinstance(fm.get("blocked_by"), list) else [],
        "issue": issue,
        "issue_ref": issue_ref,
        "is_store_only": issue is None,
        "labels": labels,
        "needs_owner": needs_owner,
        "mode": mode,
        "budget_exempt": budget_exempt,
        "budget_exempt_raw": fm.get("budget_exempt"),
        "saves": fm.get("saves"),
        "portfolio": bool(fm.get("portfolio") is True),
        "part_of_started_map": bool(fm.get("part_of_started_map") is True),
        "parent": fm.get("parent") if isinstance(fm.get("parent"), str) else None,
        "body": body.strip(),
        "raw_front_matter": fm_text,
        "raw_body": body,
        "front_matter": fm,
        "file": str(path) if path is not None else "",
        "fingerprint": fingerprint,
    }


def ticket_file_path(ticket_ref, ticket_dir=None):
    directory = resolve_ticket_dir(ticket_dir)
    if directory is None:
        raise TicketStoreError("ticket directory not configured or absent (set TICKET_DIR)")
    tid = normalise_ticket_id(ticket_ref)
    return directory / "{}.md".format(tid)


def read_ticket(ticket_ref, ticket_dir=None):
    path = ticket_file_path(ticket_ref, ticket_dir)
    if not path.is_file():
        raise TicketStoreError("ticket file not found: {}".format(path))
    return parse_ticket_text(path.read_text(encoding="utf-8"), path=path)


def list_tickets(ticket_dir=None):
    directory = resolve_ticket_dir(ticket_dir)
    if directory is None:
        return []
    tickets = []
    for entry in sorted(directory.iterdir()):
        if entry.is_file() and entry.suffix == ".md":
            tickets.append(parse_ticket_text(entry.read_text(encoding="utf-8"), path=entry))
    return tickets


def list_needs_owner(ticket_dir=None):
    """Open store-only tickets that need the owner, in backlog-labels needs-owner JSON shape."""
    items = []
    for ticket in list_tickets(ticket_dir):
        if not ticket["is_store_only"] or ticket["state"] == "closed":
            continue
        if not ticket["needs_owner"]:
            continue
        items.append({
            "slot_key": ticket["slot_key"],
            "id": ticket["id"],
            "source": "store",
            "repository": {"nameWithOwner": ticket["repo"]},
            "number": None,
            "title": ticket["title"],
            "url": "",
            "file": ticket["file"],
        })
    items.sort(key=lambda i: (i["repository"]["nameWithOwner"], i["slot_key"]))
    return items


def _run_refresh_cli(directory, dry_run=False):
    cmd = find_cli() + ["refresh", "--dir", str(directory), "--json"]
    if dry_run:
        cmd.append("--dry-run")
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, env=_cli_env(), timeout=120, check=False)
    except (OSError, subprocess.SubprocessError) as exc:
        raise TicketStoreError("ticket refresh failed to run: {}".format(exc))
    stdout = (proc.stdout or "").strip()
    if stdout:
        try:
            data = json.loads(stdout)
            if isinstance(data, dict) and "checked" in data and "errors" in data:
                return data
        except ValueError:
            pass
    detail = (proc.stderr or stdout or "exit {}".format(proc.returncode)).strip()
    raise TicketStoreError("ticket refresh failed (exit {}): {}".format(proc.returncode, detail))


def _store_checkout(directory):
    """(repo_root, relative ticket dir) when the directory sits in the acme-org/tracker checkout, else None."""
    if os.environ.get("TICKET_STORE_NO_GIT") == "1":
        return None
    top = subprocess.run(
        ["git", "-C", str(directory), "rev-parse", "--show-toplevel"], capture_output=True, text=True, check=False,
    )
    if top.returncode != 0:
        return None
    repo_root = Path(top.stdout.strip())
    remote = subprocess.run(
        ["git", "-C", str(repo_root), "config", "--get", "remote.origin.url"], capture_output=True, text=True, check=False,
    )
    if remote.returncode != 0 or not TICKET_STORE_REMOTE_RE.search(remote.stdout.strip()):
        return None
    try:
        rel = directory.resolve().relative_to(repo_root.resolve())
    except ValueError:
        return None
    return repo_root, rel


def _state_rewritten_text(original, change):
    """The original file with only its `state:` (and any changed `issue:`) line replaced, so the header stays byte-for-byte."""
    match = FRONT_MATTER_RE.match(original)
    if not match:
        raise TicketStoreError("ticket {} has no YAML front matter".format(change["id"]))
    fm_text = match.group(1)
    new_fm = _update_front_matter_key(fm_text, "state", "state: {}".format(change["to"]))
    if change.get("issue") and change["issue"] != parse_ticket_text(original).get("issue"):
        new_fm = _update_front_matter_key(new_fm, "issue", "issue: {}".format(json.dumps(change["issue"])))
    return original.replace(fm_text, new_fm, 1)


def _commit_store_states(worktree, rel, count):
    status = subprocess.run(
        ["git", "-C", str(worktree), "status", "--porcelain", "--", str(rel)],
        capture_output=True, text=True, check=False,
    )
    if status.returncode != 0 or not status.stdout.strip():
        return
    subprocess.run(["git", "-C", str(worktree), "add", "--", str(rel)], capture_output=True, text=True, check=False)
    commit = subprocess.run(
        ["git", "-C", str(worktree), "commit", "--only", "-m", "chore(tickets): refresh {} state(s) from GitHub".format(count), "--", str(rel)],
        capture_output=True, text=True, check=False,
    )
    if commit.returncode != 0:
        raise TicketStoreError("ticket refresh commit failed: {}".format(commit.stderr.strip() or commit.stdout.strip()))
    if os.environ.get("TICKET_STORE_NO_PUSH") == "1":
        return
    push = subprocess.run(
        ["git", "-C", str(worktree), "push", "origin", "HEAD:main"], capture_output=True, text=True, check=False,
    )
    if push.returncode != 0:
        print("ticket-store: warning: refresh push failed, the next refresh recomputes from origin/main: {}".format(
            push.stderr.strip()), file=sys.stderr)


def _refresh_in_store_worktree(repo_root, rel, dry_run=False):
    """Refresh against a detached worktree of origin/main, so the primary checkout is never written."""
    fetch = subprocess.run(
        ["git", "-C", str(repo_root), "fetch", "--quiet", "origin", "main"], capture_output=True, text=True, check=False,
    )
    if fetch.returncode != 0:
        raise TicketStoreError("ticket refresh: git fetch origin main failed: {}".format(fetch.stderr.strip()))
    scratch = Path(tempfile.mkdtemp(prefix="ticket-refresh-"))
    worktree = scratch / "store"
    add = subprocess.run(
        ["git", "-C", str(repo_root), "worktree", "add", "--detach", str(worktree), "origin/main"],
        capture_output=True, text=True, check=False,
    )
    if add.returncode != 0:
        shutil.rmtree(scratch, ignore_errors=True)
        raise TicketStoreError("ticket refresh: git worktree add failed: {}".format(add.stderr.strip()))
    try:
        tickets = worktree / rel
        originals = {path.name: path.read_text(encoding="utf-8") for path in tickets.glob("*.md")}
        result = _run_refresh_cli(tickets, dry_run=dry_run)
        if not dry_run and result.get("updated"):
            for change in result["updated"]:
                name = "{}.md".format(change["id"])
                if name in originals:
                    (tickets / name).write_text(_state_rewritten_text(originals[name], change), encoding="utf-8")
            _commit_store_states(worktree, rel, len(result["updated"]))
        return result
    finally:
        subprocess.run(
            ["git", "-C", str(repo_root), "worktree", "remove", "--force", str(worktree)],
            capture_output=True, text=True, check=False,
        )
        shutil.rmtree(scratch, ignore_errors=True)


def refresh_tickets(ticket_dir=None, dry_run=False):
    """Run `apps/ticket-store` `ticket refresh --json` so reopened/closed GitHub issues sync first.

    In the acme-org/tracker checkout the refresh runs against a worktree of origin/main and commits and
    pushes only its state changes, so the checkout never goes dirty. Elsewhere (and under TICKET_STORE_NO_GIT)
    it runs in place.
    """
    directory = resolve_ticket_dir(ticket_dir)
    if directory is None:
        return {"checked": 0, "skipped": 0, "updated": [], "errors": []}
    store = _store_checkout(directory)
    if store is None:
        return _run_refresh_cli(directory, dry_run=dry_run)
    return _refresh_in_store_worktree(store[0], store[1], dry_run=dry_run)


def verify_states(ticket_dir=None):
    """Compare each linked ticket's state on origin/main with its live GitHub issue. Returns (ok, lines)."""
    result = refresh_tickets(ticket_dir, dry_run=True)
    lines = [
        "{}: origin/main says {}, GitHub says {} ({})".format(c["id"], c["from"], c["to"], c["issue"])
        for c in result.get("updated") or []
    ]
    lines += ["{}: {} ({})".format(e["id"], e["error"], e["issue"]) for e in result.get("errors") or []]
    if not lines:
        lines = ["states match their issues: checked {}, skipped {}".format(result["checked"], result["skipped"])]
    return not (result.get("updated") or result.get("errors")), lines


def rank_tickets(ticket_dir=None, running_bugs=0, running_repos=()):
    """Run `apps/ticket-store` `ticket rank --json` with running bug count and running repos."""
    directory = resolve_ticket_dir(ticket_dir)
    if directory is None:
        return []
    cmd = find_cli() + ["rank", "--dir", str(directory), "--json", "--running-bugs", str(int(running_bugs))]
    for repo in sorted({r for r in (running_repos or ()) if isinstance(r, str) and r}):
        cmd += ["--running-repo", repo]
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, env=_cli_env(), timeout=120, check=False)
    except (OSError, subprocess.SubprocessError) as exc:
        raise TicketStoreError("ticket rank failed to run: {}".format(exc))
    if proc.returncode != 0:
        detail = (proc.stderr or proc.stdout or "exit {}".format(proc.returncode)).strip()
        raise TicketStoreError("ticket rank failed (exit {}): {}".format(proc.returncode, detail))
    try:
        data = json.loads(proc.stdout)
    except ValueError as exc:
        raise TicketStoreError("ticket rank returned invalid JSON: {}".format(exc))
    if not isinstance(data, list):
        raise TicketStoreError("ticket rank returned non-list JSON")
    return data


def _update_front_matter_key(fm_text, key, value_line):
    """Replace `key: ...` in place, add before end when value_line is not None, or remove when None."""
    lines = fm_text.splitlines()
    pattern = re.compile(r"^{}:\s*".format(re.escape(key)))
    out = []
    replaced = False
    idx = 0
    while idx < len(lines):
        line = lines[idx]
        if pattern.match(line):
            # Skip any indented continuation lines of this key.
            idx += 1
            while idx < len(lines) and lines[idx] and lines[idx][0].isspace():
                idx += 1
            if value_line is not None and not replaced:
                out.append(value_line)
                replaced = True
            continue
        out.append(line)
        idx += 1
    if value_line is not None and not replaced:
        out.append(value_line)
    return "\n".join(out)


def _remove_label_from_front_matter(fm_text, target_label):
    """Remove `target_label` from `labels:` in front matter (inline JSON list or block list)."""
    target_lower = target_label.lower()
    lines = fm_text.splitlines()
    out = []
    idx = 0
    while idx < len(lines):
        line = lines[idx]
        if re.match(r"^labels:\s*\[.*\]\s*$", line):
            _, _, rest = line.partition(":")
            parsed = _parse_scalar(rest)
            if isinstance(parsed, list):
                kept = [item for item in parsed if not (isinstance(item, str) and item.lower() == target_lower)]
                out.append("labels: " + json.dumps(kept))
                idx += 1
                continue
        if re.match(r"^labels:\s*$", line):
            out.append(line)
            idx += 1
            while idx < len(lines) and lines[idx] and lines[idx][0].isspace():
                stripped = lines[idx].lstrip()
                if stripped.startswith("- "):
                    val = _parse_scalar(stripped[2:])
                    if isinstance(val, str) and val.lower() == target_lower:
                        idx += 1
                        continue
                out.append(lines[idx])
                idx += 1
            continue
        out.append(line)
        idx += 1
    return "\n".join(out)


def _append_comment_block(raw_body, comment_text, author="deanjstone", at=None):
    stamp = at or datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    body = raw_body.rstrip("\n")
    comment = comment_text.strip()
    if not comment:
        return raw_body
    entry = "### {} {}\n\n{}\n".format(author, stamp, comment)
    if re.search(r"^## Comments\s*$", body, re.MULTILINE):
        return body + "\n\n" + entry
    if body:
        return body + "\n\n## Comments\n\n" + entry
    return "\n## Comments\n\n" + entry


def _write_ticket_atomic(path, fm_text, raw_body, tid):
    body_part = raw_body if raw_body.startswith("\n") else ("\n" + raw_body)
    text = "---\n{}\n---\n{}".format(fm_text.rstrip("\n"), body_part.lstrip("\n"))
    if not text.endswith("\n"):
        text += "\n"
    encoded = text.encode("utf-8")
    if len(encoded) > MAX_RECORD_BYTES:
        raise TicketStoreError(
            "ticket {} is {} bytes; the record limit is {} KB".format(tid, len(encoded), MAX_RECORD_BYTES // 1024)
        )
    fd, tmp_path = tempfile.mkstemp(prefix=".{}.".format(tid), suffix=".tmp", dir=str(path.parent))
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(encoded)
        os.replace(tmp_path, path)
    except Exception:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise
    return path


def _maybe_git_commit(path, message):
    """Commit (and push) a single ticket file directly to `main` when it lives in `acme-org/tracker`."""
    if os.environ.get("TICKET_STORE_NO_GIT") == "1":
        return
    top = subprocess.run(
        ["git", "-C", str(path.parent), "rev-parse", "--show-toplevel"],
        capture_output=True, text=True, check=False,
    )
    if top.returncode != 0:
        return
    repo_root = Path(top.stdout.strip())
    # The raw URL, not `remote get-url`: insteadOf rewrites the latter, and the guard reads the raw one too.
    remote = subprocess.run(
        ["git", "-C", str(repo_root), "config", "--get", "remote.origin.url"],
        capture_output=True, text=True, check=False,
    )
    if remote.returncode != 0 or not TICKET_STORE_REMOTE_RE.search(remote.stdout.strip()):
        return
    # A worker runs in a detached worktree (config#2453), so HEAD may be detached; the commit goes on HEAD
    # and reaches main through `HEAD:main`. Any other named branch stays uncommitted.
    branch = subprocess.run(
        ["git", "-C", str(repo_root), "rev-parse", "--abbrev-ref", "HEAD"],
        capture_output=True, text=True, check=False,
    )
    if branch.returncode != 0 or branch.stdout.strip() not in ("main", "HEAD"):
        return
    try:
        rel = path.resolve().relative_to(repo_root.resolve())
    except ValueError:
        return
    if not rel.parts or rel.parts[0] != "tickets":
        return
    subprocess.run(["git", "-C", str(repo_root), "add", "--", str(rel)], capture_output=True, text=True, check=False)
    diff = subprocess.run(
        ["git", "-C", str(repo_root), "diff", "--cached", "--quiet", "--", str(rel)],
        capture_output=True, text=True, check=False,
    )
    if diff.returncode == 0:
        return
    commit = subprocess.run(
        ["git", "-C", str(repo_root), "commit", "--only", "-m", message, "--", str(rel)],
        capture_output=True, text=True, check=False,
    )
    if commit.returncode != 0:
        print("ticket-store: warning: git commit of {} failed: {}".format(rel, commit.stderr.strip()), file=sys.stderr)
        return
    if os.environ.get("TICKET_STORE_NO_PUSH") != "1":
        _push_head_to_store_main(repo_root, rel)


def _push_head_to_store_main(repo_root, rel):
    """Rebase the new ticket commit onto the fetched store main, then push HEAD to it (config#2453).

    `HEAD:main` is explicit: a bare `push origin main` pushes the local `main` ref, which a detached worker
    checkout does not hold. A rebase that conflicts is aborted and reported, never forced."""
    fetch = subprocess.run(
        ["git", "-C", str(repo_root), "fetch", "-q", "origin", "main"],
        capture_output=True, text=True, check=False,
    )
    if fetch.returncode != 0:
        print("ticket-store: warning: git fetch for {} failed: {}".format(rel, fetch.stderr.strip()), file=sys.stderr)
        return
    behind = subprocess.run(
        ["git", "-C", str(repo_root), "merge-base", "--is-ancestor", "origin/main", "HEAD"],
        capture_output=True, text=True, check=False,
    )
    if behind.returncode != 0:
        rebase = subprocess.run(
            ["git", "-C", str(repo_root), "rebase", "-q", "origin/main"],
            capture_output=True, text=True, check=False,
        )
        if rebase.returncode != 0:
            subprocess.run(["git", "-C", str(repo_root), "rebase", "--abort"], capture_output=True, text=True, check=False)
            print("ticket-store: warning: rebase of {} onto origin/main failed; not pushed".format(rel), file=sys.stderr)
            return
    push = subprocess.run(
        ["git", "-C", str(repo_root), "push", "origin", "HEAD:main"],
        capture_output=True, text=True, check=False,
    )
    if push.returncode != 0:
        print("ticket-store: warning: git push of {} failed: {}".format(rel, push.stderr.strip()), file=sys.stderr)


def append_comment(ticket_ref, comment_text, ticket_dir=None, author="deanjstone", at=None, commit=True):
    ticket = read_ticket(ticket_ref, ticket_dir)
    path = Path(ticket["file"])
    new_body = _append_comment_block(ticket["raw_body"], comment_text, author=author, at=at)
    _write_ticket_atomic(path, ticket["raw_front_matter"], new_body, ticket["id"])
    if commit:
        _maybe_git_commit(path, "chore(tickets): comment on {}".format(ticket["slot_key"]))
    return path


def set_needs_owner(ticket_ref, value, comment_text=None, ticket_dir=None, author="deanjstone", at=None, commit=True):
    ticket = read_ticket(ticket_ref, ticket_dir)
    path = Path(ticket["file"])
    fm = ticket["raw_front_matter"]
    if value:
        fm = _update_front_matter_key(fm, "needs_owner", "needs_owner: true")
    else:
        fm = _update_front_matter_key(fm, "needs_owner", None)
        fm = _remove_label_from_front_matter(fm, "needs:owner")
    new_body = (
        _append_comment_block(ticket["raw_body"], comment_text, author=author, at=at)
        if comment_text
        else ticket["raw_body"]
    )
    _write_ticket_atomic(path, fm, new_body, ticket["id"])
    if commit:
        verb = "mark needs:owner" if value else "clear needs:owner"
        _maybe_git_commit(path, "chore(tickets): {} on {}".format(verb, ticket["slot_key"]))
    return path


def close_ticket(ticket_ref, comment_text=None, ticket_dir=None, author="deanjstone", at=None, commit=True):
    ticket = read_ticket(ticket_ref, ticket_dir)
    path = Path(ticket["file"])
    fm = _update_front_matter_key(ticket["raw_front_matter"], "state", "state: closed")
    fm = _update_front_matter_key(fm, "needs_owner", None)
    fm = _remove_label_from_front_matter(fm, "needs:owner")
    new_body = (
        _append_comment_block(ticket["raw_body"], comment_text, author=author, at=at)
        if comment_text
        else ticket["raw_body"]
    )
    _write_ticket_atomic(path, fm, new_body, ticket["id"])
    if commit:
        _maybe_git_commit(path, "chore(tickets): close {}".format(ticket["slot_key"]))
    return path


def has_resolution_comment(ticket):
    return bool(RESOLUTION_RE.search(ticket.get("raw_body") or ""))


def has_resolution_receipt(ticket_ref, ticket_dir=None):
    ticket = read_ticket(ticket_ref, ticket_dir)
    return RECEIPT_RESOLUTION in (ticket.get("raw_body") or "")


def verify_resolution(ticket_ref, ticket_dir=None):
    try:
        ticket = read_ticket(ticket_ref, ticket_dir)
    except TicketStoreError as exc:
        return False, "resolution {}: {}".format(ticket_ref, exc)
    key = ticket["slot_key"]
    if ticket["state"] == "closed":
        return False, "resolution {}: state is closed, a worker leaves the ticket open for the orchestrator".format(key)
    if not has_resolution_comment(ticket):
        return False, "resolution {}: no Resolution comment on the ticket".format(key)
    return True, "resolution {}: open, with a Resolution comment".format(key)


def verify_closed(ticket_ref, ticket_dir=None):
    try:
        ticket = read_ticket(ticket_ref, ticket_dir)
    except TicketStoreError as exc:
        return False, "closed {}: {}".format(ticket_ref, exc)
    key = ticket["slot_key"]
    if ticket["state"] != "closed":
        return False, "closed {}: state is {}".format(key, ticket["state"])
    if not has_resolution_comment(ticket):
        return False, "closed {}: closed without a Resolution comment".format(key)
    return True, "closed {}: closed, with a Resolution comment".format(key)


def _read_body_file(path):
    try:
        return Path(path).read_text(encoding="utf-8")
    except OSError as exc:
        raise TicketStoreError("cannot read body file {}: {}".format(path, exc))


def main(argv=None):
    parser = argparse.ArgumentParser(prog="ticket_store.py")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_show = sub.add_parser("show")
    p_show.add_argument("ticket")
    p_show.add_argument("--dir", dest="ticket_dir")
    p_show.add_argument("--field")
    p_show.add_argument("--json", action="store_true")

    p_no = sub.add_parser("needs-owner")
    p_no.add_argument("ticket")
    group = p_no.add_mutually_exclusive_group(required=True)
    group.add_argument("--set", action="store_true", dest="set_flag")
    group.add_argument("--clear", action="store_true", dest="clear_flag")
    p_no.add_argument("--comment-file")
    p_no.add_argument("--dir", dest="ticket_dir")
    p_no.add_argument("--no-commit", action="store_true")

    p_comment = sub.add_parser("comment")
    p_comment.add_argument("ticket")
    p_comment.add_argument("--body-file", required=True)
    p_comment.add_argument("--dir", dest="ticket_dir")
    p_comment.add_argument("--no-commit", action="store_true")

    p_close = sub.add_parser("close")
    p_close.add_argument("ticket")
    p_close.add_argument("--body-file")
    p_close.add_argument("--dir", dest="ticket_dir")
    p_close.add_argument("--no-commit", action="store_true")

    for name in ("verify-resolution", "verify-closed", "has-receipt", "fingerprint"):
        p_check = sub.add_parser(name)
        p_check.add_argument("ticket")
        p_check.add_argument("--dir", dest="ticket_dir")

    p_refresh = sub.add_parser("refresh")
    p_refresh.add_argument("--dir", dest="ticket_dir")
    p_refresh.add_argument("--dry-run", action="store_true")

    p_states = sub.add_parser("verify-states")
    p_states.add_argument("--dir", dest="ticket_dir")

    p_rank = sub.add_parser("rank")
    p_rank.add_argument("--dir", dest="ticket_dir")
    p_rank.add_argument("--running-bugs", type=int, default=0)
    p_rank.add_argument("--running-repo", action="append", default=[])

    args = parser.parse_args(argv)
    try:
        if args.cmd == "show":
            ticket = read_ticket(args.ticket, args.ticket_dir)
            if args.field:
                val = ticket.get(args.field)
                if isinstance(val, bool):
                    print("true" if val else "false")
                elif isinstance(val, (list, dict)):
                    print(json.dumps(val))
                elif val is None:
                    print("")
                else:
                    print(val)
            else:
                out = {k: v for k, v in ticket.items() if k not in ("raw_front_matter", "raw_body", "front_matter")}
                print(json.dumps(out, indent=2))
            return 0
        if args.cmd == "needs-owner":
            comment = _read_body_file(args.comment_file) if args.comment_file else None
            path = set_needs_owner(
                args.ticket,
                bool(args.set_flag),
                comment_text=comment,
                ticket_dir=args.ticket_dir,
                commit=not args.no_commit,
            )
            print(str(path))
            return 0
        if args.cmd == "comment":
            path = append_comment(
                args.ticket,
                _read_body_file(args.body_file),
                ticket_dir=args.ticket_dir,
                commit=not args.no_commit,
            )
            print(str(path))
            return 0
        if args.cmd == "close":
            comment = _read_body_file(args.body_file) if args.body_file else None
            path = close_ticket(
                args.ticket,
                comment_text=comment,
                ticket_dir=args.ticket_dir,
                commit=not args.no_commit,
            )
            print(str(path))
            return 0
        if args.cmd == "verify-resolution":
            ok, msg = verify_resolution(args.ticket, args.ticket_dir)
            print(msg)
            return 0 if ok else 1
        if args.cmd == "verify-closed":
            ok, msg = verify_closed(args.ticket, args.ticket_dir)
            print(msg)
            return 0 if ok else 1
        if args.cmd == "has-receipt":
            return 0 if has_resolution_receipt(args.ticket, args.ticket_dir) else 1
        if args.cmd == "fingerprint":
            ticket = read_ticket(args.ticket, args.ticket_dir)
            print(ticket["fingerprint"])
            return 0
        if args.cmd == "refresh":
            print(json.dumps(refresh_tickets(args.ticket_dir, dry_run=args.dry_run)))
            return 0
        if args.cmd == "verify-states":
            ok, lines = verify_states(args.ticket_dir)
            print("\n".join(lines))
            return 0 if ok else 1
        if args.cmd == "rank":
            print(json.dumps(rank_tickets(args.ticket_dir, running_bugs=args.running_bugs, running_repos=args.running_repo)))
            return 0
    except TicketStoreError as exc:
        print("ticket-store: {}".format(exc), file=sys.stderr)
        return 1
    return 2


if __name__ == "__main__":
    sys.exit(main())
