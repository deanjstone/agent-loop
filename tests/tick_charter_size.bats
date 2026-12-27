#!/usr/bin/env bats
#
# The tick charter's size budget (example_conf#1684). Every webhook tick run is a fresh
# session that loads envs/hstb/charters/orchestrator.md whole (about 52.5k tokens at 147 KB),
# so each rarely-needed section lives in docs/reference/tick-charter/ and the charter keeps a
# pointer that says when to read it.

load test_helper.bash

# Bytes, not tokens: the charter ran at about 0.355 tokens a byte (52.5k tokens at 147,817 B).
CHARTER_BYTE_BUDGET=92000

setup() {
  REPO_ROOT="$(repo_root)"
  CHARTER="$REPO_ROOT/envs/hstb/charters/orchestrator.md"
  DOCS="$REPO_ROOT/docs/reference/tick-charter"
}

@test "the tick charter stays inside its byte budget" {
  size=$(wc -c < "$CHARTER")
  [ "$size" -le "$CHARTER_BYTE_BUDGET" ] || { echo "charter is $size bytes, budget $CHARTER_BYTE_BUDGET"; return 1; }
}

@test "every on-demand file the charter names exists" {
  mapfile -t paths < <(grep -o 'docs/reference/tick-charter/[a-z0-9-]*\.md' "$CHARTER" | sort -u)
  [ "${#paths[@]}" -ge 11 ]
  for p in "${paths[@]}"; do
    [ -f "$REPO_ROOT/$p" ] || { echo "charter names $p, which does not exist"; return 1; }
  done
}

@test "every on-demand file is named by the charter and says when to read it" {
  for f in "$DOCS"/*.md; do
    name="docs/reference/tick-charter/$(basename "$f")"
    grep -qF "$name" "$CHARTER" || { echo "$name is not named in the charter"; return 1; }
    head -1 "$f" | grep -qx -- '---' || { echo "$name has no front matter"; return 1; }
    grep -q '^summary: .\+' "$f" || { echo "$name has no summary"; return 1; }
    grep -q '^read_when: .\+' "$f" || { echo "$name has no read_when"; return 1; }
  done
}

@test "the moved sections are gone from the charter body" {
  for heading in 'Owner-directed handover' 'Cross-env control' 'Overnight review' 'Degraded thread and rotation'; do
    if grep -qx "## $heading" "$CHARTER"; then echo "## $heading is still a charter section"; return 1; fi
  done
}

@test "each pointer in the charter names its trigger" {
  # A pointer reads: "Read docs/reference/tick-charter/<name>.md when <trigger>".
  while read -r line; do
    [[ "$line" == *"when "* || "$line" == *"before "* || "$line" == *"on "* ]] || { echo "pointer without a trigger: $line"; return 1; }
  done < <(grep -o 'Read `docs/reference/tick-charter/[a-z0-9-]*\.md`[^.]*' "$CHARTER")
  [ "$(grep -c 'Read `docs/reference/tick-charter/' "$CHARTER")" -ge 11 ]
}
