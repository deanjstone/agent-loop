#!/usr/bin/env bats
#
# The owner-chat charter (example_conf#1535, decided in example_conf#1426): the owner's own
# conversation, split from the tick. envs/wsl2/charters/aquila.md keeps owner turns, the
# status block, the decision queue, relays and approved live steps, and makes no loop-state
# write but `owner_turn` (the server refuses the rest from a registered owner thread, argus#54).
# The tick charter is envs/wsl2/charters/orchestrator.md (tests/orchestrator_charter.bats).
#
# Deployed as ~/aquila/CLAUDE.md (envs/wsl2/charters.txt).

load test_helper.bash

setup() {
  REPO_ROOT="$(repo_root)"
  OWNER="$REPO_ROOT/envs/wsl2/charters/aquila.md"
  TICK="$REPO_ROOT/envs/wsl2/charters/orchestrator.md"
}

section() {
  sed -n "/^## $1\$/,/^## /p" "$OWNER"
}

@test "the Aquila charter exists, names itself, carries the identity block and says it is not the tick" {
  [ -f "$OWNER" ]
  grep -qx "# Aquila charter (the owner's pathway)" "$OWNER"
  grep -qx '<!-- identity -->' "$OWNER"
  grep -qx '<!-- /identity -->' "$OWNER"
  grep -qF 'example_conf/1535' "$OWNER"
  grep -qF 'tick thread' "$OWNER"
  grep -qF 'envs/wsl2/charters/orchestrator.md' "$OWNER"
}

@test "it is deployed as ~/aquila/CLAUDE.md, the Aquila project, with no tick prompt in it (example_conf#1622)" {
  grep -qx 'owner:~/aquila:aquila' "$REPO_ROOT/envs/wsl2/charters.txt"
  grep -qF 'deployed as `~/aquila/CLAUDE.md`' "$OWNER"
  [ "$(grep -cF '[aquila-tick v1]' "$OWNER")" -eq 0 ]
}

@test "its only loop-state write is owner_turn, and every other write tool is named as refused" {
  writes="$(section 'What this thread writes')"
  grep -qF '`owner_turn` and nothing else' <<<"$writes"
  grep -qF 'owner_thread_id' <<<"$writes"
  for tool in tick_gate status_tick 'slot_*' 'slot_unpark' 'lease_*' directives_set 'child_*' away_note notify_claim outage_observe owner_thread_set; do
    grep -qF "\`$tool\`" <<<"$writes" || { echo "write tool not named: $tool"; return 1; }
  done
  grep -qF 'refuses them' <<<"$writes"
  # The reads it does use.
  for tool in status_read lease_read ledger_read directives_read; do
    grep -qF "\`$tool\`" <<<"$writes" || { echo "read tool not named: $tool"; return 1; }
  done
}

@test "it closes no slot issue; an owner-requested close of another item is an owner-driven close with a Resolution" {
  writes="$(section 'What this thread writes')"
  grep -qF 'You close no slot issue' <<<"$writes"
  grep -qF 'ARGUS_OWNER_CLOSE=1' <<<"$writes"
  grep -qF 'Resolution comment' <<<"$writes"
}

@test "it starts no slot workers and no research children: both belong in the ledger, which only the tick writes" {
  writes="$(section 'What this thread writes')"
  grep -qF 'You start no slot workers and no research children' <<<"$writes"
  grep -qF '`child_start`' <<<"$writes"
  grep -qF '`slot_start`' <<<"$writes"
  grep -qF '`mode:afk` issue' <<<"$writes"
}

@test "it keeps turns short and delegates work to background agents, widening no live-step approval (owner, 4 Dec 2026)" {
  rules="$(section 'Ground rules')"
  grep -qF 'Keep turns short; delegate the work' <<<"$rules"
  grep -qF 'Hand investigation' <<<"$rules"
  grep -qF '`delegate_task` in async mode' <<<"$rules"
  grep -qF 'Never sleep, poll or wait in the foreground' <<<"$rules"
  grep -qF 'widens no approval' <<<"$rules"
  grep -qF 'aquila/owner-chat-delegates-to-background-agents' <<<"$rules"
}

@test "every turn takes its thread id from t3_thread_configure, then calls owner_turn with it as caller_thread_id" {
  turns="$(section 'Owner turns')"
  grep -qF '`t3_thread_configure`' <<<"$turns"
  grep -qF 'with no `threadId`' <<<"$turns"
  grep -qF 'example_conf#1453' <<<"$turns"
  configure_line="$(grep -n '`t3_thread_configure`' <<<"$turns" | head -1 | cut -d: -f1)"
  turn_line="$(grep -n '^2\. \*\*`owner_turn`' <<<"$turns" | head -1 | cut -d: -f1)"
  [ -n "$configure_line" ] && [ -n "$turn_line" ] && [ "$configure_line" -lt "$turn_line" ]
  grep -F '`owner_turn`' <<<"$turns" | grep -qF '`caller_thread_id`'
  grep -qF '`stepping_away: true`' <<<"$turns"
}

@test "a refused owner_turn means no other loop-state call, and the fix is a registration from the tick thread" {
  turns="$(section 'Owner turns')"
  grep -qF 'Refused?' <<<"$turns"
  grep -qF 'Make no other loop-state call' <<<"$turns"
  grep -qF 'register the owner chat' <<<"$turns"
  grep -qF '`owner_thread_set`' <<<"$turns"
}

@test "a relay wakes the tick by the webhook helper, falling back to one [owner-relay] thread send, and never touches the URL" {
  wake="$(section 'Waking the tick')"
  grep -qF 'bash ~/.claude/hooks/tick-webhook-post.sh <owner/repo#N> owner-answered' <<<"$wake"
  grep -qF 'tick-webhook.url' <<<"$wake"
  grep -qF 'Exit 3' <<<"$wake"
  grep -qF '`t3_thread_send`' <<<"$wake"
  grep -qF '[owner-relay]' <<<"$wake"
  grep -qF '~/.argus/loop-wake/direction.thread' <<<"$wake"
  grep -qF 'Never `cat`, echo or quote the file' <<<"$wake"
  grep -qF 'run no `curl` of your own' <<<"$wake"
  [ -x "$REPO_ROOT/hooks/tick-webhook-post.sh" ]
}

@test "a directives change is made by the tick thread, relayed with the owner's words after an owner_turn, and the 30-minute presence gate stays" {
  wake="$(section 'Waking the tick')"
  grep -qF '**A directives change** is not yours' <<<"$wake"
  grep -qF '[owner-relay] directives:' <<<"$wake"
  grep -qF 'expected_version' <<<"$wake"
  grep -qF 'within the last 30 minutes' <<<"$wake"
  grep -qF '`directives_read`' <<<"$wake"
}

@test "the status block and the decision queue moved here whole: status line, relay, approved live step, owner-step script" {
  grep -qx '## Status block' "$OWNER"
  grep -qx '## Decision queue' "$OWNER"
  grep -qF 'one plain-text status line' <<<"$(section 'Status block')"
  if grep -qF 'html_render' "$OWNER"; then return 1; fi
  grep -qF '**Approved live step:**' "$OWNER"
  grep -qF '**Owner-step script.**' "$OWNER"
  grep -qF '**A promotion approval is not an Approved live step.**' "$OWNER"
  # The tick charter keeps neither section's text.
  ! grep -qx '## Status block' "$TICK" || return 1
  ! grep -qF 'one plain-text status line' "$TICK" || return 1
  ! grep -qF '**Approved live step:**' "$TICK" || return 1
}

@test "the relay leaves slot_unpark to the tick: label removed, tick un-parks on its next pass (step 13b)" {
  queue="$(section 'Decision queue')"
  relay="$(grep -F '**Relay:**' <<<"$queue")"
  grep -qF 'remove `needs:owner`' <<<"$relay"
  grep -qF 'You never call `slot_unpark`' <<<"$relay"
  grep -qF 'step 13b' <<<"$relay"
  grep -qF 'Waking the tick' <<<"$relay"
}

@test "the standing rules carry over: notation, AEDT, file suspected bugs, own the outcome, live changes need the owner's yes" {
  rules="$(section 'Ground rules')"
  grep -qF 'example_conf#1288' <<<"$rules"
  grep -qF 'markdown link' <<<"$rules"
  grep -qF 'AEDT' <<<"$rules"
  grep -qF 'File suspected bugs' <<<"$rules"
  grep -qF 'verify-claim.sh' <<<"$rules"
  grep -qF "explicit yes in this conversation" <<<"$rules"
  grep -qF 'Owner-confirmation rules apply to you unchanged' <<<"$rules"
}

# config#2584: the tick pushes only a new or replaced promotion card, and reports the rest to this chat.
@test "stepping away: the tick keeps verifying and filling slots, pushes only a promotion card summary and reports to this chat (#1570, #1572, config#2584)" {
  leaving="$(section 'Leaving')"
  grep -qF 'pushes only one summary for a new or replaced promotion card' <<<"$leaving"
  ! grep -qF 'only pushing thread' <<<"$leaving"
  grep -qF '`[tick-report]`' <<<"$leaving"
  ! grep -qF 'it notifies' <<<"$leaving"
}

@test "a [tick-report] message is a report, not an owner turn: render it, send one brrr-notify push, never call owner_turn (#1572, config#2495)" {
  rep="$(section 'Tick reports')"
  [ -n "$rep" ]
  grep -qF 'example_conf#1572' <<<"$rep"
  grep -qF 'starts with `[tick-report]`' <<<"$rep"
  grep -qF 'not an owner turn' <<<"$rep"
  grep -qF 'not a tick prompt' <<<"$rep"
  grep -qF 'Do not call `owner_turn`' <<<"$rep"
  grep -qF 'present' <<<"$rep"
  grep -qF 'one `brrr-notify`' <<<"$rep"
  grep -qF 'envs/wsl2/bin/brrr-notify' <<<"$rep"
  grep -qF -- '--open-thread' <<<"$rep"
  grep -qF 'do not push again for a card the tick already pushed' <<<"$rep"
  grep -qF 'config#2584' <<<"$rep"
  grep -qF 'markdown link' <<<"$rep"
  ! grep -qF 'PushNotification' <<<"$rep"
  ! grep -qF 'select:PushNotification' <<<"$rep"
  ! grep -qF 'not sent' <<<"$rep"
  # The Owner turns section says it too, so step 1 and 2 are not run for a report.
  grep -qF '[tick-report]' <<<"$(section 'Owner turns')"
}

# example_conf#1576: owner refinements to #1572, 21 Nov 2026 15:19 and 15:22 AEDT.
@test "a [tick-report] item is acted on by this chat when it is GitHub-only or a gate tripped by an owner-approved action, and raised otherwise (#1576)" {
  rep="$(section 'Tick reports')"
  grep -qF 'example_conf#1576' <<<"$rep"
  ! grep -qF 'Act on nothing' <<<"$rep"
  grep -qF 'recommended action' <<<"$rep"
  grep -qF 'GitHub-only' <<<"$rep"
  grep -qF 'approve' <<<"$rep"
  grep -qF 'AskUserQuestion' <<<"$rep"
  grep -qF 'live change' <<<"$rep"
  grep -qF 'deploy' <<<"$rep"
  grep -qF 'unknown or unexpected cause' <<<"$rep"
  grep -qF 'the three checks' <<<"$rep"
  grep -qF 'owner-approved action' <<<"$rep"
  grep -qF 'no `needs:owner`' <<<"$rep"
  grep -qF 'trunk-health' <<<"$rep"
}

@test "the owner chat compacts itself by a queued /compact at 250k instead of rotating (owner, 23 Nov 2026)" {
  rules="$(section 'Ground rules')"
  grep -qF "**Compact, don't rotate**" <<<"$rules"
  grep -qF '250k or more' <<<"$rules"
  grep -qF 'exactly `/compact` with `t3_thread_send`, `mode: "queue"`' <<<"$rules"
  grep -qF 'chat-snapshot-<thread id>.md' <<<"$rules"
  ! grep -qF 'rotate this chat' "$OWNER"
  ! grep -qF 'You cannot run `/compact` yourself' "$OWNER"
}

@test "relays go by webhook --relay with the text queued, and a thread send only on exit 3 or 4 (example_conf#1682)" {
  wake="$(section 'Waking the tick')"
  grep -qF 'tick-webhook-post.sh --relay' <<<"$wake"
  grep -qF 'owner-relay.queue' <<<"$wake"
  grep -qF '`owner_relays`' <<<"$wake"
  grep -qF 'fresh session' <<<"$wake"
  grep -qF 'send mode: steer' <<<"$wake"
  grep -qF 'send mode: queue' <<<"$wake"
  grep -qF '`steer` when the tick thread has an active run' <<<"$wake"
  grep -qF '`queue` when it is idle or its state cannot be read' <<<"$wake"
  grep -qF -- '--steer-sent' <<<"$wake"
}

@test "the directives relay names the patch ops it expects, and a one-key change is a patch (example_conf#1676)" {
  wake="$(section 'Waking the tick')"
  relay="$(grep -F '**A directives change**' <<<"$wake")"
  for anchor in 'patch:' '`set`' '`unset`' '`add`' '`remove`' '`record`'; do
    grep -qF -- "$anchor" <<<"$relay" || { echo "relay rule lacks: $anchor"; return 1; }
  done
  if grep -qF 'keys: <the change>' <<<"$relay"; then return 1; fi
}

@test "a mechanical prerequisite of owner-approved live work runs without a second yes, under the three checks (example_conf#1685)" {
  rules="$(section 'Ground rules')"
  tick="$(section 'Tick reports')"
  for text in "$rules" "$tick"; do
    grep -qF 'owner decision, 25 Nov 2026 ~05:50 AEDT' <<<"$text" || { echo "owner quote missing"; return 1; }
    grep -qF '25 Nov 2026 ~05:50 AEDT' <<<"$text" || { echo "owner quote time missing"; return 1; }
    grep -qF 'prerequisite' <<<"$text" || { echo "prerequisite rule missing"; return 1; }
  done
  # The limits: a new or different live change still goes to the owner.
  grep -qF 'another service, a secret, a different repo or scope' <<<"$rules"
  # Posted on the issue, the owner told afterwards.
  grep -qF 'tell the owner afterwards' <<<"$tick"
}

@test "held CI-only repos are shown as one summary line, not one card per repo (example_conf#1554)" {
  status_sec="$(section 'Status block')"
  grep -qF 'Held CI-only repos' <<<"$status_sec"
  grep -qF 'one summary line' <<<"$status_sec"
  grep -qF 'not one card per repo' <<<"$status_sec"
}

@test "standing orders are written as standing_orders entries in directives instead of charter pushes (example_conf#1623)" {
  rules="$(section 'Ground rules')"
  line="$(grep -F '**Standing orders are written down**' <<<"$rules")"
  grep -qF '`standing_orders` entry' <<<"$line"
  grep -qF 'instead of a charter push' <<<"$line"
  ! grep -qF 'by trunk push' <<<"$line"
}

@test "the owner chat reads the narrow path first: project lookup, loop-state fields, a thread tail (config#2492)" {
  grep -qF 'Filtered reads first' "$OWNER"
  grep -qF 'scripts/t3-project-lookup.sh' "$OWNER"
  grep -qF 'scripts/loop-state-fields.py' "$OWNER"
  grep -qF 'maxCharsPerItem' "$OWNER"
  [ -x "$REPO_ROOT/scripts/t3-project-lookup.sh" ]
  [ -x "$REPO_ROOT/scripts/loop-state-fields.py" ]
}
