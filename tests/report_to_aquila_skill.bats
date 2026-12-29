load test_helper.bash
load worker_brief_helper.bash

# example_conf#1108: the /report-to-aquila skill, run at the end of any thread that
# reports to the orchestrator. These tests pin the skill's steps, its cross-env wiring
# and the charter lines that consume its `Ready to settle:` line.

setup() {
  REPO_ROOT="$(repo_root)"
  SKILL="$REPO_ROOT/envs/wsl2/skills/report-to-aquila/SKILL.md"
  CHARTER="$REPO_ROOT/envs/wsl2/charters/orchestrator.md"
}

# section <heading>: the body under a "## " heading of the skill, up to the next "## ".
section() {
  awk -v h="## $1" '$0 == h { grab = 1; next } /^## / { grab = 0 } grab' "$SKILL"
}

# line_of <text> <anchor>: first line number of the anchor in the text.
line_of() {
  grep -nF -- "$2" <<<"$1" | head -1 | cut -d: -f1
}

@test "SKILL.md exists with name, description and model invocation left on" {
  [ -f "$SKILL" ]
  head -1 "$SKILL" | grep -qx -- '---'
  grep -qx 'name: report-to-aquila' "$SKILL"
  grep -q '^description: ' "$SKILL"
  # A worker runs it itself through the Skill tool, so it must not be hand-only.
  run grep -q '^disable-model-invocation: true' "$SKILL"
  [ "$status" -ne 0 ]
}

@test "the skill is in envs/wsl2/skills, so the installers mirror it to non-Claude harnesses (#2069)" {
  [ -f "$REPO_ROOT/envs/wsl2/skills/report-to-aquila/SKILL.md" ]
}

@test "steps run in order: verify, brief, record, hygiene, report, stop" {
  body="$(cat "$SKILL")"
  local previous=0 anchor line
  for anchor in '## 1. Verify' '## 2. Brief' '## 3. Record' '## 4. Hygiene' '## 5. Report' '## 6. Stop'; do
    line="$(line_of "$body" "$anchor")"
    [ -n "$line" ] || { echo "skill lacks: $anchor"; return 1; }
    [ "$line" -gt "$previous" ] || { echo "out of order: $anchor"; return 1; }
    previous="$line"
  done
}

@test "verify runs verify-claim.sh on every claim kind, checks main CI, and fails closed" {
  s="$(section '1. Verify')"
  for anchor in 'verify-claim.sh' '`merged`' '`resolution`' '`pushed`' '`tests`' 'main CI' 'merge SHA' '`failed`' 'not `complete`'; do
    grep -qF -- "$anchor" <<<"$s" || { echo "verify lacks: $anchor"; return 1; }
  done
}

@test "brief reuses session-brief and caps the recap at 20 lines" {
  s="$(section '2. Brief')"
  for anchor in '`session-brief`' '20 lines'; do
    grep -qF -- "$anchor" <<<"$s" || { echo "brief lacks: $anchor"; return 1; }
  done
}

@test "record posts the Resolution with a Verified line and literal owner steps" {
  s="$(section '3. Record')"
  for anchor in 'Resolution' 'Verified: <' 'literal commands' 'AEDT'; do
    grep -qF -- "$anchor" <<<"$s" || { echo "record lacks: $anchor"; return 1; }
  done
}

@test "hygiene covers approvals, background jobs, PR watches, servers and worktrees" {
  s="$(section '4. Hygiene')"
  for anchor in '`pendingRequestCount`' 'background' '`unwatch_pull_request`' '`unlink_pull_request`' 'dev server' 'browser' 'worktree'; do
    grep -qF -- "$anchor" <<<"$s" || { echo "hygiene lacks: $anchor"; return 1; }
  done
}

@test "report: a slot worker uses slot_report then afk-nudge, any other thread uses aquila-nudge, in the helper's send mode (config#2585)" {
  s="$(section '5. Report')"
  for anchor in '`slot_report`' '`[afk-nudge] <issue> <outcome>`' '`[aquila-nudge] <threadId> <complete|needs_owner|failed>`' '`send mode: steer`' '`send mode: queue`' '`steer` when the tick thread has an active run' '`clientRequestId`'; do
    grep -qF -- "$anchor" <<<"$s" || { echo "report lacks: $anchor"; return 1; }
  done
  # slot_report comes first: the nudge is sent after it returns.
  worker_line="$(grep -F '`slot_report`' <<<"$s" | head -1)"
  prefix="${worker_line%%\[afk-nudge\]*}"
  [[ "$prefix" == *'`slot_report`'* ]]
  grep -qF 'After it returns' <<<"$worker_line"
}

@test "stop ends on the Ready to settle line and never settles itself" {
  s="$(section '6. Stop')"
  grep -qF 'Ready to settle: <issue> <outcome>' <<<"$s"
  grep -qF 'Never settle itself' <<<"$s"
}

@test "charter worker brief runs the skill and keeps the nudge contract" {
  brief="$(worker_brief)"
  grep -qF '/report-to-aquila' <<<"$brief"
  grep -qF '`[afk-nudge] <issue> <outcome>`' <<<"$brief"
  # The old inline bullet is replaced, not kept beside the skill.
  run grep -qF 'Report before the turn ends:' <<<"$brief"
  [ "$status" -ne 0 ]
}

@test "charter tick checklist settles a Ready to settle thread and closes ledger children" {
  tick="$(sed -n '/^## Tick checklist$/,/^## Verifying a close$/p' "$CHARTER")"
  [ -n "$tick" ]
  for anchor in 'Ready to settle:' 'Verifying a close' '`t3_thread_interrupt`' '`stop: true`' '`t3_thread_organize`' '`settle`' '`child_close`'; do
    grep -qF -- "$anchor" <<<"$tick" || { echo "tick checklist lacks: $anchor"; return 1; }
  done
}

# example_conf#1392: a worker that woke while its slot was `ready` called slot_report, was
# refused ("it is ready, not running"), never noticed, and nudged `complete` anyway. The
# skill now reads the result, and the brief keeps a leftover background task from waking it.

@test "report checks the slot_report result and fails loudly when it is refused or not recorded (#1392)" {
  s="$(section '5. Report')"
  for anchor in 'example_conf#1392' 'refused' '`report`' 'not running' 'Not reported:' 'no `[afk-nudge]`'; do
    grep -qF -- "$anchor" <<<"$s" || { echo "report lacks: $anchor"; return 1; }
  done
  # The nudge is gated on the recorded report, so the check comes before the nudge text.
  worker_line="$(grep -F '`slot_report`' <<<"$s" | head -1)"
  [[ "$worker_line" == *'check the `slot_report` result'*'`[afk-nudge] <issue> <outcome>`'* ]]
}

@test "stop has a Not reported line for a refused report, and never claims complete then (#1392)" {
  s="$(section '6. Stop')"
  grep -qF 'Not reported: <issue> <outcome>' <<<"$s"
  grep -qF 'Ready to settle: <issue> <outcome>' <<<"$s"
}

@test "charter worker brief stops own background tasks before slot_await_ci (#1392)" {
  brief="$(worker_brief)"
  line="$(grep -F '**Release your slot while CI runs**' <<<"$brief")"
  for anchor in 'example_conf#1392' 'every background task' '`Monitor`' 'before `slot_await_ci`' 'not running'; do
    grep -qF -- "$anchor" <<<"$line" || { echo "release rule lacks: $anchor"; return 1; }
  done
  grep -qF '`slot_report`' <<<"$line"
}

# example_conf#1434: a slot worker armed 13 Monitors on one local check.sh run.
@test "charter worker brief allows one watch per wait and no Monitor on a local foreground check (#1434)" {
  line="$(grep -F '**One watch per wait**' <<<"$(worker_brief)")"
  for anchor in 'example_conf#1434' 'foreground' 'at most one Monitor' 'TaskStop the old one before you re-arm' 'second watch on the same command' '`pendingBackgroundTasks`'; do
    grep -qF -- "$anchor" <<<"$line" || { echo "one-watch rule lacks: $anchor"; return 1; }
  done
}

@test "report hygiene stops stacked background tasks (#1434)" {
  s="$(section '4. Hygiene')"
  grep -qF 'TaskStop' <<<"$s"
  grep -qF 'example_conf#1434' <<<"$s"
}

# example_conf#1536: a slot worker wakes the tick by POSTing its webhook; the thread send
# stays as the fallback when the URL file is missing or the POST fails.

@test "report wakes the tick through the webhook helper and keeps the nudge as the fallback (#1536)" {
  s="$(section '5. Report')"
  for anchor in 'example_conf#1536' 'tick-webhook-post.sh <issue> <outcome>' 'exit 0 means it posted' 'send no thread message' 'non-zero exit' 'tick-webhook.url' 'dedupe.coalesceKey'; do
    grep -qF -- "$anchor" <<<"$s" || { echo "report lacks: $anchor"; return 1; }
  done
  # The helper comes before the thread send, and the result check before both.
  worker_line="$(grep -F '`slot_report`' <<<"$s" | head -1)"
  [[ "$worker_line" == *'check the `slot_report` result'*'tick-webhook-post.sh'*'`[afk-nudge] <issue> <outcome>`'* ]]
  [ -x "$REPO_ROOT/hooks/tick-webhook-post.sh" ]
}

@test "the skill never carries a webhook URL (#1536)" {
  run grep -nE 'https?://[^ )`]*(hook|webhook|schedule)[^ )`]*/[A-Za-z0-9_-]{16,}' "$SKILL"
  [ "$status" -ne 0 ]
}

@test "report: any other thread wakes the orchestrator by the webhook helper with its thread id, aquila-nudge only on a non-zero exit (example_conf#1682)" {
  s="$(section '5. Report')"
  line="$(grep -F '**Any other thread**' <<<"$s")"
  [[ "$line" == *'tick-webhook-post.sh <threadId>'*'On any non-zero exit'*'[aquila-nudge] <threadId>'* ]]
}

# example_conf#1521: cleanup step before the report, and the host state recorded as evidence.
@test "hygiene stops own processes by PID and deletes own scratch output (example_conf#1521)" {
  s="$(section '4. Hygiene')"
  for anchor in 'by the PID you started' 'never another' 'watcher' 'scratch build output'; do
    grep -qF -- "$anchor" <<<"$s" || { echo "hygiene lacks: $anchor"; return 1; }
  done
}

@test "hygiene records df -h / and free -m for the Resolution evidence (example_conf#1521)" {
  s="$(section '4. Hygiene')"
  for anchor in '`df -h /`' '`free -m`' 'Resolution evidence'; do
    grep -qF -- "$anchor" <<<"$s" || { echo "hygiene lacks: $anchor"; return 1; }
  done
  # Cleanup comes before the report step.
  [ "$(line_of "$(cat "$SKILL")" 'scratch build output')" -lt "$(line_of "$(cat "$SKILL")" '## 5. Report')" ]
}
