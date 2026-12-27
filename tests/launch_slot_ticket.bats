#!/usr/bin/env bats
#
# scripts/launch-slot.sh on a store-only ticket (config#2439, criterion 1): `launch-slot.sh ticket:<id>`
# reads the ticket from hooks/ticket_store.py, renders the brief from it, assigns no GitHub issue and
# names the ticket as the slot's issue. gh is a stub that fails any call; the ticket store, the
# render path and the addendum are the real files.

bats_require_minimum_version 1.5.0
load test_helper.bash

setup() {
  setup_fake_home
  ROOT="$(repo_root)"
  SCRIPT="$ROOT/scripts/launch-slot.sh"
  STUB="$BATS_TEST_TMPDIR/stub"
  TICKET_DIR="$BATS_TEST_TMPDIR/tickets"
  mkdir -p "$STUB/bin" "$TICKET_DIR"
  ORCH="orchestrator-thread-fixture"
  cat >"$STUB/bin/gh" <<'SH'
#!/usr/bin/env bash
echo "$*" >>"$STUB/gh-calls.txt"
echo "gh stub: a store-only ticket makes no GitHub call: $*" >&2
exit 99
SH
  chmod +x "$STUB/bin/gh"
  cat >"$STUB/directives.json" <<'JSON'
{"version":7,"record":{"ordering":["Budget: only budget/329 is taken."]}}
JSON
  export STUB TICKET_DIR TICKET_STORE_NO_GIT=1 GH_BIN="$STUB/bin/gh"
  export LAUNCH_SLOT_DIRECTIVES_FILE="$STUB/directives.json" LAUNCH_SLOT_ROUTE=inline
  cat >"$STUB/priority" <<'SH'
#!/usr/bin/env bash
printf '{"paused":false,"waiting":false,"priority":{"%s":false}}\n' "$2"
SH
  chmod +x "$STUB/priority"
  export LAUNCH_SLOT_PRIORITY="$STUB/priority"
  export LAUNCH_SLOT_BRIEF_DIR="$BATS_TEST_TMPDIR/briefs"
}

teardown() {
  teardown_fake_home
}

# write_ticket <id> <type> <state> [extra front-matter line...]: a store ticket with a title and body.
write_ticket() {
  local id="$1" type="$2" state="$3"
  shift 3
  {
    printf -- '---\n'
    printf 'id: %s\n' "$id"
    printf 'title: "Store demo %s"\n' "$id"
    printf 'repo: "acme-org/config"\n'
    printf 'type: %s\n' "$type"
    printf 'state: %s\n' "$state"
    printf 'created: "2026-12-16"\n'
    printf 'pinned: false\n'
    printf 'held: false\n'
    printf 'unblocks: []\n'
    printf 'blocked_by: []\n'
    local line
    for line in "$@"; do printf '%s\n' "$line"; done
    printf -- '---\n\nBuild the demo widget for %s.\n' "$id"
  } >"$TICKET_DIR/$id.md"
}

# run_split <args...>: the launch with stdout and stderr in their own files, so a refusal can show
# that nothing reached stdout.
run_split() {
  set +e
  "$SCRIPT" "$@" >"$BATS_TEST_TMPDIR/out.txt" 2>"$BATS_TEST_TMPDIR/err.txt"
  status=$?
  set -e
}

# A section's JSON block from the default output: the heading that contains $1.
json_section() {
  python3 -I -c '
import sys
text = open(sys.argv[1], encoding="utf-8").read()
lines = text.split("\n")
head = [i for i, line in enumerate(lines) if line.startswith("## ") and sys.argv[2] in line][0]
body = []
for line in lines[head + 1:]:
    if line.startswith("## "):
        break
    body.append(line)
block = "\n".join(body)
start = block.index("```json") + len("```json\n")
sys.stdout.write(block[start:block.index("\n```", start)])
' "$BATS_TEST_TMPDIR/out.txt" "$1"
}

@test "a store-only ticket renders its brief from the ticket text, and no GitHub call is made (criterion 1)" {
  write_ticket demo-store-1a2b3c feat open
  run_split ticket:demo-store-1a2b3c --orchestrator "$ORCH" --project-id proj-1 --brief-only
  [ "$status" -eq 0 ]
  grep -qF '# Store demo demo-store-1a2b3c' "$BATS_TEST_TMPDIR/out.txt"
  grep -qF 'Build the demo widget for demo-store-1a2b3c.' "$BATS_TEST_TMPDIR/out.txt"
  grep -qF 'Issue: `ticket:demo-store-1a2b3c`' "$BATS_TEST_TMPDIR/out.txt"
  [ ! -e "$STUB/gh-calls.txt" ]
}

@test "the slot section names the ticket, says there is no issue number, and sends the Resolution to the store" {
  write_ticket demo-store-1a2b3c feat open
  run_split ticket:demo-store-1a2b3c --orchestrator "$ORCH" --project-id proj-1 --brief-only
  [ "$status" -eq 0 ]
  grep -qF 'no GitHub issue' "$BATS_TEST_TMPDIR/out.txt"
  grep -qF '`slot_report` and `slot_await_ci` `issue`: `ticket:demo-store-1a2b3c`.' "$BATS_TEST_TMPDIR/out.txt"
  grep -qF 'hooks/ticket_store.py comment ticket:demo-store-1a2b3c' "$BATS_TEST_TMPDIR/out.txt"
  grep -qF 'Do not run `hooks/ticket_store.py close`' "$BATS_TEST_TMPDIR/out.txt"
}

@test "a launch assigns no GitHub issue and names the ticket as the slot issue in slot_start" {
  write_ticket demo-store-1a2b3c feat open
  run_split ticket:demo-store-1a2b3c --orchestrator "$ORCH" --project-id proj-1 --model haiku
  [ "$status" -eq 0 ]
  [ ! -e "$STUB/gh-calls.txt" ]
  [ "$(json_section "slot_start" | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["issue"])')" = "ticket:demo-store-1a2b3c" ]
  [ "$(json_section "t3_thread_launch" | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["title"])')" = "config Store demo demo-store-1a2b3c" ]
}

@test "a closed ticket is refused: nothing on stdout, nothing assigned, and the reason is named" {
  write_ticket demo-closed-1a2b3c feat closed
  run_split ticket:demo-closed-1a2b3c --orchestrator "$ORCH" --project-id proj-1 --brief-only
  [ "$status" -eq 1 ]
  [ ! -s "$BATS_TEST_TMPDIR/out.txt" ]
  grep -qF 'not open' "$BATS_TEST_TMPDIR/err.txt"
  [ ! -e "$STUB/gh-calls.txt" ]
}

@test "a ticket that needs the owner is refused and is not launched" {
  write_ticket demo-owner-1a2b3c feat open "needs_owner: true"
  run_split ticket:demo-owner-1a2b3c --orchestrator "$ORCH" --project-id proj-1 --brief-only
  [ "$status" -eq 1 ]
  [ ! -s "$BATS_TEST_TMPDIR/out.txt" ]
  grep -qF 'needs the owner' "$BATS_TEST_TMPDIR/err.txt"
}

@test "a held ticket is refused and is not launched" {
  write_ticket demo-held-1a2b3c feat open
  sed -i 's/^held: false$/held: true/' "$TICKET_DIR/demo-held-1a2b3c.md"
  run_split ticket:demo-held-1a2b3c --orchestrator "$ORCH" --project-id proj-1 --brief-only
  [ "$status" -eq 1 ]
  [ ! -s "$BATS_TEST_TMPDIR/out.txt" ]
  grep -qF 'held' "$BATS_TEST_TMPDIR/err.txt"
}

@test "a ticket that is not in the store is refused before anything is rendered" {
  run_split ticket:no-such-ticket-1a2b3c --orchestrator "$ORCH" --project-id proj-1 --brief-only
  [ "$status" -eq 1 ]
  [ ! -s "$BATS_TEST_TMPDIR/out.txt" ]
  [ ! -e "$STUB/gh-calls.txt" ]
}

@test "a store-only ticket with no --project-id is refused: no scratch fallback, as for a repo slot" {
  write_ticket demo-store-1a2b3c feat open
  run_split ticket:demo-store-1a2b3c --orchestrator "$ORCH"
  [ "$status" -eq 2 ]
  [ ! -s "$BATS_TEST_TMPDIR/out.txt" ]
}

@test "a running store bug blocks a second bug slot, as a running GitHub bug does (config#1947)" {
  write_ticket demo-bug-running-1a2b3c fix open
  write_ticket demo-bug-new-1a2b3c fix open
  printf '%s' '{"slots":[{"issue":"ticket:demo-bug-running-1a2b3c","state":"running"}]}' >"$STUB/slots.json"
  export LAUNCH_SLOT_SLOTS_FILE="$STUB/slots.json"
  run_split ticket:demo-bug-new-1a2b3c --orchestrator "$ORCH" --project-id proj-1 --model haiku
  [ "$status" -eq 2 ]
  [ ! -s "$BATS_TEST_TMPDIR/out.txt" ]
  grep -qF 'bug slot is already running' "$BATS_TEST_TMPDIR/err.txt"
  [ ! -e "$STUB/gh-calls.txt" ]
}

@test "a store-only ticket's brief is saved under its own name on the file route, never a shared repo name" {
  write_ticket demo-store-1a2b3c feat open
  export LAUNCH_SLOT_ROUTE=file
  run_split ticket:demo-store-1a2b3c --orchestrator "$ORCH" --project-id proj-1
  [ "$status" -eq 0 ]
  [ -s "$LAUNCH_SLOT_BRIEF_DIR/ticket-demo-store-1a2b3c.md" ]
  [ ! -e "$LAUNCH_SLOT_BRIEF_DIR/config-.md" ]
}

@test "a target that is neither owner/repo#N nor a ticket id is still a usage error" {
  run_split ticket:Bad_Id --orchestrator "$ORCH" --brief-only
  [ "$status" -eq 2 ]
}

@test "the file-route launch label names the ticket key, not an empty issue number (config#2453)" {
  run python3 -I - "$ROOT/scripts/launch_slot.py" <<'PY'
import importlib.util
import sys

spec = importlib.util.spec_from_file_location("launch_slot", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
fields = {"opener": "/opener.sh", "saved_brief": "/brief.md", "repo": "acme-org/config",
          "number": "", "slot_key": "ticket:fix-x-0c8e55"}
print(module.file_launch_step(fields, {"projectId": "p", "title": "t"}, {"instanceId": "i", "model": "m"}))
PY
  [ "$status" -eq 0 ]
  [[ "$output" == *"launch-slot ticket:fix-x-0c8e55"* ]]
  [[ "$output" != *"config#"* ]]
}

@test "decision 10: a ticket target on a non-Claude provider is refused before any call (config#2118)" {
  write_ticket demo-store-1a2b3c feat open
  run_split ticket:demo-store-1a2b3c --orchestrator "$ORCH" --project-id proj-1 --model antigravity
  [ "$status" -eq 2 ]
  [[ "$(cat "$BATS_TEST_TMPDIR/err.txt")" == *"decision 10"* ]]
  [ ! -s "$BATS_TEST_TMPDIR/out.txt" ]
  ! grep -q assignees "$STUB/gh-calls.txt" 2>/dev/null
}
