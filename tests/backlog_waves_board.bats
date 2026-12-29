load test_helper.bash

setup() {
  REPO_ROOT="$(repo_root)"
  SCRIPT="$REPO_ROOT/envs/wsl2/skills/backlog-waves/scripts/board.py"
  setup_fake_home
  mkdir -p "$HOME/bin"
  PATH="$HOME/bin:$PATH"
  # A fixture, not the live waves.json: its names change every wave.
  export BACKLOG_WAVES_META="$HOME/waves.json"
  cat > "$BACKLOG_WAVES_META" <<'JSON'
{
  "defaults": {"stale_later_days": 90},
  "waves": {
    "W1": {"name": "Red machine"},
    "W2": {"name": "Forks"}
  }
}
JSON
}

teardown() {
  teardown_fake_home
}

# Writes a fake backlog-labels.py whose `rows` output is the JSON list [$1].
# board.py reads the labelled backlog through it (example_conf#566); every call's
# argv goes to $HOME/labels-calls.log. A fake gh logs to $HOME/gh-calls.log, so a
# test can prove board.py itself never calls gh.
make_gh() {
  cat > "$HOME/backlog-labels.py" <<PY
import sys
open("$HOME/labels-calls.log", "a").write(" ".join(sys.argv[1:]) + "\\n")
print("""[$1]""")
PY
  export BACKLOG_LABELS_SCRIPT="$HOME/backlog-labels.py"
  printf '#!/usr/bin/env bash\necho "$*" >>"%s/gh-calls.log"\nexit 1\n' "$HOME" >"$HOME/bin/gh"
  chmod +x "$HOME/bin/gh"
}

# One open issue, as backlog-labels.py rows emits it.
#   $1 number  $2 state  $3 wave (empty for none)  $4 unused (was closedAt)
#   $5 unused  $6 repo name (optional, default argus)
#   $7 updatedAt (optional, default 2026-09-28T00:00:00Z)
#   $8 open blocker number (optional; an OPEN argus issue gating this one)
#   $9 parent issue number (optional; an argus issue this is a sub-issue of)
#   $10 mode (optional; AFK or HITL; omit for none)
#   $11 category (optional; "Wayfinder Map" marks a map)
item() {
  local blockers=""
  [ -n "${8:-}" ] && blockers="{\"repo\":\"deanjstone/argus\",\"number\":$8,\"state\":\"OPEN\"}"
  local parent=""
  [ -n "${9:-}" ] && parent="argus#$9"
  cat <<JSON
{"repo":"deanjstone/${6:-argus}","number":$1,"title":"issue $1","state":"$2",
 "updated_at":"${7:-2026-09-28T00:00:00Z}","wave":"$3","mode":"${10:-}",
 "wave_labels":[],"assignees":[],"blocked_by":[$blockers],"parent":"$parent",
 "category":"${11:-}","parent_is_map":$([ -n "${9:-}" ] && echo true || echo false)}
JSON
}

@test "render and close-wave are no longer commands" {
  make_gh "$(item 343 OPEN W1 null)"
  local command
  for command in render close-wave; do
    run python3 "$SCRIPT" "$command"
    [ "$status" -ne 0 ] || { echo "case: $command" >&2; return 1; }
    [[ "$output" == *"unknown command '$command'"* ]] || { echo "case: $command" >&2; return 1; }
  done
}

@test "dump emits wave, state, ref and title, with the ref in column 3" {
  make_gh "$(item 100 OPEN W1 null ci-red)"
  run python3 "$SCRIPT" dump
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | awk -F'\t' '{print $3}')" = "argus#100" ]
  [ "$(echo "$output" | awk -F'\t' '{print NF}')" = "4" ]
}

# ---- rolling waves (ADR-011) ----------------------------------------------

@test "next picks the lowest W<n>, ignoring old-* and Later" {
  make_gh "$(item 200 OPEN old-W0 null),$(item 201 OPEN Later null),$(item 202 OPEN Later null),$(item 203 OPEN W3 null),$(item 204 OPEN W2 null),$(item 205 OPEN W10 null)"
  run python3 "$SCRIPT" next
  [ "$status" -eq 0 ]
  [[ "$output" == *"Current wave: W2 — 1 open, 1 takeable"* ]]
  [[ "$output" == *"argus#204"* ]]
  [[ "$output" != *"argus#200"* ]]
  [[ "$output" != *"argus#201"* ]]
  [[ "$output" != *"argus#202"* ]]
  [[ "$output" != *"argus#203"* ]]
  [[ "$output" == *"1 in W3 (Next)"* ]]
  [[ "$output" == *"2 in Later"* ]]
  [[ "$output" != *"Triage"* ]]
}

@test "next skips a W<n> whose issues are all closed" {
  make_gh "$(item 220 CLOSED W1 2026-09-10T00:00:00Z),$(item 221 OPEN W2 null)"
  run python3 "$SCRIPT" next
  [ "$status" -eq 0 ]
  [[ "$output" == *"Current wave: W2"* ]]
}

@test "next holds back an issue with an open native blocker" {
  make_gh "$(item 230 OPEN W1 null "" argus "" 999),$(item 231 OPEN W1 null)"
  run python3 "$SCRIPT" next
  [ "$status" -eq 0 ]
  [[ "$output" == *"Current wave: W1 — 2 open, 1 takeable"* ]]
  [[ "$output" == *"blocked by argus#999"* ]]
}

@test "next tags each takeable issue with its Execution Mode, or unset when it has none" {
  make_gh "$(item 260 OPEN W1 null "" argus "" "" "" AFK),$(item 261 OPEN W1 null "" argus "" "" "" HITL),$(item 263 OPEN W1 null)"
  run python3 "$SCRIPT" next
  [ "$status" -eq 0 ]
  [[ "$output" == *"argus#260"*"issue 260  [mode: AFK]"* ]]
  [[ "$output" == *"argus#261"*"issue 261  [mode: HITL]"* ]]
  [[ "$output" == *"issue 263  [mode: unset]"* ]]
}

@test "next says so when no numbered wave has open work" {
  make_gh "$(item 240 OPEN Later null),$(item 241 CLOSED old-W1 2026-09-10T00:00:00Z)"
  run python3 "$SCRIPT" next
  [ "$status" -eq 0 ]
  [[ "$output" == *"No numbered wave has an open issue"* ]]
}

@test "drift flags a seeded stale Later item, leaves a fresh one alone, and treats exactly 90 days untouched as stale" {
  export BACKLOG_WAVES_NOW=2026-09-29T00:00:00Z
  make_gh "$(item 250 OPEN Later null "" argus 2026-06-01T00:00:00Z "" "" AFK),$(item 251 OPEN Later null "" argus 2026-09-20T00:00:00Z "" "" AFK)"
  run python3 "$SCRIPT" drift
  [ "$status" -eq 0 ]
  [[ "$output" == *"Stale in Later — 1 untouched for 90+ days"* ]]
  [[ "$output" == *"argus#250"* ]]
  [[ "$output" != *"argus#251"* ]]

  make_gh "$(item 255 OPEN Later null "" argus 2026-07-01T00:00:00Z)"
  run python3 "$SCRIPT" drift
  [ "$status" -eq 0 ] || { echo "case: exactly 90 days" >&2; return 1; }
  [[ "$output" == *"Stale in Later — 1 untouched for 90+ days"*"argus#255"* ]] || { echo "case: exactly 90 days" >&2; return 1; }
}

@test "cut-next proposes a new Next from Later once Current is the only wave, and prunes stale" {
  export BACKLOG_WAVES_NOW=2026-09-29T00:00:00Z
  make_gh "$(item 290 OPEN W2 null),$(item 291 CLOSED W1 null),$(item 292 OPEN Later null "" argus 2026-09-01T00:00:00Z),$(item 293 OPEN Later null "" argus 2026-09-20T00:00:00Z),$(item 294 OPEN Later null "" argus 2026-05-01T00:00:00Z)"
  run python3 "$SCRIPT" cut-next
  [ "$status" -eq 0 ]
  [[ "$output" == *"Current: W2"* ]]
  [[ "$output" == *"1. Cut a new Next wave (W3) from Later."* ]]
  [[ "$output" == *"Add W3 to waves.json with a name."* ]]
  # candidates are non-stale Later items, oldest-updated first
  [[ "$output" == *"argus#292"*"argus#293"*"2. Prune"* ]]
  [[ "$output" == *"2. Prune Later — 1 untouched"*"argus#294"* ]]
  [[ "$output" != *"Carry over"* ]]
  [[ "$output" != *"Goal"* ]]
}

@test "cut-next lists every non-stale Later candidate, with no size limit" {
  export BACKLOG_WAVES_NOW=2026-09-29T00:00:00Z
  local items=("$(item 400 OPEN W1 null)")
  for n in $(seq 401 425); do items+=("$(item "$n" OPEN Later null "" argus 2026-09-20T00:00:00Z)"); done
  make_gh "$(IFS=,; echo "${items[*]}")"
  run python3 "$SCRIPT" cut-next
  [ "$status" -eq 0 ]
  [[ "$output" == *"25 non-stale Later candidate(s)"* ]]
  for n in $(seq 401 425); do [[ "$output" == *"argus#$n "* ]]; done
  [[ "$output" != *"more not shown"* ]]
}

@test "cut-next does not cut a third wave while Next exists" {
  export BACKLOG_WAVES_NOW=2026-09-29T00:00:00Z
  make_gh "$(item 295 OPEN W1 null),$(item 296 OPEN W2 null),$(item 297 OPEN Later null "" argus 2026-09-20T00:00:00Z)"
  run python3 "$SCRIPT" cut-next
  [ "$status" -eq 0 ]
  [[ "$output" == *"W2 is already Next"* ]]
  [[ "$output" != *"new Next wave (W3"* ]]
}

# ---- labels and Held (example_conf#566) -----------------------------------

@test "next and cut-next read the labelled backlog, never the board, and make no mutation calls" {
  make_gh "$(item 400 OPEN W1 null)"
  run python3 "$SCRIPT" next
  [ "$status" -eq 0 ]
  [ "$(cat "$HOME/labels-calls.log")" = "rows" ]
  [ ! -e "$HOME/gh-calls.log" ]

  rm -f "$HOME/labels-calls.log"
  make_gh "$(item 298 OPEN W1 null),$(item 299 OPEN Later null "" argus 2026-01-01T00:00:00Z)"
  run python3 "$SCRIPT" cut-next
  [ "$status" -eq 0 ]
  [[ "$output" == *"PROPOSAL ONLY"* ]]
  [ "$(cat "$HOME/labels-calls.log")" = "rows" ]
  [ ! -e "$HOME/gh-calls.log" ]
}

@test "Held is never Current or Next and is counted as hidden" {
  make_gh "$(item 410 OPEN Held null),$(item 411 OPEN Held null),$(item 412 OPEN W2 null)"
  run python3 "$SCRIPT" next
  [ "$status" -eq 0 ]
  [[ "$output" == *"Current wave: W2 — 1 open, 1 takeable"* ]]
  [[ "$output" != *"argus#410"* ]]
  [[ "$output" == *"2 in Held"* ]]
}

@test "cut-next never proposes a Held issue, however old" {
  export BACKLOG_WAVES_NOW=2026-09-29T00:00:00Z
  make_gh "$(item 420 OPEN W1 null),$(item 421 OPEN Held null "" argus 2026-09-20T00:00:00Z),$(item 422 OPEN Held null "" argus 2026-01-01T00:00:00Z),$(item 423 OPEN Later null "" argus 2026-09-20T00:00:00Z)"
  run python3 "$SCRIPT" cut-next
  [ "$status" -eq 0 ]
  [[ "$output" == *"argus#423"* ]]
  [[ "$output" != *"argus#421"* ]]
  [[ "$output" != *"argus#422"* ]]
}

@test "drift reports issues with no wave label, no mode and conflicting waves, with no Triage section" {
  make_gh "$(item 430 OPEN "" null),$(item 431 OPEN W1 null "" argus "" "" "" AFK)"
  run python3 "$SCRIPT" drift
  [ "$status" -eq 0 ]
  [[ "$output" == *"Open, no wave:* label — 1"*"argus#430"* ]]
  [[ "$output" == *"No single mode:* label — 1"* ]]

  make_gh "$(item 260 OPEN "" null)"
  run python3 "$SCRIPT" drift
  [ "$status" -eq 0 ]
  [[ "$output" != *"Triage"* ]]
  [[ "$output" == *"the daily label sweep sets wave:later"* ]]
}

@test "a failing label read is an error, not an empty backlog" {
  printf 'import sys\nsys.stderr.write("boom")\nsys.exit(1)\n' >"$HOME/backlog-labels.py"
  export BACKLOG_LABELS_SCRIPT="$HOME/backlog-labels.py"
  run python3 "$SCRIPT" next
  [ "$status" -ne 0 ]
  [[ "$output" == *"backlog-labels.py rows failed: boom"* ]]
}

@test "the default label reader path resolves to this checkout's hooks/backlog-labels.py" {
  run python3 -c "import runpy; g = runpy.run_path('$SCRIPT', run_name='x'); import os; print(os.path.realpath(g['LABELS_SCRIPT']))"
  [ "$output" = "$(readlink -f "$REPO_ROOT/hooks/backlog-labels.py")" ]
}

# ---- map children count once, through their map (example_conf#1399) ---------

# A map (#500, W1) with three children in mixed waves (one blocked, one W2), a map in
# another wave (#600, W2) with one child, and two loose issues.
map_fixture() {
  make_gh "$(item 500 OPEN W1 null "" argus "" "" "" AFK "Wayfinder Map"),$(item 501 OPEN W1 null "" argus "" "" 500 AFK),$(item 502 OPEN W1 null "" argus "" 999 500 AFK),$(item 503 OPEN W2 null "" argus "" "" 500 AFK),$(item 600 OPEN W2 null "" argus "" "" "" HITL "Wayfinder Map"),$(item 601 OPEN W2 null "" argus "" "" 600 AFK),$(item 700 OPEN W1 null "" argus "" "" "" AFK),$(item 701 OPEN Later null "" argus "" "" "" AFK)"
}

@test "open lists a map as one line with its open and takeable child counts, and hides the children" {
  map_fixture
  run python3 "$SCRIPT" open
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | wc -l | tr -d ' ')" = "4" ]
  [[ "$output" == *$'W1\tOPEN\targus#500\tissue 500 (3 open / 2 takeable children)'* ]]
  [[ "$output" == *$'W2\tOPEN\targus#600\tissue 600 (1 open / 1 takeable children)'* ]]
  [[ "$output" == *"argus#700"* ]]
  [[ "$output" == *"argus#701"* ]]
  for n in 501 502 503 601; do [[ "$output" != *"argus#$n"* ]] || { echo "child $n listed" >&2; return 1; }; done
}

@test "open --expand lists that map's children, in every wave they sit in" {
  map_fixture
  run python3 "$SCRIPT" open --expand argus#500
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | awk -F'\t' '{print $3}' | tr '\n' ' ')" = "argus#500 argus#501 argus#502 argus#503 " ]
  [[ "$output" == *$'W2\tOPEN\targus#503'* ]]
  [[ "$output" != *"argus#601"* ]]
  [[ "$output" != *"argus#700"* ]]
}

@test "open --expand of something that is not an open map is an error" {
  map_fixture
  run python3 "$SCRIPT" open --expand argus#700
  [ "$status" -ne 0 ]
  [[ "$output" == *"argus#700 is not an open wayfinder map"* ]]
}

@test "dump still lists every issue, children included" {
  map_fixture
  run python3 "$SCRIPT" dump
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | wc -l | tr -d ' ')" = "8" ]
}

@test "a child whose map is not an open row is listed as itself" {
  make_gh "$(item 501 OPEN W1 null "" argus "" "" 500 AFK)"
  run python3 "$SCRIPT" open
  [ "$status" -eq 0 ]
  [[ "$output" == *$'W1\tOPEN\targus#501\tissue 501'* ]]
  [[ "$output" != *"children"* ]]
}

@test "next counts a map once, not its children, and the W1 count in the header matches open" {
  map_fixture
  run python3 "$SCRIPT" next
  [ "$status" -eq 0 ]
  [[ "$output" == *"Current wave: W1 — 2 open, 2 takeable"* ]]
  [[ "$output" == *"argus#500"*"(3 open / 2 takeable children)"* ]]
  [[ "$output" != *"argus#501"* ]]
  [[ "$output" != *"argus#502"* ]]
}

@test "the wave count helper counts a map as one and ignores its children's waves" {
  map_fixture
  run python3 - "$SCRIPT" <<'PY'
import runpy, sys
board = runpy.run_path(sys.argv[1], run_name="x")
rows = board["fetch"]()
print(board["unit_count"](rows, "W1"), board["unit_count"](rows, "W2"), board["unit_count"](rows, "Later"))
PY
  [ "$status" -eq 0 ]
  [ "$output" = "2 1 1" ]
}
