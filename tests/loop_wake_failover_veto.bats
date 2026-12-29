#!/usr/bin/env bats
#
# hooks/loop-wake.sh on homelab does not start a failover while the primary answers
# (example_conf#1640). WSL2 booted at 09:27 AEDT on 23 Nov 2026 and its tick ran at 09:30-09:36;
# homelab sent its `failover` wake at 09:32 because liveness counts missed ticks and the last one
# was old. loop-state decides on the old tick time; this run adds the check that the primary is
# gone now: `tailscale ping` on the primary's tailnet name (the private value
# ARGUS_CONFIG_TAILNET_HOST_WSL2). A pong turns the failover answer into a quiet primary_alive one
# (in the saved role file too, so a tick woken for another reason does not read `failover`).
# The veto holds for LOOP_WAKE_FAILOVER_VETO_MAX (2 h) at most, so a primary that answers the
# network but runs no ticks is still failed over from. A name that is not set or a tailscale that
# cannot be run does not block a failover.

load loop_wake_helper.bash

eval "$(declare -f setup | sed '1s/^setup/helper_setup/')"

setup() {
  helper_setup
  export LOOP_WAKE_HOST=homelab
  unset ARGUS_CONFIG_TAILNET_HOST_WSL2
  mkdir -p "$HOME/.argus/private"
  printf 'primary.tailnet.test\n' > "$HOME/.argus/private/ARGUS_CONFIG_TAILNET_HOST_WSL2"
  PONG_RC=0
  ping_stub 0
  answer '{"wake": true, "reason": "failover", "recorded": false}'
}

# ping_stub RC: a tailscale whose `ping` exits RC and logs its arguments.
ping_stub() {
  cat > "$STUB/tailscale" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$STUB/tailscale.log"
exit $1
EOF
  chmod +x "$STUB/tailscale"
}

sends() {
  [ -f "$STUB/t3.log" ] || { echo 0; return 0; }
  grep -c '^thread send' "$STUB/t3.log" || true
}

@test "veto: a failover answer while the primary answers a ping sends no tick" {
  run_wake
  [ "$(sends)" -eq 0 ]
  [ ! -f "$STUB/open-thread.log" ]
  grep -q '^ping .*primary.tailnet.test' "$STUB/tailscale.log"
  grep -q 'failover vetoed' "$STUB/out"
  grep -q 'failover vetoed' "$HOME/.argus/loop-wake/events.log"
}

@test "veto: the saved role files carry a quiet primary_alive answer, never failover" {
  run_wake
  for role in direction afk; do
    python3 - "$HOME/.argus/loop-wake/$role.json" <<'PY'
import json, sys
answer = json.load(open(sys.argv[1]))["answer"]
assert answer["wake"] is False, answer
assert answer["reason"] == "primary_alive", answer
assert answer["vetoed_failover"] is True, answer
PY
  done
}

@test "veto: a veto is a non-holder run, so no compact goes out either" {
  run_wake
  ! grep -q '/compact' "$STUB/t3.log" 2>/dev/null
}

@test "grace: a failed ping inside the grace holds the failover and sends no tick" {
  ping_stub 1
  run_wake
  [ "$(sends)" -eq 0 ]
  grep -q '^ping ' "$STUB/tailscale.log"
  grep -q 'failover held' "$STUB/out"
  grep -q 'failover held' "$HOME/.argus/loop-wake/events.log"
  [ -f "$HOME/.argus/loop-wake/failover-unreachable.since" ]
}

@test "grace: the held answer is saved as a quiet non-holder answer, never failover" {
  ping_stub 1
  run_wake
  for role in direction afk; do
    python3 - "$HOME/.argus/loop-wake/$role.json" <<'PY'
import json, sys
answer = json.load(open(sys.argv[1]))["answer"]
assert answer["wake"] is False, answer
assert answer["reason"] == "failover_unconfirmed", answer
PY
  done
  ! grep -q '/compact' "$STUB/t3.log" 2>/dev/null
}

@test "grace: a failed ping past the grace lets the failover stand" {
  ping_stub 1
  run_wake
  since="$HOME/.argus/loop-wake/failover-unreachable.since"
  echo $(( $(date +%s) - 1300 )) > "$since"
  rm -f "$HOME/.argus/loop-wake/direction.tick"
  run_wake
  [ "$(sends)" -eq 1 ]
  ! grep -q 'failover vetoed' "$STUB/out"
}

@test "grace: a ping that answers during the grace vetoes and clears the unreachable record" {
  ping_stub 1
  run_wake
  [ -f "$HOME/.argus/loop-wake/failover-unreachable.since" ]
  ping_stub 0
  rm -f "$HOME/.argus/loop-wake/direction.tick"
  run_wake
  [ "$(sends)" -eq 0 ]
  grep -q 'failover vetoed' "$STUB/out"
  [ ! -f "$HOME/.argus/loop-wake/failover-unreachable.since" ]
}

@test "grace: a run with no failover answer clears the unreachable record" {
  ping_stub 1
  run_wake
  [ -f "$HOME/.argus/loop-wake/failover-unreachable.since" ]
  answer '{"wake": false, "reason": "primary_alive", "recorded": true}'
  run_wake
  [ ! -f "$HOME/.argus/loop-wake/failover-unreachable.since" ]
}

@test "grace: LOOP_WAKE_FAILOVER_GRACE=0 fails over at once, as before" {
  ping_stub 1
  LOOP_WAKE_FAILOVER_GRACE=0 run_wake
  [ "$(sends)" -eq 1 ]
  ! grep -q 'failover held' "$STUB/out"
}

@test "veto: no primary name set fails open and says so" {
  rm -f "$HOME/.argus/private/ARGUS_CONFIG_TAILNET_HOST_WSL2"
  run_wake
  [ "$(sends)" -eq 1 ]
  [ ! -f "$STUB/tailscale.log" ]
  grep -q 'ARGUS_CONFIG_TAILNET_HOST_WSL2' "$STUB/out"
}

@test "veto: the name may come from the environment" {
  rm -f "$HOME/.argus/private/ARGUS_CONFIG_TAILNET_HOST_WSL2"
  ARGUS_CONFIG_TAILNET_HOST_WSL2=from-env.tailnet.test run_wake
  [ "$(sends)" -eq 0 ]
  grep -q 'from-env.tailnet.test' "$STUB/tailscale.log"
}

@test "veto: no tailscale on this host fails open" {
  rm -f "$STUB/tailscale"
  LOOP_WAKE_TAILSCALE_BIN="$STUB/absent" run_wake
  [ "$(sends)" -eq 1 ]
}

@test "veto: the first veto is recorded, and a later run past the cap fails over" {
  run_wake
  since="$HOME/.argus/loop-wake/failover-veto.since"
  [ -f "$since" ]
  echo $(( $(date +%s) - 7300 )) > "$since"
  rm -f "$HOME/.argus/loop-wake/direction.tick"
  run_wake
  [ "$(sends)" -eq 1 ]
  grep -q 'failover veto expired' "$STUB/out"
}

@test "veto: within the cap a second run is vetoed again and keeps the first time" {
  run_wake
  since="$HOME/.argus/loop-wake/failover-veto.since"
  first="$(cat "$since")"
  run_wake
  [ "$(sends)" -eq 0 ]
  [ "$(cat "$since")" = "$first" ]
}

@test "veto: a run with no failover answer clears the record" {
  run_wake
  [ -f "$HOME/.argus/loop-wake/failover-veto.since" ]
  answer '{"wake": false, "reason": "primary_alive", "recorded": true}'
  run_wake
  [ ! -f "$HOME/.argus/loop-wake/failover-veto.since" ]
}

@test "veto: a drain wake is not a failover and is never pinged" {
  answer '{"wake": true, "reason": "drain", "recorded": false}'
  run_wake
  [ "$(sends)" -eq 1 ]
  [ ! -f "$STUB/tailscale.log" ]
}

@test "veto: on WSL2 nothing is pinged" {
  export LOOP_WAKE_HOST=wsl2
  run_wake
  [ ! -f "$STUB/tailscale.log" ]
  [ "$(sends)" -eq 1 ]
}

@test "veto: a dry run pings nothing and writes no record" {
  "$SCRIPT" direction --dry-run > "$STUB/out" 2>&1
  [ ! -f "$STUB/tailscale.log" ]
  [ ! -f "$HOME/.argus/loop-wake/failover-veto.since" ]
}

# ── No-failover order and WSL2 tick stalled alert (config#2179) ──────────────

bar_failover_directives() {
  directives $'version: 208\nmax_slots: 2\nhost_caps:\n  wsl2: 2\n  homelab: 0\nordering:\n  - "WSL2 is the only orchestration env. Only the WSL2 tick holds the direction and afk leases. The homelab standby never calls lease_failover."'
}

@test "no-failover: with homelab barred, unreachable primary past grace wakes no homelab tick and sends no stall alert" {
  bar_failover_directives
  ping_stub 1
  printf 'homelab-owner-chat-123\n' > "$HOME/.argus/loop-wake/owner.thread"
  LOOP_WAKE_FAILOVER_GRACE=0 run_wake
  [ "$(sends)" -eq 0 ]
  [ ! -f "$STUB/open-thread.log" ]
  [ ! -f "$HOME/.argus/loop-wake/primary-stalled.alerted" ]
  grep -q 'failover barred' "$STUB/out"
  grep -q 'failover barred' "$HOME/.argus/loop-wake/events.log"
  for role in direction afk; do
    python3 - "$HOME/.argus/loop-wake/$role.json" <<'PY'
import json, sys
answer = json.load(open(sys.argv[1]))["answer"]
assert answer["wake"] is False, answer
assert answer["reason"] == "failover_barred", answer
assert answer["failover_barred"] is True, answer
PY
  done
}

@test "no-failover: with homelab barred, missing primary tailnet name still bars failover" {
  bar_failover_directives
  rm -f "$HOME/.argus/private/ARGUS_CONFIG_TAILNET_HOST_WSL2"
  run_wake
  [ "$(sends)" -eq 0 ]
  grep -q 'failover barred' "$STUB/out"
}

@test "no-failover: when directives cannot be read from loop-state, homelab fails closed and wakes nothing" {
  touch "$STUB/curl_fails_mcp"
  printf 'https://hook.test/secret\n' > "$HOME/.argus/loop-wake/tick-webhook.url"
  run run_wake
  [ "$status" -ne 0 ]
  [ "$(sends)" -eq 0 ]
  [ ! -f "$STUB/hook.calls" ]
}

@test "no-failover: when the directives bar check errors, homelab fails closed and wakes nothing" {
  ping_stub 1
  # Push a deploy copy whose directives_effective.py lacks homelab_failover_barred so sync-deploy-copy succeeds
  # and the bar check raises while version/fields still read.
  python3 - "$HOME/deploy/hooks/directives_effective.py" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(p.read_text().replace("def homelab_failover_barred(", "def _broken_homelab_failover_barred("))
PY
  git -C "$HOME/deploy" -c user.email=t@t -c user.name=t commit -q -am "break failover bar helper"
  git -C "$HOME/deploy" push -q origin HEAD:refs/heads/deploy
  LOOP_WAKE_FAILOVER_GRACE=0 run_wake
  [ "$(sends)" -eq 0 ]
  grep -q 'failover barred (fail closed)' "$STUB/out"
}

@test "no-failover: when veto expires with homelab barred, alerts owner chat that WSL2 tick is stalled and wakes no homelab tick" {
  bar_failover_directives
  printf 'homelab-owner-chat-123\n' > "$HOME/.argus/loop-wake/owner.thread"
  printf 'https://hook.test/secret\n' > "$HOME/.argus/loop-wake/tick-webhook.url"
  run_wake
  [ ! -f "$STUB/hook.calls" ]
  [ "$(sends)" -eq 0 ]
  since="$HOME/.argus/loop-wake/failover-veto.since"
  [ -f "$since" ]
  echo $(( $(date +%s) - 7300 )) > "$since"
  run_wake
  [ ! -f "$STUB/hook.calls" ]
  [ ! -f "$STUB/open-thread.log" ]
  [ "$(grep -c '^thread send homelab-owner-chat-123 ' "$STUB/t3.log")" -eq 1 ]
  ! grep -q '^thread send thread-direction-wsl2 ' "$STUB/t3.log"
  grep -q '\[tick-report\]' "$STUB/t3.log"
  grep -q 'CRITICAL:' "$STUB/t3.log"
  grep -qi 'WSL2 tick.*stalled' "$STUB/t3.log"
  [ -f "$HOME/.argus/loop-wake/primary-stalled.alerted" ]
  grep -q 'primary stalled alert sent' "$HOME/.argus/loop-wake/events.log"
  [ ! -f "$STUB/notify.log" ]
}

@test "no-failover: stalled alert reads owner_threads.homelab from lease_read ahead of stale owner.thread" {
  bar_failover_directives
  printf 'stale-owner-chat\n' > "$HOME/.argus/loop-wake/owner.thread"
  cat > "$STUB/curl" <<EOF
#!/usr/bin/env bash
case "\$*" in */mcp\ *|*/mcp)
  if [[ "\$*" == *lease_read* ]]; then
    python3 -c 'import json; print(json.dumps({"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":json.dumps({"leases":{},"owner_threads":{"wsl2":"wsl2-chat","homelab":"lease-homelab-chat"}})}]}}))'
  else
    python3 -c 'import json,sys; print(json.dumps({"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":open(sys.argv[1]).read()}]}}))' "$STUB/directives.json"
  fi
  printf '\n200'
  exit 0 ;;
esac
out="" prev=""
for a in "\$@"; do
  [ "\$prev" = "-o" ] && out="\$a"
  prev="\$a"
done
cp "$STUB/answer.json" "\$out"
echo 200
EOF
  chmod +x "$STUB/curl"
  run_wake
  echo $(( $(date +%s) - 7300 )) > "$HOME/.argus/loop-wake/failover-veto.since"
  run_wake
  [ "$(grep -c '^thread send lease-homelab-chat ' "$STUB/t3.log")" -eq 1 ]
  ! grep -q 'stale-owner-chat' "$STUB/t3.log"
}

@test "no-failover: stalled alert fires once per incident and clears when WSL2 ticks again" {
  bar_failover_directives
  printf 'homelab-owner-chat-123\n' > "$HOME/.argus/loop-wake/owner.thread"
  run_wake
  echo $(( $(date +%s) - 7300 )) > "$HOME/.argus/loop-wake/failover-veto.since"
  run_wake
  [ "$(grep -c '^thread send homelab-owner-chat-123 ' "$STUB/t3.log")" -eq 1 ]
  # Second poll in the same stall does not re-send.
  run_wake
  [ "$(grep -c '^thread send homelab-owner-chat-123 ' "$STUB/t3.log")" -eq 1 ]
  # WSL2 ticks again: marker clears and events.log records it.
  answer '{"wake": false, "reason": "primary_alive", "recorded": true}'
  run_wake
  [ ! -f "$HOME/.argus/loop-wake/primary-stalled.alerted" ]
  grep -q 'primary stalled alert cleared' "$HOME/.argus/loop-wake/events.log"
}

@test "no-failover: stalled alert falls back to brrr-notify when no owner chat is registered" {
  bar_failover_directives
  rm -f "$HOME/.argus/loop-wake/owner.thread"
  unset LOOP_WAKE_NOTIFY_CMD
  cat > "$STUB/brrr-notify" <<BR
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$STUB/brrr.log"
BR
  chmod +x "$STUB/brrr-notify"
  run_wake
  echo $(( $(date +%s) - 7300 )) > "$HOME/.argus/loop-wake/failover-veto.since"
  run_wake
  [ "$(sends)" -eq 0 ]
  [ "$(grep -c 'WSL2 tick stalled' "$STUB/brrr.log")" -eq 1 ]
  grep -q -- '--level active' "$STUB/brrr.log"
  [ -f "$HOME/.argus/loop-wake/primary-stalled.alerted" ]
}

@test "no-failover: stalled alert falls back to notify cmd when sending to owner chat fails" {
  bar_failover_directives
  printf 'homelab-owner-chat-123\n' > "$HOME/.argus/loop-wake/owner.thread"
  touch "$STUB/t3_fails"
  run_wake
  echo $(( $(date +%s) - 7300 )) > "$HOME/.argus/loop-wake/failover-veto.since"
  run_wake
  [ "$(grep -c 'WSL2 tick appears stalled' "$STUB/notify.log")" -eq 1 ]
  [ -f "$HOME/.argus/loop-wake/primary-stalled.alerted" ]
}

@test "no-failover: a live allow_lease_failover override lifts the bar and lets failover stand" {
  directives $'version: 209\nmax_slots: 2\nhost_caps:\n  wsl2: 2\n  homelab: 0\nordering:\n  - "WSL2 is the only orchestration env. The homelab standby never calls lease_failover."\noverrides:\n  - {key: allow_lease_failover, value: true, until: "2099-01-01T00:00:00+11:00", reason: "Owner temp failover"}'
  run_wake
  echo $(( $(date +%s) - 7300 )) > "$HOME/.argus/loop-wake/failover-veto.since"
  rm -f "$HOME/.argus/loop-wake/direction.tick"
  run_wake
  [ "$(sends)" -eq 1 ]
  grep -q 'failover veto expired' "$STUB/out"
  ! grep -q 'failover barred' "$STUB/out"
}

@test "no-failover: primary going offline after an earlier veto does not fire a stalled-while-pinging alert" {
  bar_failover_directives
  printf 'homelab-owner-chat-123\n' > "$HOME/.argus/loop-wake/owner.thread"
  run_wake
  echo $(( $(date +%s) - 7300 )) > "$HOME/.argus/loop-wake/failover-veto.since"
  ping_stub 1
  run_wake
  [ "$(sends)" -eq 0 ]
  [ ! -f "$HOME/.argus/loop-wake/primary-stalled.alerted" ]
  [ ! -f "$HOME/.argus/loop-wake/failover-veto.since" ]
}
