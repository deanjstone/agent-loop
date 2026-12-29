load test_helper.bash
load charter_helper.bash

# example_conf#1095: the owner-triggered /aquila-handover skill. It carries the
# charter's "Owner-directed handover" section (example_conf#1094) as steps, so these
# tests pin the skill to that section and to the cross-env wiring.

setup() {
  REPO_ROOT="$(repo_root)"
  SKILL="$REPO_ROOT/envs/wsl2/skills/aquila-handover/SKILL.md"
  CHARTER="$(charter_with_docs)"
}

# section <heading>: the body under a "## " heading of the skill, up to the next "## ".
section() {
  awk -v h="## $1" '$0 == h { grab = 1; next } /^## / { grab = 0 } grab' "$SKILL"
}

@test "SKILL.md exists in the hstb tree with name, description and hand-only invocation" {
  [ -f "$SKILL" ]
  head -1 "$SKILL" | grep -qx -- '---'
  grep -qx 'name: aquila-handover' "$SKILL"
  grep -q '^description: ' "$SKILL"
  # Owner-triggered only: a model must never start a lease move on its own.
  grep -qx 'disable-model-invocation: true' "$SKILL"
  grep -q '^argument-hint: ' "$SKILL"
}

@test "the skill is in envs/wsl2/skills, so the installers mirror it to non-Claude harnesses (#2069)" {
  [ -f "$REPO_ROOT/envs/wsl2/skills/aquila-handover/SKILL.md" ]
}

@test "usage line names both modes and every flag with its default" {
  usage="$(section 'Usage')"
  local anchor
  for anchor in '/aquila-handover <give|take>' '--until' '--slots keep|free' '--fill' '09:00' 'AEDT'; do
    grep -qF -- "$anchor" <<<"$usage" || { echo "usage lacks: $anchor"; return 1; }
  done
}

@test "give follows the charter order: owner_turn, handoff comment, stop, slot_free, snooze workers, settle, note, snooze self" {
  give="$(section 'Give')"
  [ -n "$give" ]
  local previous=0 anchor line
  for anchor in '`owner_turn`' '`stepping_away: true`' '`lease_read`' '`slot_list`' \
    'handoff comment' 'continue on the existing PR' '`t3_thread_interrupt`' '`stop: true`' \
    '`slot_free`' '`caller_thread_id`' 'Snooze each worker' '`child_close`' \
    '~/aquila/state/after-' 'hygiene.last' 'open children' 'Snooze this thread' 'keeps the leases'; do
    line="$(grep -nF -- "$anchor" <<<"$give" | head -1 | cut -d: -f1)"
    [ -n "$line" ] || { echo "give lacks: $anchor"; return 1; }
  done
  # Order of the steps themselves.
  for anchor in '`owner_turn`' 'handover-give.sh' '[tick-report] safe to shut down' 'handoff comment' '`t3_thread_interrupt`' '`slot_free`' 'Snooze each worker' '~/aquila/state/after-' 'Snooze this thread'; do
    line="$(grep -nF -- "$anchor" <<<"$give" | head -1 | cut -d: -f1)"
    [ "$line" -gt "$previous" ] || { echo "give out of order at: $anchor"; return 1; }
    previous="$line"
  done
}

# example_conf#1637: a shutdown cuts a give off, so the pushes come first, by script, and the owner
# is told at once.
@test "give pushes the PR branches by script before any bookkeeping and reports safe to shut down" {
  give="$(section 'Give')"
  for anchor in 'scripts/handover-give.sh' 'no worker turn' '`safe_to_shut_down`' 'at any hour' \
    'NOT safe to shut down' 'chore: wip snapshot'; do
    grep -qF -- "$anchor" <<<"$give" || { echo "give lacks: $anchor"; return 1; }
  done
  # The script and the report come before the first loop-state or T3 write (the comment, stop, free).
  script_line="$(grep -nF 'handover-give.sh' <<<"$give" | head -1 | cut -d: -f1)"
  for anchor in 'handoff comment' '`t3_thread_interrupt`' '`slot_free`'; do
    line="$(grep -nF -- "$anchor" <<<"$give" | head -1 | cut -d: -f1)"
    [ "$script_line" -lt "$line" ] || { echo "script runs after: $anchor"; return 1; }
  done
  [ -x "$REPO_ROOT/scripts/handover-give.sh" ]
}

# example_conf#1785: the PR branch is the handover; wip/ branches and trunk slots are retired.
@test "give and take hand over the PR branch: no wip/ ref, no trunk slot, the draft PR is opened when missing" {
  give="$(section 'Give')"
  take="$(section 'Take')"
  ! grep -qF 'wip/' <<<"$give$take"
  ! grep -qiF 'trunk' <<<"$give$take"
  grep -qF "worktree's own PR branch" <<<"$give"
  grep -qF 'gh pr create --draft' <<<"$give"
  grep -qF 'PR branch named in the handoff comment' <<<"$take"
}

@test "take follows the charter: lease_read, lease_move direction then afk, loop-wake pointer, one tick, status block" {
  take="$(section 'Take')"
  [ -n "$take" ]
  local anchor
  for anchor in '`owner_turn`' '`lease_read`' '`status_read`' '`lease_move`' '`direction` then `afk`' \
    '`from_thread_id`' '`to_thread_id`' 'does not need to be reachable' \
    '~/.argus/loop-wake/direction.thread' 'one full tick' '`queue --takeable`' \
    'latest handoff comment' 'orphan' '`slot_start`' 'hygiene.last' 'unreadable'; do
    grep -qF -- "$anchor" <<<"$take" || { echo "take lacks: $anchor"; return 1; }
  done
}

@test "guards: lease_read before writes, no unchanged retry, loop-wake untouched, children follow the lease, AEDT" {
  guards="$(section 'Guards')"
  [ -n "$guards" ]
  ! grep -qF 'start no children' <<<"$guards"
  local anchor
  for anchor in '`lease_read` before every lease or slot write' 'unchanged' \
    'Never stop or disable `loop-wake`' 'Children follow the `direction` lease, not the host' \
    'GitHub and the ledger only' 'AEDT' 'Relays are hints'; do
    grep -qF -- "$anchor" <<<"$guards" || { echo "guards lack: $anchor"; return 1; }
  done
}

@test "a freed slot's worker is stopped in the same step, both modes" {
  [ "$(grep -c 'stop: true' "$SKILL")" -ge 2 ]
  grep -qF 'same step' "$SKILL"
}

@test "dry walk-through reproduces the 3 Nov evening tool-call sequence" {
  walk="$(section 'Walk-through')"
  [ -n "$walk" ]
  local anchor
  for anchor in '17:01' '17:06' 'argus/1009' 'argus/1010'; do
    grep -qF -- "$anchor" <<<"$walk" || { echo "walk-through lacks: $anchor"; return 1; }
  done
}

@test "the charter still points at the skill" {
  grep -qF '`/aquila-handover`' "$CHARTER"
}

@test "every owner_turn step passes caller_thread_id; take calls it only after the lease moves (example_conf#1126)" {
  give_step="$(section 'Give' | grep -F '`owner_turn`')"
  grep -qF '`caller_thread_id`' <<<"$give_step"
  take="$(section 'Take')"
  owner_line="$(grep -nF '`owner_turn`' <<<"$take" | head -1 | cut -d: -f1)"
  move_line="$(grep -nF '`lease_move`' <<<"$take" | head -1 | cut -d: -f1)"
  [ "$owner_line" -ge "$move_line" ]
  grep -F '`owner_turn`' <<<"$take" | grep -qF '`caller_thread_id`'
  # Charter: the Turns table row and the Give step name the id too.
  grep -F '| **owner turn** |' "$CHARTER" | grep -qF '`caller_thread_id`'
  awk '/^## Owner-directed handover/{g=1;next} /^## /{g=0} g' "$CHARTER" | grep -F '1. `owner_turn`' | grep -qF '`caller_thread_id`'
}

# example_conf#1638: a give cut off by a shutdown is abandoned on the first tick after a boot.
@test "give records its until time and boot, and an abandoned give skips the stopping steps" {
  give="$(section 'Give')"
  for anchor in 'handover-state.sh record --until' 'give.json' "boot's id" 'handover-state.sh mark' \
    'A give cut off by a shutdown' 'handover-state.sh check' 'state: abandoned' 'Run **none** of the steps in `skip`' \
    'delete that comment' 'handover-state.sh clear' 'give abandoned'; do
    grep -qF -- "$anchor" <<<"$give" || { echo "give lacks: $anchor"; return 1; }
  done
  [ -x "$REPO_ROOT/scripts/handover-state.sh" ]
}

@test "the charter runs the give check right after the first call and skips an abandoned give" {
  grep -qF 'A give left behind' "$CHARTER"
  grep -qF 'handover-state.sh check' "$CHARTER"
  awk '/^## Owner-directed handover/{g=1;next} /^## /{g=0} g' "$CHARTER" | grep -qF 'Never resume a cut-off give from a remembered next step'
}

# example_conf#1532: a exhosta -> HSTB handover with exhosta staying up keeps exhosta's slot workers
# running; the new HSTB holder drains them and fills no exhosta slot.
@test "slots default by direction: exhosta to HSTB keeps, HSTB to exhosta frees" {
  usage="$(section 'Usage')"
  grep -F -- '`--slots keep\|free`' <<<"$usage" | grep -qF 'Default `keep`' || { echo "table row lacks a keep default"; return 1; }
  grep -F -- '`--slots keep\|free`' <<<"$usage" | grep -qF 'Default `free`' || { echo "table row lacks a free default"; return 1; }
  by_direction="$(section 'Slots by direction')"
  [ -n "$by_direction" ]
  local anchor
  for anchor in 'example_conf/1532' 'exhosta → HSTB' 'HSTB → exhosta' '`keep`' '`free`' \
    'running and `awaiting_ci`' 'stays up' 'drain only' 'steps 2–7'; do
    grep -qF -- "$anchor" <<<"$by_direction" || { echo "slots by direction lacks: $anchor"; return 1; }
  done
}

@test "take on HSTB keeps exhosta's slots and drains them over the link, filling none" {
  take="$(section 'Take')"
  for anchor in '`--slots keep`' 'cross-env.md' 'fill no exhosta slot' 'not an orphan'; do
    grep -qF -- "$anchor" <<<"$take" || { echo "take lacks: $anchor"; return 1; }
  done
}

@test "give on exhosta with its host up keeps its workers and the note lists them" {
  give="$(section 'Give')"
  for anchor in 'host stays up' 'each kept slot'; do
    grep -qF -- "$anchor" <<<"$give" || { echo "give lacks: $anchor"; return 1; }
  done
}

@test "the charter text drains kept exhosta slots over the link and fills no exhosta slot" {
  grep -qF 'Kept slots after a exhosta → HSTB handover' "$CHARTER"
  grep -qF 'fills no exhosta slot' "$CHARTER"
  grep -qF 'not refilled until the leases return to exhosta' "$CHARTER"
  grep -qF '`slot_resume_ci`' <<<"$(grep -F 'Kept slots after a exhosta → HSTB handover' "$CHARTER")"
  # The tick charter's own Starting exhosta slots paragraph carries the exception, not only the docs.
  grep -F 'Starting exhosta slots' "$REPO_ROOT/envs/wsl2/charters/orchestrator.md" | grep -qF 'fill no exhosta slot'
}

# example_conf#1813: a same-host tick restart ran a full give/take (stopped two workers, freed their slots),
# needed the old webhook schedule deleted by hand and printed the webhook URL twice. `rotate the tick` moves
# the leases and the schedule binding and touches nothing else.
@test "rotate the tick is a third mode in the description, hint and usage" {
  grep -q '^description: .*rotate the tick' "$SKILL"
  grep -q '^argument-hint: .*rotate the tick' "$SKILL"
  grep -qF '/aquila-handover rotate the tick' <<<"$(section 'Usage')"
}

# example_conf#1859: the tick schedules made in example_conf#1814 are webhooks with `freshSession: true`, bound to no
# thread of the owner's. Each owns the thread its first run started, so rotating the tick moves the leases to the
# thread of a new schedule and retires the old schedule (loop-state's retire-first rule). It never rebinds one.
@test "rotate the tick moves both leases to the new schedule's thread and retires the old schedule, keeping every slot running" {
  rotate="$(section 'Rotate the tick')"
  [ -n "$rotate" ]
  local anchor
  for anchor in 'example_conf#1813' 'example_conf#1859' 't3_thread_configure' '`lease_read`' 'same host' 'cross-host' \
    '`list_scheduled_tasks`' '`boundThreadId`' '`freshSession: true`' '`delete_scheduled_task`' \
    '`old_schedule_task_deleted: true`' '`lease_move`' '`direction` then `afk`' 'direction.thread' \
    '`slot_list`' 'keeps every slot' 'no worker is stopped' 't3_thread_organize' '`settle`' \
    '[tick-report] rotated' 'no shutdown report'; do
    grep -qF -- "$anchor" <<<"$rotate" || { echo "rotate lacks: $anchor"; return 1; }
  done
  # Order: find the schedules, retire the old one, then the lease move, then the pointer, then settle the old thread.
  local previous=0 line
  for anchor in '`list_scheduled_tasks`' '`delete_scheduled_task`' '`lease_move`' 'direction.thread' '`settle`' '[tick-report] rotated'; do
    line="$(grep -nF -- "$anchor" <<<"$rotate" | head -1 | cut -d: -f1)"
    [ "$line" -gt "$previous" ] || { echo "rotate out of order at: $anchor"; return 1; }
    previous="$line"
  done
}

@test "rotate the tick never rebinds a schedule: the schedules are unbound by design" {
  rotate="$(section 'Rotate the tick')"
  # The retired rebind step: no step may tell the tick to call schedule_task or bind to the current thread.
  if grep -qF 'bindToCurrentThread: true' "$SKILL"; then echo "the skill still tells a tick to rebind"; return 1; fi
  if grep -qE 'Rebind it|rebinds the (webhook )?schedule|rebind by `scheduledTaskId`' "$SKILL"; then echo "the skill still describes a rebind"; return 1; fi
  grep -qF 'never rebind' <<<"$rotate"
  grep -qF 'bound to no thread' <<<"$rotate"
  grep -qF 'never rebind' <<<"$(section 'Guards')"
}

@test "rotate pushes nothing, frees nothing and snoozes no worker" {
  rotate="$(section 'Rotate the tick')"
  for anchor in 'handover-give.sh' '`slot_free`' 'snooze'; do
    if grep -qF -- "$anchor" <<<"$(grep -v -i 'never\|no \|not ' <<<"$rotate")"; then
      echo "rotate runs: $anchor"; return 1
    fi
  done
  grep -qF 'run none of give steps' <<<"$rotate"
}

@test "the webhook URL never reaches a transcript: rotate never creates a schedule, the owner does" {
  rotate="$(section 'Rotate the tick')"
  for anchor in 'prints the URL on creation' 'create no schedule' 'never `cat`' 'tick-webhook.url' \
    'owner step'; do
    grep -qF -- "$anchor" <<<"$rotate" || { echo "rotate lacks: $anchor"; return 1; }
  done
  grep -qF 'create no schedule' <<<"$(section 'Guards')"
}

@test "give and take refuse a same-host move and send the owner to rotate the tick" {
  for s in Give Take; do
    body="$(section "$s")"
    grep -qF 'same host' <<<"$body" || { echo "$s lacks the same-host check"; return 1; }
    grep -qF 'rotate the tick' <<<"$body" || { echo "$s does not name rotate the tick"; return 1; }
  done
}

@test "a tick that changes what it already reported sends a correcting report" {
  grep -qF 'correcting' <<<"$(section 'Guards')"
  grep -qF 'correcting' "$REPO_ROOT/docs/reference/tick-charter/handover.md"
  grep -qF '[tick-report] correction:' <<<"$(section 'Guards')"
}

@test "the handover and rotation docs carry the same-host path" {
  grep -qF 'rotate the tick' "$REPO_ROOT/docs/reference/tick-charter/handover.md"
  grep -qF 'rotate the tick' "$REPO_ROOT/docs/reference/tick-charter/context-rotation-errors.md"
  grep -qF 'rotate the tick' "$REPO_ROOT/docs/runbooks/loop-wake.md"
}
