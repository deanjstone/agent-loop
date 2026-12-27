#!/usr/bin/env python3
"""A loop-state read that prints only the fields asked for (config#2492).

  loop-state-fields.py [--tool status_read] [--role direction] <path> [<path> ...]

A `status_read` result is 7k characters and the owner-chat caller needs about six fields of it.
This makes the same call as the MCP tool (hooks/directives_effective.fetch_tool_result) and
prints one compact JSON object keyed by the paths given: `pressure.weekly_pace` reads
result["pressure"]["weekly_pace"], `slots` a whole object. A path the result does not have is
null, never dropped. The unfiltered MCP call is unchanged and still gives full detail.

Defaults: tool status_read, role direction (the owner chat's token). Exit 0 on success, 1 with
a `loop-state-fields:` line on stderr when the read fails, 64 on usage.

Test seam: LOOP_STATE_RESULT_FILE reads the result from that JSON file instead of loop-state.
"""

import argparse
import json
import os
import sys
from pathlib import Path


def pick(result, path):
    """The value at a dotted path, or None when any step is missing."""
    node = result
    for step in path.split("."):
        if isinstance(node, dict) and step in node:
            node = node[step]
        else:
            return None
    return node


def load_result(tool, role):
    override = os.environ.get("LOOP_STATE_RESULT_FILE")
    if override:
        return json.loads(Path(override).read_text())
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "hooks"))
    import directives_effective

    return directives_effective.fetch_tool_result(tool=tool, role=role)


def main(argv):
    parser = argparse.ArgumentParser(prog="loop-state-fields.py", add_help=True)
    parser.add_argument("--tool", default="status_read")
    parser.add_argument("--role", default="direction")
    parser.add_argument("paths", nargs="+", metavar="path")
    try:
        args = parser.parse_args(argv)
    except SystemExit as stop:
        return 64 if stop.code else 0
    try:
        result = load_result(args.tool, args.role)
    except (OSError, ValueError) as exc:
        sys.stderr.write(f"loop-state-fields: {str(exc) or type(exc).__name__}\n")
        return 1
    sys.stdout.write(json.dumps({path: pick(result, path) for path in args.paths}, separators=(",", ":")) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
