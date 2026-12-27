#!/usr/bin/env bats
#
# hooks/loop-wake.sh wakes the tick by POSTing its T3 webhook when ~/.argus/loop-wake/tick-webhook.url
# exists (example_conf#1537, decided in example_conf#1426): each webhook run is a fresh session, so
# the tick prompt send and the /compact send both go. With no file it behaves as it always did.
# The URL is the webhook's only auth: it is read inside the call and never printed or logged.
# The stubs and helpers are in loop_wake_helper.bash.

load loop_wake_helper.bash

HOOK_URL='https://hook.test/webhooks/SECRET-webhook-token-0123456789'

hook_file() { echo "$HOME/.argus/loop-wake/tick-webhook.url"; }

with_hook() { (umask 077 && printf '%s\n' "$HOOK_URL" >"$(hook_file)"); }

wake_afk() { answer '{"wake": true, "reason": "free_slot", "recorded": false}'; }

# Nothing the run wrote or printed carries the URL or its token (the URL file itself aside).
assert_url_unseen() {
  ! grep -rqF --exclude=tick-webhook.url 'SECRET-webhook-token' "$STUB/out" "$HOME/.argus/loop-wake" "$STUB/notify.log" "$STUB/hook.argv" 2>/dev/null
}

@test "webhook: with no URL file a wake sends the tick prompt as before and makes no webhook call" {
  wake_afk
  run_wake
  [ "$(cat "$STUB/t3.log")" = "thread send thread-direction-hstb $DIRECTION_PROMPT" ]
  [ ! -e "$STUB/hook.calls" ]
}

@test "webhook: with no URL file a context over the threshold still sends /compact" {
  context 300000
  run_wake
  grep -qxF 'thread send thread-direction-hstb /compact' "$STUB/t3.log"
}

@test "webhook: a blank URL file counts as missing" {
  printf '\n' >"$(hook_file)"
  wake_afk
  run_wake
  [ "$(cat "$STUB/t3.log")" = "thread send thread-direction-hstb $DIRECTION_PROMPT" ]
  [ ! -e "$STUB/hook.calls" ]
}

@test "webhook: a wake POSTs the URL from the file with the reason in a JSON body and sends no tick prompt" {
  with_hook
  wake_afk
  run_wake
  [ "$(cat "$STUB/hook.urls")" = "$HOOK_URL" ]
  [ "$(grep -c . "$STUB/hook.calls")" -eq 1 ]
  python3 - "$STUB/hook.body.json" <<'PY'
import json, sys
body = json.load(open(sys.argv[1]))
assert "free_slot" in body["reason"], body
assert body["host"] == "hstb", body
assert body["source"] == "loop-wake", body
PY
  [ ! -e "$STUB/t3.log" ]
}

@test "webhook: the run logs only 'webhook posted http=<code>', records the tick and never shows the URL" {
  with_hook
  wake_afk
  run_wake
  grep -qF 'webhook posted http=202' "$STUB/out"
  [ "$(cat "$HOME/.argus/loop-wake/direction.tick")" -gt 1700000000 ]
  grep -q 'tick sent webhook' "$HOME/.argus/loop-wake/events.log"
  assert_url_unseen
  [ "$(grep -c -- '-K ' "$STUB/hook.argv")" -eq 1 ]
  ! grep -q 'https://' "$STUB/hook.argv"
}

@test "webhook: a tick-prep wake that loop-state answered quiet is POSTed with the prep reason" {
  with_hook
  prep_stub
  work_order true '["wave_check"]'
  run_wake
  [ "$(grep -c . "$STUB/hook.calls")" -eq 1 ]
  grep -q 'wave_check' "$STUB/hook.body.json"
  [ ! -e "$STUB/t3.log" ]
}

@test "webhook: a quiet answer posts nothing" {
  with_hook
  run_wake
  [ ! -e "$STUB/hook.calls" ]
  [ ! -e "$STUB/t3.log" ]
}

@test "webhook: a context over the compaction threshold sends no /compact and writes no compact record" {
  with_hook
  context 300000
  wake_afk
  run_wake
  [ ! -e "$STUB/t3.log" ]
  [ ! -e "$(compact_state)" ]
  [ "$(grep -c . "$STUB/hook.calls")" -eq 1 ]
}

@test "webhook: a quiet run over the threshold sends no /compact either" {
  with_hook
  context 300000
  run_wake
  [ ! -e "$STUB/t3.log" ]
}

@test "webhook: a non-2xx answer fails the run, pushes once and leaves no tick record or URL in the report" {
  with_hook
  wake_afk
  echo 500 > "$STUB/hook_code"
  run run_wake
  [ "$status" -eq 1 ]
  grep -q 'webhook' "$STUB/notify.log"
  grep -q 'http=500' "$STUB/notify.log"
  [ "$(grep -c . "$STUB/notify.log")" -eq 1 ]
  [ ! -e "$HOME/.argus/loop-wake/direction.tick" ]
  [ ! -e "$STUB/t3.log" ]
  assert_url_unseen
}

@test "webhook: a webhook that cannot be reached fails the run the same way" {
  with_hook
  wake_afk
  touch "$STUB/hook_curl_fails"
  run run_wake
  [ "$status" -eq 1 ]
  grep -q 'webhook' "$STUB/notify.log"
  [ ! -e "$HOME/.argus/loop-wake/direction.tick" ]
  assert_url_unseen
}

@test "webhook: a tick this script posted that is still pending on a busy thread is not posted again" {
  with_hook
  wake_afk
  run_wake
  [ "$(grep -c . "$STUB/hook.calls")" -eq 1 ]
  busy_thread
  run_wake
  [ "$(grep -c . "$STUB/hook.calls")" -eq 1 ]
  grep -q 'tick skipped: one queued' "$STUB/out"
}

@test "webhook: --dry-run posts nothing and names the webhook without printing the URL" {
  with_hook
  wake_afk
  run "$SCRIPT" direction --dry-run
  [ "$status" -eq 0 ]
  [ ! -e "$STUB/hook.calls" ]
  [[ "$output" == *"tick webhook"* ]]
  [[ "$output" != *SECRET-webhook-token* ]]
}
