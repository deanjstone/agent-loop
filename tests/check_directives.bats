load test_helper.bash

# tests/check_directives.py (example_conf#665, retargeted by example_conf#1154): the AFK
# directives are loop-state's record. The default check keeps envs/wsl2/afk/directives.md a
# pointer with a Keys table and no values; `--record PATH` validates a JSON export of the
# record, where a typo'd key or a non-integer version would be read as "no directive" or
# break the quiet-tick gate, and nothing else reports it. Each failure case builds a
# synthetic tree, so it never touches the repo.

setup() {
  REPO_ROOT="$(repo_root)"
  FIX="$(mktemp -d)"
  mkdir -p "$FIX/tests" "$FIX/hooks" "$FIX/envs/wsl2/afk" "$FIX/vendor/loop-state"
  cp "$REPO_ROOT/tests/check_directives.py" "$FIX/tests/"
  cp "$REPO_ROOT/hooks/directives_effective.py" "$FIX/hooks/"
  if [ -f "$REPO_ROOT/vendor/loop-state/directive-keys.json" ]; then
    cp "$REPO_ROOT/vendor/loop-state/directive-keys.json" "$FIX/vendor/loop-state/"
  fi
}

teardown() {
  [ -n "${FIX:-}" ] && rm -rf "$FIX"
}

directives() {  # directives <record as YAML, with a version: line>: an export of the record
  directives_result "$1" > "$FIX/record.json"
}

# pointer <extra text>: a pointer file, the Keys rows from $rows after it.
pointer() {
  printf '# AFK loop directives\n\nThe values are in loop-state: `directives_read`, `directives_set`.\n\n## Keys\n\n| Key | Meaning |\n|---|---|\n%s%s' "${rows:-}" "${1:-}" > "$FIX/envs/wsl2/afk/directives.md"
}

VALID=$'version: 1\ncadence_minutes: 30\nmax_slots: 3\nrepo_holds: []\ntake_next: []\nordering: []'

@test "directives: a valid file with holds, take-next and ordering passes" {
  directives $'version: 4\ncadence_minutes: 30\nmax_slots: 2\nrepo_holds:\n  - repo: deanjstone/example_app_6\n    reason: owner is mid-migration\ntake_next:\n  - deanjstone/argus#706\nordering:\n  - argus before example_app_6'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 0 ]
  [[ "$output" == "OK: $FIX/record.json version 4" ]]
}

@test "directives: a missing pointer file fails" {
  run python3 "$FIX/tests/check_directives.py"
  [ "$status" -eq 1 ]
  [[ "$output" == *"envs/wsl2/afk/directives.md: missing"* ]]
}

@test "directives: a pointer file that carries front matter fails, because the values must live in loop-state only (#1154)" {
  printf -- '---\nversion: 4\nmax_slots: 2\n---\n\n# AFK loop directives\n\n`directives_read`, `directives_set`\n\n## Keys\n' > "$FIX/envs/wsl2/afk/directives.md"
  run python3 "$FIX/tests/check_directives.py"
  [ "$status" -eq 1 ]
  [[ "$output" == *"carries front matter"* ]]
}

@test "directives: a pointer that names neither tool, or has no Keys table, fails" {
  printf '# AFK loop directives\n\nsome text\n' > "$FIX/envs/wsl2/afk/directives.md"
  run python3 "$FIX/tests/check_directives.py"
  [ "$status" -eq 1 ]
  [[ "$output" == *"never names directives_read"* ]]
  [[ "$output" == *"never names directives_set"* ]]
  [[ "$output" == *"no \`## Keys\` table"* ]]
}

@test "directives: a record export that is missing, not JSON, null or a bare record with a version fails" {
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/absent.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"cannot read"* ]]
  printf -- '---\nversion: 1\n---\n' > "$FIX/record.json"
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"not JSON"* ]]
  echo '{"directives": null}' > "$FIX/record.json"
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"directives: null"* ]]
  echo '{"version": 3, "cadence_minutes": 30}' > "$FIX/record.json"
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"version is assigned by the server"* ]]
}

@test "directives: a bare record, a bare entry and a directives_read result all validate" {
  echo '{"cadence_minutes": 30, "max_slots": 2, "repo_holds": [], "take_next": [], "ordering": []}' > "$FIX/record.json"
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 0 ]
  [[ "$output" == *"(none: a bare record)"* ]]
  echo '{"version": 5, "record": {"cadence_minutes": 30, "max_slots": 2, "repo_holds": [], "take_next": [], "ordering": []}}' > "$FIX/record.json"
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 0 ]
  [[ "$output" == *"version 5" ]]
  directives "$VALID"
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 0 ]
}

@test "directives: a version, cadence and slot cap that are not positive integers fail" {
  directives "${VALID/version: 1/version: \"1.2\"}"
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 1 ] || { echo "case: version 1.2" >&2; return 1; }
  [[ "$output" == *"version must be a positive integer"* ]] || { echo "case: version 1.2" >&2; return 1; }
  directives "${VALID/version: 1/version: 0}"
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 1 ] || { echo "case: version 0" >&2; return 1; }
  directives "${VALID/max_slots: 3/max_slots: three}"
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 1 ] || { echo "case: max_slots three" >&2; return 1; }
  [[ "$output" == *"max_slots must be a positive integer"* ]] || { echo "case: max_slots three" >&2; return 1; }
  directives "${VALID/cadence_minutes: 30/cadence_minutes: -5}"
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 1 ] || { echo "case: cadence -5" >&2; return 1; }
  [[ "$output" == *"cadence_minutes must be a positive integer"* ]] || { echo "case: cadence -5" >&2; return 1; }
}

@test "directives: a missing key fails and names it" {
  directives "${VALID/$'max_slots: 3\n'/}"
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"missing key: max_slots"* ]]
}

@test "directives: an unknown key fails, so a typo is never read as no directive" {
  directives "$VALID"$'\nmax_slot: 2'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"unknown key: max_slot"* ]]
}

@test "directives: a bad repo hold, take_next entry or ordering list fails and names the field" {
  directives "${VALID/repo_holds: []/repo_holds:
  - repo: example_app_6}"
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 1 ] || { echo "case: repo_holds" >&2; return 1; }
  [[ "$output" == *"repo_holds[0]: repo must be owner/name"* ]] || { echo "case: repo_holds" >&2; return 1; }
  [[ "$output" == *"repo_holds[0]: reason must be a non-empty string"* ]] || { echo "case: repo_holds" >&2; return 1; }
  directives "${VALID/take_next: []/take_next: [\"#706\"]}"
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 1 ] || { echo "case: take_next" >&2; return 1; }
  [[ "$output" == *"take_next[0]: must be owner/repo#N"* ]] || { echo "case: take_next" >&2; return 1; }
  directives "${VALID/ordering: []/ordering: argus first}"
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 1 ] || { echo "case: ordering" >&2; return 1; }
  [[ "$output" == *"ordering must be a list of strings"* ]] || { echo "case: ordering" >&2; return 1; }
}

# max_load (example_conf#809): the load gate's optional threshold. Absent means
# the charter's default of 6, so every file written before the key stays valid.

@test "directives: max_load accepts a positive integer or decimal" {
  directives "$VALID"$'\nmax_load: 6'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 0 ]
  directives "$VALID"$'\nmax_load: 4.5'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 0 ]
}

@test "directives: max_load rejects zero, negatives, strings, lists, null, nan, infinity and booleans" {
  local bad
  for bad in '0' '-2' '-0.5' 'six' '"6"' '[6]' 'null' '.nan' '.inf' 'true' 'false'; do
    directives "$VALID"$'\nmax_load: '"$bad"
    run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
    [ "$status" -eq 1 ] || { echo "case: accepted max_load: $bad" >&2; return 1; }
    [[ "$output" == *"max_load must be a positive number"* ]] || { echo "case: no message for max_load: $bad" >&2; return 1; }
  done
}

# max_io_pressure (example_conf#886): the I/O pressure gate's optional threshold,
# a percentage applied to /proc/pressure/io `full avg60`. Absent means ignore it.

@test "directives: max_io_pressure accepts a percentage from above 0 to 100" {
  local good
  for good in '40' '12.5' '100'; do
    directives "$VALID"$'\nmax_io_pressure: '"$good"
    run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
    [ "$status" -eq 0 ] || { echo "case: rejected max_io_pressure: $good" >&2; return 1; }
  done
}

@test "directives: max_io_pressure rejects zero, negatives, over 100, strings, lists, null, nan, infinity and booleans" {
  local bad
  for bad in '0' '-2' '100.5' '250' 'forty' '"40"' '[40]' 'null' '.nan' '.inf' 'true' 'false'; do
    directives "$VALID"$'\nmax_io_pressure: '"$bad"
    run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
    [ "$status" -eq 1 ] || { echo "case: accepted max_io_pressure: $bad" >&2; return 1; }
    [[ "$output" == *"max_io_pressure must be a percentage above 0 and at most 100"* ]] || { echo "case: no message for max_io_pressure: $bad" >&2; return 1; }
  done
}

@test "directives: max_io_pressure sits beside max_load, and an unset one leaves a file valid" {
  directives "$VALID"$'\nmax_load: 6\nmax_io_pressure: 40'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 0 ]
  directives "$VALID"$'\nmax_load: 6'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 0 ]
}

# reserve_percent (example_conf#871): the share of the week the budget ladder holds
# back, passed to loop-state on every tick. Absent means loop-state's default, 10.

@test "directives: reserve_percent accepts a percentage from 0 to below 100" {
  local good
  for good in '0' '5' '10' '12.5' '99'; do
    directives "$VALID"$'\nreserve_percent: '"$good"
    run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
    [ "$status" -eq 0 ] || { echo "case: rejected reserve_percent: $good" >&2; return 1; }
  done
}

@test "directives: reserve_percent rejects negatives, 100 and over, strings, lists, null, nan, infinity and booleans" {
  local bad
  for bad in '-1' '100' '150' 'five' '"5"' '[5]' 'null' '.nan' '.inf' 'true' 'false'; do
    directives "$VALID"$'\nreserve_percent: '"$bad"
    run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
    [ "$status" -eq 1 ] || { echo "case: accepted reserve_percent: $bad" >&2; return 1; }
    [[ "$output" == *"reserve_percent must be a percentage from 0 to below 100"* ]] || { echo "case: no message for reserve_percent: $bad" >&2; return 1; }
  done
}

# awaiting_ci_cap (example_conf#1169): how many slots may await CI at once. Absent means
# loop-state's default, 3; 0 turns the awaiting_ci state off. Documented, not set.

@test "directives: awaiting_ci_cap accepts a non-negative whole number" {
  local good
  for good in '0' '1' '3' '10'; do
    directives "$VALID"$'\nawaiting_ci_cap: '"$good"
    run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
    [ "$status" -eq 0 ] || { echo "case: rejected awaiting_ci_cap: $good" >&2; return 1; }
  done
}

@test "directives: awaiting_ci_cap rejects negatives, fractions, strings, lists, null and booleans" {
  local bad
  for bad in '-1' '2.5' '"3"' 'three' '[3]' 'null' 'true' 'false'; do
    directives "$VALID"$'\nawaiting_ci_cap: '"$bad"
    run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
    [ "$status" -eq 1 ] || { echo "case: accepted awaiting_ci_cap: $bad" >&2; return 1; }
    [[ "$output" == *"awaiting_ci_cap must be a non-negative whole number"* ]] || { echo "case: no message for awaiting_ci_cap: $bad" >&2; return 1; }
  done
}

# w1_cap (optional, example_conf#1398): the most actionable issues W1 holds. Absent = no cap.

@test "directives: w1_cap accepts a positive whole number" {
  local good
  for good in '1' '20' '100'; do
    directives "$VALID"$'\nw1_cap: '"$good"
    run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
    [ "$status" -eq 0 ] || { echo "case: rejected w1_cap: $good" >&2; return 1; }
  done
}

@test "directives: w1_cap rejects zero, negatives, fractions, strings, lists, null and booleans" {
  local bad
  for bad in '0' '-1' '2.5' '"20"' 'twenty' '[20]' 'null' 'true' 'false'; do
    directives "$VALID"$'\nw1_cap: '"$bad"
    run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
    [ "$status" -eq 1 ] || { echo "case: accepted w1_cap: $bad" >&2; return 1; }
    [[ "$output" == *"w1_cap must be a positive whole number"* ]] || { echo "case: no message for w1_cap: $bad" >&2; return 1; }
  done
}

# pace_slot_bonus (optional): {below_pace, total_cap}, loop-state's rules (argus#64, example_conf#1649).

@test "directives: pace_slot_bonus with below_pace and total_cap passes" {
  local good
  for good in '{below_pace: 1.0, total_cap: 3}' '{below_pace: 1, total_cap: 3}' '{below_pace: 0.5, total_cap: 9}'; do
    directives "$VALID"$'\npace_slot_bonus: '"$good"
    run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
    [ "$status" -eq 0 ] || { echo "case: rejected pace_slot_bonus: $good" >&2; return 1; }
  done
}

@test "directives: pace_slot_bonus rejects a bad shape or value" {
  local bad
  for bad in 'null' '3' '"3"' '[]' '{}' '{below_pace: 1.0}' '{total_cap: 3}' \
             '{below_pace: 0, total_cap: 3}' '{below_pace: -1, total_cap: 3}' '{below_pace: true, total_cap: 3}' \
             '{below_pace: "1", total_cap: 3}' '{below_pace: 1.0, total_cap: 0}' '{below_pace: 1.0, total_cap: 2.5}' \
             '{below_pace: 1.0, total_cap: 2}' '{below_pace: 1.0, total_cap: 3, extra: 1}'; do
    directives "$VALID"$'\npace_slot_bonus: '"$bad"
    run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
    [ "$status" -eq 1 ] || { echo "case: accepted pace_slot_bonus: $bad" >&2; return 1; }
    [[ "$output" == *"pace_slot_bonus"* ]] || { echo "case: no message for pace_slot_bonus: $bad" >&2; return 1; }
  done
}

# weekly_pace_cap (optional): while weekly usage runs ahead of pace (used % /
# elapsed % of the week > above), the slot cap drops to its max_slots. At or
# below that pace the top-level max_slots applies again, with no PR.

@test "directives: weekly_pace_cap with above and max_slots passes" {
  directives "$VALID"$'\nweekly_pace_cap:\n  above: 1.0\n  max_slots: 1'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 0 ]
  directives "$VALID"$'\nweekly_pace_cap:\n  above: 1.25\n  max_slots: 3'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 0 ]
}

@test "directives: weekly_pace_cap rejects a bad mapping, a bad above and a bad max_slots" {
  local bad
  for bad in '1' '[1]' 'null' $'\n  above: 1.0' $'\n  max_slots: 1' $'\n  above: 1.0\n  max_slots: 1\n  below: 0.9'; do
    directives "$VALID"$'\nweekly_pace_cap: '"$bad"
    run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
    [ "$status" -eq 1 ] || { echo "case: accepted weekly_pace_cap: $bad" >&2; return 1; }
    [[ "$output" == *"weekly_pace_cap must be a mapping of above and max_slots"* ]] || { echo "case: no message for: $bad" >&2; return 1; }
  done
  for bad in '0' '-1' 'fast' 'true' '.nan' '.inf'; do
    directives "$VALID"$'\nweekly_pace_cap:\n  above: '"$bad"$'\n  max_slots: 1'
    run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
    [ "$status" -eq 1 ] || { echo "case: accepted above: $bad" >&2; return 1; }
    [[ "$output" == *"weekly_pace_cap.above must be a positive number"* ]] || { echo "case: no message for above: $bad" >&2; return 1; }
  done
  for bad in '0' '1.5' 'true' 'one' '4'; do
    directives "$VALID"$'\nweekly_pace_cap:\n  above: 1.0\n  max_slots: '"$bad"
    run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
    [ "$status" -eq 1 ] || { echo "case: accepted max_slots: $bad" >&2; return 1; }
    [[ "$output" == *"weekly_pace_cap.max_slots must be a positive integer, at most max_slots"* ]] || { echo "case: no message for max_slots: $bad" >&2; return 1; }
  done
}

# host_caps (optional): per-host slot caps, {wsl2, homelab}, each a non-negative
# integer at most max_slots. loop-state refuses a slot_start past the starting
# host's cap as well as the total (owner, 31 Oct 2026: homelab 1, WSL2 2).

@test "directives: host_caps with wsl2 and homelab passes" {
  directives "$VALID"$'\nhost_caps:\n  wsl2: 2\n  homelab: 1'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 0 ]
  directives "$VALID"$'\nhost_caps:\n  homelab: 0'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 0 ]
}

@test "directives: host_caps rejects a bad mapping, an unknown host and a bad cap" {
  local bad
  for bad in '1' '[1]' 'null' '{}' $'\n  laptop: 1' $'\n  wsl2: 2\n  minis: 1'; do
    directives "$VALID"$'\nhost_caps: '"$bad"
    run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
    [ "$status" -eq 1 ] || { echo "case: accepted host_caps: $bad" >&2; return 1; }
    [[ "$output" == *"host_caps must be a mapping of wsl2 and/or homelab"* ]] || { echo "case: no message for: $bad" >&2; return 1; }
  done
  for bad in '-1' '1.5' 'true' 'one' '4' '"2"' 'null' '[2]'; do
    directives "$VALID"$'\nhost_caps:\n  homelab: '"$bad"
    run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
    [ "$status" -eq 1 ] || { echo "case: accepted homelab: $bad" >&2; return 1; }
    [[ "$output" == *"host_caps.homelab must be a non-negative integer, at most max_slots"* ]] || { echo "case: no message for homelab: $bad" >&2; return 1; }
  done
}

# weekly_pace_cap is retired from version 10 (example_conf#871): the budget ladder in
# loop-state replaces weekly pace. A file below version 10 may still carry it.

@test "directives: weekly_pace_cap is rejected from version 10 on and allowed below it" {
  local version
  for version in 10 11 12; do
    directives "${VALID/version: 1/version: $version}"$'\nweekly_pace_cap:\n  above: 1.0\n  max_slots: 1'
    run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
    [ "$status" -eq 1 ] || { echo "case: accepted weekly_pace_cap at version $version" >&2; return 1; }
    [[ "$output" == *"weekly_pace_cap was retired in version 10"* ]] || { echo "case: no message at version $version" >&2; return 1; }
  done
  directives "${VALID/version: 1/version: 9}"$'\nweekly_pace_cap:\n  above: 1.0\n  max_slots: 1'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 0 ]
}

# max_memory_pressure (example_conf#871): the memory gate's threshold, a percentage
# applied to /proc/pressure/memory `some avg60` on the starting host.

@test "directives: max_memory_pressure accepts a percentage from above 0 to 100" {
  local good
  for good in '20' '12.5' '100'; do
    directives "$VALID"$'\nmax_memory_pressure: '"$good"
    run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
    [ "$status" -eq 0 ] || { echo "case: rejected max_memory_pressure: $good" >&2; return 1; }
  done
}

@test "directives: max_memory_pressure rejects zero, negatives, over 100, strings, lists, null, nan, infinity and booleans" {
  local bad
  for bad in '0' '-2' '100.5' '250' 'twenty' '"20"' '[20]' 'null' '.nan' '.inf' 'true' 'false'; do
    directives "$VALID"$'\nmax_memory_pressure: '"$bad"
    run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
    [ "$status" -eq 1 ] || { echo "case: accepted max_memory_pressure: $bad" >&2; return 1; }
    [[ "$output" == *"max_memory_pressure must be a percentage above 0 and at most 100"* ]] || { echo "case: no message for max_memory_pressure: $bad" >&2; return 1; }
  done
}

# max_disk_percent (homelab#390): the disk gate's threshold, the percentage of the starting
# host's `/` in use above which the AFK thread starts no new slot. Absent = ignored, so the
# key can land in the directives file in its own change.

@test "directives: max_disk_percent accepts a percentage from above 0 to 100" {
  local good
  for good in '90' '85.5' '100'; do
    directives "$VALID"$'\nmax_disk_percent: '"$good"
    run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
    [ "$status" -eq 0 ] || { echo "case: rejected max_disk_percent: $good" >&2; return 1; }
  done
}

@test "directives: max_disk_percent rejects zero, negatives, over 100, strings, lists, null, nan, infinity and booleans" {
  local bad
  for bad in '0' '-2' '100.5' '250' 'ninety' '"90"' '[90]' 'null' '.nan' '.inf' 'true' 'false'; do
    directives "$VALID"$'\nmax_disk_percent: '"$bad"
    run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
    [ "$status" -eq 1 ] || { echo "case: accepted max_disk_percent: $bad" >&2; return 1; }
    [[ "$output" == *"max_disk_percent must be a percentage above 0 and at most 100"* ]] || { echo "case: no message for max_disk_percent: $bad" >&2; return 1; }
  done
}

@test "directives: max_disk_percent inside host_gates and overrides is validated like the other gates (#390)" {
  directives "$VALID"$'\nhost_gates:\n  homelab:\n    max_disk_percent: 90'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 0 ]
  directives "$VALID"$'\nhost_gates:\n  homelab:\n    max_disk_percent: 150'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"host_gates.homelab.max_disk_percent must be a percentage"* ]]
  directives "$VALID"$'\noverrides:\n  - {key: max_disk_percent, value: 80, until: "2099-01-01T00:00:00+11:00", reason: r}'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 0 ]
  directives "$VALID"$'\noverrides:\n  - {key: max_disk_percent, value: 0, until: "2099-01-01T00:00:00+11:00", reason: r}'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"max_disk_percent must be a percentage"* ]]
}

@test "directives: an ignore_weekly_budget override takes only true (example_conf#1573)" {
  directives "$VALID"$'\noverrides:\n  - {key: ignore_weekly_budget, value: true, until: "2099-01-01T00:00:00+11:00", reason: r}'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 0 ]
  directives "$VALID"$'\noverrides:\n  - {key: ignore_weekly_budget, value: false, until: "2099-01-01T00:00:00+11:00", reason: r}'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"ignore_weekly_budget must be true"* ]]
}

@test "directives: a budget_lift_scope override takes {maps, issues} of owner/repo#N and nothing else (example_conf#1772)" {
  directives "$VALID"$'\noverrides:\n  - {key: budget_lift_scope, value: {maps: ["acme-org/example_conf#1763"], issues: ["acme-org/example_conf#1772"]}, until: "2099-01-01T00:00:00+11:00", reason: r}'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 0 ]
  local bad
  for bad in '{}' '{maps: []}' '{maps: [atto#22]}' '{issues: ["deanjstone/atto"]}' '{repos: ["deanjstone/atto#1"]}' 'true'; do
    directives "$VALID"$'\noverrides:\n  - {key: budget_lift_scope, value: '"$bad"$', until: "2099-01-01T00:00:00+11:00", reason: r}'
    run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
    [ "$status" -eq 1 ]
    [[ "$output" == *"budget_lift_scope"* ]]
  done
}

@test "directives: a lift_budget_rung override takes the loop-state rules (example_conf#1648)" {
  local ok='{slots: 2, models: [sonnet, haiku], weekly_ceiling_percent: 85}'
  directives "$VALID"$'\noverrides:\n  - {key: lift_budget_rung, value: '"$ok"$', until: "2099-01-01T00:00:00+11:00", reason: r}'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 0 ]
  directives "$VALID"$'\noverrides:\n  - {key: lift_budget_rung, value: {slots: 1, weekly_ceiling_percent: 100}, until: "2099-01-01T00:00:00+11:00", reason: r}'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 0 ]
  local bad
  for bad in '{slots: 0, weekly_ceiling_percent: 85}' '{slots: 99, weekly_ceiling_percent: 85}' \
             '{slots: 1, weekly_ceiling_percent: 0}' '{slots: 1, weekly_ceiling_percent: 101}' \
             '{slots: 1, models: [opus], weekly_ceiling_percent: 85}' '{slots: 1, models: [], weekly_ceiling_percent: 85}' \
             '{slots: 1, weekly_ceiling_percent: 85, extra: 1}' '{slots: 1}' '2'; do
    directives "$VALID"$'\noverrides:\n  - {key: lift_budget_rung, value: '"$bad"$', until: "2099-01-01T00:00:00+11:00", reason: r}'
    run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
    [ "$status" -eq 1 ]
    [[ "$output" == *"lift_budget_rung"* ]]
  done
}

@test "directives: max_slots below the sum of host_caps passes (host_caps are per-host limits under the total)" {
  directives "${VALID/max_slots: 3/max_slots: 2}"$'\nhost_caps:\n  wsl2: 2\n  homelab: 1'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 0 ]
}

@test "directives: the real file holds no value a reader could take for the directives (#1154)" {
  if grep -qE '^(max_slots|cadence_minutes|repo_holds|take_next|version):' "$REPO_ROOT/envs/wsl2/afk/directives.md"; then return 1; fi
}

# trunk_repos (example_conf#1018, dropped by example_conf#1423): no longer a key. A record that
# carries it is an unknown key, and a Keys row for it is an unknown key too.

@test "directives: a record carrying trunk_repos fails as an unknown key (example_conf#1423)" {
  directives "$VALID"$'\ntrunk_repos: []'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"unknown key: trunk_repos"* ]]
}

@test "directives: a Keys row for trunk_repos fails: the checker no longer knows the key (example_conf#1423)" {
  local rows="" k
  for k in version cadence_minutes max_slots repo_holds take_next ordering max_load max_io_pressure max_memory_pressure reserve_percent host_caps host_gates pr_flow_repos budget_exempt_repos budget_exempt_issues budget_exempt_slots order_groups map_order overrides awaiting_ci_cap pace_slot_bonus w1_cap worker_model_default standing_orders owner_quiet_hours priority trunk_repos; do
    rows+="| \`$k\` | m |"$'\n'
  done
  pointer "$rows"
  run python3 "$FIX/tests/check_directives.py"
  [ "$status" -eq 1 ]
  [[ "$output" == *"trunk_repos"* ]]
}

# pr_flow_repos (example_conf#1185, retired by example_conf#1763): still valid in a record, read by nothing.

@test "directives: pr_flow_repos absent, empty or a list of owner/repo strings passes" {
  local extra
  for extra in '' $'\npr_flow_repos: []' $'\npr_flow_repos:\n  - deanjstone/budget\n  - deanjstone/example_app_1'; do
    directives "$VALID$extra"
    run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
    [ "$status" -eq 0 ] || { echo "case: rejected: $extra" >&2; return 1; }
  done
}

@test "directives: a malformed pr_flow_repos entry or shape fails" {
  local bad
  for bad in $'\n  - budget' $'\n  - deanjstone/budget#4' $'\n  - 12' $'\n  - deanjstone/a/b'; do
    directives "$VALID"$'\npr_flow_repos:'"$bad"
    run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
    [ "$status" -eq 1 ] || { echo "case: accepted pr_flow_repos entry: $bad" >&2; return 1; }
    [[ "$output" == *"pr_flow_repos[0]: must be owner/repo"* ]] || { echo "case: no message for: $bad" >&2; return 1; }
  done
  for bad in 'deanjstone/budget' '{a: b}' 'null'; do
    directives "$VALID"$'\npr_flow_repos: '"$bad"
    run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
    [ "$status" -eq 1 ] || { echo "case: accepted pr_flow_repos: $bad" >&2; return 1; }
    [[ "$output" == *"pr_flow_repos must be a list"* ]] || { echo "case: no message for: $bad" >&2; return 1; }
  done
}

# budget_exempt_repos (example_conf#1026): trunk-trial repos whose slots skip only the
# budget ladder's cut of the slot cap. Absent means none.

@test "directives: budget_exempt_repos absent passes" {
  directives "$VALID"
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 0 ]
}

@test "directives: an empty budget_exempt_repos list passes" {
  directives "$VALID"$'\nbudget_exempt_repos: []'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 0 ]
}

@test "directives: a budget_exempt_repos list of owner/repo strings passes" {
  directives "$VALID"$'\nbudget_exempt_repos:\n  - deanjstone/frontend'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 0 ]
}

@test "directives: a malformed budget_exempt_repos entry or shape fails" {
  local bad
  for bad in $'\n  - frontend' $'\n  - deanjstone/frontend#4' $'\n  - 12' $'\n  - ""' $'\n  - deanjstone/a/b'; do
    directives "$VALID"$'\nbudget_exempt_repos:'"$bad"
    run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
    [ "$status" -eq 1 ] || { echo "case: accepted budget_exempt_repos entry: $bad" >&2; return 1; }
    [[ "$output" == *"budget_exempt_repos[0]: must be owner/repo"* ]] || { echo "case: no message for budget_exempt_repos entry: $bad" >&2; return 1; }
  done
  for bad in 'deanjstone/frontend' '{a: b}' 'null'; do
    directives "$VALID"$'\nbudget_exempt_repos: '"$bad"
    run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
    [ "$status" -eq 1 ] || { echo "case: accepted budget_exempt_repos: $bad" >&2; return 1; }
    [[ "$output" == *"budget_exempt_repos must be a list"* ]] || { echo "case: no message for budget_exempt_repos: $bad" >&2; return 1; }
  done
}

# order_groups and map_order (example_conf#1057): the order `backlog-labels.py
# queue --takeable --ranked` applies, so a typo must fail here, not rank wrongly.

@test "directives: order_groups and map_order accept the known groups and owner/repo#N maps" {
  directives "$VALID"$'\norder_groups: [bug, security, homelab, map_child, rest]\nmap_order:\n  - deanjstone/argus#931\n  - deanjstone/context#295'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 0 ]
  directives "$VALID"$'\norder_groups: []\nmap_order: []'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 0 ]
}

@test "directives: order_groups rejects an unknown group, a repeat and a non-list" {
  local bad
  for bad in '[bug, bugs]' '[bug, bug]' 'bug' '[1]' 'null'; do
    directives "$VALID"$'\norder_groups: '"$bad"
    run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
    [ "$status" -eq 1 ] || { echo "case: accepted order_groups: $bad" >&2; return 1; }
    [[ "$output" == *"order_groups"* ]] || { echo "case: no message for order_groups: $bad" >&2; return 1; }
  done
}

@test "directives: map_order rejects a malformed ref, a repeat and a non-list" {
  local bad
  for bad in '[argus#1]' '[deanjstone/argus]' '[deanjstone/argus#0]' '[deanjstone/argus#1, deanjstone/argus#1]' 'deanjstone/argus#1' 'null'; do
    directives "$VALID"$'\nmap_order: '"$bad"
    run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
    [ "$status" -eq 1 ] || { echo "case: accepted map_order: $bad" >&2; return 1; }
    [[ "$output" == *"map_order"* ]] || { echo "case: no message for map_order: $bad" >&2; return 1; }
  done
}

# overrides (example_conf#1096): time-boxed owner orders. Absent is empty; a live or
# an expired entry must both validate, so a stale entry cannot hide a typo.

OVERRIDE_OK=$'overrides:\n  - key: max_slots\n    value: 1\n    until: 2026-11-04T18:00:00+11:00\n    reason: "Owner, 4 Nov 2026 11:00 AEDT: limit to one slot"'

@test "directives: a file with no overrides key passes" {
  directives "$VALID"
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 0 ]
}

@test "directives: an empty overrides list passes" {
  directives "$VALID"$'\noverrides: []'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 0 ]
}

@test "directives: a live override of each allowed key passes" {
  directives "$VALID"$'\nhost_caps:\n  wsl2: 2\noverrides:\n  - {key: max_slots, value: 1, until: "2099-01-01T00:00:00+11:00", reason: r1}\n  - {key: host_caps, value: {wsl2: 0}, until: "2099-01-01T00:00:00+11:00", reason: r2}\n  - {key: max_load, value: 3, until: "2099-01-01T00:00:00+11:00", reason: r3}\n  - {key: max_memory_pressure, value: 10, until: "2099-01-01T00:00:00+11:00", reason: r4}\n  - {key: max_io_pressure, value: 30, until: "2099-01-01T00:00:00+11:00", reason: r5}\n  - {key: repo_holds, value: [deanjstone/example_app_1], until: "2099-01-01T00:00:00+11:00", reason: r6}'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 0 ]
}

@test "directives: an unquoted ISO until with an offset passes" {
  directives "$VALID"$'\n'"$OVERRIDE_OK"
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 0 ]
}

@test "directives: an expired override still validates and passes" {
  directives "$VALID"$'\noverrides:\n  - {key: max_slots, value: 1, until: "2020-01-01T00:00:00+11:00", reason: old}'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 0 ]
}

@test "directives: an expired override with a bad value fails" {
  directives "$VALID"$'\noverrides:\n  - {key: max_slots, value: 0, until: "2020-01-01T00:00:00+11:00", reason: old}'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"overrides[0]: max_slots must be a positive integer"* ]]
}

@test "directives: an override with an unknown key fails" {
  directives "$VALID"$'\noverrides:\n  - {key: cadence_minutes, value: 5, until: "2099-01-01T00:00:00+11:00", reason: r}'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"overrides[0]: key must be one of max_slots"* ]]
}

@test "directives: an override until without an offset, or a bare date, fails" {
  directives "$VALID"$'\noverrides:\n  - {key: max_slots, value: 1, until: "2099-01-01T00:00:00", reason: r}'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"overrides[0]: until must be an ISO date-time with an offset"* ]]
  directives "$VALID"$'\noverrides:\n  - {key: max_slots, value: 1, until: 2099-01-01, reason: r}'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"overrides[0]: until must be an ISO date-time with an offset"* ]]
}

@test "directives: an override with an empty reason fails" {
  directives "$VALID"$'\noverrides:\n  - {key: max_slots, value: 1, until: "2099-01-01T00:00:00+11:00", reason: ""}'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"overrides[0]: reason must be a non-empty string"* ]]
}

@test "directives: overrides that is not a list fails" {
  directives "$VALID"$'\noverrides: {key: max_slots}'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"overrides must be a list"* ]]
}

@test "directives: host_gates with a host override and a partial entry passes (#1097)" {
  directives "$VALID"$'\nmax_load: 6\nmax_memory_pressure: 20\nhost_gates:\n  homelab:\n    max_load: 10\n    max_io_pressure: 60\n  wsl2:\n    max_memory_pressure: 25'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 0 ]
}

@test "directives: a file without host_gates passes (#1097)" {
  directives "$VALID"$'\nmax_load: 6'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 0 ]
}

@test "directives: host_gates with an unknown host, an empty entry or a bad value fails (#1097)" {
  directives "$VALID"$'\nhost_gates:\n  mac:\n    max_load: 3'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"host_gates must be a mapping of wsl2 and/or homelab"* ]]
  directives "$VALID"$'\nhost_gates:\n  homelab: {}'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"host_gates.homelab must be a mapping of max_load"* ]]
  directives "$VALID"$'\nhost_gates:\n  homelab:\n    max_io_pressure: 150'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"host_gates.homelab.max_io_pressure must be a percentage"* ]]
}

@test "directives: host_gates quiet_window takes HH:MM-HH:MM, midnight-spanning included, and rejects a malformed one" {
  directives "$VALID"$'\nhost_gates:\n  wsl2:\n    quiet_window: "04:00-05:00"'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 0 ]
  directives "$VALID"$'\nhost_gates:\n  homelab:\n    quiet_window: "23:00-05:00"\n    max_load: 4'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 0 ]
  local bad
  for bad in '"04:00"' '"25:00-05:00"' '"04:00-04:00"' '"4:00-5:00"' '400'; do
    directives "$VALID"$'\nhost_gates:\n  wsl2:\n    quiet_window: '"$bad"
    run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
    [ "$status" -eq 1 ]
    [[ "$output" == *"host_gates.wsl2.quiet_window must be HH:MM-HH:MM"* ]]
  done
}

@test "directives: quiet_window is not an override key" {
  directives "$VALID"$'\noverrides:\n  - {key: quiet_window, value: "04:00-05:00", until: "2099-01-01T00:00:00+11:00", reason: r}'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"key must be one of"* ]]
}

@test "directives: every key the checker accepts has a Keys table row (#1097)" {
  local rows='| `version` | v |'$'\n'
  pointer
  run python3 "$FIX/tests/check_directives.py"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Keys table has no row for cadence_minutes"* ]]
  [[ "$output" == *"Keys table has no row for host_gates"* ]]
  [[ "$output" == *"Keys table has no row for overrides"* ]]
  [[ "$output" == *"Keys table has no row for pr_flow_repos"* ]]
}

@test "directives: a Keys table naming a key the checker does not know fails (#1097)" {
  local rows="" k
  for k in version cadence_minutes max_slots repo_holds take_next ordering max_load max_io_pressure max_memory_pressure reserve_percent host_caps host_gates pr_flow_repos budget_exempt_repos budget_exempt_issues budget_exempt_slots order_groups map_order overrides awaiting_ci_cap pace_slot_bonus w1_cap worker_model_default standing_orders owner_quiet_hours priority; do
    rows+="| \`$k\` | m |"$'\n'
  done
  pointer '| `max_loda` | typo |'$'\n'
  run python3 "$FIX/tests/check_directives.py"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Keys table row max_loda is not a directives key"* ]]
  [[ "$output" != *"has no row for"* ]]
}

@test "directives: priority.issues validates and a prose-only standing_orders pause exemption is rejected naming priority.issues (config#2616)" {
  directives "$VALID"$'\npriority:\n  maps: [acme-org/tracker#1]\n  labels: [efficiency:orchestrator]\n  issues:\n    - deanjstone/ex_mem_svc#198\n    - {issue: acme-org/config#2611, until: "2026-12-22T00:00:00+11:00"}\n  paused: true'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 0 ]
  directives "$VALID"$'\npriority:\n  issues: [deanjstone/argus#7]\n  paused: true'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 0 ]
  directives "$VALID"$'\npriority:\n  issues:\n    - {issue: deanjstone/argus#7, until: soon}\n  paused: true'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"priority.issues"* ]]
  directives "$VALID"$'\nstanding_orders:\n  - order: "deanjstone/argus#7 is exempt from the off-priority pause"\n    owner_quote: "exempt it"\n    at: "2026-12-21T13:01:00+11:00"'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"priority.issues"* ]]
}

@test "directives: standing_orders and owner_quiet_hours validate when valid and fail when malformed (example_conf#1623)" {
  directives "$VALID"$'\nstanding_orders:\n  - {order: "Keep Haiku", owner_quote: "Use Haiku", at: "2026-11-23T05:33:00+11:00"}\nowner_quiet_hours: "23:00-06:00"'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 0 ]
  directives "$VALID"$'\nstanding_orders:\n  - {order: "Missing quote", at: "2026-11-23T05:33:00+11:00"}'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"standing_orders[0]:"* ]]
  directives "$VALID"$'\nowner_quiet_hours: "22:00-22:00"'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"owner_quiet_hours"* ]]
}

# budget_exempt_issues (argus#60, example_conf#1651), budget_exempt_slots (argus#316),
# allow_lease_failover (argus#228): keys loop-state accepts that example_conf validates too.

@test "directives: budget_exempt_issues accepts owner/repo#N lists and rejects malformed entries (#1651)" {
  local good
  for good in '' $'\nbudget_exempt_issues: []' $'\nbudget_exempt_issues:\n  - acme-org/argus#60\n  - acme-org/config#1651'; do
    directives "$VALID$good"
    run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
    [ "$status" -eq 0 ] || { echo "case: rejected: $good" >&2; return 1; }
  done
  local bad
  for bad in $'\n  - argus#60' $'\n  - acme-org/argus' $'\n  - acme-org/argus#0' $'\n  - 12'; do
    directives "$VALID"$'\nbudget_exempt_issues:'"$bad"
    run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
    [ "$status" -eq 1 ] || { echo "case: accepted budget_exempt_issues entry: $bad" >&2; return 1; }
    [[ "$output" == *"budget_exempt_issues[0]: must be owner/repo#N"* ]] || { echo "case: no message for: $bad" >&2; return 1; }
  done
  for bad in 'acme-org/argus#60' '{a: b}' 'null'; do
    directives "$VALID"$'\nbudget_exempt_issues: '"$bad"
    run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
    [ "$status" -eq 1 ] || { echo "case: accepted budget_exempt_issues: $bad" >&2; return 1; }
    [[ "$output" == *"budget_exempt_issues must be a list"* ]] || { echo "case: no message for: $bad" >&2; return 1; }
  done
}

@test "directives: budget_exempt_slots accepts positive integers and rejects bad values (#1651)" {
  local good
  for good in '1' '2' '5'; do
    directives "$VALID"$'\nbudget_exempt_slots: '"$good"
    run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
    [ "$status" -eq 0 ] || { echo "case: rejected budget_exempt_slots: $good" >&2; return 1; }
  done
  local bad
  for bad in '0' '-1' '2.5' '"2"' 'two' '[2]' 'null' 'true' 'false'; do
    directives "$VALID"$'\nbudget_exempt_slots: '"$bad"
    run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
    [ "$status" -eq 1 ] || { echo "case: accepted budget_exempt_slots: $bad" >&2; return 1; }
    [[ "$output" == *"budget_exempt_slots must be a positive integer"* ]] || { echo "case: no message for: $bad" >&2; return 1; }
  done
}

@test "directives: an allow_lease_failover override takes only true (#1651)" {
  directives "$VALID"$'\noverrides:\n  - {key: allow_lease_failover, value: true, until: "2099-01-01T00:00:00+11:00", reason: r}'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 0 ]
  directives "$VALID"$'\noverrides:\n  - {key: allow_lease_failover, value: false, until: "2099-01-01T00:00:00+11:00", reason: r}'
  run python3 "$FIX/tests/check_directives.py" --record "$FIX/record.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"allow_lease_failover must be true"* ]]
}

# Vendored loop-state directive-keys.json check (example_conf#1651).

@test "directives: the committed key lists match vendored vendor/loop-state/directive-keys.json (#1651)" {
  [ -f "$REPO_ROOT/vendor/loop-state/directive-keys.json" ]
  run python3 "$REPO_ROOT/tests/check_directives.py" --keys
  [ "$status" -eq 0 ]
  [[ "$output" == *"OK: directive key lists match"* ]]
}

@test "directives: --keys fails and names the key and lacking side when directive-keys.json adds or drops a key (#1651)" {
  local keys_file="$FIX/custom-keys.json"
  cp "$REPO_ROOT/vendor/loop-state/directive-keys.json" "$keys_file"
  python3 - "$keys_file" <<'PY'
import json, sys
p = sys.argv[1]
data = json.load(open(p))
data["future_record_key"] = ["record"]
data["future_gate_key"] = ["host_gate"]
data["future_override_key"] = ["override"]
json.dump(data, open(p, "w"), indent=2)
PY
  run python3 "$FIX/tests/check_directives.py" --keys "$keys_file"
  [ "$status" -eq 1 ]
  [[ "$output" == *"record: future_record_key"*"example_conf"* ]]
  [[ "$output" == *"host_gates: future_gate_key"*"example_conf"* ]]
  [[ "$output" == *"overrides: future_override_key"*"example_conf"* ]]

  cp "$REPO_ROOT/vendor/loop-state/directive-keys.json" "$keys_file"
  python3 - "$keys_file" <<'PY'
import json, sys
p = sys.argv[1]
data = json.load(open(p))
del data["w1_cap"]
del data["quiet_window"]
del data["lift_budget_rung"]
json.dump(data, open(p, "w"), indent=2)
PY
  run python3 "$FIX/tests/check_directives.py" --keys "$keys_file"
  [ "$status" -eq 1 ]
  [[ "$output" == *"record: w1_cap"*"loop-state"* ]]
  [[ "$output" == *"host_gates: quiet_window"*"loop-state"* ]]
  [[ "$output" == *"overrides: lift_budget_rung"*"loop-state"* ]]
}

@test "directives: --keys fails when a known cross-repo lag entry is resolved and left stale (#1651)" {
  local keys_file="$FIX/resolved-keys.json"
  cp "$REPO_ROOT/vendor/loop-state/directive-keys.json" "$keys_file"
  python3 - "$keys_file" <<'PY'
import json, sys
p = sys.argv[1]
data = json.load(open(p))
data.pop("trunk_repos", None)
json.dump(data, open(p, "w"), indent=2)
PY
  run python3 "$FIX/tests/check_directives.py" --keys "$keys_file"
  [ "$status" -eq 1 ]
  [[ "$output" == *"trunk_repos"*"KNOWN_LOOP_STATE_ONLY"* ]]
}

@test "directives: --keys fails on a missing or malformed directive-keys.json (#1651)" {
  run python3 "$FIX/tests/check_directives.py" --keys "$FIX/missing.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"cannot read"* ]]
  printf 'not json\n' > "$FIX/bad.json"
  run python3 "$FIX/tests/check_directives.py" --keys "$FIX/bad.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"not JSON"* ]]
}

