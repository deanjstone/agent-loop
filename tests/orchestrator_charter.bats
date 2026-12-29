#!/usr/bin/env bats
#
# The merged orchestrator charter (example_conf#796): envs/wsl2/charters/orchestrator.md folds the AFK
# charter into Aquila's. The pins on it are rows of tests/orchestrator_charter_pins.txt, read by the one
# test below, which names every missing pin with its issue. A new pin is a row; a dropped pin is a
# deleted row, reviewed as one. The row format and the scope and op vocabulary are in that file's header.
#
# NOTE: scripts/lib.sh defines a run() helper that shadows bats' built-in `run`. This file does not use it.

load test_helper.bash
load worker_brief_helper.bash
load charter_helper.bash

setup() {
  declare -gA SCOPE_FILE=()
  REPO_ROOT="$(repo_root)"
  CHARTER_MAIN="$REPO_ROOT/envs/wsl2/charters/orchestrator.md"
  CHARTER="$(charter_with_docs)"
  OWNER_CHARTER="$REPO_ROOT/envs/wsl2/charters/aquila.md"
  PINS="$REPO_ROOT/tests/orchestrator_charter_pins.txt"
  BRIEF_FILE="$BATS_TEST_TMPDIR/worker-brief.md"
  worker_brief > "$BRIEF_FILE" < /dev/null
}

# A section is its text in the charter plus every on-demand file (example_conf#1684).
section() {
  section_main "$1"
  tick_docs_text
}

section_main() {
  sed -n "/^## $1\$/,/^## /p" "$CHARTER_MAIN"
}

owner_section() {
  sed -n "/^## $1\$/,/^## /p" "$OWNER_CHARTER"
}

filling_slot_text() {
  sed -n '/^## Filling a slot/,/^\*\*Launch:\*\*/p' "$CHARTER_MAIN"
  tick_docs_text
}

base_text() {
  case "$1" in
    charter) cat "$CHARTER" ;;
    main) cat "$CHARTER_MAIN" ;;
    owner) cat "$OWNER_CHARTER" ;;
    brief) cat "$BRIEF_FILE" ;;
    filling) filling_slot_text ;;
    sec:*) section "${1#sec:}" ;;
    msec:*) section_main "${1#msec:}" ;;
    osec:*) owner_section "${1#osec:}" ;;
    file:*) cat "$REPO_ROOT/${1#file:}" 2>/dev/null || true ;;
    *) echo "unknown scope: $1" >&2; return 1 ;;
  esac
}

# Each base scope renders once per run into a file under BATS_TEST_TMPDIR. scope_text leaves SCOPED at
# the file holding the scope's text, after its filters; pin_holds greps that file. Pins run in this
# shell, so a row costs a grep, not a subshell.
load_base() {
  if [ -z "${SCOPE_FILE[$1]+set}" ]; then
    SCOPE_FILE[$1]="$BATS_TEST_TMPDIR/base-$(( ${#SCOPE_FILE[@]} + 1 ))"
    base_text "$1" > "${SCOPE_FILE[$1]}"
  fi
}

# scope_text SCOPE: sets SCOPED to the file holding the scope text with each |filter applied in turn.
scope_text() {
  local -a parts
  local filter spec_block range step marker text
  IFS='|' read -r -a parts <<< "$1"
  load_base "${parts[0]}"
  SCOPED="${SCOPE_FILE[${parts[0]}]}"
  for filter in "${parts[@]:1}"; do
    step="$BATS_TEST_TMPDIR/step-$RANDOM-$RANDOM"
    case "$filter" in
      grep:*) grep -F -- "${filter#grep:}" "$SCOPED" > "$step" || true ;;
      grepE:*) grep -E -- "${filter#grepE:}" "$SCOPED" > "$step" || true ;;
      from:*) sed -n "/${filter#from:}/,\$p" "$SCOPED" > "$step" ;;
      block:*)
        spec_block="${filter#block:}"
        sed -n "/${spec_block%%@@*}/,/${spec_block#*@@}/p" "$SCOPED" > "$step"
        ;;
      after:*)
        marker="${filter#after:}"
        text="$(cat "$SCOPED")"
        printf '%s\n' "${text#*"$marker"}" > "$step"
        ;;
      lines:*)
        range="${filter#lines:}"
        sed -n "${range/-/,}p" "$SCOPED" > "$step"
        ;;
      head:*) head -n "${filter#head:}" "$SCOPED" > "$step" ;;
      *) echo "unknown filter: $filter" >&2; return 1 ;;
    esac
    SCOPED="$step"
  done
}

# check:toolsearch, on the Tick checklist's one **Tool loading** line.
check_toolsearch() {
  local line list entries name
  scope_text 'sec:Tick checklist|grep:**Tool loading**' || return 1
  line="$(cat "$SCOPED")"
  grep -qF '`ToolSearch`' <<< "$line" || return 1
  list="$(grep -oE 'select:[^` ]+' <<< "$line")"
  [ "$(wc -l <<< "$list")" -eq 1 ] || return 1
  entries="$(tr ',' '\n' <<< "${list#select:}")"
  [ "$(sort <<< "$entries" | uniq -d | wc -l)" -eq 0 ] || return 1
  [ "$(grep -c '^$' <<< "$entries")" -eq 0 ] || return 1
  [ "$(wc -l <<< "$entries")" -ge 20 ] || return 1
  for name in mcp__loop-state__tick_gate mcp__loop-state-afk__tick_gate mcp__loop-state__status_tick \
    mcp__loop-state__lease_read mcp__sample_board__promotion_flag_raise mcp__t3-code__t3_thread_configure \
    mcp__t3-code__t3_thread_send Monitor; do
    grep -qF "$name" <<< "$list" || return 1
  done
  while IFS= read -r name; do
    grep -qF "\`${name##*__}\`" "$CHARTER" || return 1
  done < <(grep '^mcp__loop-state' <<< "$entries")
}

# pin_holds SCOPE OP PATTERN: 0 when the pin holds.
pin_holds() {
  local scope="$1" op="$2" pattern="$3" first second a b line
  case "$op" in
    exists) [ -f "$REPO_ROOT/${scope#file:}" ]; return ;;
    check:toolsearch) check_toolsearch; return ;;
  esac
  scope_text "$scope" || return 1
  case "$op" in
    has) grep -qF -- "$pattern" "$SCOPED" ;;
    hasi) grep -qiF -- "$pattern" "$SCOPED" ;;
    lacks) ! grep -qF -- "$pattern" "$SCOPED" ;;
    re) grep -qE -- "$pattern" "$SCOPED" ;;
    relacks) ! grep -qE -- "$pattern" "$SCOPED" ;;
    relacksi) ! grep -qiE -- "$pattern" "$SCOPED" ;;
    count:*) [ "$(grep -cF -- "$pattern" "$SCOPED" || true)" -eq "${op#count:}" ] ;;
    countge:*) [ "$(grep -cF -- "$pattern" "$SCOPED" || true)" -ge "${op#countge:}" ] ;;
    countre:*) [ "$(grep -cE -- "$pattern" "$SCOPED" || true)" -eq "${op#countre:}" ] ;;
    before)
      first="${pattern%%@@*}"
      second="${pattern#*@@}"
      a="$(grep -nF -- "$first" "$SCOPED" | head -n 1 | cut -d: -f1)"
      b="$(grep -nF -- "$second" "$SCOPED" | head -n 1 | cut -d: -f1)"
      [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]
      ;;
    linestarts:*)
      line="$(sed -n "${op#linestarts:}p" "$SCOPED")"
      [[ "$line" == "$pattern"* ]]
      ;;
    lines-lt:*) [ "$(wc -l < "$SCOPED")" -lt "${op#lines-lt:}" ] ;;
    *) echo "unknown op: $op" >&2; return 1 ;;
  esac
}

@test "every orchestrator charter pin in tests/orchestrator_charter_pins.txt holds; a missing pin is named with its issue" {
  local row scope op pattern issue total=0 missing=0
  while IFS= read -r row; do
    case "$row" in ''|'#'*) continue ;; esac
    scope="${row%% ||| *}"
    row="${row#* ||| }"
    op="${row%% ||| *}"
    row="${row#* ||| }"
    pattern="${row%% ||| *}"
    issue="${row#* ||| }"
    total=$((total + 1))
    if ! pin_holds "$scope" "$op" "$pattern" < /dev/null; then
      missing=$((missing + 1))
      echo "missing pin [$issue]: $scope $op $pattern"
    fi
  done < "$PINS"
  echo "$total pins checked, $missing missing"
  [ "$missing" -eq 0 ]
}
