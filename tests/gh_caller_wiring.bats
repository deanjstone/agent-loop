#!/usr/bin/env bats
#
# example_conf#1700: the gh shim and its role hook do nothing until they are wired. The installers must link
# hooks/gh-caller.sh as ~/.local/bin/gh (WSL2 and homelab, where workers run), and each env's settings.json must
# register hooks/gh-role-mark.py on UserPromptSubmit. A file on disk is not active until it is registered.

bats_require_minimum_version 1.5.0
load test_helper.bash

setup() {
  ROOT="$(repo_root)"
}

@test "the shim and the hook name the same role directory and the same role words" {
  grep -q '\.argus/loop-wake/roles' "$ROOT/hooks/gh-caller.sh"
  grep -q '"loop-wake" / "roles"' "$ROOT/hooks/gh-role-mark.py"
  grep -q 'GH_CALLER_ROLE_DIR' "$ROOT/hooks/gh-caller.sh"
  grep -q 'GH_CALLER_ROLE_DIR' "$ROOT/hooks/gh-role-mark.py"
}
