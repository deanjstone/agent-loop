#!/usr/bin/env bash
# The state file of `/aquila-handover give` (example_conf#1638). A give cut off by a shutdown
# used to resume after the boot and act on stale intent: on 23 Nov 2026 the tick started a new run
# at 09:30, after WSL2 booted at 09:27, that was about to free and snooze a slot the owner no
# longer wanted stopped. The give now records when it was meant to end and the boot it ran in, so
# the first tick after a boot can tell a dead give from a live one.
#
#   handover-state.sh record --until <time>   start a give: write the state file
#   handover-state.sh mark <step>...          note steps the give has finished
#   handover-state.sh check                   print the verdict as one JSON object
#   handover-state.sh clear                   remove the state file
#
# Steps: push report comment note (safe: they only save or tell) and stop free snooze_workers
# settle snooze_self (stopping: they change what runs).
#
# check prints {state: none|active|abandoned, reason, until, boot_id, current_boot_id, done[],
# skip[], finish[]}. A give is abandoned when its boot id differs from this boot's, when its --until
# has passed, or when the file cannot be read. For an abandoned give `skip` lists the stopping
# steps not yet done (the tick must not run them) and `finish` the safe steps not yet done (the
# tick may still run them: post the handoff comment, or delete it when the slot is resumed). check
# changes nothing; the tick runs `clear` once it has finished or skipped everything and said so
# in its turn text. Exit 0 for every verdict, 2 on a usage error.
#
# Env: HANDOVER_STATE_DIR (default ~/.argus/loop-wake), HANDOVER_BOOT_ID (default the kernel's
# /proc/sys/kernel/random/boot_id), HANDOVER_NOW (epoch seconds, default the clock; tests set it).
set -euo pipefail

: "${HANDOVER_STATE_DIR:=$HOME/.argus/loop-wake}"
state_file="$HANDOVER_STATE_DIR/give.json"

safe_steps='["push","report","comment","note"]'
stopping_steps='["stop","free","snooze_workers","settle","snooze_self"]'

usage_error() {
  echo "handover-state: $1" >&2
  exit 2
}

command -v jq >/dev/null 2>&1 || usage_error "jq is not installed"

boot_id() {
  if [ -n "${HANDOVER_BOOT_ID:-}" ]; then
    printf '%s' "$HANDOVER_BOOT_ID"
  else
    tr -d '[:space:]' </proc/sys/kernel/random/boot_id
  fi
}

now_epoch() {
  printf '%s' "${HANDOVER_NOW:-$(date +%s)}"
}

iso_utc() {
  date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ
}

cmd_record() {
  local until_text="" until_epoch
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --until)
        [ "$#" -ge 2 ] || usage_error "--until needs a time"
        until_text="$2"
        shift 2
        ;;
      *) usage_error "unknown argument: $1" ;;
    esac
  done
  [ -n "$until_text" ] || usage_error "record needs --until <time>"
  until_epoch="$(date -d "$until_text" +%s 2>/dev/null)" || usage_error "cannot parse --until: $until_text"
  mkdir -p "$HANDOVER_STATE_DIR"
  jq -n --arg boot "$(boot_id)" --arg started "$(iso_utc "$(now_epoch)")" \
    --arg until "$(iso_utc "$until_epoch")" \
    '{boot_id: $boot, started_at: $started, until: $until, done: []}' >"$state_file.tmp"
  mv "$state_file.tmp" "$state_file"
  cat "$state_file"
}

cmd_mark() {
  [ "$#" -gt 0 ] || usage_error "mark needs at least one step"
  [ -f "$state_file" ] || usage_error "no give recorded"
  local step
  for step in "$@"; do
    jq -e --arg s "$step" --argjson a "$safe_steps" --argjson b "$stopping_steps" \
      '($a + $b) | index($s)' >/dev/null <<<'null' || usage_error "unknown step: $step"
  done
  jq -e 'type == "object"' "$state_file" >/dev/null 2>&1 || usage_error "state file unreadable"
  jq --argjson steps "$(jq -n -c '$ARGS.positional' --args "$@")" \
    '.done = (reduce ((.done // []) + $steps)[] as $step ([]; if index($step) then . else . + [$step] end))' \
    "$state_file" >"$state_file.tmp"
  mv "$state_file.tmp" "$state_file"
}

cmd_check() {
  local current now
  current="$(boot_id)"
  now="$(now_epoch)"
  if [ ! -e "$state_file" ]; then
    jq -n --arg cur "$current" '{state: "none", reason: "no give recorded", current_boot_id: $cur,
      done: [], skip: [], finish: []}'
    return
  fi
  local verdict_filter='
    def pending($steps; $done): [$steps[] | select(. as $step | ($done | index($step)) | not)];
    ($state | if type == "object" then . else {} end) as $s
    | ($s.done // []) as $done
    | ($s.boot_id // null) as $boot
    | (try ($s.until | fromdateiso8601) catch null) as $until
    | (if ($s | length) == 0 then "state file unreadable"
       elif $boot != $cur then "boot changed (give started in \($boot), now \($cur))"
       elif $until == null then "until time missing or unreadable"
       elif $until <= $now then "until time \($s.until) has passed"
       else null end) as $reason
    | {state: (if $reason == null then "active" else "abandoned" end),
       reason: ($reason // "same boot and until not passed"),
       until: ($s.until // null), boot_id: $boot, current_boot_id: $cur, done: $done,
       skip: (if $reason == null then [] else pending($stopping; $done) end),
       finish: (if $reason == null then [] else pending($safe; $done) end)}'
  local state_json
  state_json="$(jq -c '.' "$state_file" 2>/dev/null || echo '{}')"
  jq -n --argjson state "$state_json" --arg cur "$current" --argjson now "$now" \
    --argjson safe "$safe_steps" --argjson stopping "$stopping_steps" "$verdict_filter"
}

cmd_clear() {
  rm -f "$state_file" "$state_file.tmp"
}

[ "$#" -ge 1 ] || usage_error "usage: handover-state.sh record|mark|check|clear"
command_name="$1"
shift
case "$command_name" in
  record) cmd_record "$@" ;;
  mark) cmd_mark "$@" ;;
  check) cmd_check ;;
  clear) cmd_clear ;;
  *) usage_error "unknown command: $command_name" ;;
esac
