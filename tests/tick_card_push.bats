#!/usr/bin/env bats
#
# hooks/tick-card-push.py (config#2584): the tick pushes the owner's phone itself for a new or
# replaced promotion card, one summary per tick pass, through brrr-notify with --open-thread
# set to the owner chat, never critical and never during owner_quiet_hours.

load test_helper.bash

setup() {
  REPO_ROOT="$(repo_root)"
  HELPER="$REPO_ROOT/hooks/tick-card-push.py"
  setup_fake_home
  STUB="$(mktemp -d)"
  STATE="$STUB/state"
  mkdir -p "$STATE"
  printf 'owner-chat-thread\n' > "$STATE/owner.thread"
  export TICK_CARD_PUSH_NOTIFY="$STUB/brrr-notify"
  cat > "$TICK_CARD_PUSH_NOTIFY" <<'EOF'
#!/usr/bin/env bash
{
  printf '%s\n' "---"
  printf '%s\n' "$@"
} >> "$STUB/notify.log"
exit 0
EOF
  chmod +x "$TICK_CARD_PUSH_NOTIFY"
  export STUB
  DIRECTIVES="$STUB/directives.json"
  printf '{"directives":{"version":1,"record":{"owner_quiet_hours":"22:00-05:00"}}}\n' > "$DIRECTIVES"
  CARD_A='{"repo":"acme-org/config","sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","short_sha":"aaaaaaa","raised_at":"2026-12-21T01:00:00Z","issue":"config/2584","note":"PR 1","card":"https://hub.example/p/1","card_kind":"new"}'
  CARD_B='{"repo":"acme-org/argus","sha":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","short_sha":"bbbbbbb","raised_at":"2026-12-21T01:05:00Z","issue":"argus/9","note":"PR 2","card":"https://hub.example/p/2","card_kind":"replacement"}'
  export REPO_ROOT HELPER STATE DIRECTIVES CARD_A CARD_B
}

teardown() {
  teardown_fake_home
  rm -rf "$STUB"
}

run_push() {
  local cards="$1"
  shift
  printf '%s\n' "$cards" | "$HELPER" --state-dir "$STATE" --directives "$DIRECTIVES" "$@"
}

@test "present hours: a new card calls brrr-notify once with --open-thread set to the owner chat" {
  run_push "[$CARD_A]" --now 2026-12-21T02:00:00Z
  [ "$(grep -c '^---$' "$STUB/notify.log")" -eq 1 ]
  args="$(cat "$STUB/notify.log")"
  [[ "$args" == *"--open-thread"* ]]
  grep -qx 'owner-chat-thread' <<<"$args"
  [[ "$args" == *"acme-org/config aaaaaaa"* ]]
  [[ "$args" != *"critical"* ]]
}

@test "two cards in one tick give one push, with both cards in the summary" {
  run_push "[$CARD_A,$CARD_B]" --now 2026-12-21T02:00:00Z
  [ "$(grep -c '^---$' "$STUB/notify.log")" -eq 1 ]
  args="$(cat "$STUB/notify.log")"
  [[ "$args" == *"acme-org/config aaaaaaa"* ]]
  [[ "$args" == *"acme-org/argus bbbbbbb"* ]]
  grep -qx -- '--level' <<<"$args"
  grep -qx 'active' <<<"$args"
  [[ "$args" != *"critical"* ]]
}

@test "a card already pushed is not pushed again on the next pass" {
  run_push "[$CARD_A]" --now 2026-12-21T02:00:00Z
  run_push "[$CARD_A]" --now 2026-12-21T02:10:00Z
  [ "$(grep -c '^---$' "$STUB/notify.log")" -eq 1 ]
}

@test "standing and replacement checks: a standing card sends no push, a replaced card does" {
  local standing='{"repo":"acme-org/config","sha":"cccccccccccccccccccccccccccccccccccccccc","short_sha":"ccccccc","raised_at":"2026-12-21T01:00:00Z","card_kind":"standing"}'
  run_push "[$standing]" --now 2026-12-21T02:00:00Z
  [ ! -e "$STUB/notify.log" ]
  run_push "[$CARD_B]" --now 2026-12-21T02:00:00Z
  [ "$(grep -c '^---$' "$STUB/notify.log")" -eq 1 ]
  args="$(cat "$STUB/notify.log")"
  [[ "$args" == *"acme-org/argus bbbbbbb"* ]]
}

@test "a live standing order holding promotion card pushes suppresses the push, and lifting it restores the push" {
  local hold="$STUB/directives-hold.json"
  printf '%s\n' '{"directives":{"version":388,"record":{"owner_quiet_hours":"22:00-05:00","standing_orders":[{"order":"Hold promotion approvals. Keep raising and replacing flags as usual, but send no push and no [tick-report] item for a card unless it is critical for security. While this stands it overrides the push-per-card order. Ends when the owner says so.","owner_quote":"example quote","at":"2026-12-24T08:30:00+11:00"}]}}}' > "$hold"
  printf '%s\n' "[$CARD_A]" | "$HELPER" --state-dir "$STATE" --directives "$hold" --now 2026-12-24T00:00:00Z
  [ ! -e "$STUB/notify.log" ]
  run_push "[$CARD_A]" --now 2026-12-24T01:00:00Z
  [ "$(grep -c '^---$' "$STUB/notify.log")" -eq 1 ]
}

@test "an unrelated standing order does not suppress a card push" {
  local other="$STUB/directives-other.json"
  printf '%s\n' '{"directives":{"version":388,"record":{"owner_quiet_hours":"22:00-05:00","standing_orders":[{"order":"Keep Haiku on docs.","owner_quote":"haiku","at":"2026-12-24T08:30:00+11:00"}]}}}' > "$other"
  printf '%s\n' "[$CARD_A]" | "$HELPER" --state-dir "$STATE" --directives "$other" --now 2026-12-24T00:00:00Z
  [ "$(grep -c '^---$' "$STUB/notify.log")" -eq 1 ]
}

@test "an expired standing order holding card pushes does not suppress the push" {
  local expired="$STUB/directives-expired.json"
  printf '%s\n' '{"directives":{"version":388,"record":{"owner_quiet_hours":"22:00-05:00","standing_orders":[{"order":"Send no push for a card until this expires.","owner_quote":"example quote","at":"2026-12-23T08:30:00+11:00","until":"2026-12-24T00:00:00Z"}]}}}' > "$expired"
  printf '%s\n' "[$CARD_A]" | "$HELPER" --state-dir "$STATE" --directives "$expired" --now 2026-12-24T00:00:00Z
  [ "$(grep -c '^---$' "$STUB/notify.log")" -eq 1 ]
}

@test "quiet hours give no card push, and it is not pushed later" {
  run_push "[$CARD_A]" --now 2026-12-20T14:00:00Z
  [ ! -e "$STUB/notify.log" ]
  run_push "[$CARD_A]" --now 2026-12-21T02:00:00Z
  [ ! -e "$STUB/notify.log" ]
}

@test "with no registered owner chat nothing is pushed" {
  rm -f "$STATE/owner.thread"
  run_push "[$CARD_A]" --now 2026-12-21T02:00:00Z
  [ ! -e "$STUB/notify.log" ]
}

@test "the helper is wired into tick-prep's real entrypoint (config#2584)" {
  grep -qF 'tick-card-push.py' "$REPO_ROOT/hooks/tick-prep.py"
  grep -qF 'TICK_PREP_CARD_PUSH' "$REPO_ROOT/hooks/tick-prep.py"
}
