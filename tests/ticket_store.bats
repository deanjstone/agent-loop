#!/usr/bin/env bats
# Tests for hooks/ticket_store.py (config#2439).

load test_helper.bash

setup() {
  REPO_ROOT="$(repo_root)"
  SCRIPT="$REPO_ROOT/hooks/ticket_store.py"
  export HOME="$BATS_TEST_TMPDIR/home"
  mkdir -p "$HOME"
  export TICKET_DIR="$BATS_TEST_TMPDIR/tickets"
  mkdir -p "$TICKET_DIR"
  export TICKET_STORE_NO_GIT=1
}

@test "ticket_store.py Python unit suite passes" {
  run python3 "$REPO_ROOT/tests/test_ticket_store.py"
  [ "$status" -eq 0 ]
}

@test "ticket_store.py CLI supports show, needs-owner, comment, verify-resolution, close, verify-closed" {
  cat >"$TICKET_DIR/demo-task-1a2b3c.md" <<'EOF'
---
id: demo-task-1a2b3c
title: "Demo store-only task"
repo: "acme-org/config"
type: feat
state: open
created: "2026-12-16"
pinned: false
held: false
unblocks: []
blocked_by: []
---

Do the demo task.
EOF

  run python3 "$SCRIPT" show ticket:demo-task-1a2b3c --field repo
  [ "$status" -eq 0 ]
  [ "$output" = "acme-org/config" ]

  printf 'Need owner choice: A or B?\n' >"$BATS_TEST_TMPDIR/q.md"
  run python3 "$SCRIPT" needs-owner ticket:demo-task-1a2b3c --set --comment-file "$BATS_TEST_TMPDIR/q.md"
  [ "$status" -eq 0 ]

  run python3 "$SCRIPT" show ticket:demo-task-1a2b3c --field needs_owner
  [ "$status" -eq 0 ]
  [ "$output" = "true" ]

  printf 'owner answered: "Example option"\n' >"$BATS_TEST_TMPDIR/a.md"
  run python3 "$SCRIPT" needs-owner ticket:demo-task-1a2b3c --clear --comment-file "$BATS_TEST_TMPDIR/a.md"
  [ "$status" -eq 0 ]

  run python3 "$SCRIPT" show ticket:demo-task-1a2b3c --field needs_owner
  [ "$status" -eq 0 ]
  [ "$output" = "false" ]

  run python3 "$SCRIPT" verify-resolution ticket:demo-task-1a2b3c
  [ "$status" -eq 1 ]

  cat >"$BATS_TEST_TMPDIR/res.md" <<'EOF'
Nothing for you to do.

## What now works

Demo works.

## Resolution evidence

- PR #1 merged.

<!-- t3-worker-receipt: resolution.sh -->
EOF
  run python3 "$SCRIPT" comment ticket:demo-task-1a2b3c --body-file "$BATS_TEST_TMPDIR/res.md"
  [ "$status" -eq 0 ]

  run python3 "$SCRIPT" verify-resolution ticket:demo-task-1a2b3c
  [ "$status" -eq 0 ]
  run python3 "$SCRIPT" has-receipt ticket:demo-task-1a2b3c
  [ "$status" -eq 0 ]

  printf 'Verified: `ticket:demo-task-1a2b3c`; PR merged\n' >"$BATS_TEST_TMPDIR/ver.md"
  run python3 "$SCRIPT" close ticket:demo-task-1a2b3c --body-file "$BATS_TEST_TMPDIR/ver.md"
  [ "$status" -eq 0 ]

  run python3 "$SCRIPT" verify-closed ticket:demo-task-1a2b3c
  [ "$status" -eq 0 ]
}

@test "backlog-labels queue refreshes store first, ranks store tickets, deduplicates dual tickets, and skips slotted/needs-owner" {
  local gh_bin="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$gh_bin"
  export PATH="$gh_bin:$PATH"
  export GH_BIN="$gh_bin/gh"

  # Fake gh returning one open GitHub issue (acme-org/config#99) and one GitHub-only issue (#100)
  cat >"$gh_bin/gh" <<'SH'
#!/usr/bin/env bash
if [[ "$*" == *"user/repos"* ]]; then
  echo '{"full_name":"deanjstone/argus","owner":{"login":"deanjstone"},"fork":false,"archived":false}'
  exit 0
fi
if [[ "$*" == *"orgs/acme-org/repos"* ]]; then
  echo '{"full_name":"acme-org/config","owner":{"login":"acme-org"},"fork":false,"archived":false}'
  exit 0
fi
if [[ "$*" == *"graphql"* ]]; then
  cat <<'JSON'
{"data":{"search":{"pageInfo":{"hasNextPage":false,"endCursor":null},"issueCount":2,"nodes":[
  {"id":"I_99","repository":{"nameWithOwner":"acme-org/config"},"number":99,"title":"Dual ticket on GitHub and store","body":"Mode: afk","url":"https://github.com/acme-org/config/issues/99","state":"OPEN","createdAt":"2026-12-10T00:00:00Z","updatedAt":"2026-12-10T00:00:00Z","author":{"login":"deanjstone"},"issueType":null,"labels":{"nodes":[{"name":"wave:w1"},{"name":"mode:afk"},{"name":"type:feat"}]},"assignees":{"nodes":[]},"parent":null,"subIssuesSummary":{"total":0,"completed":0},"blockedBy":{"nodes":[]}},
  {"id":"I_100","repository":{"nameWithOwner":"acme-org/config"},"number":100,"title":"GitHub only issue","body":"Mode: afk","url":"https://github.com/acme-org/config/issues/100","state":"OPEN","createdAt":"2026-12-15T00:00:00Z","updatedAt":"2026-12-15T00:00:00Z","author":{"login":"deanjstone"},"issueType":null,"labels":{"nodes":[{"name":"wave:w1"},{"name":"mode:afk"},{"name":"type:feat"}]},"assignees":{"nodes":[]},"parent":null,"subIssuesSummary":{"total":0,"completed":0},"blockedBy":{"nodes":[]}}
]}}}
JSON
  exit 0
fi
exit 0
SH
  chmod +x "$gh_bin/gh"

  # Fake ticket-store CLI logging call order (refresh MUST precede rank)
  local cli_log="$BATS_TEST_TMPDIR/cli.log"
  local fake_cli="$BATS_TEST_TMPDIR/fake-ticket-cli.sh"
  cat >"$fake_cli" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$cli_log"
if [ "\$1" = "refresh" ]; then
  echo '{"checked":1,"skipped":3,"updated":[],"errors":[]}'
  exit 0
fi
if [ "\$1" = "rank" ]; then
  cat <<'JSON'
[
  {"position":1,"id":"store-pinned-a1b2c3","slot_key":"ticket:store-pinned-a1b2c3","title":"Pinned store-only ticket","repo":"acme-org/config","type":"feat","state":"open","created":"2026-12-16","pinned":true,"score":15,"breakdown":[],"issue":null,"issue_ref":null,"file":"$TICKET_DIR/store-pinned-a1b2c3.md","body":"Work in store.","parent":null,"blocked_by":[],"unblocks":[],"portfolio":true,"part_of_started_map":false,"budget_exempt":null,"saves":null,"extra":{}},
  {"position":2,"id":"dual-ticket-99","slot_key":"acme-org/config#99","title":"Dual ticket on GitHub and store","repo":"acme-org/config","type":"security","state":"open","created":"2026-12-10","pinned":false,"score":30,"breakdown":[],"issue":"https://github.com/acme-org/example_conf/issues/99","issue_ref":"acme-org/example_conf#99","file":"$TICKET_DIR/dual-ticket-99.md","body":"Dual.","parent":null,"blocked_by":[],"unblocks":[],"portfolio":false,"part_of_started_map":false,"budget_exempt":null,"saves":null,"extra":{}},
  {"position":3,"id":"store-slotted-d4e5f6","slot_key":"ticket:store-slotted-d4e5f6","title":"Already slotted store ticket","repo":"acme-org/config","type":"feat","state":"open","created":"2026-12-16","pinned":false,"score":25,"breakdown":[],"issue":null,"issue_ref":null,"file":"$TICKET_DIR/store-slotted-d4e5f6.md","body":"Slotted.","parent":null,"blocked_by":[],"unblocks":[],"portfolio":false,"part_of_started_map":false,"budget_exempt":null,"saves":null,"extra":{}},
  {"position":4,"id":"store-owner-112233","slot_key":"ticket:store-owner-112233","title":"Store ticket needing owner","repo":"acme-org/config","type":"feat","state":"open","created":"2026-12-16","pinned":false,"score":20,"breakdown":[],"issue":null,"issue_ref":null,"file":"$TICKET_DIR/store-owner-112233.md","body":"Ask owner.","parent":null,"blocked_by":[],"unblocks":[],"portfolio":false,"part_of_started_map":false,"budget_exempt":null,"saves":null,"extra":{"needs_owner":true}}
]
JSON
  exit 0
fi
exit 2
SH
  chmod +x "$fake_cli"
  export TICKET_STORE_CMD="$fake_cli"

  cat >"$BATS_TEST_TMPDIR/directives.json" <<'JSON'
{"version":1,"record":{"repo_holds":[],"take_next":[],"order_groups":["bug","security","exhosta","map_child","rest"],"map_order":[]}}
JSON
  cat >"$BATS_TEST_TMPDIR/slots.json" <<'JSON'
{"slots":[{"issue":"ticket:store-slotted-d4e5f6","state":"running","host":"hstb"}]}
JSON
  export BACKLOG_DIRECTIVES="$BATS_TEST_TMPDIR/directives.json"
  export BACKLOG_SLOTS="$BATS_TEST_TMPDIR/slots.json"

  run python3 "$REPO_ROOT/hooks/backlog-labels.py" queue --takeable --ranked
  [ "$status" -eq 0 ]

  # Refresh ran before rank
  run head -n 1 "$cli_log"
  [[ "$output" == refresh* ]]
  run sed -n '2p' "$cli_log"
  [[ "$output" == rank* ]]

  # Verify order and deduplication:
  # 1. ticket:store-pinned-a1b2c3 (pinned store-only)
  # 2. config#99 (dual ticket, score 30, picked ONCE despite example_conf/config rename)
  # 3. config#100 (GitHub-only)
  # Excluded: ticket:store-slotted-d4e5f6 (slotted) and ticket:store-owner-112233 (needs_owner)
  run python3 "$REPO_ROOT/hooks/backlog-labels.py" queue --takeable --ranked --no-refresh
  [ "$status" -eq 0 ]
  local line1 line2 line3 count
  count=$(printf '%s\n' "$output" | grep -c .)
  [ "$count" -eq 3 ]
  line1=$(printf '%s\n' "$output" | sed -n '1p')
  line2=$(printf '%s\n' "$output" | sed -n '2p')
  line3=$(printf '%s\n' "$output" | sed -n '3p')
  [[ "$line1" == *"ticket:store-pinned-a1b2c3"* ]]
  [[ "$line1" == *"repo=acme-org/config"* ]]
  [[ "$line1" == *"score=15"* ]]
  [[ "$line2" == *"config#99"* ]]
  [[ "$line3" == *"config#100"* ]]
}

@test "backlog-labels needs-owner includes store-only tickets and tick-report-guard deduplicates them by file fingerprint" {
  local gh_bin="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$gh_bin"
  export GH_BIN="$gh_bin/gh"
  cat >"$gh_bin/gh" <<'SH'
#!/usr/bin/env bash
if [[ "$*" == *"user/repos"* ]]; then
  echo '{"full_name":"deanjstone/argus","owner":{"login":"deanjstone"},"fork":false,"archived":false}'
  exit 0
fi
if [[ "$*" == *"orgs/acme-org/repos"* ]]; then
  echo '{"full_name":"acme-org/config","owner":{"login":"acme-org"},"fork":false,"archived":false}'
  exit 0
fi
exit 0
SH
  chmod +x "$gh_bin/gh"

  cat >"$TICKET_DIR/owner-q-abcdef.md" <<'EOF'
---
id: owner-q-abcdef
title: "Choose auth mode"
repo: "acme-org/config"
type: feat
state: open
created: "2026-12-16"
pinned: false
held: false
unblocks: []
blocked_by: []
needs_owner: true
---

Option A or Option B?
EOF

  run python3 "$REPO_ROOT/hooks/backlog-labels.py" needs-owner
  [ "$status" -eq 0 ]
  [[ "$output" == *'"slot_key": "ticket:owner-q-abcdef"'* ]]

  # tick-report-guard allows the first report for ticket:owner-q-abcdef, denies unchanged repeat, allows after edit
  local state_dir="$BATS_TEST_TMPDIR/state"
  mkdir -p "$state_dir"
  printf 'owner-thread-1\n' >"$state_dir/owner.thread"
  printf 'tick-thread-1\n' >"$state_dir/direction.thread"

  export TICK_GUARD_STATE_DIR="$state_dir"
  export T3CODE_THREAD_ID="tick-thread-1"
  export TICK_GUARD_NOW="1797390000"  # daytime Sydney

  local payload='{"tool_name":"mcp__t3-code__t3_thread_send","cwd":"/tmp","tool_input":{"threadId":"owner-thread-1","message":"[tick-report] 14:00\n- ticket:owner-q-abcdef (acme-org/config): Choose auth mode; recommend: Option A"}}'
  run python3 "$REPO_ROOT/hooks/tick-report-guard.py" <<<"$payload"
  [ "$status" -eq 0 ]

  # The send succeeds; the PostToolUse pass records the items (config#2533)
  local posted
  posted="$(jq -c '. + {hook_event_name:"PostToolUse", tool_response:{content:[{type:"text",text:"sent"}]}}' <<<"$payload")"
  run python3 "$REPO_ROOT/hooks/tick-report-guard.py" <<<"$posted"
  [ "$status" -eq 0 ]

  # Second send while file unchanged is denied
  run python3 "$REPO_ROOT/hooks/tick-report-guard.py" <<<"$payload"
  [ "$status" -eq 2 ]
  [[ "$output" == *"already has these items"* ]]

  # After comment added to ticket file, fingerprint moves and report is allowed again
  printf 'Updated question details.\n' >"$BATS_TEST_TMPDIR/c.md"
  python3 "$SCRIPT" comment ticket:owner-q-abcdef --body-file "$BATS_TEST_TMPDIR/c.md"
  run python3 "$REPO_ROOT/hooks/tick-report-guard.py" <<<"$payload"
  [ "$status" -eq 0 ]
}

@test "a store ticket's mode comes from its mode:* label or mode front matter, never a body Mode line (config#2605)" {
  run python3 - "$REPO_ROOT/hooks" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import ticket_store as ts

def mode_of(front, body):
    return ts.parse_ticket_text("---\n" + front + "---\n" + body, path="x.md")["mode"]

base = 'id: t1\ntitle: "T"\nrepo: "acme-org/config"\ntype: feat\nstate: open\n'
assert mode_of(base + "labels: [\"mode:hitl\"]\n", "Mode: afk\n") == "HITL"
assert mode_of(base + "mode: hitl\n", "Body only.\n") == "HITL"
assert mode_of(base, "Mode: hitl\n") == "AFK"
assert mode_of(base, "Body only.\n") == "AFK"
PY
  [ "$status" -eq 0 ]
}
