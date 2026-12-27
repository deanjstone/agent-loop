load test_helper.bash

# board-wave-sweep.sh is the daily label sweep (example_conf#566): it runs
# backlog-labels.py sweep and relays its heartbeat lines. The board intake it
# used to do went with project board 2 at the cutover (example_conf#574).
# backlog-labels.py's own sweep logic is tested in backlog_labels.bats.

setup() {
  REPO_ROOT="$(repo_root)"
  SCRIPT="$REPO_ROOT/hooks/board-wave-sweep.sh"
  setup_fake_home
  mkdir -p "$HOME/bin"
  export GH_BIN="$HOME/bin/gh"
  printf '#!/usr/bin/env bash\necho "$*" >>"%s/gh-calls.txt"\nexit 1\n' "$HOME" >"$GH_BIN"
  chmod +x "$GH_BIN"
  fake_label_sweep "ℹ️ label-sweep — every open issue has a wave label"
}

teardown() {
  teardown_fake_home
}

# Stand-in for backlog-labels.py: records its argv and the GH_BIN it was given,
# prints $1 as the sweep's heartbeat lines; LABEL_SWEEP_EXIT sets its exit.
fake_label_sweep() {
  cat >"$HOME/backlog-labels.py" <<PY
import os, sys
open("$HOME/label-calls.txt", "a").write(" ".join(sys.argv[1:]) + "\\n")
open("$HOME/label-env.txt", "w").write(os.environ.get("GH_BIN", "") + " " + os.environ.get("BACKLOG_OWNER", ""))
print("""$1""")
sys.exit(int(os.environ.get("LABEL_SWEEP_EXIT", "0")))
PY
  export BACKLOG_LABELS_SCRIPT="$HOME/backlog-labels.py"
}

@test "runs the label sweep, relays its lines as-is, passes gh and the owner through, never touches the board" {
  fake_label_sweep "✅ label-sweep — set 2 unwaved open issue(s) to wave:later
ℹ️ label-sweep — 3 open issue(s) with no single mode:* label"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(cat "$HOME/label-calls.txt")" = "sweep" ]
  [ "${lines[0]}" = "✅ label-sweep — set 2 unwaved open issue(s) to wave:later" ]
  [ "${lines[1]}" = "ℹ️ label-sweep — 3 open issue(s) with no single mode:* label" ]
  [ "${#lines[@]}" -eq 2 ]
  [ "$(cat "$HOME/label-env.txt")" = "$GH_BIN deanjstone" ]
  [ ! -e "$HOME/gh-calls.txt" ]
}

@test "BOARD_DRY_RUN=1 passes --dry-run" {
  BOARD_DRY_RUN=1 run bash "$SCRIPT"
  [ "$(cat "$HOME/label-calls.txt")" = "sweep --dry-run" ]
}

@test "a failed sweep prints a ❌ line and exits 1" {
  LABEL_SWEEP_EXIT=3 run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ label-sweep — failed (exit 3)"* ]]
}
