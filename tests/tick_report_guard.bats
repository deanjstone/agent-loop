load test_helper.bash

# hooks/tick-report-guard.py (example_conf#1622): a PreToolUse guard on
# mcp__t3-code__t3_thread_send. From the tick workspace (~/aquila/opsmgr), a message starting
# `[tick-report]` must go to the registered owner chat, carry only actionable items (any no-op line denies, naming it), and,
# in the owner's quiet hours, be CRITICAL: or the morning digest. Anything else is allowed, and
# an internal error allows (it never blocks on a bug).

setup() {
  REPO_ROOT="$(repo_root)"
  setup_fake_home
  HOOK="$REPO_ROOT/hooks/tick-report-guard.py"
  TICK_DIR="$HOME/aquila/opsmgr"
  mkdir -p "$TICK_DIR/sub" "$HOME/aquila/research" "$HOME/elsewhere"
  export TICK_GUARD_STATE_DIR="$HOME/state"
  mkdir -p "$TICK_GUARD_STATE_DIR"
  printf '  owner-thread-1111\n' > "$TICK_GUARD_STATE_DIR/owner.thread"
  # 2026-11-23 12:00 AEDT (01:00 UTC): daytime in Sydney.
  export TICK_GUARD_NOW=1795395600
  unset TICK_GUARD_QUIET_HOURS
  OWNER=owner-thread-1111
  install_gh_stub
}

teardown() {
  teardown_fake_home
}

# send <message> [threadId] [cwd]
send() {
  local payload
  payload="$(jq -nc --arg message "$1" --arg thread "${2:-$OWNER}" --arg cwd "${3:-$TICK_DIR}" \
    '{tool_name:"mcp__t3-code__t3_thread_send", cwd:$cwd, tool_input:{threadId:$thread, message:$message}}')"
  run python3 "$HOOK" <<<"$payload"
}

# post_send <message> <tool_response-json> [threadId]: the PostToolUse pass after the send (config#2533)
post_send() {
  local payload
  payload="$(jq -nc --arg message "$1" --argjson response "$2" --arg thread "${3:-$OWNER}" --arg cwd "$TICK_DIR" \
    '{hook_event_name:"PostToolUse", tool_name:"mcp__t3-code__t3_thread_send", cwd:$cwd, tool_input:{threadId:$thread, message:$message}, tool_response:$response}')"
  run python3 "$HOOK" <<<"$payload"
}

# sent <message>: the pre-check allows it and the send succeeds
sent() {
  send "$1"
  allowed
  post_send "$1" '{"content":[{"type":"text","text":"sent"}]}'
  allowed
}

denied() {
  [ "$status" -eq 2 ] || { echo "status=$status output=$output" >&2; return 1; }
  [[ "$output" == *"tick-report-guard"* ]]
}

allowed() {
  [ "$status" -eq 0 ] || { echo "status=$status output=$output" >&2; return 1; }
  [ -z "$output" ]
}

ACTIONABLE=$'[tick-report] 12:00\nexample_conf#1622 needs your decision on the merge order'

# --- scope -------------------------------------------------------------------

@test "a non-tick cwd is allowed silently, whatever the report says" {
  send $'[tick-report]\ndirectives v12 written' wrong-thread "$HOME/elsewhere"
  allowed
  send $'[tick-report]\ndirectives v12 written' wrong-thread "$HOME/aquila"
  allowed
  send $'[tick-report]\ndirectives v12 written' wrong-thread "$HOME/aquila/research"
  allowed
  send $'[tick-report]\ndirectives v12 written' wrong-thread "$HOME/aquila/opsmgr-old"
  allowed
}

@test "a message that is not a tick report is allowed from the tick" {
  send $'hello\ndirectives v12 written' wrong-thread
  allowed
  send $' [tick-report] not at the start' wrong-thread
  allowed
}

@test "another tool is allowed" {
  run python3 "$HOOK" <<<'{"tool_name":"Bash","cwd":"'"$TICK_DIR"'","tool_input":{"command":"ls"}}'
  allowed
}

# --- (a) the owner chat ------------------------------------------------------

@test "an actionable report to the registered owner chat is allowed, from the tick and below" {
  send "$ACTIONABLE"
  allowed
  send "$ACTIONABLE" "$OWNER" "$TICK_DIR/sub"
  allowed
}

@test "a report to any other thread is denied" {
  send "$ACTIONABLE" some-other-thread
  denied
  [[ "$output" == *"owner chat"* ]]
}

@test "a tick ack to another thread is denied and names the registered owner chat" {
  send '[tick-ack] relay batch: done config#1948; queued none; refused none' some-other-thread
  denied
  [[ "$output" == *"owner-thread-1111"* ]]
}

@test "a tick ack to the registered owner chat is allowed" {
  send '[tick-ack] relay batch: done config#1948; queued none; refused none'
  allowed
}

@test "a tick ack with no registered owner chat is denied" {
  rm "$TICK_GUARD_STATE_DIR/owner.thread"
  send '[tick-ack] relay batch: done config#1948; queued none; refused none'
  denied
  [[ "$output" == *"owner chat not registered"* ]]
}

@test "a missing owner.thread denies: put it in errors, send nothing" {
  rm "$TICK_GUARD_STATE_DIR/owner.thread"
  send "$ACTIONABLE"
  denied
  [[ "$output" == *"owner chat not registered: put it in errors, send nothing"* ]]
}

@test "an empty owner.thread denies as not registered" {
  printf '  \n' > "$TICK_GUARD_STATE_DIR/owner.thread"
  send "$ACTIONABLE"
  denied
  [[ "$output" == *"owner chat not registered"* ]]
}

# --- (b) non-actionable items ------------------------------------------------

@test "a report whose every item is an ack, no-op or replace is denied" {
  for line in 'directives v12 written' 'Directives v3 applied' 'directives v7 set' \
    'nothing for you' 'Nothing to action this tick' 'nothing needs your attention' \
    'no action needed' 'No action required' 'flag replaced' 'argus flag replaces 1a2b3c4' \
    'replace 1a2b3c4' 'promotion flag 1a2b3c4 → 5d6e7f8 (replaced)'; do
    send $'[tick-report] 12:00\n'"$line"$'\n\nno action needed'
    denied || { echo "case: $line" >&2; return 1; }
    [[ "$output" == *"Resend without"* ]] || { echo "case: $line" >&2; return 1; }
  done
}

@test "a header-only report (no items) is denied as having nothing actionable" {
  send '[tick-report] 12:00'
  denied
}

@test "one actionable line riding with a no-op line is denied, naming the no-op line" {
  send $'[tick-report] 12:00\ndirectives v12 written\nargus#55 CI red on main: reverted, needs a look'
  denied
  [[ "$output" == *"directives v12 written"* ]]
  [[ "$output" != *"argus#55"* ]]
}

@test "the 23 Nov 07:41 report (one actionable item, two nothing-for-you lines) is denied" {
  local report
  report=$'[tick-report] 3 items.\n'
  report+=$'- [frontend/245](https://github.com/deanjstone/frontend/issues/245) budget exemption needs your yes; recommend: approve\n'
  report+=$'- Started the efficiency-exempt example_conf/1628 as a budget-exempt slot. Nothing for you to do.\n'
  report+=$'- The exhosta hooks settings drift is stale: your 07:39 AEDT sync cleared it. Nothing for you to do.'
  send "$report"
  denied
  [[ "$output" == *"example_conf/1628"* ]]
  [[ "$output" == *"settings drift"* ]]
  [[ "$output" != *"frontend/245"* ]]
}

@test "a report of only actionable lines is allowed" {
  send $'[tick-report] 2 items.\n- example_conf#1622 needs your decision on the merge order\n- argus#55 CI red on main: reverted, needs a look'
  allowed
}

@test "a CRITICAL: line is actionable even when it says nothing for you" {
  send $'[tick-report] 12:00\nCRITICAL: exhosta runner down; nothing for you until it is back'
  allowed
}

@test "a refused line that recommends no action is a no-op: the 24 Nov 19:10 report is denied" {
  local report
  report=$'[tick-report] 1 item.\n'
  report+=$'- Lease conflict, 19:07 AEDT: loop-state refused a write from the worker role. Recommend: no action; the tick re-checks on the next gate.\n'
  report+=$'Handled by the tick, no action needed: exhosta/445 slot started.'
  send "$report"
  denied
  [[ "$output" == *"Lease conflict"* ]]
}

@test "an arrow with no replac is not a replace line" {
  send $'[tick-report] 12:00\nargus deploy 1a2b3c4 → 5d6e7f8 failed'
  allowed
}

@test "a line containing refused is actionable, even when it matches a no-op pattern" {
  send $'[tick-report] 12:00\nflag replaced: refused by the hub, no action needed?'
  allowed
}

# --- (c) quiet hours ---------------------------------------------------------

# 2026-11-23 23:30 AEDT = 12:30 UTC.
QUIET_NOW=1795437000
# 2026-11-24 06:55 AEDT = 2026-11-23 19:55 UTC: inside the morning digest window.
MORNING_NOW=1795463700

@test "an ordinary report in quiet hours is denied: hold it for the morning digest" {
  TICK_GUARD_NOW=$QUIET_NOW send "$ACTIONABLE"
  denied
  [[ "$output" == *"morning digest"* ]]
}

@test "quiet hours span midnight: 04:59 AEDT is quiet, 05:00 is not" {
  # 2026-11-24 04:59 AEDT = 2026-11-23 17:59 UTC
  TICK_GUARD_NOW=1795456740 send "$ACTIONABLE"
  denied
  TICK_GUARD_NOW=1795456800 send "$ACTIONABLE"
  allowed
}

@test "quiet plus a CRITICAL: line is allowed" {
  TICK_GUARD_NOW=$QUIET_NOW send $'[tick-report] 23:30\nCRITICAL: exhosta runner down, deploys blocked'
  allowed
}

@test "the morning digest is allowed from 05:00, while quiet hours end" {
  TICK_GUARD_NOW=$MORNING_NOW send $'[tick-report] digest 06:55\nexample_conf#1622 needs your decision'
  allowed
}

@test "TICK_GUARD_QUIET_HOURS overrides the window" {
  TICK_GUARD_QUIET_HOURS=11:00-13:00 send "$ACTIONABLE"
  denied
  TICK_GUARD_QUIET_HOURS=13:00-14:00 send "$ACTIONABLE"
  allowed
}

# --- never block on a bug ----------------------------------------------------

@test "unparseable input or a bad override allows, with a stderr note" {
  run python3 "$HOOK" <<<'not json'
  [ "$status" -eq 0 ]
  [[ "$output" == *"tick-report-guard"* ]]
  TICK_GUARD_QUIET_HOURS=garbage send "$ACTIONABLE"
  [ "$status" -eq 0 ]
  [[ "$output" == *"tick-report-guard"* ]]
}

# --- at-any-hour reports (example_conf#1637) ---------------------------------

@test "a one-line safe to shut down report is allowed in quiet hours" {
  TICK_GUARD_NOW=$QUIET_NOW send '[tick-report] safe to shut down: 1 slot pushed in 9 s (frontend#245: feat/x 1a2b3c4)'
  allowed
}

@test "a one-line NOT safe to shut down report is allowed in quiet hours" {
  TICK_GUARD_NOW=$QUIET_NOW send '[tick-report] NOT safe to shut down: frontend#245: push timed out after 40 s'
  allowed
}

@test "a one-line registered: report is allowed in quiet hours" {
  TICK_GUARD_NOW=$QUIET_NOW send '[tick-report] registered: owner chat new-1 on exhosta; old chat old-1 settled'
  allowed
}

@test "a one-line registered: report is allowed in daytime too" {
  send '[tick-report] registered: owner chat new-1 on exhosta; old chat <none>, nothing to settle'
  allowed
}

@test "a registered: report with old chat <none> is allowed in quiet hours" {
  TICK_GUARD_NOW=$QUIET_NOW send '[tick-report] registered: owner chat new-1 on exhosta; old chat <none>, nothing to settle'
  allowed
}

@test "a registered: report with a failed settle is allowed in quiet hours" {
  TICK_GUARD_NOW=$QUIET_NOW send '[tick-report] registered: owner chat new-1 on exhosta; old chat old-1 not settled: thread busy'
  allowed
}

@test "a registered: report to another thread is denied" {
  send '[tick-report] registered: owner chat new-1 on exhosta; old chat <none>, nothing to settle' some-other-thread
  denied
}

@test "an acks-only report is still denied by day and in quiet hours" {
  send $'[tick-report] 12:00\ndirectives v12 written, nothing for you'
  denied
  TICK_GUARD_NOW=$QUIET_NOW send $'[tick-report] 23:30\ndirectives v12 written, nothing for you'
  denied
}

@test "an at-any-hour report still goes only to the registered owner chat" {
  send '[tick-report] safe to shut down: 1 slot pushed' some-other-thread
  denied
  [[ "$output" == *"registered owner chat"* ]]
}

@test "a header that merely contains the words later in the line is not exempt from quiet hours" {
  TICK_GUARD_NOW=$QUIET_NOW send '[tick-report] 12:00 safe to shut down'
  denied
  [[ "$output" == *"morning digest"* ]]
}

# --- item text on the header line (example_conf#1748) -------------------------

@test "an actionable item on the header line is allowed (the 26 Nov 07:59 exhosta flag shape)" {
  send '[tick-report] [exhosta/1](https://github.com/deanjstone/exhosta/issues/1) flag on 18803fb needs your Approve; recommend: approve'
  allowed
}

@test "an item on the header line after a time or count label is allowed" {
  send '[tick-report] 12:00 example_conf#1622 needs your decision on the merge order'
  allowed
  send '[tick-report] 1 item. example_conf#1622 needs your decision on the merge order'
  allowed
}

@test "a header-line item is also checked: a no-op there is denied and named" {
  send '[tick-report] directives v12 written'
  denied
  [[ "$output" == *"directives v12 written"* ]]
}

@test "a header-line no-op riding with an actionable next line is denied, naming only the no-op" {
  send $'[tick-report] directives v12 written\nargus#55 CI red on main: reverted, needs a look'
  denied
  [[ "$output" == *"directives v12 written"* ]]
  [[ "$output" != *"argus#55"* ]]
}

@test "a CRITICAL: item on the header line is allowed in quiet hours" {
  TICK_GUARD_NOW=$QUIET_NOW send '[tick-report] CRITICAL: exhosta runner down, deploys blocked'
  allowed
}

@test "a header-line item in quiet hours is denied unless critical, and a digest only in the morning" {
  TICK_GUARD_NOW=$QUIET_NOW send '[tick-report] example_conf#1622 needs your decision'
  denied
  [[ "$output" == *"morning digest"* ]]
  TICK_GUARD_NOW=$MORNING_NOW send '[tick-report] digest example_conf#1622 needs your decision'
  allowed
}

@test "a header that is only a label still has no item, and the denial says where items go" {
  send '[tick-report] digest 06:55'
  denied
  send '[tick-report] 3 items.'
  denied
  send '[tick-report]'
  denied
  [[ "$output" == *"on its own line after the [tick-report] header"* ]]
}

# --- (e) a digest is the morning one only (example_conf#1789) -----------------

# 2026-11-27 17:48 AEDT = 06:48 UTC: the off-schedule standby digest.
STANDBY_EVENING=1795848480

@test "a digest at 17:48 is denied: the digest goes only in the morning window" {
  TICK_GUARD_NOW=$STANDBY_EVENING send $'[tick-report] digest\nexample_conf#1622 needs your decision'
  denied
  [[ "$output" == *"morning digest"* ]]
  [[ "$output" == *"CRITICAL:"* ]]
}

@test "a digest in quiet hours is denied: it is not the morning digest yet" {
  TICK_GUARD_NOW=$QUIET_NOW send $'[tick-report] digest 23:30\nexample_conf#1622 needs your decision'
  denied
  [[ "$output" == *"morning digest"* ]]
}

@test "the digest window runs from 05:00 for six hours: 10:59 allowed, 11:00 denied" {
  # 2026-11-24 10:59 AEDT = 23:59 UTC the day before
  TICK_GUARD_NOW=1795478340 send $'[tick-report] digest\nexample_conf#1622 needs your decision'
  allowed
  TICK_GUARD_NOW=1795478400 send $'[tick-report] digest\nexample_conf#1622 needs your decision'
  denied
}

@test "TICK_GUARD_DIGEST_WINDOW_HOURS moves the window's end" {
  TICK_GUARD_DIGEST_WINDOW_HOURS=2 TICK_GUARD_NOW=$MORNING_NOW send $'[tick-report] digest\nexample_conf#1622 needs your decision'
  allowed
  TICK_GUARD_DIGEST_WINDOW_HOURS=1 TICK_GUARD_NOW=$MORNING_NOW send $'[tick-report] digest\nexample_conf#1622 needs your decision'
  denied
}

@test "a second digest the same Sydney day is denied once digest.last holds today" {
  printf '2026-11-24\n' > "$TICK_GUARD_STATE_DIR/digest.last"
  TICK_GUARD_NOW=$MORNING_NOW send $'[tick-report] digest\nexample_conf#1622 needs your decision'
  denied
  [[ "$output" == *"already sent"* ]]
  printf '2026-11-23\n' > "$TICK_GUARD_STATE_DIR/digest.last"
  TICK_GUARD_NOW=$MORNING_NOW send $'[tick-report] digest\nexample_conf#1622 needs your decision'
  allowed
}

@test "a CRITICAL: line in a digest-labelled report is still allowed at any hour" {
  TICK_GUARD_NOW=$STANDBY_EVENING send $'[tick-report] digest\nCRITICAL: exhosta runner down'
  allowed
}

@test "an ordinary daytime report is not held by the digest window" {
  TICK_GUARD_NOW=$STANDBY_EVENING send "$ACTIONABLE"
  allowed
}

# --- failover status lines are not items (example_conf#1789) -------------------

@test "the 27 Nov 17:48 standby lines are denied and named; the actionable one rides through" {
  local line
  for line in \
    'Failover: exhosta held direction 07:10-17:40 AEDT. Expected, not degraded. Recommend: nothing' \
    'Open needs:owner (7), unchanged' \
    "Filed in today's briefing" \
    'Failover held the lease; expected, not degraded'; do
    send "[tick-report] 17:48"$'\n'"$line"$'\nexample_conf#1622 needs your decision'
    denied || { echo "case: $line" >&2; return 1; }
    [[ "$output" == *"$line"* ]] || { echo "case: $line" >&2; return 1; }
    [[ "$output" != *"- example_conf#1622"* ]] || { echo "case: $line" >&2; return 1; }
  done
}

@test "recommends nothing is a no-op in either wording" {
  send $'[tick-report] 17:48\nargus#9 flag raised; recommend: nothing'
  denied
  send $'[tick-report] 17:48\nargus#9 flag raised; recommends nothing'
  denied
}

@test "a line that merely says unchanged but recommends an action is still an item" {
  send $'[tick-report] 17:48\nexample_conf#1622 budget rung unchanged; recommend: approve the exemption'
  allowed
}

# --- the tick by thread id (example_conf#1812) ---------------------------------
#
# The tick is the direction lease holder's thread (<state>/direction.thread), so it is the tick
# from the owner's ~/aquila project too. The owner chat there is a different thread and is not.

@test "the tick thread is guarded from the owner's ~/aquila, where its project now puts it" {
  printf 'tick-thread-1812\n' > "$TICK_GUARD_STATE_DIR/direction.thread"
  export T3CODE_THREAD_ID=tick-thread-1812
  send "$ACTIONABLE" "some-other-thread" "$HOME/aquila"
  denied
  [[ "$output" == *"owner chat"* ]]
}

@test "the owner chat in ~/aquila is not the tick: the same report passes silently" {
  printf 'tick-thread-1812\n' > "$TICK_GUARD_STATE_DIR/direction.thread"
  export T3CODE_THREAD_ID=owner-chat-thread
  send "$ACTIONABLE" "some-other-thread" "$HOME/aquila"
  allowed
}

@test "with no lease file, a session in ~/aquila with a thread id is not the tick" {
  export T3CODE_THREAD_ID=tick-thread-1812
  send "$ACTIONABLE" "some-other-thread" "$HOME/aquila"
  allowed
}

# --- an item already reported is not sent again (research/37 double report) --
#
# The owner chat got the same item twice, 28 s apart, with opposite recommendations. The guard
# keeps <state>/reported.json (issue -> updatedAt when it was sent) and denies a repeat of an
# item whose issue has not changed since. A digest is exempt: the morning digest may repeat it.

REPORTED_LINE='[research/37](https://github.com/acme-org/tracker/issues/37) order the trial? Recommended: order the trial and name the three references'
REPORTED_REPORT=$'[tick-report] 05:52\n'"$REPORTED_LINE"

# A gh stub for `gh issue view <N> -R <repo> --json updatedAt`: prints $HOME/gh/<N>.updated when it
# exists, else a fixed updatedAt. Installed for every test so the guard never reaches real GitHub.
install_gh_stub() {
  mkdir -p "$HOME/gh"
  cat > "$HOME/gh/gh" <<'SH'
#!/usr/bin/env bash
file="$HOME/gh/$3.updated"
updated="2026-01-01T00:00:00Z"
[ -f "$file" ] && updated="$(cat "$file")"
printf '{"updatedAt":"%s"}\n' "$updated"
SH
  chmod +x "$HOME/gh/gh"
  export OWNER_ANSWERED_GH="$HOME/gh/gh"
}

setup_reported_gh() {
  printf '2026-12-03T18:00:00Z' > "$HOME/gh/37.updated"
}

@test "an item already sent is denied on a repeat while its issue is unchanged" {
  setup_reported_gh
  sent "$REPORTED_REPORT"
  [ -f "$TICK_GUARD_STATE_DIR/reported.json" ]
  send $'[tick-report] 05:52:29\n'"$REPORTED_LINE"
  denied
  [[ "$output" == *"not sent again"* ]]
  [[ "$output" == *"research/37"* ]]
}

@test "an item whose issue changed since it was sent is sent again" {
  setup_reported_gh
  sent "$REPORTED_REPORT"
  printf '2026-12-04T06:00:00Z' > "$HOME/gh/37.updated"
  sent "$REPORTED_REPORT"
}

@test "a repeat is allowed when its issue cannot be read" {
  setup_reported_gh
  sent "$REPORTED_REPORT"
  : > "$HOME/gh/37.updated"
  send "$REPORTED_REPORT"
  [ "$status" -eq 0 ]
  [[ "$output" != *"already has"* ]]
}

@test "the morning digest may repeat an item already sent" {
  setup_reported_gh
  export TICK_GUARD_NOW=1795375800   # 2026-11-23 06:30 AEDT: inside the digest window
  send $'[tick-report] digest\n'"$REPORTED_LINE"
  allowed
  send $'[tick-report] digest\n'"$REPORTED_LINE"
  allowed
}

# --- a blocked promotion card is never recommended for Approve (config#2010) --

blocked_file() {
  printf '%s\n' "$1" > "$TICK_GUARD_STATE_DIR/flags-blocked.json"
}

EXHOSTA_BLOCKED='[{"repo":"acme-org/exhosta","sha":"4e61eb4d2c9a7f0e1b3a5c6d8e9f0a1b2c3d4e5f","short_sha":"4e61eb4","issue":"acme-org/exhosta#539","checks":["README guard"]}]'

@test "recommend Approve on a SHA whose checks are red is denied, naming the fix (config#2010)" {
  blocked_file "$EXHOSTA_BLOCKED"
  send $'[tick-report] 12:00\n[exhosta 4e61eb4] ships exhosta/538, 533, 536; deploy is at d71cc9f. Recommend: Approve.'
  denied
  [[ "$output" == *"blocked"* ]]
  [[ "$output" == *"README guard"* ]]
  [[ "$output" == *"acme-org/exhosta#539"* ]]
}

@test "the same item worded as blocked, naming the fix, is allowed (config#2010)" {
  blocked_file "$EXHOSTA_BLOCKED"
  send $'[tick-report] 12:00\n[exhosta 4e61eb4] blocked: README guard red on that SHA; fix acme-org/exhosta#539, then a green main commit.'
  allowed
}

@test "recommend Approve on a SHA with no blocked entry is allowed (config#2010)" {
  blocked_file "$EXHOSTA_BLOCKED"
  send $'[tick-report] 12:00\n[exhosta 9f0e1d2] ships exhosta/540. Recommend: Approve.'
  allowed
}

@test "a missing or unreadable flags-blocked file does not block a recommendation (config#2010)" {
  send $'[tick-report] 12:00\n[exhosta 4e61eb4] ships exhosta/538. Recommend: Approve.'
  allowed
  blocked_file "not json"
  send $'[tick-report] 12:00\n[exhosta 4e61eb4] ships exhosta/538. Recommend: Approve.'
  allowed
}

# --- per-run sent list (config#2589) -----------------------------------------
#
# The tick sends each item right after the flag, close or finding that creates it, so one
# report carries one item and an item sent this tick run is not sent again. The run is
# <state>/tick-running, written by tick-read.sh at the start of the tick and cleared at --end.

start_run() {
  printf '%s\n' "${1:-1700000000}" > "$TICK_GUARD_STATE_DIR/tick-running"
}

@test "a mid-run single-item report is accepted" {
  start_run
  setup_reported_gh
  send $'[tick-report] 12:00\n'"$REPORTED_LINE"
  allowed
}

@test "a second report for an item already sent this run is denied even if the issue changed" {
  start_run
  setup_reported_gh
  sent $'[tick-report] 12:00\n'"$REPORTED_LINE"
  printf '2026-12-03T19:00:00Z' > "$HOME/gh/37.updated"
  send $'[tick-report] 12:05\n'"$REPORTED_LINE"
  denied
  [[ "$output" == *"already sent this tick run"* ]]
}

@test "a same-run duplicate of an item with no issue link is denied" {
  start_run
  sent $'[tick-report] 12:00\nCRITICAL: exhosta runner down, deploys blocked'
  send $'[tick-report] 12:01\nCRITICAL: exhosta runner down, deploys blocked'
  denied
  [[ "$output" == *"already sent this tick run"* ]]
}

@test "a new tick run resets the per-run sent list" {
  start_run 1700000000
  setup_reported_gh
  sent $'[tick-report] 12:00\n'"$REPORTED_LINE"
  start_run 1700003600
  printf '2026-12-03T20:00:00Z' > "$HOME/gh/37.updated"
  send $'[tick-report] 12:10\n'"$REPORTED_LINE"
  allowed
}

@test "quiet hours still hold a non-critical item even with a tick run id" {
  start_run
  TICK_GUARD_NOW=$QUIET_NOW send $'[tick-report] 23:00\nexample_conf#1622 needs your decision'
  denied
  [[ "$output" == *"quiet hours"* ]]
}

# --- a send that fails records nothing (config#2533) --------------------------
#
# The pre-check allows a report; its items are recorded only by the PostToolUse pass, and only
# when the send succeeded. A failed send (thread_not_sendable) must leave the item unsent on record.

FAILED_SEND='{"isError":true,"content":[{"type":"text","text":"thread_not_sendable"}]}'

@test "a send that fails leaves its items unrecorded, so the retry is allowed (config#2533)" {
  setup_reported_gh
  send "$REPORTED_REPORT"
  allowed
  post_send "$REPORTED_REPORT" "$FAILED_SEND"
  [ "$status" -eq 0 ]
  [ ! -f "$TICK_GUARD_STATE_DIR/reported.json" ]
  send "$REPORTED_REPORT"
  allowed
}

@test "an error string from a failed send leaves its items unrecorded (config#2533)" {
  setup_reported_gh
  send "$REPORTED_REPORT"
  allowed
  post_send "$REPORTED_REPORT" '"Error: thread_not_sendable"'
  [ "$status" -eq 0 ]
  send "$REPORTED_REPORT"
  allowed
}

@test "a failed send does not put its items in this run's sent list (config#2533)" {
  start_run
  setup_reported_gh
  send $'[tick-report] 12:00\n'"$REPORTED_LINE"
  allowed
  post_send $'[tick-report] 12:00\n'"$REPORTED_LINE" "$FAILED_SEND"
  [ "$status" -eq 0 ]
  [ ! -f "$TICK_GUARD_STATE_DIR/reported-run.json" ]
  send $'[tick-report] 12:05\n'"$REPORTED_LINE"
  allowed
}

# --- a promotion card is reported once per repo and SHA (config#2701) ----------
#
# The same card was reported twice under different issues (config 9d2cf6a citing config/2699, then
# config#2693 as plain text). A promotion card line is keyed by its short SHA, so a repeat with other
# wording or another issue is refused. A new SHA, a replaced card and a CRITICAL: line still pass.

CARD_WITH_ISSUE='- promotion card open: config 9d2cf6a, see [config/2699](https://github.com/acme-org/config/issues/2699); recommend: approve'
CARD_LATER_OTHER_ISSUE='- promotion card open: config 9d2cf6a, see config#2693; recommend: approve'

@test "a promotion card sent with one issue is refused when a later report cites another issue (config#2701)" {
  setup_reported_gh
  sent $'[tick-report] 07:03\n'"$CARD_WITH_ISSUE"
  send $'[tick-report] 07:14\n'"$CARD_LATER_OTHER_ISSUE"
  denied
  [[ "$output" == *"already sent"* ]]
  [[ "$output" == *"config#2693"* ]]
}

@test "a promotion card for a new SHA on the same repo is still reported (config#2701)" {
  sent $'[tick-report] 07:03\n- promotion card open: config 9d2cf6a; recommend: approve'
  send $'[tick-report] 07:14\n- promotion card open: config 1a2b3c4; recommend: approve'
  allowed
}

@test "a CRITICAL: promotion card line is never refused as a repeat (config#2701)" {
  sent $'[tick-report] 07:03\n- promotion card open: config 9d2cf6a; recommend: approve'
  send $'[tick-report] 07:14\nCRITICAL: promotion card open: config 9d2cf6a; recommend: approve'
  allowed
}

@test "a replaced promotion card is not refused as a repeat (config#2701)" {
  sent $'[tick-report] 07:03\n- promotion card open: config 9d2cf6a; recommend: approve'
  send $'[tick-report] 07:14\n- promotion card replaced: config 1a2b3c4 (was 9d2cf6a); recommend: approve'
  allowed
}

@test "a promotion card in the morning digest is not repeated by a single-card report (config#2717, config#2701)" {
  TICK_GUARD_NOW=$MORNING_NOW sent $'[tick-report] digest 06:55\n- promotion card open: argus 57e8f0f; recommend: approve'
  TICK_GUARD_NOW=$MORNING_NOW send $'[tick-report] 07:10\n- promotion card open: argus 57e8f0f; recommend: approve'
  denied
  [[ "$output" == *"already sent"* ]]
}

@test "a promotion card repeated within one tick run is refused under another issue (config#2701)" {
  start_run
  sent $'[tick-report] 07:03\n'"$CARD_WITH_ISSUE"
  send $'[tick-report] 07:05\n'"$CARD_LATER_OTHER_ISSUE"
  denied
  [[ "$output" == *"this tick run"* ]]
}

@test "a card flagged with a promotions link is keyed by repo and SHA, so its later plain repeat is refused (config#2701)" {
  sent $'[tick-report] 20:07\n- New promotion card: [exhosta 907d0a1](https://ops.example.com/promotions/deanjstone/exhosta/907d0a1); recommend: approve'
  send $'[tick-report] 20:13\n- card flagged: exhosta 907d0a1; recommend: Approve on https://ops.example.com/promotions/deanjstone/exhosta/907d0a1'
  denied
  [[ "$output" == *"already sent"* ]]
}

@test "a promotions link for a new SHA on the same repo is still reported (config#2701)" {
  sent $'[tick-report] 20:07\n- New promotion card: [exhosta 907d0a1](https://ops.example.com/promotions/deanjstone/exhosta/907d0a1); recommend: approve'
  send $'[tick-report] 20:20\n- card flagged: exhosta 1a2b3c4; recommend: Approve on https://ops.example.com/promotions/deanjstone/exhosta/1a2b3c4'
  allowed
}

@test "the same SHA under a different repo is still reported (config#2701)" {
  sent $'[tick-report] 20:07\n- New promotion card: [exhosta 907d0a1](https://ops.example.com/promotions/deanjstone/exhosta/907d0a1); recommend: approve'
  send $'[tick-report] 20:20\n- card flagged: argus 907d0a1; recommend: Approve'
  allowed
}
