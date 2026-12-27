#!/usr/bin/env bash
# Daily label sweep for the Argus Ecosystem Backlog (ADR-011, argus#424; labels
# since example_conf#566).
#
# Runs `backlog-labels.py sweep`, which:
#   - creates no label (`backlog-labels.py sync` is the one label writer, example_conf#1323):
#     it warns about a repo that lacks the wave/mode labels and about a name the code
#     reads that exists in no repo;
#   - gives every open issue with no wave:* label its filing wave: `wave:later`
#     in every repo (example_conf#628, example_conf#1400);
#   - places each issue filed since the last sweep in W1, W2 or Later with one
#     headless `claude -p --model sonnet` call per issue (example_conf#629). It
#     never moves an issue already placed, never touches wave:held, and a failed
#     call leaves the issue in Later with a ⚠️ line;
#   - reports issues with no mode and conflicting wave labels.
#
# The name is historical: until the cutover (example_conf#574) this also added
# open issues to project board deanjstone/projects/2. The board is closed and is
# neither read nor written.
#
# Stdout is heartbeat-ready: one line per finding, each starting with a status
# glyph, for session-tasks-daily.sh to relay as-is. Diagnostics go to stderr.
# Exits 1 when the sweep fails, so an unread backlog never looks like "nothing
# to do".
#
# BOARD_DRY_RUN=1 reads everything and writes nothing.
set -uo pipefail

OWNER="${BOARD_PROJECT_OWNER:-deanjstone}"
DRY_RUN="${BOARD_DRY_RUN:-0}"

PATH="${HOME}/.local/bin:${PATH}"
export PATH
GH_BIN="${GH_BIN:-$(command -v gh || true)}"

if [[ -z "$GH_BIN" ]]; then
  echo "[board-wave-sweep] ERROR: gh not found (checked ~/.local/bin and PATH)." >&2
  exit 1
fi

LABELS_SCRIPT="${BACKLOG_LABELS_SCRIPT:-$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/backlog-labels.py}"

args=(sweep)
[[ "$DRY_RUN" == "1" ]] && args+=(--dry-run)
status=0
GH_BIN="$GH_BIN" BACKLOG_OWNER="$OWNER" python3 "$LABELS_SCRIPT" "${args[@]}" || status=$?
if [[ "$status" -ne 0 ]]; then
  echo "❌ label-sweep — failed (exit ${status}); see the log for backlog-labels.py's error"
  exit 1
fi
exit 0
