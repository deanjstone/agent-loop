#!/usr/bin/env python3
"""JSONC-safe registration of an MCP server under mcp.servers in OpenCode config (config#2139).

Usage:
  opencode-mcp-register.py [--dry-run] <config-path> <server-name> --command <cmd> [args...]
  opencode-mcp-register.py --check <config-path> <server-name>

Preserves comments and formatting when inserting a top-level `mcp` block into an existing
JSONC file (such as ~/.config/opencode/opencode.jsonc). Never overwrites an existing entry
under mcp.servers.<server-name>. Refuses invalid JSONC without modifying the target file.
"""

from __future__ import annotations

import json
import os
import re
import sys
import tempfile
from pathlib import Path


def strip_jsonc(raw: str) -> str:
    """Remove // and /* */ comments and trailing commas outside JSON string literals."""
    out: list[str] = []
    i = 0
    n = len(raw)
    in_str = False
    while i < n:
        ch = raw[i]
        if in_str:
            out.append(ch)
            if ch == "\\" and i + 1 < n:
                out.append(raw[i + 1])
                i += 2
                continue
            if ch == '"':
                in_str = False
            i += 1
            continue
        if ch == '"':
            in_str = True
            out.append(ch)
            i += 1
            continue
        if ch == "/" and i + 1 < n and raw[i + 1] == "/":
            i += 2
            while i < n and raw[i] != "\n":
                i += 1
            continue
        if ch == "/" and i + 1 < n and raw[i + 1] == "*":
            i += 2
            while i + 1 < n and not (raw[i] == "*" and raw[i + 1] == "/"):
                if raw[i] == "\n":
                    out.append("\n")
                i += 1
            if i + 1 >= n:
                raise ValueError("unterminated block comment")
            i += 2
            continue
        out.append(ch)
        i += 1

    text = "".join(out)
    # Strip trailing commas outside strings before } or ].
    cleaned: list[str] = []
    in_str = False
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        if in_str:
            cleaned.append(ch)
            if ch == "\\" and i + 1 < n:
                cleaned.append(text[i + 1])
                i += 2
                continue
            if ch == '"':
                in_str = False
            i += 1
            continue
        if ch == '"':
            in_str = True
            cleaned.append(ch)
            i += 1
            continue
        if ch == ",":
            j = i + 1
            while j < n and text[j] in " \t\r\n":
                j += 1
            if j < n and text[j] in "}]":
                i += 1
                continue
        cleaned.append(ch)
        i += 1
    return "".join(cleaned)


def parse_jsonc(raw: str) -> dict:
    data = json.loads(strip_jsonc(raw))
    if not isinstance(data, dict):
        raise ValueError("top-level JSONC value must be an object")
    return data


def insert_mcp_block_preserving_jsonc(raw: str, server_name: str, entry: dict) -> str:
    """Insert top-level `mcp` block before the final closing brace while keeping comments intact."""
    close_idx = raw.rfind("}")
    if close_idx == -1:
        raise ValueError("missing closing brace")

    prefix = raw[:close_idx]
    suffix = raw[close_idx:]

    # Find last meaningful token before final `}` (skipping whitespace and // comments).
    stripped = strip_jsonc(prefix).rstrip()
    needs_comma = bool(stripped) and not stripped.endswith("{") and not stripped.endswith(",")

    # If we need a comma, insert it right after the last non-whitespace/non-comment character.
    # For safety, if a trailing // comment sits on the last line without a comma, fall back to
    # checking whether the stripped prefix ends with a value token.
    if needs_comma:
        # Walk backwards over whitespace and comment-only lines.
        lines = prefix.splitlines(keepends=True)
        inserted = False
        for idx in range(len(lines) - 1, -1, -1):
            line = lines[idx]
            code_part = strip_jsonc(line).rstrip()
            if not code_part:
                continue
            if code_part.endswith(",") or code_part.endswith("{"):
                inserted = True
                break
            # Find where the code ends before any trailing // comment or whitespace.
            in_str = False
            comment_pos = len(line)
            k = 0
            while k < len(line):
                c = line[k]
                if in_str:
                    if c == "\\" and k + 1 < len(line):
                        k += 2
                        continue
                    if c == '"':
                        in_str = False
                    k += 1
                    continue
                if c == '"':
                    in_str = True
                    k += 1
                    continue
                if c == "/" and k + 1 < len(line) and line[k + 1] == "/":
                    comment_pos = k
                    break
                k += 1
            head = line[:comment_pos].rstrip()
            tail = line[len(head) :]
            lines[idx] = head + "," + tail
            inserted = True
            break
        if not inserted:
            raise ValueError("could not locate insertion point for comma")
        prefix = "".join(lines)

    if prefix and not prefix.endswith("\n"):
        prefix += "\n"

    block = json.dumps({"servers": {server_name: entry}}, indent=2)
    indented = "\n".join("  " + ln for ln in block.splitlines())
    mcp_fragment = f'  "mcp": {indented.lstrip()}'
    result = f"{prefix}{mcp_fragment}\n{suffix}"
    if not result.endswith("\n"):
        result += "\n"
    return result


def atomic_write(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    mode = None
    if path.exists():
        mode = path.stat().st_mode & 0o777
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=str(path.parent))
    tmp_path = Path(tmp_name)
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="") as handle:
            handle.write(content)
        if mode is not None:
            os.chmod(tmp_path, mode)
        os.replace(tmp_path, path)
    except Exception:
        try:
            tmp_path.unlink(missing_ok=True)
        except OSError:
            pass
        raise


def usage() -> int:
    sys.stderr.write(
        "usage: opencode-mcp-register.py [--dry-run] [--no-codemode] <config-path> <server-name> --command <cmd> [args...]\n"
        "       opencode-mcp-register.py --check <config-path> <server-name>\n"
    )
    return 2


def main(argv: list[str]) -> int:
    dry_run = False
    check_only = False
    no_codemode = False
    pos: list[str] = []
    command: list[str] = []

    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg == "--dry-run":
            dry_run = True
            i += 1
        elif arg == "--check":
            check_only = True
            i += 1
        elif arg == "--no-codemode":
            no_codemode = True
            i += 1
        elif arg == "--command":
            command = argv[i + 1 :]
            break
        elif arg in ("-h", "--help"):
            usage()
            return 0
        else:
            pos.append(arg)
            i += 1

    if len(pos) != 2:
        return usage()

    cfg_path = Path(pos[0])
    server_name = pos[1]

    if check_only:
        if not cfg_path.is_file():
            sys.stderr.write(f"opencode-mcp-register: missing {cfg_path}\n")
            return 1
        try:
            data = parse_jsonc(cfg_path.read_text(encoding="utf-8"))
        except Exception as exc:
            sys.stderr.write(f"opencode-mcp-register: invalid JSONC in {cfg_path}: {exc}\n")
            return 1
        servers = (data.get("mcp") or {}).get("servers") if isinstance(data.get("mcp"), dict) else None
        if isinstance(servers, dict) and server_name in servers:
            return 0
        sys.stderr.write(f"opencode-mcp-register: {server_name} not registered in {cfg_path}\n")
        return 1

    if not command:
        sys.stderr.write("opencode-mcp-register: --command requires at least one argument\n")
        return 2

    entry: dict[str, object] = {"type": "local", "command": command}
    if no_codemode:
        entry["codemode"] = False

    raw = ""
    has_content = False
    if cfg_path.exists():
        raw = cfg_path.read_text(encoding="utf-8")
        if raw.strip():
            has_content = True
            try:
                data = parse_jsonc(raw)
            except Exception as exc:
                sys.stderr.write(f"opencode-mcp-register: {cfg_path} is not valid JSONC ({exc}) — left untouched\n")
                return 1
            mcp = data.get("mcp")
            if isinstance(mcp, dict):
                servers = mcp.get("servers")
                if isinstance(servers, dict) and server_name in servers:
                    print(f"{server_name} already registered in {cfg_path}")
                    return 0
        else:
            data = {}
    else:
        data = {}

    if dry_run:
        print(f"  [dry-run] register {server_name} in {cfg_path}")
        return 0

    if not has_content:
        new_data = {
            "$schema": "https://opencode.ai/config.json",
            "mcp": {"servers": {server_name: entry}},
        }
        new_text = json.dumps(new_data, indent=2) + "\n"
    elif "mcp" not in data:
        new_text = insert_mcp_block_preserving_jsonc(raw, server_name, entry)
    else:
        mcp_obj = data.get("mcp")
        if not isinstance(mcp_obj, dict):
            sys.stderr.write(f"opencode-mcp-register: top-level mcp in {cfg_path} is not an object — left untouched\n")
            return 1
        servers_obj = mcp_obj.get("servers")
        if servers_obj is None:
            servers_obj = {}
            mcp_obj["servers"] = servers_obj
        if not isinstance(servers_obj, dict):
            sys.stderr.write(f"opencode-mcp-register: mcp.servers in {cfg_path} is not an object — left untouched\n")
            return 1
        servers_obj[server_name] = entry
        new_text = json.dumps(data, indent=2) + "\n"

    # Validate before writing so we never corrupt the target file.
    try:
        verified = parse_jsonc(new_text)
        v_servers = verified.get("mcp", {}).get("servers", {})
        if v_servers.get(server_name) != entry:
            raise ValueError("verification mismatch after insertion")
    except Exception as exc:
        sys.stderr.write(f"opencode-mcp-register: generated invalid config ({exc}) — left untouched\n")
        return 1

    atomic_write(cfg_path, new_text)
    print(f"{server_name} registered in {cfg_path}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
