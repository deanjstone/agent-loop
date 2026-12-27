#!/usr/bin/env bats
#
# config#2474: on 17 Dec 2026 ticks ended quiet while finished work sat unclosed, a new promotion card went
# unreported, a directives relay was declined unread and free slots were left empty without reading the top of the
# queue. The code half (tick-prep, loop-wake, tick-read) is tested in tick_prep.bats, loop_wake_gates_tickprep.bats
# and tick_read.bats; these tests pin the charter rules the model follows, so a later edit cannot drop one.

load test_helper.bash

setup() {
  REPO_ROOT="$(repo_root)"
  CHARTER="$REPO_ROOT/envs/hstb/charters/orchestrator.md"
  DOCS="$REPO_ROOT/docs/reference/tick-charter"
}

@test "case 1 and 2: the work order lists worker_idle, a handed-over row stays an item and quiet_exit decides the quiet exit" {
  grep -q '`hygiene_pass`, `worker_idle`, `errors`' "$CHARTER"
  grep -q 'A handed-over row (`new: false`) stays an item: `work_order.quiet_exit` false' "$CHARTER"
  grep -q 'AFK quiet:\*\* `changed: false` \*\*and\*\* no slot is free \*\*and\*\* `work_order.quiet_exit` is true' "$CHARTER"
  grep -q 'is finished or unblocked work that nothing resumes' "$DOCS/step-details.md"
}

@test "case 3: a flag raised after a withdrawn card is reported as new, a replacement of a standing card is not" {
  grep -q 'open flag with `card_kind` `new`' "$CHARTER"
  grep -q 'raised after the earlier card was withdrawn is new' "$CHARTER"
  grep -q 'replaces a standing, reported card (`replacement`) is not reported' "$CHARTER"
}

@test "case 4: a directives relay ends in a written version or a report carrying the refusal, never declined unread" {
  grep -q 'or for an `\[owner-relay\] directives:`' "$CHARTER"
  grep -q 'A relay ends in a written version or a `\[tick-report\]` with loop-state.s refusal' "$CHARTER"
  ! grep -q 'in a turn the owner is driving, with a `reason`' "$CHARTER"
  grep -q 'make the `directives_set` call, never decline it unread' "$DOCS/owner-turn.md"
}

@test "case 5: a tick that leaves a slot empty records the rank-1 row and why it was not started" {
  grep -q 'the rank-1 row of `queue --takeable --ranked` first (`rank 1 <repo>/<N>: <gate>`' "$CHARTER"
  grep -q 'A ready, ordered issue is started this tick, never put off, or reported with its gate' "$CHARTER"
  grep -q 'rank 1 <repo>/<N>: <named gate, with its figures>' "$DOCS/gates.md"
  grep -q 'search the repo.s open issues for the title before `gh issue create`' "$DOCS/gates.md"
}

@test "a standing hold that blocks an ordered issue is reported with the hold named" {
  grep -q 'a standing hold on an ordered issue is such a gate: name it' "$CHARTER"
  grep -q 'is a gate, and it is named in that report' "$DOCS/gates.md"
}

@test "the gates doc is read when a slot stays empty" {
  grep -q '^read_when: .*a free slot is left empty' "$DOCS/gates.md"
  grep -q 'gates.md` when .*a slot stays empty' "$CHARTER"
}
