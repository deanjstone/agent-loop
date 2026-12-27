#!/usr/bin/env bats
#
# A handoff comment steers where a worker restarts. Every instruction that sends an agent to read one
# must send it through scripts/worker/read-issue.sh, which leaves out untrusted authors.

load test_helper.bash

setup() { ROOT="$(repo_root)"; }

@test "every instruction that reads a handoff comment names read-issue.sh" {
  local file
  for file in \
    docs/reference/tick-charter/handover.md \
    docs/reference/tick-charter/scoped-budget-lift.md \
    envs/hstb/skills/aquila-handover/SKILL.md \
    envs/hstb/charters/orchestrator.md; do
    grep -qE "handoff comment.*read-issue\.sh|read-issue\.sh.*handoff comment" "$ROOT/$file" || { echo "$file" >&2; return 1; }
  done
}
