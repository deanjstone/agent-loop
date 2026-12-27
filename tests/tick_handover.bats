load test_helper.bash
load charter_helper.bash

# example_conf#1538 (map example_conf#1426, decisions 1 and 3): handover and standby move the
# leases between the two per-host TICK threads. The owner chat holds nothing and moves with the
# owner. These tests pin the charter's exhosta standby and Owner-directed handover sections and
# the /aquila-handover skill to that keying.

setup() {
  REPO_ROOT="$(repo_root)"
  SKILL="$REPO_ROOT/envs/hstb/skills/aquila-handover/SKILL.md"
  CHARTER_MAIN="$REPO_ROOT/envs/hstb/charters/orchestrator.md"
  CHARTER="$(charter_with_docs)"
}

# charter_section <heading>: the body under a "## " heading of the charter.
charter_section() {
  { cat "$CHARTER_MAIN"; tick_docs_text; } | awk -v h="## $1" '$0 == h { grab = 1; next } /^## / { grab = 0 } grab'
}

# skill_section <heading>: the body under a "## " heading of the skill.
skill_section() {
  awk -v h="## $1" '$0 == h { grab = 1; next } /^## / { grab = 0 } grab' "$SKILL"
}

@test "standby section names the host's tick thread as primary and standby, not 'the HSTB thread'" {
  standby="$(charter_section 'exhosta standby and handback')"
  grep -qF 'HSTB tick thread' <<<"$standby"
  grep -qF 'exhosta tick thread' <<<"$standby"
  ! grep -qF 'The HSTB thread is the **primary**' <<<"$standby"
  ! grep -qF 'The exhosta thread is the **standby**' <<<"$standby"
}

@test "standby: primary_thread_id is a tick thread's id, direction.thread holds the host's tick thread id, the owner chat is never a candidate" {
  standby="$(charter_section 'exhosta standby and handback')"
  grep -qF '`primary_thread_id`' <<<"$standby"
  grep -qF 'loop-wake/direction.thread' <<<"$standby"
  grep -qF "host's tick thread id" <<<"$standby"
  grep -qF 'owner chat' <<<"$standby"
  grep -qF 'never' <<<"$(grep -F 'owner chat' <<<"$standby")"
  # Failover and reclaim stay keyed by the lease record.
  grep -qF '`lease_reclaim` hands a lease back only to its recorded `primary_thread_id`' <<<"$standby"
  grep -qF '`lease_failover`' <<<"$standby"
}

@test "handover section: take and give run in the tick thread, the owner chat holds nothing and relays" {
  handover="$(charter_section 'Owner-directed handover')"
  grep -qF 'tick thread' <<<"$handover"
  grep -qF 'owner chat' <<<"$handover"
  grep -qF '`[owner-relay]`' <<<"$handover"
  grep -qF 'holds nothing' <<<"$handover"
  grep -qF '`ledger_read`' <<<"$handover"
}

@test "handover section: the receiving tick thread's own id is the lease_move target and direction.thread" {
  handover="$(charter_section 'Owner-directed handover')"
  grep -qF '`t3_thread_configure`' <<<"$handover"
  grep -qF 'direction.thread' <<<"$handover"
  grep -qF '`to_thread_id`' <<<"$handover"
}

@test "handover section: a relay is a hint, so the tick acts only with the owner present and on the durable state" {
  handover="$(charter_section 'Owner-directed handover')"
  line="$(grep -F '`[owner-relay]`' <<<"$handover" | head -1)"
  grep -qF 'owner_turn' <<<"$line"
  grep -qF 'hint' <<<"$line"
}

@test "handover section: the owner chat is not moved, and a chat on the receiving host is registered from that host's tick" {
  handover="$(charter_section 'Owner-directed handover')"
  grep -qF '`owner_threads`' <<<"$handover"
  grep -qF '`owner_thread_set`' <<<"$handover"
  grep -qF 'lease_move' <<<"$handover"
  grep -qF "leaves each host's \`owner_thread_id\` alone" <<<"$handover"
}

@test "skill give and take run in the tick thread with the thread id from t3_thread_configure" {
  give="$(skill_section 'Give')"
  take="$(skill_section 'Take')"
  intro="$(awk '/^# \/aquila-handover/{g=1;next} /^## /{g=0} g' "$SKILL")"
  grep -qF 'tick thread' <<<"$intro"
  grep -qF 'owner chat' <<<"$intro"
  grep -qF '`t3_thread_configure`' <<<"$give"
  grep -qF '`t3_thread_configure`' <<<"$take"
}

@test "skill: owner_turn is the owner chat's call, the tick's only in an owner turn in its own thread" {
  give="$(skill_section 'Give')"
  take="$(skill_section 'Take')"
  grep -F '`owner_turn`' <<<"$give" | grep -qF 'owner chat'
  grep -F '`owner_turn`' <<<"$take" | grep -qF 'owner chat'
}

@test "skill take: moves direction then afk to the tick thread, writes direction.thread, checks the owner chat registration" {
  take="$(skill_section 'Take')"
  grep -qF '`direction` then `afk`' <<<"$take"
  grep -qF '~/.argus/loop-wake/direction.thread' <<<"$take"
  grep -qF '`owner_threads`' <<<"$take"
  grep -qF 'the tick thread' <<<"$take"
}

@test "skill give: the snooze is of the tick thread, with the refusal case and the unchanged schedule named" {
  give="$(skill_section 'Give')"
  line="$(grep -F 'Snooze this' <<<"$give")"
  grep -qF 'tick thread' <<<"$line"
  grep -qF 'refuses' <<<"$line"
  grep -qF 'schedule' <<<"$line"
}

@test "skill guards: the owner chat and the webhook schedule are left alone by a handover" {
  guards="$(skill_section 'Guards')"
  grep -qF 'owner chat' <<<"$guards"
  grep -qF 'schedule' <<<"$guards"
}

@test "skill relay form: an owner-chat relay carries the owner's verbatim words and AEDT time" {
  usage="$(skill_section 'Usage')"
  grep -qF '[owner-relay] handover' <<<"$usage"
  grep -qF 'verbatim' <<<"$usage"
}
