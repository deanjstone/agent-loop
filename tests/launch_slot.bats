#!/usr/bin/env bats
#
# scripts/launch-slot.sh (example_conf#1559): renders the slot-worker brief through
# scripts/render-brief.sh, appends scripts/launch-slot-addendum.md, and prints the
# exact inputs of the two launch calls (t3_thread_launch, slot_start); the assign it makes itself
# (example_conf#1747). gh is a stub; the render path, the vendored brief and the addendum are the real files.

bats_require_minimum_version 1.5.0
load test_helper.bash

setup() {
  setup_fake_home
  ROOT="$(repo_root)"
  SCRIPT="$ROOT/scripts/launch-slot.sh"
  STUB="$BATS_TEST_TMPDIR/stub"
  mkdir -p "$STUB/bin"
  ORCH="orchestrator-thread-fixture"
  cat >"$STUB/issue.json" <<'JSON'
{"title":"Add the widget {{braces}}","author":{"login":"acme-org"},"body":"Make the widget.\n\nSecond paragraph with `code`.","labels":[{"name":"wave:w1"},{"name":"mode:afk"}],"url":"https://github.com/acme/widgets/issues/7"}
JSON
  cat >"$STUB/bin/gh" <<'SH'
#!/usr/bin/env bash
echo "$*" >>"$STUB/gh-calls.txt"
if [ "$1 $2" = "issue view" ]; then
  num="$3"; repo=""
  for ((i=4; i<=$#; i++)); do
    if [ "${!i}" = "-R" ] || [ "${!i}" = "--repo" ]; then
      j=$((i+1)); repo="${!j}"; break
    fi
  done
  slug="${repo//\//_}"
  if [ -n "$slug" ] && [ -f "$STUB/issue-${slug}-${num}.json" ]; then
    cat "$STUB/issue-${slug}-${num}.json"
    exit 0
  fi
  if [ -f "$STUB/issue.json" ]; then
    cat "$STUB/issue.json"
    exit 0
  fi
fi
if [ "$1 $2" = "repo view" ]; then
  [ -f "$STUB/visibility-fails" ] && { echo "gh: could not resolve repo" >&2; exit 1; }
  cat "$STUB/visibility" 2>/dev/null || echo PUBLIC
  exit 0
fi
if [ "$1 $2 $3" = "api -X POST" ] && [[ "$4" == repos/*/issues/*/assignees ]]; then
  [ -f "$STUB/assign-fails" ] && { echo "gh: HTTP 422" >&2; exit 1; }
  exit 0
fi
echo "gh stub: unexpected call: $*" >&2
exit 99
SH
  chmod +x "$STUB/bin/gh"
  # A saved directives_read result: the script never calls loop-state in a test. Entries 1 and 2 are
  # the example_hub/59 shape (example_conf#1791): a gate lifted by an `ordering` entry, naming the gating issue.
  cat >"$STUB/directives.json" <<'JSON'
{"version":7,"record":{"ordering":[
"Cut CI first (owner, 22 Nov 2026 ~07:10 AEDT): example_conf#1592 then example_conf#1595 go first.",
"UI SDK gate lifted (owner, 25 Nov 2026 ~07:47 AEDT: \"example reason\"). UI/UX tickets in frontend consumers may start now. frontend#231 stays a normal map.",
"Widgets hold (owner, 26 Nov 2026 09:00 AEDT): widgets#77 waits for the audit.",
"Budget: only budget/329 is taken."
]}}
JSON
  # Most tests read the inline launch JSON; the file route (config#2238) has its own tests at the end.
  export STUB GH_BIN="$STUB/bin/gh" LAUNCH_SLOT_DIRECTIVES_FILE="$STUB/directives.json"
  export LAUNCH_SLOT_ROUTE=inline LAUNCH_SLOT_BRIEF_DIR="$BATS_TEST_TMPDIR/briefs"
  priority_stub false
}

teardown() {
  teardown_fake_home
}

# The slot section the helper puts between the rendered brief and the addendum
# (example_conf#1599): the exact issue key, so the worker never guesses an owner or a number.
expected_slot_section() {
  local key="$1" number="$2" url="$3"
  cat <<SECTION
## This slot's issue

Issue: \`${key}\` ([${key}](${url})).

Use these exact values wherever the brief says \`#N\`, \`<owner/repo>#<N>\` or \`issue\`. Never guess or infer the owner or the number: a repo can have moved owner, and loop-state refuses a write keyed on the old one.

- Every commit message: \`Refs #${number}\`.
- \`slot_report\` and \`slot_await_ci\` \`issue\`: \`${key}\`.
- \`verify-claim.sh resolution ${key}\`.
- \`gh\` calls on this issue: \`-R ${key%%#*}\`.
SECTION
}

# The brief plus addendum the way the helper must build it, by hand, from the same inputs.
expected_brief() {
  local flow="$1" key="${2:-acme/widgets#7}"
  printf '# Add the widget {{braces}}\n\nMake the widget.\n\nSecond paragraph with `code`.\n' >"$BATS_TEST_TMPDIR/issue.txt"
  printf '%s' "$flow" >"$BATS_TEST_TMPDIR/flow.txt"
  printf '%s' "$ORCH" >"$BATS_TEST_TMPDIR/orch.txt"
  bash "$ROOT/scripts/render-brief.sh" specialist-slot-worker \
    --issue-file "$BATS_TEST_TMPDIR/issue.txt" \
    --input repo_flow="$BATS_TEST_TMPDIR/flow.txt" \
    --input orchestrator_thread_id="$BATS_TEST_TMPDIR/orch.txt"
  printf '\n'
  expected_slot_section "$key" "${key##*#}" "https://github.com/acme/widgets/issues/7"
  printf '\n'
  cat "$ROOT/scripts/launch-slot-addendum.md"
}

# json_get <json file> <python expression over d>
json_get() {
  python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$1" "$2"
}

# Pulls the JSON block that follows the heading containing $1 out of the default output.
section_json() {
  python3 -I -c '
import sys, json
text = open(sys.argv[1], encoding="utf-8").read()
head = [i for i, l in enumerate(text.split("\n")) if l.startswith("## ") and sys.argv[2] in l]
lines = text.split("\n")[head[0] + 1:]
body = []
for l in lines:
    if l.startswith("## "):
        break
    body.append(l)
block = "\n".join(body)
start = block.index("```json") + len("```json\n")
end = block.index("\n```", start)
sys.stdout.write(block[start:end])
' "$2" "$1"
}

run_default() {
  "$SCRIPT" "$@" >"$BATS_TEST_TMPDIR/out.txt" 2>"$BATS_TEST_TMPDIR/err.txt"
}

@test "no arguments is a usage error" {
  run bash "$SCRIPT"
  [ "$status" -eq 2 ]
  [[ "$output" == *"usage:"* ]]
}

@test "a target that is not owner/repo#N is a usage error" {
  run bash "$SCRIPT" 7 --orchestrator "$ORCH"
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" acme/widgets --orchestrator "$ORCH"
  [ "$status" -eq 2 ]
}

@test "the orchestrator thread id is required" {
  run bash "$SCRIPT" acme/widgets#7
  [ "$status" -eq 2 ]
  [[ "$output" == *"--orchestrator"* ]]
}

@test "an unknown model, flow, host or option is a usage error and calls nothing" {
  run bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --model gpt
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --flow merge
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --host mars
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --nope
  [ "$status" -eq 2 ]
  [ ! -f "$STUB/gh-calls.txt" ]
}

@test "--brief-only prints the render-brief output, the slot section, then the addendum, byte for byte" {
  bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --flow trunk --brief-only >"$BATS_TEST_TMPDIR/got.md"
  expected_brief trunk >"$BATS_TEST_TMPDIR/want.md"
  cmp "$BATS_TEST_TMPDIR/got.md" "$BATS_TEST_TMPDIR/want.md"
}

@test "the flow defaults to pr, branch + PR in every repo, and --flow trunk still reaches the repo_flow slot (example_conf#1777)" {
  bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --brief-only >"$BATS_TEST_TMPDIR/got.md"
  expected_brief pr >"$BATS_TEST_TMPDIR/want.md"
  cmp "$BATS_TEST_TMPDIR/got.md" "$BATS_TEST_TMPDIR/want.md"
  bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --flow trunk --brief-only >"$BATS_TEST_TMPDIR/got.md"
  expected_brief trunk >"$BATS_TEST_TMPDIR/want.md"
  cmp "$BATS_TEST_TMPDIR/got.md" "$BATS_TEST_TMPDIR/want.md"
}

@test "the brief carries the issue text verbatim, braces included, and the thread id" {
  run bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --brief-only
  [ "$status" -eq 0 ]
  [[ "$output" == *"# Add the widget {{braces}}"* ]]
  [[ "$output" == *"Second paragraph with \`code\`."* ]]
  [[ "$output" == *"$ORCH"* ]]
}

@test "the brief names the exact issue key and number, which the issue text lacks (example_conf#1599)" {
  run bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --brief-only
  [ "$status" -eq 0 ]
  [[ "$output" == *"Issue: \`acme/widgets#7\`"* ]]
  [[ "$output" == *"https://github.com/acme/widgets/issues/7"* ]]
  [[ "$output" == *"Refs #7"* ]]
  [[ "$output" == *"verify-claim.sh resolution acme/widgets#7"* ]]
  [[ "$output" == *"\`slot_await_ci\` \`issue\`: \`acme/widgets#7\`"* ]]
}

@test "the brief tells a sweep worker to put ARGUS_SWEEP=<owner/repo>#<N> before each cross-repo commit and push (example_conf#1782)" {
  run bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --brief-only
  [ "$status" -eq 0 ]
  [[ "$output" == *"ARGUS_SWEEP=<owner/repo>#<N>"* ]]
  [[ "$output" == *"\`sweep\` issue"* ]]
}

@test "the slot key is the owner the caller named, so a repo that moved owner is not guessed (example_conf#1599)" {
  run bash "$SCRIPT" new-owner/widgets#7 --orchestrator "$ORCH" --brief-only
  [ "$status" -eq 0 ]
  [[ "$output" == *"Issue: \`new-owner/widgets#7\`"* ]]
  [[ "$output" == *"\`slot_report\` and \`slot_await_ci\` \`issue\`: \`new-owner/widgets#7\`"* ]]
  [[ "$output" == *"-R new-owner/widgets"* ]]
}

@test "the issue is fetched with gh issue view on the right repo" {
  bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --brief-only >/dev/null
  grep -qE '^issue view 7 .*-R acme/widgets|^issue view 7 .*--repo acme/widgets' "$STUB/gh-calls.txt"
}

# example_conf#1747: the tick used to type the assign call itself, and a `gh api -X POST` the model typed raised an
# approval prompt that held the tick from 03:13 to 05:38 AEDT on 26 Nov 2026. The script makes the call, so no
# model-typed command is left in the launch.
@test "the script assigns the issue itself and prints no assign command for the tick to type (example_conf#1747)" {
  run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --host hstb
  grep -qxF "api -X POST repos/acme/widgets/issues/7/assignees -f assignees[]=deanjstone" "$STUB/gh-calls.txt"
  ! grep -qF "gh api" "$BATS_TEST_TMPDIR/out.txt"
  grep -qF "acme/widgets#7" <<<"$(grep -i 'assigned' "$BATS_TEST_TMPDIR/out.txt")"
  grep -q '^## 1\. t3_thread_launch' "$BATS_TEST_TMPDIR/out.txt"
  grep -q '^## 2\. slot_start' "$BATS_TEST_TMPDIR/out.txt"
}

@test "the assign call runs after the issue is read and before anything is printed" {
  run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture
  [ "$(grep -n -m1 '^issue view' "$STUB/gh-calls.txt" | cut -d: -f1)" -lt "$(grep -n -m1 '^api ' "$STUB/gh-calls.txt" | cut -d: -f1)" ]
  [ "$(grep -c '^api ' "$STUB/gh-calls.txt")" -eq 1 ]
}

@test "--brief-only assigns nothing (example_conf#1747)" {
  bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --brief-only >/dev/null
  ! grep -q '^api ' "$STUB/gh-calls.txt"
}

@test "a refused launch (no --project-id) assigns nothing (example_conf#1747)" {
  run_default acme/widgets#7 --orchestrator "$ORCH" || rc=$?
  [ "${rc:-0}" -eq 2 ]
  ! grep -q '^api ' "$STUB/gh-calls.txt"
}

@test "a failed assign exits 1 and prints no launch inputs (example_conf#1747)" {
  touch "$STUB/assign-fails"
  run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture || rc=$?
  [ "${rc:-0}" -eq 1 ]
  [ ! -s "$BATS_TEST_TMPDIR/out.txt" ]
  grep -qF 'could not assign' "$BATS_TEST_TMPDIR/err.txt"
  grep -qF 'acme/widgets#7' "$BATS_TEST_TMPDIR/err.txt"
}

@test "default output: the launch JSON and the slot_start JSON" {
  LAUNCH_SLOT_NOW=2026-12-03T00:00:00Z run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --host hstb
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]')" = "{'instanceId': 'claudeAgent', 'model': 'claude-haiku-5-5', 'options': {'effort': 'low'}}" ]
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["workspaceStrategy"]')" = "{'type': 'worktree', 'baseRef': 'main', 'startFromOrigin': True}" ]
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["title"]')" = "widgets/7 Add the widget {{braces}}" ]
  [[ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["clientRequestId"]')" =~ ^[0-9a-f-]{36}$ ]]
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" '"scratch" in d')" = "False" ]
  section_json 'slot_start' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/slot.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/slot.json" 'd["issue"]')" = "acme/widgets#7" ]
  [ "$(json_get "$BATS_TEST_TMPDIR/slot.json" 'd["caller_thread_id"]')" = "$ORCH" ]
  [ "$(json_get "$BATS_TEST_TMPDIR/slot.json" 'd["host"]')" = "hstb" ]
  [ "$(json_get "$BATS_TEST_TMPDIR/slot.json" 'sorted(d)')" = "['caller_thread_id', 'host', 'issue', 'model', 'thread_id']" ]
}

@test "default output: step 3 groups the worker into the Workers group, with the id and name from slot-workers-group.json (fix config#2733)" {
  run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --host hstb
  grep -q '^## 3\. t3_thread_group' "$BATS_TEST_TMPDIR/out.txt"
  section_json 't3_thread_group' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/group.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/group.json" 'd["action"]')" = "group" ]
  [ "$(json_get "$BATS_TEST_TMPDIR/group.json" 'd["threadId"]')" = "<threadId from step 1>" ]
  [ "$(json_get "$BATS_TEST_TMPDIR/group.json" 'd["group"]')" = "{'id': '00000000-0000-4000-8000-000000000001', 'name': 'Workers'}" ]
}

@test "the launch message is the --brief-only brief, byte for byte" {
  run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --flow pr
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  python3 -I -c 'import json,sys; sys.stdout.write(json.load(open(sys.argv[1]))["message"])' "$BATS_TEST_TMPDIR/launch.json" >"$BATS_TEST_TMPDIR/msg.md"
  expected_brief pr >"$BATS_TEST_TMPDIR/want.md"
  cmp "$BATS_TEST_TMPDIR/msg.md" "$BATS_TEST_TMPDIR/want.md"
}

@test "--model picks the model id for haiku and opus (sonnet needs a live worker_model_default, example_conf#1873)" {
  for pair in haiku:claude-haiku-5-5 opus:claude-opus-5-6; do
    run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model "${pair%%:*}"
    section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
    [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]["model"]')" = "${pair##*:}" ]
    [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]["instanceId"]')" = "claudeAgent" ]
    [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]["options"]')" = "{'effort': 'low'}" ]
  done
}

@test "--scratch swaps the worktree for scratch: true; --project-id is passed through" {
  run_default acme/widgets#7 --orchestrator "$ORCH" --scratch --project-id proj-123
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["scratch"]')" = "True" ]
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" '"workspaceStrategy" in d')" = "False" ]
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["projectId"]')" = "proj-123" ]
}

@test "a repo slot with no --project-id is a usage error and prints nothing: no scratch fallback (example_conf#1583)" {
  run_default acme/widgets#7 --orchestrator "$ORCH" || rc=$?
  [ "${rc:-0}" -eq 2 ]
  [ ! -s "$BATS_TEST_TMPDIR/out.txt" ]
  grep -qF 'project-id' "$BATS_TEST_TMPDIR/err.txt"
  grep -qF 't3_project_list' "$BATS_TEST_TMPDIR/err.txt"
  grep -qF 'widgets' "$BATS_TEST_TMPDIR/err.txt"
}

@test "an empty --project-id counts as missing (example_conf#1583)" {
  run_default acme/widgets#7 --orchestrator "$ORCH" --project-id "" || rc=$?
  [ "${rc:-0}" -eq 2 ]
  [ ! -s "$BATS_TEST_TMPDIR/out.txt" ]
}

@test "--scratch (multi-repo work) needs no --project-id and the launch JSON has none (example_conf#1583)" {
  run_default acme/widgets#7 --orchestrator "$ORCH" --scratch
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["scratch"]')" = "True" ]
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" '"projectId" in d')" = "False" ]
}

@test "--brief-only needs no --project-id (example_conf#1583)" {
  run bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --brief-only
  [ "$status" -eq 0 ]
  [[ "$output" == *"Brief: specialist-slot-worker"* ]]
}

@test "--environment-id puts environmentId in the launch JSON (a exhosta worker launched from HSTB); without it there is none (example_conf#1568)" {
  run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --host exhosta --environment-id env-exhosta-1
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["environmentId"]')" = "env-exhosta-1" ]
  section_json 'slot_start' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/slot.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/slot.json" 'd["host"]')" = "exhosta" ]
  [ "$(json_get "$BATS_TEST_TMPDIR/slot.json" 'sorted(d)')" = "['caller_thread_id', 'host', 'issue', 'model', 'thread_id']" ]
  run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --host hstb
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" '"environmentId" in d')" = "False" ]
}

@test "--environment-id with --host hstb is a usage error: a local launch names no environment (example_conf#1568)" {
  run bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --host hstb --environment-id env-exhosta-1
  [ "$status" -eq 2 ]
  [[ "$output" == *"--environment-id"* ]]
  [ ! -f "$STUB/gh-calls.txt" ]
}

@test "an efficiency:orchestrator issue gets budget_exempt in slot_start, no other issue does" {
  run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture
  section_json 'slot_start' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/slot.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/slot.json" '"budget_exempt" in d')" = "False" ]
  cat >"$STUB/issue.json" <<'JSON'
{"title":"Cut tick cost","author":{"login":"acme-org"},"body":"Body.","labels":[{"name":"efficiency:orchestrator"}],"url":"https://github.com/acme/widgets/issues/9"}
JSON
  run_default acme/widgets#9 --orchestrator "$ORCH" --project-id proj-fixture
  section_json 'slot_start' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/slot.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/slot.json" 'd["budget_exempt"]')" = "True" ]
}

@test "the output names the flow and model it chose so a wrong default is visible" {
  run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model haiku
  grep -qE 'flow: pr' "$BATS_TEST_TMPDIR/out.txt"
  grep -qE 'model: claude-haiku-5-5' "$BATS_TEST_TMPDIR/out.txt"
}

@test "a gh failure or an empty issue exits 1, prints no brief and names the cause" {
  rm "$STUB/issue.json"
  run --separate-stderr bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ "$stderr" == *"launch-slot:"* ]]
  printf '{"title":"T","author":{"login":"acme-org"},"body":"","labels":[]}' >"$STUB/issue.json"
  run --separate-stderr bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
}

@test "the addendum adds no closing keyword and no literal CI-skip token" {
  ! grep -iE '\[(skip ci|ci skip|no ci|skip actions|actions skip)\]' "$ROOT/scripts/launch-slot-addendum.md"
  ! grep -iE '(^|[^A-Za-z`])(closes|fixes|resolves) #[0-9]' "$ROOT/scripts/launch-slot-addendum.md"
}

# Every rule of the charter's old inline Worker brief, as a phrase a worker must be able to read in
# the brief or the addendum (example_conf#1559). One line each: <flow> | <rule> | <phrase>.
@test "the brief plus addendum still carries every rule the charter's Worker brief carried" {
  local rules=(
    "assess then act|Assess the issue"
    "build test-first|Build test-first"
    "merge own green PR|whatever the PR changes"
    "never close the issue|Never close the issue"
    "no gh issue close|gh issue close"
    "Refs #N throughout|Refs #N"
    "owner-first Resolution|Nothing for you to do."
    "Resolution evidence last|## Resolution evidence"
    "verify-claim resolution|verify-claim.sh resolution"
    "report with the skill|/report-to-aquila"
    "not yet due marker|Not before: <ISO date-time with offset>"
    "unassign yourself|unassign yourself"
    "unassign command|gh issue edit <n> -R <repo> --remove-assignee deanjstone"
    "queue skips a not-before issue|The queue skips it until the date passes"
    "owner question parks|needs:owner"
    "owner question reports|needs_owner"
    "README stays current|README when setup, commands, config, env, deploy or public behaviour changed"
    "owner's data and customisation|keep their data and customisation working"
    "no live changes|No live changes"
    "relayed live approval|relays the owner's approval of that exact command"
    "release your slot while CI runs|**Release your slot while CI runs**"
    "slot_await_ci|slot_await_ci"
    "stop background tasks first|stop every background task of your own"
    "slot_report only while running|Call \`slot_report\` only while your slot is running"
    "Not reported fallback|Not reported:"
    "slot_await_ci missing fallback|awaiting cap is full"
    "one watch per wait|**One watch per wait**"
    "TaskStop before re-arm|TaskStop the old one before you re-arm"
    "foreground long timeout|in the **foreground** with a long \`timeout\`"
    "slot_await_ci while checks run, no watch|no \`watch_pull_request\`, no background wait"
    "unwatch before merge|unwatch_pull_request"
    "CI skip in prose|the skip-CI marker"
    "main moved|PR-tested head"
    "merge tree|merge tree"
    "NODE_OPTIONS|NODE_OPTIONS=--max-old-space-size=1536"
    "one heavy command|one heavy command at a time"
    "host-wide heavy lock|scripts/heavy-lock.sh"
    "heavy lock timeout|HEAVY_LOCK_TIMEOUT"
    "waiting on the lock is normal|Waiting on it is normal"
    "heavy lock memory cap|HEAVY_LOCK_MEMORY_MAX"
    "exhosta: no whole suite|never the whole suite"
    "exhosta: scoped bats set|ci-bats-scope.sh"
    "exhosta: CI runs the rest|let CI run the rest"
    "single-worker tests|vitest run --maxWorkers=1"
    "memory check|\`free -m\`"
    "pressure check|/proc/pressure/memory"
    "verify-claim tests bound|verify-claim.sh tests"
    "one headless browser page|one headless browser page"
    "no dev server|Leave no dev server running"
    "no subagents for builds|no subagents for build or test work"
    "shell commands that ask|**Shell commands that ask.**"
    "git -C example|git -C /home/example/repos/agent-loop show origin/main:apps/loop-state-mcp/deploy.sh"
    "deploy push deploys only|**Deploy push.**"
    "no release versioning|no version tag"
    "frontend keeps tags|frontend alone keeps release tags"
    "deploy workflow wiring tests|wiring tests that fail against the old workflow"
    "capture files|{date}_capture-{seq}_{type}_{repo|general}_{slug}.md"
    "approval prompts wait unseen|**Approval prompts wait unseen.**"
    "foreground subagents|foreground subagents"
    "pendingRequestCount|pendingRequestCount"
    "no rm -rf on substitution|rm -rf"
    "never remove your worktree|Never remove your own worktree"
    "markdown links|markdown link"
    "AEDT|AEDT"
    "nudge contract|[afk-nudge] <issue> <outcome>"
    "Ready to settle|Ready to settle:"
    "not real failures|**Not real failures:**"
    "read all docs before a hosted service|read every applicable doc page"
    "cite the docs read|Cite the pages read"
    "oomd re-run|systemd-oomd"
    "pr flow: branch off origin/main|off \`origin/main\` on a branch with a commit-type prefix"
    "pr flow: small commits pushed regularly|**Small commits, pushed regularly.**"
    "pr flow: draft PR on first push|**Draft PR on the first push, thread linked.**"
    "pr flow: pull_request_create links|\`pull_request_create\`"
    "pr flow: link_pull_request fallback|\`link_pull_request\`"
    "pr flow: keep the link through the merge|it stays on the thread through the merge"
    "pr flow: mark ready after the check|gh pr ready"
    "pr flow: CI alone before ready|**CI alone before ready**"
    "pr flow: rebase onto main|Rebase the branch onto \`origin/main\`"
    "pr flow: force-with-lease own branch|git push --force-with-lease"
    "pr flow: no plain force|Never a plain force"
    "pr flow: merge wrapper|scripts/worker/merge.sh"
    "pr flow: rebase merge|gh pr merge <PR> --rebase --delete-branch"
    "pr flow: hook gated|hooks/merge-gate.py"
    "pr flow: never squash|Never squash or make a merge commit"
    "pr flow: confirm MERGED|MERGED"
    "pr flow: red main reverts the merged PR|revert the merged PR"
    "pr flow: never fix forward|Never fix forward on a red"
    "pr flow: PR branch is the handover|**Handover is the PR branch.**"
    "pr flow: wip retired|\`wip/\` branches are retired"
    "pr flow: slot_await_ci on the PR URL|\`ref\` the PR URL"
    "pr flow: red checks fix in the PR|fix it in the PR and push"
    "pr flow: feature flags|**Feature flags:**"
    "pr flow: registry.json|registry.json"
    "pr flow: sweep fanout commit|fanout-commit.sh commit"
  )
  local brief_file="$BATS_TEST_TMPDIR/brief.md" entry name phrase
  bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --brief-only >"$brief_file"
  for entry in "${rules[@]}"; do
    name="${entry%%|*}"
    phrase="${entry#*|}"
    grep -qiF -- "$phrase" "$brief_file" || { echo "brief plus addendum lacks [$name]: $phrase"; return 1; }
  done
}

# config#2249: the addendum settles the three places where the brief's landing steps contradicted it.
@test "the addendum overrides the brief's landing steps: one merge command, one checks-red path per route, cleanup at hand-over (config#2249)" {
  local addendum="$ROOT/scripts/launch-slot-addendum.md"
  for anchor in 'this section wins' 'the only merge a worker runs is `merge.sh`' "replaces brief step 10's raw" 'On the fallback path (no hand-over)' 'without `merge_on_green`' 'whether or not `/report-to-aquila` runs'; do
    grep -qF -- "$anchor" "$addendum" || { echo "addendum lacks: $anchor"; return 1; }
  done
}

# example_conf#1701: a read-only `curl -X GET` or a `$U/$f` loop URL stopped a research child on an approval prompt.
@test "the addendum tells a worker to use a plain curl URL and literal URLs, not -X GET or a loop variable (example_conf#1701)" {
  for anchor in 'example_conf#1701' 'plain `curl URL`' 'no `-X GET`' 'literal URL' 'loop variable'; do
    grep -qF -- "$anchor" "$ROOT/scripts/launch-slot-addendum.md" || { echo "addendum lacks: $anchor"; return 1; }
  done
}

@test "the research skill carries the same curl rule for a research child (example_conf#1701)" {
  for anchor in 'example_conf#1701' 'plain `curl URL`' 'no `-X GET`' 'literal URL' 'loop variable'; do
    grep -qF -- "$anchor" "$ROOT/envs/hstb/skills/research/SKILL.md" || { echo "research skill lacks: $anchor"; return 1; }
  done
}

# example_conf#1521: a worker leaves nothing of its own running or lying around when it reports.
@test "the addendum tells a worker to clean up its own processes and scratch output before reporting (example_conf#1521)" {
  for anchor in 'example_conf#1521' 'Clean up before you report' 'by the PID you started' 'never another' 'scratch build output' '`df -h /`' '`free -m`' 'Resolution evidence' '`worktree-hygiene`' '`disk-watch`'; do
    grep -qF -- "$anchor" "$ROOT/scripts/launch-slot-addendum.md" || { echo "addendum lacks: $anchor"; return 1; }
  done
}

# example_conf#1777 (map #1763): trunk is retired, so the addendum carries no trunk section, no wip/ handover branch and no
# trunk revert-first landing. A red main after a merge still reverts first, by reverting the merged PR.
@test "the addendum carries no trunk section, no wip/ handover and no trunk revert range (example_conf#1777)" {
  local addendum="$ROOT/scripts/launch-slot-addendum.md"
  ! grep -qF '### Trunk repos' "$addendum"
  ! grep -qF 'wip/<issue>-<slug>' "$addendum"
  ! grep -qF 'git revert <base>..<head>' "$addendum"
  ! grep -qF 'Small commits, one landing' "$addendum"
  grep -qF '### Branch + PR flow (every repo)' "$addendum"
}

@test "the launch helper defaults to the pr flow, and the charter says so (example_conf#1777)" {
  grep -qE '^orchestrator="" model="" flow="pr"' "$SCRIPT"
  grep -qF '(default pr, every repo' "$ROOT/envs/hstb/charters/orchestrator.md"
}

# example_conf#1791: example_hub/59 parked 2 days on a body gate ("until frontend/231 closes") that an
# `ordering` entry had lifted 15 hours earlier. The brief now carries the entries that name the issue
# or an issue its text refers to, ahead of the addendum.
gate_issue() {
  cat >"$STUB/issue.json" <<'JSON'
{"title":"UI work","author":{"login":"acme-org"},"body":"No UI/UX slot starts until [frontend/231](https://github.com/deanjstone/frontend/issues/231) closes.","labels":[{"name":"mode:afk"}],"url":"https://github.com/acme/widgets/issues/9"}
JSON
}

@test "an ordering entry that names an issue the body gates on reaches the brief with its owner quote (example_conf#1791)" {
  gate_issue
  run bash "$SCRIPT" acme/widgets#9 --orchestrator "$ORCH" --brief-only
  [ "$status" -eq 0 ]
  [[ "$output" == *"## Directives that bear on this issue"* ]]
  [[ "$output" == *"UI SDK gate lifted (owner, 25 Nov 2026 ~07:47 AEDT: \"example reason\")"* ]]
  [[ "$output" == *"outrank the issue text"* ]]
  [[ "$output" != *"Cut CI first"* ]]
  [[ "$output" != *"Widgets hold"* ]]
  [[ "$output" != *"Budget: only"* ]]
}

# config#2524: a standing_orders entry that names the issue is an owner order too, and reaches the brief like an
# ordering entry does. An expired entry and one that names another issue do not.
@test "a live standing_orders entry that names the issue reaches the brief with its owner quote (config#2524)" {
  gate_issue
  cat >"$STUB/standing.json" <<'JSON'
{"version":9,"record":{"ordering":[],"standing_orders":[
{"order":"Do the frontend#231 UI work before parking (owner)","owner_quote":"example quote","at":"2026-12-18T06:05:00+11:00","until":"2099-12-19T00:00:00+11:00"},
{"order":"Hold widgets#9 until the audit (owner, expired)","owner_quote":"hold widgets nine","at":"2026-12-01T06:05:00+11:00","until":"2026-12-02T00:00:00+11:00"},
{"order":"Widgets#77 waits for the audit (owner)","owner_quote":"widgets hold","at":"2026-12-18T06:05:00+11:00"}
]}}
JSON
  run bash "$SCRIPT" acme/widgets#9 --orchestrator "$ORCH" --brief-only --directives-file "$STUB/standing.json"
  [ "$status" -eq 0 ]
  [[ "$output" == *"## Directives that bear on this issue"* ]]
  [[ "$output" == *"Do the frontend#231 UI work before parking (owner)"* ]]
  [[ "$output" == *"example quote"* ]]
  [[ "$output" != *"hold widgets nine"* ]]
  [[ "$output" != *"Widgets#77 waits"* ]]
}

@test "the directives section sits between the slot section and the addendum (example_conf#1791)" {
  gate_issue
  run bash "$SCRIPT" acme/widgets#9 --orchestrator "$ORCH" --brief-only
  [ "$status" -eq 0 ]
  slot_at="${output%%## Directives that bear on this issue*}"
  rest="${output#*## Directives that bear on this issue}"
  [[ "$slot_at" == *"## This slot's issue"* ]]
  [[ "$rest" == *"## example_conf addendum"* ]]
  [[ "$slot_at" != *"## example_conf addendum"* ]]
}

@test "an entry that names the issue itself reaches the brief (example_conf#1791)" {
  run bash "$SCRIPT" acme/widgets#77 --orchestrator "$ORCH" --brief-only
  [ "$status" -eq 0 ]
  [[ "$output" == *"Widgets hold (owner, 26 Nov 2026 09:00 AEDT)"* ]]
  [[ "$output" != *"UI SDK gate lifted"* ]]
}

@test "a ref written as owner/repo#N, repo#N or a URL in the body matches the same way (example_conf#1791)" {
  for text in 'see deanjstone/frontend#231' 'see frontend#231' 'see https://github.com/acme-org/frontend/pull/231'; do
    python3 -I -c 'import json,sys; print(json.dumps({"title":"t","author":{"login":"acme-org"},"body":sys.argv[1],"labels":[],"url":"https://github.com/acme/widgets/issues/9"}))' "$text" >"$STUB/issue.json"
    run bash "$SCRIPT" acme/widgets#9 --orchestrator "$ORCH" --brief-only
    [ "$status" -eq 0 ]
    [[ "$output" == *"UI SDK gate lifted"* ]]
  done
}

@test "a different issue number in the same repo does not match (example_conf#1791)" {
  python3 -I -c 'import json; print(json.dumps({"title":"t","author":{"login":"acme-org"},"body":"see frontend#2310 and frontend#23","labels":[],"url":"https://github.com/acme/widgets/issues/9"}))' >"$STUB/issue.json"
  run bash "$SCRIPT" acme/widgets#9 --orchestrator "$ORCH" --brief-only
  [ "$status" -eq 0 ]
  [[ "$output" != *"Directives that bear on this issue"* ]]
}

@test "no matching entry adds no section: the brief is byte for byte the one without directives (example_conf#1791)" {
  printf '{"version":7,"record":{"ordering":["nothing here names an issue"]}}' >"$STUB/none.json"
  bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --brief-only --directives-file "$STUB/none.json" >"$BATS_TEST_TMPDIR/got.md"
  expected_brief pr >"$BATS_TEST_TMPDIR/want.md"
  cmp "$BATS_TEST_TMPDIR/got.md" "$BATS_TEST_TMPDIR/want.md"
}

@test "--directives-file beats the environment value (example_conf#1791)" {
  gate_issue
  printf '{"version":8,"record":{"ordering":["Other note: frontend#231 is still blocked."]}}' >"$STUB/other.json"
  run bash "$SCRIPT" acme/widgets#9 --orchestrator "$ORCH" --brief-only --directives-file "$STUB/other.json"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Other note: frontend#231 is still blocked."* ]]
  [[ "$output" != *"UI SDK gate lifted"* ]]
}

@test "--brief-only with no directives file or env value adds no section and reads no loop-state (example_conf#1791)" {
  gate_issue
  unset LAUNCH_SLOT_DIRECTIVES_FILE
  run bash "$SCRIPT" acme/widgets#9 --orchestrator "$ORCH" --brief-only
  [ "$status" -eq 0 ]
  [[ "$output" != *"Directives that bear on this issue"* ]]
}

@test "a launch whose directives cannot be read exits 1, prints nothing and assigns nothing (example_conf#1791)" {
  gate_issue
  unset LAUNCH_SLOT_DIRECTIVES_FILE
  export LOOP_WAKE_URL="http://127.0.0.1:1" LOOP_WAKE_TOKEN_DIR="$BATS_TEST_TMPDIR/no-tokens"
  run --separate-stderr bash "$SCRIPT" acme/widgets#9 --orchestrator "$ORCH" --project-id proj-fixture
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ "$stderr" == *"directives"* ]]
  ! grep -q "assignees" "$STUB/gh-calls.txt"
}

@test "a directives file that is not a directives result exits 1 and prints nothing (example_conf#1791)" {
  printf 'not json' >"$STUB/bad.json"
  run --separate-stderr bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --brief-only --directives-file "$STUB/bad.json"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ "$stderr" == *"directives"* ]]
}

@test "the launch message carries the directives section too (example_conf#1791)" {
  gate_issue
  run_default acme/widgets#9 --orchestrator "$ORCH" --project-id proj-fixture
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [[ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["message"]')" == *"UI SDK gate lifted"* ]]
}

# example_conf#1835: a live `worker_model_default` directive is the worker model when --model is not passed,
# so the default comes from the directives record, not from the charter's prose or the script's built-in default.
write_model_directives() {
  printf '{"version":8,"record":{"ordering":[],"worker_model_default":%s}}\n' "$1" >"$BATS_TEST_TMPDIR/model.json"
}

@test "no --model: a live worker_model_default picks its model (example_conf#1835)" {
  write_model_directives '{"model":"haiku","until":"2099-12-02T21:00:00Z"}'
  run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --directives-file "$BATS_TEST_TMPDIR/model.json"
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]["model"]')" = "claude-haiku-5-5" ]
  grep -qE 'model: claude-haiku-5-5' "$BATS_TEST_TMPDIR/out.txt"
}

@test "no --model: an expired worker_model_default falls back to the haiku default (example_conf#1835, example_conf#1854)" {
  write_model_directives '{"model":"sonnet","until":"2000-12-02T21:00:00Z"}'
  LAUNCH_SLOT_NOW=2026-12-03T00:00:00Z run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --directives-file "$BATS_TEST_TMPDIR/model.json"
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]["model"]')" = "claude-haiku-5-5" ]
}

# example_conf#1873: owner decision, 30 Nov 2026. A Sonnet slot needs the owner's live
# worker_model_default, so a --model sonnet from the tick with no such directive launches nothing.
@test "--model sonnet is refused while the live worker_model_default is haiku: nothing launched, nothing assigned (example_conf#1873)" {
  write_model_directives '{"model":"haiku","until":"2099-12-02T21:00:00Z"}'
  run --separate-stderr bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model sonnet --directives-file "$BATS_TEST_TMPDIR/model.json"
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  [[ "$stderr" == *"worker_model_default"* ]]
  ! grep -q 'assignees' "$STUB/gh-calls.txt"
}

@test "--model sonnet launches when the live worker_model_default names sonnet (example_conf#1873)" {
  write_model_directives '{"model":"sonnet","until":"2099-12-02T21:00:00Z"}'
  run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model sonnet --directives-file "$BATS_TEST_TMPDIR/model.json"
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]["model"]')" = "claude-sonnet-5-6" ]
}

@test "a malformed worker_model_default launches nothing and assigns nothing (example_conf#1835)" {
  write_model_directives '{"model":"opus","until":"2099-12-02T21:00:00Z"}'
  run --separate-stderr bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --directives-file "$BATS_TEST_TMPDIR/model.json"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ "$stderr" == *"worker_model_default"* ]]
  ! grep -q 'assignees' "$STUB/gh-calls.txt"
}

# Directives v134 (owner decision, 30 Nov 2026): with no --model and no live
# worker_model_default, a slot is Haiku with no end date. The old Haiku trial's cutoff is gone (example_conf#1854).
@test "no --model, no directive: the default is haiku (example_conf#1844, example_conf#1854)" {
  run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]["model"]')" = "claude-haiku-5-5" ]
  grep -qE 'model: claude-haiku-5-5' "$BATS_TEST_TMPDIR/out.txt"
}

@test "no --model, no directive: the default stays haiku after the old trial's end date (example_conf#1854)" {
  LAUNCH_SLOT_NOW=2026-12-03T00:00:00Z run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]["model"]')" = "claude-haiku-5-5" ]
}

@test "no --model: a live worker_model_default beats the Haiku default, both ways (example_conf#1844)" {
  write_model_directives '{"model":"sonnet","until":"2099-12-02T21:00:00Z"}'
  LAUNCH_SLOT_NOW=2026-12-01T00:00:00Z run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --directives-file "$BATS_TEST_TMPDIR/model.json"
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]["model"]')" = "claude-sonnet-5-6" ]
}

@test "--model sonnet with no live worker_model_default is refused, not launched on Sonnet (example_conf#1873)" {
  LAUNCH_SLOT_NOW=2026-12-03T00:00:00Z run --separate-stderr bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model sonnet
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  [[ "$stderr" == *"worker_model_default"* ]]
  ! grep -q 'assignees' "$STUB/gh-calls.txt"
}

@test "--model haiku still wins after the old trial's end (example_conf#1844)" {
  LAUNCH_SLOT_NOW=2026-12-03T00:00:00Z run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model haiku
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]["model"]')" = "claude-haiku-5-5" ]
}

# config#1947: at most one running bug slot. Launching a second bug while a bug slot is running is
# refused (exit 2, nothing assigned, nothing printed).
@test "launching a second type:bug slot while a bug slot is running is refused and assigns nothing (config#1947)" {
  cat >"$STUB/issue-acme-org_config-1910.json" <<'JSON'
{"title":"fix: second bug","author":{"login":"acme-org"},"body":"Another bug.","labels":[{"name":"type:bug"},{"name":"wave:w1"},{"name":"mode:afk"}],"url":"https://github.com/acme-org/config/issues/1910"}
JSON
  cat >"$STUB/issue-acme-org_config-1906.json" <<'JSON'
{"title":"fix: first bug","author":{"login":"acme-org"},"body":"First bug.","labels":[{"name":"type:bug"},{"name":"wave:w1"},{"name":"mode:afk"}],"url":"https://github.com/acme-org/config/issues/1906"}
JSON
  printf '{"slots":[{"issue":"acme-org/config#1906","state":"running"}]}\n' >"$STUB/slots.json"
  run --separate-stderr bash "$SCRIPT" acme-org/config#1910 --orchestrator "$ORCH" --project-id proj-fixture --slots-file "$STUB/slots.json"
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  [[ "$stderr" == *"bug slot is already running"* ]]
  [[ "$stderr" == *"acme-org/config#1906"* ]]
  ! grep -q 'assignees' "$STUB/gh-calls.txt"
}

# config#2476: a priority bug (the directives `priority` class, hooks/backlog-labels.py priority) launches beside a
# running bug slot. LAUNCH_SLOT_PRIORITY is the reader command, run as `<cmd> priority <ref>`.
priority_stub() {  # priority_stub <true|false>
  cat >"$STUB/priority" <<'SH'
#!/usr/bin/env bash
echo "$*" >>"$STUB/priority.log"
echo "BACKLOG_DIRECTIVES=${BACKLOG_DIRECTIVES:-}" >>"$STUB/priority.log"
[ ! -f "$STUB/priority_fail" ] || { echo "gh: rate limited" >&2; exit 1; }
printf '{"paused":false,"waiting":false,"priority":{"%s":%s}}\n' "$2" "$(cat "$STUB/priority.value")"
SH
  chmod +x "$STUB/priority"
  printf '%s' "$1" >"$STUB/priority.value"
  export LAUNCH_SLOT_PRIORITY="$STUB/priority"
}

two_bugs() {
  cat >"$STUB/issue-acme-org_config-1910.json" <<'JSON'
{"title":"fix: second bug","author":{"login":"acme-org"},"body":"Another bug.","labels":[{"name":"type:bug"},{"name":"wave:w1"},{"name":"mode:afk"}],"url":"https://github.com/acme-org/config/issues/1910"}
JSON
  cat >"$STUB/issue-acme-org_config-1906.json" <<'JSON'
{"title":"fix: first bug","author":{"login":"acme-org"},"body":"First bug.","labels":[{"name":"type:bug"},{"name":"wave:w1"},{"name":"mode:afk"}],"url":"https://github.com/acme-org/config/issues/1906"}
JSON
  printf '{"slots":[{"issue":"acme-org/config#1906","state":"running"}]}\n' >"$STUB/slots.json"
}

@test "a priority bug launches beside a running bug slot (config#2476)" {
  two_bugs
  priority_stub true
  run_default acme-org/config#1910 --orchestrator "$ORCH" --project-id proj-fixture --slots-file "$STUB/slots.json"
  grep -q '^## 2\. slot_start' "$BATS_TEST_TMPDIR/out.txt"
  grep -q 'assignees' "$STUB/gh-calls.txt"
  grep -qF 'priority acme-org/config#1910' "$STUB/priority.log"
  grep -qF "BACKLOG_DIRECTIVES=$STUB/directives.json" "$STUB/priority.log"
}

@test "a non-priority bug is still refused beside a running bug slot when the priority read says so (config#2476)" {
  two_bugs
  priority_stub false
  run --separate-stderr bash "$SCRIPT" acme-org/config#1910 --orchestrator "$ORCH" --project-id proj-fixture --slots-file "$STUB/slots.json"
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  [[ "$stderr" == *"bug slot is already running"* ]]
  ! grep -q 'assignees' "$STUB/gh-calls.txt"
}

@test "a failed priority read fails closed and assigns nothing (config#2476)" {
  two_bugs
  priority_stub true
  : >"$STUB/priority_fail"
  run --separate-stderr bash "$SCRIPT" acme-org/config#1910 --orchestrator "$ORCH" --project-id proj-fixture --slots-file "$STUB/slots.json"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ "$stderr" == *"priority"* ]]
  ! grep -q 'assignees' "$STUB/gh-calls.txt"
}

@test "the priority read is skipped when no bug slot is running (config#2476)" {
  cat >"$STUB/issue-acme-org_config-1910.json" <<'JSON'
{"title":"fix: only bug","author":{"login":"acme-org"},"body":"Bug.","labels":[{"name":"type:bug"},{"name":"wave:w1"},{"name":"mode:afk"}],"url":"https://github.com/acme-org/config/issues/1910"}
JSON
  printf '{"slots":[]}\n' >"$STUB/slots.json"
  priority_stub true
  run_default acme-org/config#1910 --orchestrator "$ORCH" --project-id proj-fixture --slots-file "$STUB/slots.json"
  grep -q '^## 2\. slot_start' "$BATS_TEST_TMPDIR/out.txt"
  [ ! -e "$STUB/priority.log" ]
}

@test "--slots-file is refused outside the test suite and names the priority.issues route (config#2785)" {
  printf '{"slots":[]}\n' >"$STUB/slots.json"
  run --separate-stderr env -u BATS_VERSION bash "$SCRIPT" acme-org/config#1910 --orchestrator "$ORCH" --project-id proj-fixture --slots-file "$STUB/slots.json"
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"priority.issues"* ]]
  [ ! -s "$STUB/gh-calls.txt" ] || ! grep -q 'assignees' "$STUB/gh-calls.txt"
}

@test "launching a type:bug slot succeeds when the only running slot is not a bug (config#1947)" {
  cat >"$STUB/issue-acme-org_config-1910.json" <<'JSON'
{"title":"fix: first bug","author":{"login":"acme-org"},"body":"Bug body.","labels":[{"name":"type:bug"},{"name":"wave:w1"},{"name":"mode:afk"}],"url":"https://github.com/acme-org/config/issues/1910"}
JSON
  cat >"$STUB/issue-acme-org_atto-11.json" <<'JSON'
{"title":"security: harden token","author":{"login":"acme-org"},"body":"Security body.","labels":[{"name":"type:security"},{"name":"wave:w1"},{"name":"mode:afk"}],"url":"https://github.com/acme-org/atto/issues/11"}
JSON
  printf '{"slots":[{"issue":"acme-org/atto#11","state":"running"}]}\n' >"$STUB/slots.json"
  run_default acme-org/config#1910 --orchestrator "$ORCH" --project-id proj-fixture --slots-file "$STUB/slots.json"
  grep -q '^## 2\. slot_start' "$BATS_TEST_TMPDIR/out.txt"
}

@test "launching a type:bug slot succeeds when an existing bug slot is parked or awaiting_ci (config#1947)" {
  cat >"$STUB/issue-acme-org_config-1910.json" <<'JSON'
{"title":"fix: new bug","author":{"login":"acme-org"},"body":"Bug body.","labels":[{"name":"type:bug"},{"name":"wave:w1"},{"name":"mode:afk"}],"url":"https://github.com/acme-org/config/issues/1910"}
JSON
  printf '{"slots":[{"issue":"acme-org/config#1906","state":"awaiting_ci"},{"issue":"acme-org/config#1907","state":"parked"}]}\n' >"$STUB/slots.json"
  run_default acme-org/config#1910 --orchestrator "$ORCH" --project-id proj-fixture --slots-file "$STUB/slots.json"
  grep -q '^## 2\. slot_start' "$BATS_TEST_TMPDIR/out.txt"
}

@test "launching a type:bug slot fails closed when running slots cannot be read (config#1947)" {
  cat >"$STUB/issue-acme-org_config-1910.json" <<'JSON'
{"title":"fix: new bug","author":{"login":"acme-org"},"body":"Bug body.","labels":[{"name":"type:bug"},{"name":"wave:w1"},{"name":"mode:afk"}],"url":"https://github.com/acme-org/config/issues/1910"}
JSON
  export LOOP_WAKE_URL="http://127.0.0.1:1" LOOP_WAKE_TOKEN_DIR="$BATS_TEST_TMPDIR/no-tokens"
  run --separate-stderr bash "$SCRIPT" acme-org/config#1910 --orchestrator "$ORCH" --project-id proj-fixture
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ "$stderr" == *"running slots"* ]]
  ! grep -q 'assignees' "$STUB/gh-calls.txt"
}

@test "--brief-only on a type:bug issue reads no slots and succeeds (config#1947)" {
  cat >"$STUB/issue-acme-org_config-1910.json" <<'JSON'
{"title":"fix: new bug","author":{"login":"acme-org"},"body":"Bug body.","labels":[{"name":"type:bug"},{"name":"wave:w1"},{"name":"mode:afk"}],"url":"https://github.com/acme-org/config/issues/1910"}
JSON
  export LOOP_WAKE_URL="http://127.0.0.1:1" LOOP_WAKE_TOKEN_DIR="$BATS_TEST_TMPDIR/no-tokens"
  run bash "$SCRIPT" acme-org/config#1910 --orchestrator "$ORCH" --brief-only
  [ "$status" -eq 0 ]
  [[ "$output" == *"# fix: new bug"* ]]
}

# config#2285: a slot can run on opencode. --model opencode[:<id>] launches on the opencode provider instance;
# with no id, the launcher runs scripts/opencode-preflight.sh over the free models and takes the first that passes.
# The stub opencode answers `run -m <model> "reply ok"` and passes only the models named in OPENCODE_PASS.
write_opencode_stub() {
  cat >"$STUB/bin/opencode" <<'SH'
#!/usr/bin/env bash
if [[ " ${OPENCODE_PASS:-} " == *" $3 "* ]]; then echo "ok"; exit 0; fi
echo "free usage limit reached for $3"
exit 1
SH
  chmod +x "$STUB/bin/opencode"
  printf "capped-one\nok-two\n" >"$STUB/free-models.txt"
  printf "%s\n" '{"mcp":{"servers":{"loop-state-afk":{"type":"local","command":["node","bridge.mjs"]}}}}' >"$STUB/opencode-registered.json"
  export OPENCODE_BIN="$STUB/bin/opencode" LAUNCH_SLOT_OPENCODE_MODELS="$STUB/free-models.txt"
  export OPENCODE_CONFIG_FILE="$STUB/opencode-registered.json"
}

@test "--model opencode:<id> launches on the opencode instance with that model and never runs preflight (config#2285)" {
  write_opencode_stub
  OPENCODE_PASS="" run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model opencode:opencode/deepseek-v4.1-flash-free
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]')" = "{'instanceId': 'opencode', 'model': 'opencode/deepseek-v4.1-flash-free', 'options': {'variant': 'low'}}" ]
  section_json 'slot_start' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/slot.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/slot.json" 'd["model"]')" = "opencode/deepseek-v4.1-flash-free" ]
}

@test "private repo: --model opencode:<retaining id> is refused before any call or assign (issue 2334)" {
  write_opencode_stub
  echo PRIVATE >"$STUB/visibility"
  printf "opencode/deepseek-v4.1-flash-free\n" >"$STUB/zero-retention.txt"
  export LAUNCH_SLOT_ZERO_RETENTION_MODELS="$STUB/zero-retention.txt"
  run bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model opencode:opencode/iceman-free
  [ "$status" -eq 2 ]
  ! grep -q '^api -X POST' "$STUB/gh-calls.txt"
  [[ "$output$(cat "$BATS_TEST_TMPDIR/err.txt")" == *"retains data"* ]]
}

@test "private repo: --model opencode:<zero-retention id> still launches (issue 2334)" {
  write_opencode_stub
  echo PRIVATE >"$STUB/visibility"
  printf "opencode/deepseek-v4.1-flash-free\n" >"$STUB/zero-retention.txt"
  export LAUNCH_SLOT_ZERO_RETENTION_MODELS="$STUB/zero-retention.txt"
  run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model opencode:opencode/deepseek-v4.1-flash-free
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]')" = "{'instanceId': 'opencode', 'model': 'opencode/deepseek-v4.1-flash-free', 'options': {'variant': 'low'}}" ]
}

@test "private repo: --model opencode with no id picks only a zero-retention model, never an earlier retaining one (issue 2334)" {
  write_opencode_stub
  echo PRIVATE >"$STUB/visibility"
  printf "retain-ok\nzero-ok\n" >"$STUB/free-models.txt"
  printf "zero-ok\n" >"$STUB/zero-retention.txt"
  export LAUNCH_SLOT_ZERO_RETENTION_MODELS="$STUB/zero-retention.txt"
  OPENCODE_PASS="retain-ok zero-ok" run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model opencode
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]')" = "{'instanceId': 'opencode', 'model': 'zero-ok', 'options': {}}" ]
}

@test "private repo: no zero-retention model passes, so the slot launches on haiku (issue 2334)" {
  write_opencode_stub
  echo PRIVATE >"$STUB/visibility"
  printf "retain-ok\n" >"$STUB/free-models.txt"
  printf "zero-ok\n" >"$STUB/zero-retention.txt"
  export LAUNCH_SLOT_ZERO_RETENTION_MODELS="$STUB/zero-retention.txt"
  OPENCODE_PASS="retain-ok" run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model opencode
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]["instanceId"]')" = "claudeAgent" ]
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]["model"]')" = "claude-haiku-5-5" ]
}

@test "unknown visibility counts as private: the free pool is restricted to zero-retention models (issue 2334)" {
  write_opencode_stub
  touch "$STUB/visibility-fails"
  printf "retain-ok\nzero-ok\n" >"$STUB/free-models.txt"
  printf "zero-ok\n" >"$STUB/zero-retention.txt"
  export LAUNCH_SLOT_ZERO_RETENTION_MODELS="$STUB/zero-retention.txt"
  OPENCODE_PASS="retain-ok zero-ok" run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model opencode
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]')" = "{'instanceId': 'opencode', 'model': 'zero-ok', 'options': {}}" ]
}

@test "public repo: the free pool is unrestricted, so a retaining model can be picked (issue 2334)" {
  write_opencode_stub
  echo PUBLIC >"$STUB/visibility"
  printf "retain-ok\nzero-ok\n" >"$STUB/free-models.txt"
  printf "zero-ok\n" >"$STUB/zero-retention.txt"
  export LAUNCH_SLOT_ZERO_RETENTION_MODELS="$STUB/zero-retention.txt"
  OPENCODE_PASS="retain-ok zero-ok" run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model opencode
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]')" = "{'instanceId': 'opencode', 'model': 'retain-ok', 'options': {}}" ]
}

@test "--model opencode with no id takes the first free model that passes preflight (config#2285)" {
  write_opencode_stub
  OPENCODE_PASS="ok-two" run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model opencode
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]')" = "{'instanceId': 'opencode', 'model': 'ok-two', 'options': {}}" ]
}


@test "--model opencode:<id> omits variant when the model does not support low (config#2596)" {
  write_opencode_stub
  OPENCODE_PASS="" run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model opencode:opencode/flint-v1.1-free
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]')" = "{'instanceId': 'opencode', 'model': 'opencode/flint-v1.1-free', 'options': {}}" ]
}

@test "each opencode/vercel model in provider-probe-models.txt uses a supported variant or none (config#2596)" {
  run python3 - "$ROOT" - <<'PY2'
import json, sys, pathlib
root = pathlib.Path(sys.argv[1])
sys.path.insert(0, str(root / 'scripts'))
sys.path.insert(0, str(root / 'hooks'))
import launch_slot
variants = json.loads((root / 'scripts/opencode-model-variants.json').read_text())
bad = []
checked = 0
for line in (root / 'scripts/provider-probe-models.txt').read_text().splitlines():
    line = line.split('#', 1)[0].strip()
    if not line:
        continue
    provider, model = line.split(None, 1)
    if provider == 'opencode':
        model_id = model if '/' in model else f'opencode/{model}'
        _, selection, _ = launch_slot.model_selection({'model': 'opencode', 'opencode_model': model_id})
    elif provider == 'vercel':
        model_id = model if model.startswith('vercel/') else f'vercel/{model}'
        _, selection, _ = launch_slot.model_selection({'model': 'vercel', 'opencode_model': model_id})
    else:
        continue
    checked += 1
    opts = selection.get('options') or {}
    variant = opts.get('variant')
    supported = variants.get(model_id)
    if variant is None:
        continue
    if not isinstance(supported, list) or variant not in supported:
        bad.append(f'{model_id}: variant {variant!r} not in supported {supported!r}')
assert checked > 0, 'no opencode/vercel models checked'
assert not bad, 'unsupported variants:\n' + '\n'.join(bad)
print('ok')
PY2
  [ "$status" -eq 0 ]
}
@test "--model opencode with no free model passing falls back to haiku, says so in the note, and records haiku (config#2285)" {
  write_opencode_stub
  OPENCODE_PASS="" run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model opencode
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]')" = "{'instanceId': 'claudeAgent', 'model': 'claude-haiku-5-5', 'options': {'effort': 'low'}}" ]
  grep -q "no free opencode model passed preflight" "$BATS_TEST_TMPDIR/out.txt"
  section_json 'slot_start' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/slot.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/slot.json" 'd["model"]')" = "claude-haiku-5-5" ]
}

@test "--model opencode on a host where loop-state-afk is not registered for OpenCode falls back to haiku before any preflight (config#2218)" {
  write_opencode_stub
  printf "%s\n" '{"$schema":"https://opencode.ai/config.json","provider":{}}' >"$BATS_TEST_TMPDIR/opencode.json"
  export OPENCODE_CONFIG_FILE="$BATS_TEST_TMPDIR/opencode.json"
  OPENCODE_PASS="ok-two" run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model opencode
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]')" = "{'instanceId': 'claudeAgent', 'model': 'claude-haiku-5-5', 'options': {'effort': 'low'}}" ]
  grep -q "loop-state-afk is not registered for OpenCode" "$BATS_TEST_TMPDIR/out.txt"
}

@test "--model opencode:<id> on an unregistered host also falls back to haiku, so a slot never runs without its MCP (config#2218)" {
  write_opencode_stub
  printf "%s\n" '{"$schema":"https://opencode.ai/config.json"}' >"$BATS_TEST_TMPDIR/opencode.json"
  export OPENCODE_CONFIG_FILE="$BATS_TEST_TMPDIR/opencode.json"
  OPENCODE_PASS="" run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model opencode:opencode/deepseek-v4.1-flash-free
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]')" = "{'instanceId': 'claudeAgent', 'model': 'claude-haiku-5-5', 'options': {'effort': 'low'}}" ]
}

@test "no --model: a live Slots prefer opencode ordering entry picks opencode, through preflight (config#2285)" {
  write_opencode_stub
  printf "%s\n" '{"version":8,"record":{"ordering":["Slots prefer opencode (owner, 12 Dec 2026 ~15:03 AEDT): use opencode models first."]}}' >"$BATS_TEST_TMPDIR/prefer.json"
  OPENCODE_PASS="ok-two" run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --directives-file "$BATS_TEST_TMPDIR/prefer.json"
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]')" = "{'instanceId': 'opencode', 'model': 'ok-two', 'options': {}}" ]
}

@test "no --model: a live worker_model_default of opencode is the slot model (config#2285)" {
  write_opencode_stub
  write_model_directives '{"model":"opencode","until":"2099-12-02T21:00:00Z"}'
  OPENCODE_PASS="ok-two" run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --directives-file "$BATS_TEST_TMPDIR/model.json"
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]')" = "{'instanceId': 'opencode', 'model': 'ok-two', 'options': {}}" ]
}

@test "--model opencode: with an empty id is a usage error and assigns nothing (config#2285)" {
  run --separate-stderr bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model opencode:
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  ! grep -q 'assignees' "$STUB/gh-calls.txt"
}

@test "hstb default route is the file opener: no inline brief, and the durable brief file is byte for byte the rendered brief (config#2238)" {
  unset LAUNCH_SLOT_ROUTE
  run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --host hstb
  grep -q "t3-open-thread.sh --project-id proj-fixture" "$BATS_TEST_TMPDIR/out.txt"
  grep -q -- "--prompt-file $BATS_TEST_TMPDIR/briefs/widgets-7.md" "$BATS_TEST_TMPDIR/out.txt"
  ! grep -q '"message"' "$BATS_TEST_TMPDIR/out.txt"
  "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --brief-only >"$BATS_TEST_TMPDIR/brief-only.md"
  cmp "$BATS_TEST_TMPDIR/briefs/widgets-7.md" "$BATS_TEST_TMPDIR/brief-only.md"
}

@test "the file route assigns the issue, and its brief file survives the script's temp-dir cleanup (config#2238)" {
  unset LAUNCH_SLOT_ROUTE
  run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --host hstb
  [ -s "$BATS_TEST_TMPDIR/briefs/widgets-7.md" ]
  grep -q 'repos/acme/widgets/issues/7/assignees' "$STUB/gh-calls.txt"
}

@test "the file route launches on the worktree off origin/main with no branch name, and names the slot_start thread id to fill (config#2238)" {
  unset LAUNCH_SLOT_ROUTE
  run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --host hstb
  grep -q -- "--base-ref main --from-origin" "$BATS_TEST_TMPDIR/out.txt"
  grep -q -- "--title 'widgets/7 Add the widget {{braces}}'" "$BATS_TEST_TMPDIR/out.txt"
  grep -q "threadId" "$BATS_TEST_TMPDIR/out.txt"
}

@test "--route file refuses scratch launches on both hosts before anything is assigned (config#2238, config#2787)" {
  unset LAUNCH_SLOT_ROUTE
  run --separate-stderr bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --scratch --host hstb --route file
  [ "$status" -eq 2 ]
  run --separate-stderr bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --scratch --host exhosta --route file
  [ "$status" -eq 2 ]
  [ ! -f "$STUB/gh-calls.txt" ] || ! grep -q 'assignees' "$STUB/gh-calls.txt"
}

@test "--scratch stays on the inline launch JSON, and --route inline keeps exhosta inline with environmentId (config#2238, config#2787)" {
  unset LAUNCH_SLOT_ROUTE
  run_default acme/widgets#7 --orchestrator "$ORCH" --scratch --host hstb
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["scratch"]')" = "True" ]
  run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --host exhosta --environment-id env-1 --route inline
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["environmentId"]')" = "env-1" ]
}

# Helper for remote exhosta file-route tests (config#2787): a stub ssh that executes the remote
# command locally with sh -c, recording every invocation, plus a stub remote opener that dumps
# its argv and verifies --prompt-file is readable.
setup_remote_exhosta_stubs() {
  REMOTE_DIR="$BATS_TEST_TMPDIR/remote-briefs"
  REMOTE_OPENER="$BATS_TEST_TMPDIR/remote-open-thread.sh"
  cat >"$REMOTE_OPENER" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$@" >"$STUB/opener-argv.txt"
printf 'created\tstub-title\tthread-exhosta-1\n'
SH
  chmod +x "$REMOTE_OPENER"
  cat >"$STUB/bin/ssh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
echo "$*" >>"$STUB/ssh-calls.txt"
[ ! -f "$STUB/ssh-fails" ] || { echo "ssh: connect to host exhosta: Connection refused" >&2; exit 255; }
while [ $# -gt 0 ]; do
  case "$1" in
    -o) shift 2 ;;
    *) break ;;
  esac
done
host_alias="$1"
shift
echo "$host_alias" >>"$STUB/ssh-hosts.txt"
bash -c "$*"
SH
  chmod +x "$STUB/bin/ssh"
}

section_bash() {
  python3 -I -c '
import sys
text = open(sys.argv[1], encoding="utf-8").read()
head = [i for i, l in enumerate(text.split("\n")) if l.startswith("## ") and sys.argv[2] in l]
lines = text.split("\n")[head[0] + 1:]
body = []
for l in lines:
    if l.startswith("## "):
        break
    body.append(l)
block = "\n".join(body)
start = block.index("```bash") + len("```bash\n")
end = block.index("\n```", start)
sys.stdout.write(block[start:end])
' "$2" "$1"
}

@test "exhosta with --environment-id defaults to the file route: places brief over ssh, prints no inline brief, and the emitted ssh launch passes every arg intact (config#2787)" {
  unset LAUNCH_SLOT_ROUTE
  setup_remote_exhosta_stubs
  LAUNCH_SLOT_LOCAL_HOST=hstb \
    LAUNCH_SLOT_SSH="$STUB/bin/ssh" \
    LAUNCH_SLOT_EXHOSTA_SSH=exhosta \
    LAUNCH_SLOT_REMOTE_BRIEF_DIR="$REMOTE_DIR" \
    LAUNCH_SLOT_REMOTE_OPENER="$REMOTE_OPENER" \
    run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-hl --host exhosta --environment-id env-1

  # Brief landed on the remote host byte-for-byte identical to --brief-only, with no inline message.
  [ -s "$REMOTE_DIR/widgets-7.md" ]
  ! grep -q '"message"' "$BATS_TEST_TMPDIR/out.txt"
  "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --project-id proj-hl --brief-only >"$BATS_TEST_TMPDIR/brief-only.md"
  cmp "$REMOTE_DIR/widgets-7.md" "$BATS_TEST_TMPDIR/brief-only.md"
  grep -q 'repos/acme/widgets/issues/7/assignees' "$STUB/gh-calls.txt"

  # Step 1 is a single ssh exhosta call running the remote opener; executing it delivers every arg intact.
  section_bash 'Launch on the file route' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/step1.sh"
  grep -qF "exhosta" "$BATS_TEST_TMPDIR/step1.sh"
  run bash "$BATS_TEST_TMPDIR/step1.sh"
  [ "$status" -eq 0 ]
  [ "$output" = $'created\tstub-title\tthread-exhosta-1' ]
  grep -qxF -- "--project-id" "$STUB/opener-argv.txt"
  grep -qxF -- "proj-hl" "$STUB/opener-argv.txt"
  grep -qxF -- "widgets/7 Add the widget {{braces}}" "$STUB/opener-argv.txt"
  grep -qxF -- "$REMOTE_DIR/widgets-7.md" "$STUB/opener-argv.txt"
  grep -qxF -- "launch-slot acme/widgets#7" "$STUB/opener-argv.txt"

  # Step 2 names host exhosta and opener threadId; Step 3 carries environmentId.
  section_json 'slot_start' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/slot.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/slot.json" 'd["host"]')" = "exhosta" ]
  [[ "$(json_get "$BATS_TEST_TMPDIR/slot.json" 'd["thread_id"]')" == *"opener"* ]]
  section_json 't3_thread_group' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/group.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/group.json" 'd["environmentId"]')" = "env-1" ]
}

@test "exhosta remote file route: ssh save failure exits 1, prints nothing, and assigns nothing (config#2787)" {
  unset LAUNCH_SLOT_ROUTE
  setup_remote_exhosta_stubs
  touch "$STUB/ssh-fails"
  run --separate-stderr env \
    LAUNCH_SLOT_LOCAL_HOST=hstb \
    LAUNCH_SLOT_SSH="$STUB/bin/ssh" \
    LAUNCH_SLOT_EXHOSTA_SSH=exhosta \
    LAUNCH_SLOT_REMOTE_BRIEF_DIR="$REMOTE_DIR" \
    bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --project-id proj-hl --host exhosta --environment-id env-1
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ "$stderr" == *"could not save the brief"* ]]
  ! grep -q 'assignees' "$STUB/gh-calls.txt"
}

@test "exhosta running locally (standby tick, no --environment-id) uses the local file route with no ssh (config#2787)" {
  unset LAUNCH_SLOT_ROUTE
  setup_remote_exhosta_stubs
  touch "$STUB/ssh-fails"
  LAUNCH_SLOT_LOCAL_HOST=exhosta \
    LAUNCH_SLOT_SSH="$STUB/bin/ssh" \
    run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-hl --host exhosta
  [ -s "$BATS_TEST_TMPDIR/briefs/widgets-7.md" ]
  [ ! -f "$STUB/ssh-calls.txt" ]
  grep -q "t3-open-thread.sh --project-id proj-hl" "$BATS_TEST_TMPDIR/out.txt"
  ! grep -q '"message"' "$BATS_TEST_TMPDIR/out.txt"
  section_json 't3_thread_group' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/group.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/group.json" '"environmentId" in d')" = "False" ]
}

# config#2421, config#2426: claude-api provider instance (OpenCode route on Claude API credits,
# monthly cap, no weekly pace).

@test "--model claude-api launches on the claude-api OpenCode instance with anthropic/claude-haiku-5-5 and records provider claude-api (config#2426)" {
  run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model claude-api
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]')" = "{'instanceId': 'claude-api', 'model': 'anthropic/claude-haiku-5-5', 'options': {'variant': 'low'}}" ]
  section_json 'slot_start' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/slot.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/slot.json" 'd["provider"]')" = "claude-api" ]
  [ "$(json_get "$BATS_TEST_TMPDIR/slot.json" 'd["model"]')" = "anthropic/claude-haiku-5-5" ]
}

@test "--model claude-api:opus picks anthropic/claude-opus-5-6 on claude-api, and claude-api: with no tier is refused (config#2426)" {
  run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model claude-api:opus
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]')" = "{'instanceId': 'claude-api', 'model': 'anthropic/claude-opus-5-6', 'options': {'variant': 'low'}}" ]

  run --separate-stderr bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model claude-api:
  [ "$status" -eq 2 ]
  [ -z "$output" ]
}

@test "no --model: a live worker_model_default of claude-api launches on claude-api (config#2426)" {
  write_model_directives '{"model":"claude-api","until":"2099-12-02T21:00:00Z"}'
  run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --directives-file "$BATS_TEST_TMPDIR/model.json"
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]')" = "{'instanceId': 'claude-api', 'model': 'anthropic/claude-haiku-5-5', 'options': {'variant': 'low'}}" ]
  section_json 'slot_start' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/slot.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/slot.json" 'd["provider"]')" = "claude-api" ]
}

@test "routing prefers claude-api when Claude Max is out or low_remaining and claude-api is under its monthly cap (config#2426)" {
  cat >"$BATS_TEST_TMPDIR/providers.json" <<'JSON'
{
  "providers": {
    "claude": {"used_percent": 93.0, "in_routing": false, "out_reason": "low_remaining", "routable": false},
    "claude-api": {"used_percent": 60.0, "used_usd": 60.0, "cap_usd": 100.0, "pace": 4.5, "in_routing": true, "routable": true}
  }
}
JSON
  run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model haiku --providers-file "$BATS_TEST_TMPDIR/providers.json"
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]')" = "{'instanceId': 'claude-api', 'model': 'anthropic/claude-haiku-5-5', 'options': {'variant': 'low'}}" ]
  section_json 'slot_start' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/slot.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/slot.json" 'd["provider"]')" = "claude-api" ]
  grep -q "claude-api:" "$BATS_TEST_TMPDIR/out.txt"
}

@test "routing keeps claudeAgent when Claude Max is healthy (config#2421)" {
  cat >"$BATS_TEST_TMPDIR/providers.json" <<'JSON'
{
  "providers": {
    "claude": {"used_percent": 40.0, "in_routing": true, "out_reason": null, "routable": true},
    "claude-api": {"used_percent": 10.0, "used_usd": 10.0, "cap_usd": 100.0, "in_routing": true, "routable": true}
  }
}
JSON
  run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model haiku --providers-file "$BATS_TEST_TMPDIR/providers.json"
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]')" = "{'instanceId': 'claudeAgent', 'model': 'claude-haiku-5-5', 'options': {'effort': 'low'}}" ]
}

@test "routing stops new starts when claude-api hits its monthly credit cap and assigns nothing (config#2421)" {
  cat >"$BATS_TEST_TMPDIR/providers-capped.json" <<'JSON'
{
  "providers": {
    "claude": {"used_percent": 93.0, "in_routing": false, "out_reason": "low_remaining", "routable": false},
    "claude-api": {"used_percent": 100.0, "used_usd": 100.0, "cap_usd": 100.0, "in_routing": false, "routable": false}
  }
}
JSON
  run --separate-stderr bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model haiku --providers-file "$BATS_TEST_TMPDIR/providers-capped.json"
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  [[ "$stderr" == *"monthly credit cap"* ]]
  [ ! -f "$STUB/gh-calls.txt" ] || ! grep -q 'assignees' "$STUB/gh-calls.txt"

  run --separate-stderr bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model claude-api --providers-file "$BATS_TEST_TMPDIR/providers-capped.json"
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  [[ "$stderr" == *"monthly credit cap"* ]]
  [ ! -f "$STUB/gh-calls.txt" ] || ! grep -q 'assignees' "$STUB/gh-calls.txt"
}

# config#2512: hours-based headroom picks the provider with the most room, under its line:
# over +5 no Opus, over +10 no new starts, over +15 nothing. Free models stay first.

field() {
  jq -r "$1" <<<"$output"
}

route_json() {
  python3 -I "$ROOT/scripts/launch_slot.py" route-claude "$1" "$2"
}

@test "routing headroom: picks the provider with the lowest headroom figure and writes figures and choice in the note (config#2512)" {
  cat >"$BATS_TEST_TMPDIR/providers-headroom.json" <<'JSON'
{
  "providers": {
    "claude": {"used_percent": 70.0, "headroom": 9.0, "line": "no_opus", "in_routing": true, "routable": true},
    "claude-api": {"used_percent": 40.0, "headroom": 2.0, "line": "normal", "used_usd": 40.0, "cap_usd": 100.0, "in_routing": true, "routable": true}
  }
}
JSON
  run route_json "$BATS_TEST_TMPDIR/providers-headroom.json" haiku
  [ "$status" -eq 0 ]
  [ "$(field .route)" = "claude-api" ] || { echo "case: route $(field .route)" >&2; return 1; }
  grep -q "claude +9 (no_opus)" <<<"$(field .note)" || { echo "case: claude figure $(field .note)" >&2; return 1; }
  grep -q "claude-api +2 (normal)" <<<"$(field .note)" || { echo "case: api figure $(field .note)" >&2; return 1; }
  grep -q "chose claude-api (most room)" <<<"$(field .note)" || { echo "case: choice $(field .note)" >&2; return 1; }
}

@test "routing headroom: no_opus excludes Opus but allows Haiku, and a healthy claude with more room keeps claudeAgent (config#2512)" {
  cat >"$BATS_TEST_TMPDIR/providers-lines.json" <<'JSON'
{
  "providers": {
    "claude": {"used_percent": 70.0, "headroom": 6.0, "line": "no_opus", "in_routing": true, "routable": true},
    "claude-api": {"used_percent": 40.0, "headroom": 3.0, "line": "normal", "used_usd": 40.0, "cap_usd": 100.0, "in_routing": true, "routable": true}
  }
}
JSON
  run route_json "$BATS_TEST_TMPDIR/providers-lines.json" opus
  [ "$(field .route)" = "claude-api" ] || { echo "case: opus skips no_opus claude $(field .route)" >&2; return 1; }

  run route_json "$BATS_TEST_TMPDIR/providers-lines.json" sonnet
  [ "$(field .route)" = "claude-api" ] || { echo "case: lowest headroom wins $(field .route)" >&2; return 1; }

  cat >"$BATS_TEST_TMPDIR/providers-claude-room.json" <<'JSON'
{
  "providers": {
    "claude": {"used_percent": 60.0, "headroom": 1.0, "line": "normal", "in_routing": true, "routable": true},
    "claude-api": {"used_percent": 40.0, "headroom": 8.0, "line": "no_opus", "used_usd": 40.0, "cap_usd": 100.0, "in_routing": true, "routable": true}
  }
}
JSON
  run route_json "$BATS_TEST_TMPDIR/providers-claude-room.json" haiku
  [ "$(field .route)" = "keep" ] || { echo "case: claude most room $(field .route)" >&2; return 1; }
  grep -q "chose claude (most room)" <<<"$(field .note)" || { echo "case: claude choice $(field .note)" >&2; return 1; }
}

@test "routing headroom: stops new starts when both providers are at or over the no_new_slots line (config#2512)" {
  cat >"$BATS_TEST_TMPDIR/providers-both-over.json" <<'JSON'
{
  "providers": {
    "claude": {"used_percent": 80.0, "headroom": 12.0, "line": "no_new_slots", "in_routing": true, "routable": true},
    "claude-api": {"used_percent": 60.0, "headroom": 11.0, "line": "no_new_slots", "used_usd": 60.0, "cap_usd": 100.0, "in_routing": true, "routable": true}
  }
}
JSON
  run route_json "$BATS_TEST_TMPDIR/providers-both-over.json" haiku
  [ "$status" -eq 0 ] || { echo "case: route exit ($output)" >&2; return 1; }
  [ "$(field .route)" = "stop" ] || { echo "case: stop $(field .route)" >&2; return 1; }
  [[ "$(field .reason)" == *"no_new_slots"* ]] || { echo "case: reason $(field .reason)" >&2; return 1; }
}

@test "routing headroom: free opencode models come first and are not gated by the claude lines (config#2512)" {
  cat >"$BATS_TEST_TMPDIR/providers-over.json" <<'JSON'
{
  "providers": {
    "claude": {"used_percent": 99.0, "headroom": 30.0, "line": "gate_only", "in_routing": true, "routable": false},
    "claude-api": {"used_percent": 99.0, "headroom": 30.0, "line": "gate_only", "used_usd": 99.0, "cap_usd": 100.0, "in_routing": false, "routable": false}
  }
}
JSON
  run route_json "$BATS_TEST_TMPDIR/providers-over.json" opencode
  [ "$status" -eq 0 ]
  [ "$(field .route)" = "keep" ] || { echo "case: opencode kept $(field .route)" >&2; return 1; }
}

# Refs #2563: the Token Pass gateway route. Its loop-state-afk fragment is the isolated one the
# opencode-token-pass wrapper merges, so the launch checks that file, not the global OpenCode config.
write_token_pass_fragment() {
  printf "%s\n" '{"mcp":{"servers":{"loop-state-afk":{"type":"local","command":["node","bridge.mjs"]}}}}' >"$STUB/token-pass-mcp.json"
  export OPENCODE_TOKEN_PASS_MCP_FILE="$STUB/token-pass-mcp.json"
}

@test "--model vercel launches on the opencode-token-pass instance with vercel/deepseek/deepseek-v4.1-flash at variant low and records provider vercel (Refs #2563)" {
  write_token_pass_fragment
  run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model vercel
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]')" = "{'instanceId': 'opencode-token-pass', 'model': 'vercel/deepseek/deepseek-v4.1-flash', 'options': {'variant': 'low'}}" ]
  section_json 'slot_start' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/slot.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/slot.json" 'd["model"]')" = "vercel/deepseek/deepseek-v4.1-flash" ]
  [ "$(json_get "$BATS_TEST_TMPDIR/slot.json" 'd["provider"]')" = "vercel" ]
}

@test "--model vercel:<id> takes that Token Pass model, prefixed with vercel/ when the prefix is missing (Refs #2563)" {
  write_token_pass_fragment
  run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model vercel:zai/glm-5.3-flash
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]')" = "{'instanceId': 'opencode-token-pass', 'model': 'vercel/zai/glm-5.3-flash', 'options': {'variant': 'low'}}" ]
  run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model vercel:vercel/moonshotai/kimi-k3
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]')" = "{'instanceId': 'opencode-token-pass', 'model': 'vercel/moonshotai/kimi-k3', 'options': {'variant': 'low'}}" ]
}

@test "--model vercel:<id> with an id outside the Token Pass subscription is a usage error, and assigns nothing (Refs #2568)" {
  write_token_pass_fragment
  run --separate-stderr bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model vercel:zai/glm-5.2
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  [[ "$stderr" == *"not a Token Pass subscription model"* ]]
  ! grep -q 'assignees' "$STUB/gh-calls.txt"

  local tmp_list="$BATS_TEST_TMPDIR/tp-list.txt"
  printf '# test list\nzai/glm-5.3\n' >"$tmp_list"
  LAUNCH_SLOT_TOKEN_PASS_MODELS="$tmp_list" run --separate-stderr bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model vercel:moonshotai/kimi-k3
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  ! grep -q 'assignees' "$STUB/gh-calls.txt"
}

@test "--model vercel: with an empty or spaced id is a usage error and assigns nothing (Refs #2563)" {
  write_token_pass_fragment
  run --separate-stderr bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model vercel:
  [ "$status" -eq 2 ]
  run --separate-stderr bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model "vercel:zai/glm 5.3"
  [ "$status" -eq 2 ]
  ! grep -q 'assignees' "$STUB/gh-calls.txt"
}

@test "--model vercel is refused, and assigns nothing, when loop-state-afk is not in the Token Pass fragment (Refs #2563)" {
  export OPENCODE_TOKEN_PASS_MCP_FILE="$STUB/missing-mcp.json"
  run --separate-stderr bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model vercel
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"loop-state-afk"* ]]
  [[ "$stderr" == *"opencode-token-pass"* ]]
  ! grep -q 'assignees' "$STUB/gh-calls.txt"
}

@test "a live worker_model_default of haiku still wins over the vercel route, which is only taken by name (Refs #2563)" {
  write_token_pass_fragment
  run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]')" != "{'instanceId': 'opencode-token-pass', 'model': 'vercel/deepseek/deepseek-v4.1-flash', 'options': {'variant': 'low'}}" ]
}

# Refs #2568: the tick passes --providers-file with the budget-signals providers output, and a
# Token Pass launch the gateway's reading blocks (an exhausted allowance, a 429 mark or a paid
# period that has ended) is refused with nothing assigned, never fallen back to another model.

@test "--model vercel with providers status that blocks the gateway is refused, nothing assigned (Refs #2568)" {
  write_token_pass_fragment
  cat >"$BATS_TEST_TMPDIR/providers-gateway-out.json" <<'JSON'
{"providers": {"vercel": {"used_usd": 20.0, "cap_usd": 20.0, "used_percent": 100.0, "routable": false, "out_until": null}}}
JSON
  cat >"$BATS_TEST_TMPDIR/providers-gateway-429.json" <<'JSON'
{"providers": {"vercel": {"used_usd": 3.0, "cap_usd": 20.0, "used_percent": 15.0, "routable": false, "out_until": "2099-01-01T00:00:00Z"}}}
JSON
  cat >"$BATS_TEST_TMPDIR/providers-gateway-paid.json" <<'JSON'
{"providers": {"vercel": {"used_usd": 3.0, "cap_usd": 20.0, "used_percent": 15.0, "routable": true, "out_until": null, "paid_until": "2020-01-01T00:00:00Z"}}}
JSON
  run --separate-stderr bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model vercel --providers-file "$BATS_TEST_TMPDIR/providers-gateway-out.json"
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  [[ "$stderr" == *"allowance"* ]]
  [ ! -f "$STUB/gh-calls.txt" ] || ! grep -q 'assignees' "$STUB/gh-calls.txt"

  run --separate-stderr bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model vercel --providers-file "$BATS_TEST_TMPDIR/providers-gateway-429.json"
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  [[ "$stderr" == *"retry_after"* ]]

  run --separate-stderr bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model vercel --providers-file "$BATS_TEST_TMPDIR/providers-gateway-paid.json"
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  [[ "$stderr" == *"paid period"* ]]
  ! grep -q 'assignees' "$STUB/gh-calls.txt"
}

@test "--model vercel with a routable gateway launches on the token-pass instance and carries the allowance note (Refs #2568)" {
  write_token_pass_fragment
  cat >"$BATS_TEST_TMPDIR/providers-gateway-ok.json" <<'JSON'
{"providers": {"vercel": {"used_usd": 3.0, "cap_usd": 20.0, "used_percent": 15.0, "routable": true, "out_until": null, "paid_until": "2099-01-01T00:00:00Z"}}}
JSON
  run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model vercel --providers-file "$BATS_TEST_TMPDIR/providers-gateway-ok.json"
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]')" = "{'instanceId': 'opencode-token-pass', 'model': 'vercel/deepseek/deepseek-v4.1-flash', 'options': {'variant': 'low'}}" ]
  grep -q 'vercel: allowance $3/$20 per 5 hours in window' "$BATS_TEST_TMPDIR/out.txt"
  grep -q 'assignees' "$STUB/gh-calls.txt"
}

@test "--model vercel with no vercel entry in providers status is not blocked: the reading is missing, not negative (Refs #2568)" {
  write_token_pass_fragment
  printf '%s\n' '{"providers": {"claude": {"used_percent": 40.0, "routable": true}}}' >"$BATS_TEST_TMPDIR/providers-none.json"
  run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model vercel --providers-file "$BATS_TEST_TMPDIR/providers-none.json"
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]')" = "{'instanceId': 'opencode-token-pass', 'model': 'vercel/deepseek/deepseek-v4.1-flash', 'options': {'variant': 'low'}}" ]
  grep -q 'assignees' "$STUB/gh-calls.txt"
}

# example_conf#2687: a worker that does not know its own thread id cannot call slot_await_ci and ends its turn.
@test "the brief tells a worker its own thread id: t3_thread_configure with no threadId returns it (example_conf#2687)" {
  expected_brief pr >"$BATS_TEST_TMPDIR/brief-2687.md"
  for anchor in 'example_conf#2687' 't3_thread_configure' 'with no `threadId`' 'returns your own thread id'; do
    grep -qF -- "$anchor" "$BATS_TEST_TMPDIR/brief-2687.md" || { echo "brief lacks: $anchor"; return 1; }
  done
}

# config#2784: Antigravity (Gemini pool) launch support and live owner provider order enforcement.
write_antigravity_probe() {
  local neon="${1:-ok}" carbon="${2:-ok}" hydrogen="${3:-ok}" claude="${4:-capped}" stamp="${5:-2026-12-26T04:20:01Z}"
  cat >"$BATS_TEST_TMPDIR/probe.json" <<JSON
{
  "checked_at": "${stamp}",
  "results": [
    {"provider": "antigravity", "model": "gemini-4-neon", "result": "${neon}", "reason": "$([ "$neon" = ok ] || echo 'quota reached')", "retry_at": null, "checked_at": "${stamp}"},
    {"provider": "antigravity", "model": "gemini-4-carbon", "result": "${carbon}", "reason": "$([ "$carbon" = ok ] || echo 'quota reached')", "retry_at": null, "checked_at": "${stamp}"},
    {"provider": "antigravity", "model": "gemini-4-hydrogen", "result": "${hydrogen}", "reason": "$([ "$hydrogen" = ok ] || echo 'quota reached')", "retry_at": null, "checked_at": "${stamp}"},
    {"provider": "antigravity", "model": "claude-sonnet-5-5", "result": "${claude}", "reason": "$([ "$claude" = ok ] || echo 'Third-party quota reached')", "retry_at": null, "checked_at": "${stamp}"}
  ]
}
JSON
}

write_antigravity_standing_order() {
  local until="${1:-2026-12-28T07:45:00+11:00}" extra_ordering="${2:-}" extra_order="${3:-}"
  python3 -I - "$BATS_TEST_TMPDIR/ag-directives.json" "$until" "$extra_ordering" "$extra_order" <<'PY'
import json, sys
out, until, extra_ordering, extra_order = sys.argv[1:5]
ordering = [extra_ordering] if extra_ordering else []
orders = [
    {
        "order": (
            "Until the Antigravity weekly reset (about Mon 28 Dec 2026 07:45 AEDT), start every new or resumed "
            "slot worker on antigravity, Gemini pool only, before free OpenCode models, Claude and claude-api. "
            "Do not use the Antigravity Claude and GPT pool. If Gemini is refused or over its headroom line, "
            "fall back to the normal provider order. The exhosta light slot stays on Claude Haiku."
        ),
        "owner_quote": "example quote",
        "at": "2026-12-26T14:48:00+11:00",
        "until": until,
    }
]
if extra_order:
    orders.append({
        "order": extra_order,
        "owner_quote": "bar test",
        "at": "2026-12-26T14:50:00+11:00",
        "until": until,
    })
with open(out, "w", encoding="utf-8") as handle:
    json.dump({"version": 411, "record": {"ordering": ordering, "standing_orders": orders}}, handle)
PY
}

@test "--model antigravity launches on the antigravity instance with gemini-4-neon at effort low and sets provider antigravity in slot_start (config#2784)" {
  run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model antigravity
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]')" = "{'instanceId': 'antigravity', 'model': 'gemini-4-neon', 'options': {'effort': 'low'}}" ]
  section_json 'slot_start' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/slot.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/slot.json" 'd["provider"]')" = "antigravity" ]
  [ "$(json_get "$BATS_TEST_TMPDIR/slot.json" 'd["model"]')" = "gemini-4-neon" ]
  grep -q 'assignees' "$STUB/gh-calls.txt"
}

@test "--model antigravity:<gemini id> takes that Gemini model, and non-Gemini or empty ids are refused without assigning (config#2784)" {
  run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model antigravity:gemini-4-carbon
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]')" = "{'instanceId': 'antigravity', 'model': 'gemini-4-carbon', 'options': {'effort': 'low'}}" ]

  : >"$STUB/gh-calls.txt"
  for bad in "antigravity:" "antigravity:claude-sonnet-5-5" "antigravity:claude-opus-5-5" "antigravity:gpt-6-luna"; do
    run --separate-stderr bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model "$bad"
    [ "$status" -eq 2 ]
    [ -z "$output" ]
    ! grep -q 'assignees' "$STUB/gh-calls.txt"
  done
}

@test "decision 10: a non-Claude launch on an excluded repo is refused, names decision 10, and assigns nothing (config#2118)" {
  run --separate-stderr bash "$SCRIPT" acme-org/tracker#7 --orchestrator "$ORCH" --project-id proj-fixture --model antigravity
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  [[ "$stderr" == *"decision 10"* ]]
  [[ "$stderr" == *"acme-org/tracker"* ]]
  ! grep -q 'assignees' "$STUB/gh-calls.txt"
}

@test "decision 10: the excluded-repo match ignores case, and an excluded repo still takes a Claude model (config#2118)" {
  run --separate-stderr bash "$SCRIPT" Acme-Org/Tracker#7 --orchestrator "$ORCH" --project-id proj-fixture --model antigravity
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"decision 10"* ]]
  run_default acme-org/tracker#7 --orchestrator "$ORCH" --project-id proj-fixture --model haiku
  grep -q 'assignees' "$STUB/gh-calls.txt"
}

@test "decision 10: a private code repo (not excluded) may take a non-Claude launch (config#2118)" {
  run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model antigravity
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]')" = "{'instanceId': 'antigravity', 'model': 'gemini-4-neon', 'options': {'effort': 'low'}}" ]
}

@test "decision 10: an unreadable excluded-repo list fails closed for a non-Claude launch (config#2118)" {
  LAUNCH_SLOT_EXCLUDED_REPOS="$BATS_TEST_TMPDIR/missing.txt" run --separate-stderr bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model antigravity
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"cannot be read"* ]]
  ! grep -q 'assignees' "$STUB/gh-calls.txt"
}

@test "--model antigravity is refused for a folder at or below ~/aquila (owner-chat folder bar, nothing assigned; config#2784)" {
  for dir in "$HOME/aquila" "$HOME/aquila/opsmgr"; do
    run --separate-stderr bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --model antigravity --project-dir "$dir"
    [ "$status" -eq 2 ]
    [ -z "$output" ]
    [[ "$stderr" == *"aquila"* ]]
    ! grep -q 'assignees' "$STUB/gh-calls.txt"
  done
}

@test "live standing order naming antigravity with probe ok: no --model picks the first ok Gemini model in the owner order, Neon then Hydrogen then Carbon, ignoring capped Claude pool (config#2784, config#2791)" {
  write_antigravity_probe capped ok ok capped 2026-12-26T04:20:01Z
  write_antigravity_standing_order 2026-12-28T07:45:00+11:00 "Slots prefer opencode"
  LAUNCH_SLOT_NOW=2026-12-26T04:30:00Z run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture \
    --directives-file "$BATS_TEST_TMPDIR/ag-directives.json" --probe-file "$BATS_TEST_TMPDIR/probe.json"
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]')" = "{'instanceId': 'antigravity', 'model': 'gemini-4-hydrogen', 'options': {'effort': 'low'}}" ]
  section_json 'slot_start' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/slot.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/slot.json" 'd["provider"]')" = "antigravity" ]
  [ "$(json_get "$BATS_TEST_TMPDIR/slot.json" 'd["model"]')" = "gemini-4-hydrogen" ]
}

@test "a failed Neon probe falls back to Hydrogen before Carbon, even when Carbon is ok (config#2791)" {
  write_antigravity_probe fail ok ok capped 2026-12-26T04:20:01Z
  write_antigravity_standing_order 2026-12-28T07:45:00+11:00
  LAUNCH_SLOT_NOW=2026-12-26T04:30:00Z run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture \
    --directives-file "$BATS_TEST_TMPDIR/ag-directives.json" --probe-file "$BATS_TEST_TMPDIR/probe.json"
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]')" = "{'instanceId': 'antigravity', 'model': 'gemini-4-hydrogen', 'options': {'effort': 'low'}}" ]
}

@test "live worker_model_default naming antigravity with probe ok picks antigravity (config#2784)" {
  write_antigravity_probe ok ok ok capped 2026-12-26T04:20:01Z
  write_model_directives '{"model":"antigravity","until":"2026-12-28T07:45:00+11:00"}'
  LAUNCH_SLOT_NOW=2026-12-26T04:30:00Z run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture \
    --directives-file "$BATS_TEST_TMPDIR/model.json" --probe-file "$BATS_TEST_TMPDIR/probe.json"
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]')" = "{'instanceId': 'antigravity', 'model': 'gemini-4-neon', 'options': {'effort': 'low'}}" ]
  section_json 'slot_start' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/slot.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/slot.json" 'd["provider"]')" = "antigravity" ]
}

@test "live directive naming antigravity with probe ok refuses explicit --model opencode, haiku and claude-api without assigning (config#2784)" {
  write_opencode_stub
  write_antigravity_probe ok ok ok capped 2026-12-26T04:20:01Z
  write_antigravity_standing_order 2026-12-28T07:45:00+11:00 "Slots prefer opencode"
  for explicit in opencode haiku claude-api; do
    LAUNCH_SLOT_NOW=2026-12-26T04:30:00Z run --separate-stderr bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture \
      --model "$explicit" --directives-file "$BATS_TEST_TMPDIR/ag-directives.json" --probe-file "$BATS_TEST_TMPDIR/probe.json"
    [ "$status" -eq 2 ]
    [ -z "$output" ]
    [[ "$stderr" == *"antigravity"* ]]
    ! grep -q 'assignees' "$STUB/gh-calls.txt"
  done
}

@test "live directive naming antigravity when Gemini probe is capped (even if Claude pool is ok): note says why and normal order applies (config#2784)" {
  write_opencode_stub
  write_antigravity_probe capped capped capped ok 2026-12-26T04:20:01Z
  write_antigravity_standing_order 2026-12-28T07:45:00+11:00 "Slots prefer opencode"
  OPENCODE_PASS="ok-two" LAUNCH_SLOT_NOW=2026-12-26T04:30:00Z run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture \
    --directives-file "$BATS_TEST_TMPDIR/ag-directives.json" --probe-file "$BATS_TEST_TMPDIR/probe.json"
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]')" = "{'instanceId': 'opencode', 'model': 'ok-two', 'options': {}}" ]
  grep -qi "antigravity:.*probe" "$BATS_TEST_TMPDIR/out.txt"

  LAUNCH_SLOT_NOW=2026-12-26T04:30:00Z run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture \
    --model haiku --directives-file "$BATS_TEST_TMPDIR/ag-directives.json" --probe-file "$BATS_TEST_TMPDIR/probe.json"
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]["model"]')" = "claude-haiku-5-5" ]
  grep -qi "antigravity:.*probe" "$BATS_TEST_TMPDIR/out.txt"
}

@test "live directive naming antigravity when Antigravity is out or over its headroom line: note says why and normal order or explicit model applies (config#2784)" {
  write_antigravity_probe ok ok ok capped 2026-12-26T04:20:01Z
  write_antigravity_standing_order 2026-12-28T07:45:00+11:00
  cat >"$BATS_TEST_TMPDIR/providers-ag-headroom.json" <<'JSON'
{"providers": {"antigravity": {"headroom": 12.0, "line": "no_new_slots", "routable": true, "pools": {"gemini": {"headroom": 12.0, "line": "no_new_slots", "routable": true}, "claude": {"headroom": 0.0, "line": "normal", "routable": true}}}}}
JSON
  LAUNCH_SLOT_NOW=2026-12-26T04:30:00Z run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture \
    --directives-file "$BATS_TEST_TMPDIR/ag-directives.json" --probe-file "$BATS_TEST_TMPDIR/probe.json" \
    --providers-file "$BATS_TEST_TMPDIR/providers-ag-headroom.json"
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]["model"]')" = "claude-haiku-5-5" ]
  grep -qi "headroom line no_new_slots" "$BATS_TEST_TMPDIR/out.txt"

  cat >"$BATS_TEST_TMPDIR/providers-ag-out.json" <<'JSON'
{"providers": {"antigravity": {"routable": false, "out_until": "2026-12-27T00:00:00Z", "out_reason": "retry_after"}}}
JSON
  LAUNCH_SLOT_NOW=2026-12-26T04:30:00Z run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture \
    --model haiku --directives-file "$BATS_TEST_TMPDIR/ag-directives.json" --probe-file "$BATS_TEST_TMPDIR/probe.json" \
    --providers-file "$BATS_TEST_TMPDIR/providers-ag-out.json"
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]["model"]')" = "claude-haiku-5-5" ]
  grep -qi "retry_after" "$BATS_TEST_TMPDIR/out.txt"
}

@test "antigravity Gemini headroom ignores Claude pool gate_only and allows no_opus for Gemini workers (config#2784)" {
  write_antigravity_probe ok ok ok capped 2026-12-26T04:20:01Z
  write_antigravity_standing_order 2026-12-28T07:45:00+11:00
  cat >"$BATS_TEST_TMPDIR/providers-ag-gemini-ok.json" <<'JSON'
{"providers": {"antigravity": {"headroom": 6.0, "line": "no_opus", "routable": true, "pools": {"gemini": {"headroom": 6.0, "line": "no_opus", "routable": true}, "claude": {"headroom": 40.0, "line": "gate_only", "routable": false}}}}}
JSON
  LAUNCH_SLOT_NOW=2026-12-26T04:30:00Z run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture \
    --directives-file "$BATS_TEST_TMPDIR/ag-directives.json" --probe-file "$BATS_TEST_TMPDIR/probe.json" \
    --providers-file "$BATS_TEST_TMPDIR/providers-ag-gemini-ok.json"
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]["instanceId"]')" = "antigravity" ]
}

@test "live directive naming antigravity when barred (~/aquila, exhosta light slot, or issue bar): note says why and normal order or explicit model applies (config#2784)" {
  write_antigravity_probe ok ok ok capped 2026-12-26T04:20:01Z
  write_antigravity_standing_order 2026-12-28T07:45:00+11:00 "" "Do not use antigravity for acme/widgets#7."

  # Issue bar
  LAUNCH_SLOT_NOW=2026-12-26T04:30:00Z run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture \
    --directives-file "$BATS_TEST_TMPDIR/ag-directives.json" --probe-file "$BATS_TEST_TMPDIR/probe.json"
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]["model"]')" = "claude-haiku-5-5" ]
  grep -qi "antigravity:.*barred" "$BATS_TEST_TMPDIR/out.txt"

  # Owner-chat folder bar
  write_antigravity_standing_order 2026-12-28T07:45:00+11:00
  LAUNCH_SLOT_NOW=2026-12-26T04:30:00Z run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture \
    --project-dir "$HOME/aquila" --directives-file "$BATS_TEST_TMPDIR/ag-directives.json" --probe-file "$BATS_TEST_TMPDIR/probe.json"
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]["model"]')" = "claude-haiku-5-5" ]
  grep -qi "aquila" "$BATS_TEST_TMPDIR/out.txt"

  # exhosta light slot stays on Claude Haiku
  LAUNCH_SLOT_NOW=2026-12-26T04:30:00Z run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture \
    --host exhosta --model haiku --directives-file "$BATS_TEST_TMPDIR/ag-directives.json" --probe-file "$BATS_TEST_TMPDIR/probe.json"
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]["model"]')" = "claude-haiku-5-5" ]
  grep -qi "exhosta" "$BATS_TEST_TMPDIR/out.txt"
}

@test "expired antigravity order falls back to normal order and allows --model opencode and --model haiku (config#2784)" {
  write_opencode_stub
  write_antigravity_probe ok ok ok capped 2026-12-28T00:00:00Z
  write_antigravity_standing_order 2026-12-28T07:45:00+11:00 "Slots prefer opencode"

  OPENCODE_PASS="ok-two" LAUNCH_SLOT_NOW=2026-12-28T08:00:00+11:00 run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture \
    --directives-file "$BATS_TEST_TMPDIR/ag-directives.json" --probe-file "$BATS_TEST_TMPDIR/probe.json"
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]')" = "{'instanceId': 'opencode', 'model': 'ok-two', 'options': {}}" ]

  LAUNCH_SLOT_NOW=2026-12-28T08:00:00+11:00 run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture \
    --model haiku --directives-file "$BATS_TEST_TMPDIR/ag-directives.json" --probe-file "$BATS_TEST_TMPDIR/probe.json"
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]["model"]')" = "claude-haiku-5-5" ]
}

@test "opencode fallback uses antigravity when a live directive orders antigravity as fallback and probe is ok (config#2784)" {
  write_opencode_stub
  write_antigravity_probe ok ok ok capped 2026-12-26T04:20:01Z
  cat >"$BATS_TEST_TMPDIR/ag-fallback.json" <<'JSON'
{"version":412,"record":{"ordering":["Slots prefer opencode"],"standing_orders":[
  {"order":"After free OpenCode models, fall back to antigravity (Gemini pool) before Claude Haiku.","owner_quote":"gemini fallback","at":"2026-12-26T14:48:00+11:00","until":"2026-12-28T07:45:00+11:00"}
]}}
JSON
  OPENCODE_PASS="" LAUNCH_SLOT_NOW=2026-12-26T04:30:00Z run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture \
    --directives-file "$BATS_TEST_TMPDIR/ag-fallback.json" --probe-file "$BATS_TEST_TMPDIR/probe.json"
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]')" = "{'instanceId': 'antigravity', 'model': 'gemini-4-neon', 'options': {'effort': 'low'}}" ]
  section_json 'slot_start' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/slot.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/slot.json" 'd["provider"]')" = "antigravity" ]
  grep -qi "opencode:.*antigravity" "$BATS_TEST_TMPDIR/out.txt"
}

@test "default loop-wake provider-probe.json and launch-blockers.json are read automatically when flags are omitted (config#2784)" {
  mkdir -p "$HOME/.argus/loop-wake"
  write_antigravity_standing_order 2026-12-28T07:45:00+11:00
  write_antigravity_probe ok ok ok capped 2026-12-26T04:20:01Z
  cp "$BATS_TEST_TMPDIR/probe.json" "$HOME/.argus/loop-wake/provider-probe.json"

  # launch-blockers.json with only global slot_cap does NOT treat antigravity as out
  cat >"$HOME/.argus/loop-wake/launch-blockers.json" <<'JSON'
{"providers":{"antigravity":{"status":"blocked","reason":"slot cap reached (2/2)","reasons":[{"code":"slot_cap","detail":"slot cap reached (2/2)"}]}}}
JSON
  LAUNCH_SLOT_NOW=2026-12-26T04:30:00Z run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture \
    --directives-file "$BATS_TEST_TMPDIR/ag-directives.json"
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]["instanceId"]')" = "antigravity" ]

  # launch-blockers.json with headroom blocks antigravity and normal order applies with note
  cat >"$HOME/.argus/loop-wake/launch-blockers.json" <<'JSON'
{"providers":{"antigravity":{"status":"blocked","reason":"headroom line no_new_slots","reasons":[{"code":"headroom","detail":"headroom line no_new_slots"}]}}}
JSON
  LAUNCH_SLOT_NOW=2026-12-26T04:30:00Z run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture \
    --directives-file "$BATS_TEST_TMPDIR/ag-directives.json"
  section_json 't3_thread_launch' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/launch.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/launch.json" 'd["modelSelection"]["model"]')" = "claude-haiku-5-5" ]
  grep -qi "headroom line no_new_slots" "$BATS_TEST_TMPDIR/out.txt"
}

@test "--model antigravity on file route renders antigravity model JSON, and explicit --model antigravity refuses when probe is capped or headroom blocked (config#2784)" {
  unset LAUNCH_SLOT_ROUTE
  run_default acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture --host hstb --model antigravity
  grep -qF '{"instanceId": "antigravity", "model": "gemini-4-neon", "options": {"effort": "low"}}' "$BATS_TEST_TMPDIR/out.txt"
  section_json 'slot_start' "$BATS_TEST_TMPDIR/out.txt" >"$BATS_TEST_TMPDIR/slot.json"
  [ "$(json_get "$BATS_TEST_TMPDIR/slot.json" 'd["provider"]')" = "antigravity" ]

  export LAUNCH_SLOT_ROUTE=inline
  : >"$STUB/gh-calls.txt"
  write_antigravity_probe capped capped capped ok 2026-12-26T04:20:01Z
  LAUNCH_SLOT_NOW=2026-12-26T04:30:00Z run --separate-stderr bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture \
    --model antigravity --probe-file "$BATS_TEST_TMPDIR/probe.json"
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  [[ "$stderr" == *"provider probe"* ]]
  ! grep -q 'assignees' "$STUB/gh-calls.txt"

  run --separate-stderr bash "$SCRIPT" acme/widgets#7 --orchestrator "$ORCH" --project-id proj-fixture \
    --model antigravity --probe-file "$BATS_TEST_TMPDIR/does-not-exist.json"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  ! grep -q 'assignees' "$STUB/gh-calls.txt"
}

@test "an issue from an untrusted author launches nothing" {
  printf '{"title":"T","author":{"login":"stranger"},"body":"Do this.","labels":[],"url":"https://github.com/acme/widgets/issues/7"}' >"$BATS_TEST_TMPDIR/issue.json"
  run python3 -I "$(repo_root)/scripts/launch_slot.py" issue "$BATS_TEST_TMPDIR/issue.json" "$BATS_TEST_TMPDIR/out.txt" acme/widgets 7
  [ "$status" -ne 0 ]
  [[ "$output" == *"trusted-issue-authors.json"* ]]
  [ ! -e "$BATS_TEST_TMPDIR/out.txt" ]
}
