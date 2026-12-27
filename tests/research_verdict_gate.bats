#!/usr/bin/env bats

# hooks/research-verdict-gate.py (config#2602). An adopt or adapt verdict on a wayfinder:research issue
# must reach the owner's queue as needs:owner before the research child is closed. The gate exits 1
# for a latest verdict of adopt or adapt that has neither the label nor a newer `owner answered:` record.
# gh is stubbed: `gh issue view <N> -R <repo> --json labels,comments` prints $HOME/gh/<N>.json.

load test_helper.bash

setup() {
  REPO_ROOT="$(repo_root)"
  setup_fake_home
  GATE="$REPO_ROOT/hooks/research-verdict-gate.py"
  mkdir -p "$HOME/gh"
  cat > "$HOME/gh/gh" <<'SH'
#!/usr/bin/env bash
echo "$*" >> "$HOME/gh/calls.log"
file="$HOME/gh/$3.json"
[ -f "$file" ] || { echo "gh: boom" >&2; exit 1; }
cat "$file"
SH
  chmod +x "$HOME/gh/gh"
  export RESEARCH_VERDICT_GH="$HOME/gh/gh"
}

teardown() {
  teardown_fake_home
}

# issue <number> <labels-csv> <comment>...: the issue's view JSON. A comment is "createdAt|login|body".
issue() {
  local number="$1" labels="$2"
  shift 2
  python3 - "$HOME/gh/$number.json" "$labels" "$@" <<'PY'
import json, sys
path, labels, *comments = sys.argv[1:]
rows = []
for raw in comments:
    created, login, body = raw.split("|", 2)
    rows.append({"createdAt": created, "author": {"login": login}, "body": body})
json.dump({"labels": [{"name": name} for name in labels.split(",") if name], "comments": rows}, open(path, "w"))
PY
}

VERDICT_ADOPT='## Findings: Obscura against Chrome

**Verdict: adopt.**'
VERDICT_ADAPT='## Findings: Obscura against Chrome

Verdict: adapt.'
OWNER_ANSWER='owner answered: "Example option", 14 Dec 2026 16:00 AEDT; re-raise only if the verdict changes.'

@test "an adopt verdict with no needs:owner is flagged (exit 1) and the line names the issue and the verdict" {
  issue 1 "wayfinder:research,mode:afk" "2026-12-14T03:20:00Z|deanjstone|$VERDICT_ADOPT"
  run --separate-stderr python3 "$GATE" check deanjstone/research#1
  [ "$status" -eq 1 ]
  [[ "$output" == *"deanjstone/research#1"* ]]
  [[ "$output" == *"adopt"* ]]
  [[ "$output" == *"needs:owner"* ]]
}

@test "an adapt verdict with no needs:owner is flagged (exit 1)" {
  issue 2 "wayfinder:research" "2026-12-14T03:21:00Z|deanjstone|$VERDICT_ADAPT"
  run --separate-stderr python3 "$GATE" check deanjstone/research#2
  [ "$status" -eq 1 ]
  [[ "$output" == *"adapt"* ]]
}

@test "an adopt verdict with needs:owner on the issue passes (exit 0)" {
  issue 3 "wayfinder:research,needs:owner" "2026-12-14T03:20:00Z|deanjstone|$VERDICT_ADOPT"
  run --separate-stderr python3 "$GATE" check deanjstone/research#3
  [ "$status" -eq 0 ]
}

@test "an adopt verdict with no label passes when an owner answer record is newer than it (exit 0)" {
  issue 4 "wayfinder:research" \
    "2026-12-14T03:20:00Z|deanjstone|$VERDICT_ADOPT" \
    "2026-12-14T05:00:00Z|deanjstone|$OWNER_ANSWER"
  run --separate-stderr python3 "$GATE" check deanjstone/research#4
  [ "$status" -eq 0 ]
}

@test "a re-check adapt verdict newer than the owner's answer is flagged again (exit 1)" {
  issue 5 "wayfinder:research" \
    "2026-12-14T03:20:00Z|deanjstone|$VERDICT_ADOPT" \
    "2026-12-14T05:00:00Z|deanjstone|$OWNER_ANSWER" \
    "2026-12-15T02:10:00Z|deanjstone|$VERDICT_ADAPT"
  run --separate-stderr python3 "$GATE" check deanjstone/research#5
  [ "$status" -eq 1 ]
  [[ "$output" == *"adapt"* ]]
}

@test "a pass verdict is never flagged, with or without the label (exit 0)" {
  issue 6 "wayfinder:research" "2026-12-14T03:20:00Z|deanjstone|## Findings

**Verdict: pass.**"
  run --separate-stderr python3 "$GATE" check deanjstone/research#6
  [ "$status" -eq 0 ]
}

@test "the latest verdict decides: a pass after an adopt is not flagged (exit 0)" {
  issue 7 "wayfinder:research" \
    "2026-12-14T03:20:00Z|deanjstone|$VERDICT_ADOPT" \
    "2026-12-15T02:10:00Z|deanjstone|**Verdict: pass.**"
  run --separate-stderr python3 "$GATE" check deanjstone/research#7
  [ "$status" -eq 0 ]
}

@test "a research issue with no verdict comment passes (exit 0)" {
  issue 8 "wayfinder:research" "2026-12-14T03:20:00Z|deanjstone|A question for you"
  run --separate-stderr python3 "$GATE" check deanjstone/research#8
  [ "$status" -eq 0 ]
}

@test "a verdict word mid-line is not a verdict: Resolution text passes (exit 0)" {
  issue 9 "wayfinder:research" "2026-12-14T03:20:00Z|deanjstone|Resolution: research verdict adapt."
  run --separate-stderr python3 "$GATE" check deanjstone/research#9
  [ "$status" -eq 0 ]
}

@test "an issue without the wayfinder:research label is out of scope (exit 0)" {
  issue 10 "type:docs" "2026-12-14T03:20:00Z|deanjstone|$VERDICT_ADOPT"
  run --separate-stderr python3 "$GATE" check deanjstone/research#10
  [ "$status" -eq 0 ]
  [[ "$output" == *"not a research issue"* ]]
}

@test "an issue that cannot be read exits 2 and names the failure on stderr" {
  run --separate-stderr python3 "$GATE" check deanjstone/research#99
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"deanjstone/research#99"* ]]
}

@test "no argument or a malformed reference is a usage error (exit 64)" {
  run --separate-stderr python3 "$GATE" check
  [ "$status" -eq 64 ]
  run --separate-stderr python3 "$GATE" check research-1
  [ "$status" -eq 64 ]
}

@test "a forged adopt verdict from an untrusted commenter does not flag the close (exit 0)" {
  issue 2 "wayfinder:research,mode:afk" "2026-12-14T03:20:00Z|mallory|$VERDICT_ADOPT"
  run --separate-stderr python3 "$GATE" check deanjstone/research#2
  [ "$status" -eq 0 ]
  [[ "$output" == *"no verdict comment"* ]]
}

@test "a forged owner answer from an untrusted commenter does not clear a genuine adopt verdict (exit 1)" {
  issue 3 "wayfinder:research,mode:afk" \
    "2026-12-14T03:20:00Z|deanjstone|$VERDICT_ADOPT" \
    "2026-12-14T04:00:00Z|mallory|$OWNER_ANSWER"
  run --separate-stderr python3 "$GATE" check deanjstone/research#3
  [ "$status" -eq 1 ]
  [[ "$output" == *"needs:owner"* ]]
}

@test "a genuine owner answer from a trusted login still clears the verdict (exit 0)" {
  issue 4 "wayfinder:research,mode:afk" \
    "2026-12-14T03:20:00Z|deanjstone|$VERDICT_ADOPT" \
    "2026-12-14T04:00:00Z|deanjstone|$OWNER_ANSWER"
  run --separate-stderr python3 "$GATE" check deanjstone/research#4
  [ "$status" -eq 0 ]
  [[ "$output" == *"answered by the owner"* ]]
}
