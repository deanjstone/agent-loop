load test_helper.bash

bats_require_minimum_version 1.5.0

# hooks/backlog-labels.py: the label tables read from labels/labels.json, `sync`
# (the one label writer, example_conf#1323), the label readers and the sweep
# (example_conf#566). The board -> labels sync and the board/label count check went
# with project board 2 (example_conf#574).

setup() {
  REPO_ROOT="$(repo_root)"
  SCRIPT="$REPO_ROOT/hooks/backlog-labels.py"
  setup_fake_home
  mkdir -p "$HOME/comments" "$HOME/bin" "$HOME/labels" "$HOME/search" "$HOME/issues" "$HOME/issues-fail" "$HOME/issues-by-label"
  export GH_BIN="$HOME/bin/gh"
  export BACKLOG_LABELS_PACE=0 BACKLOG_LABELS_BACKOFF=0
  export BACKLOG_SYNC_LOG="$HOME/sync-log.jsonl"
  # Placement (#629): a fixed clock, and a stubbed claude that answers from
  # $HOME/claude-reply.json (default: Later) and logs each prompt.
  export BACKLOG_NOW="2026-10-16T12:00:00Z"
  # queue --takeable reads loop-state's slots (#1530); the tests read a saved slot_list result.
  export BACKLOG_SLOTS="$HOME/slots.json"
  echo '{"slots":[]}' >"$BACKLOG_SLOTS"
  export CLAUDE_BIN="$HOME/bin/claude"
  make_claude
  repos "deanjstone/argus"
  echo '{"data":{"search":{"issueCount":0,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}' >"$HOME/search.json"
  make_gh
}

teardown() {
  teardown_fake_home
}

# Fake gh. Every call's argv goes to $HOME/gh-calls.txt. A file $HOME/rate-limit
# holding N makes the next N calls fail as a secondary rate limit would.
make_gh() {
  cat >"$GH_BIN" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$HOME/gh-calls.txt"
if [ -s "$HOME/rate-limit" ]; then
  n=\$(cat "$HOME/rate-limit"); echo \$((n - 1)) >"$HOME/rate-limit"
  [ "\$n" -le 1 ] && rm -f "$HOME/rate-limit"
  echo "gh: You have exceeded a secondary rate limit (HTTP 403)" >&2; exit 1
fi
case "\$1 \$2" in
  "api --paginate")
    case "\$3" in
      user/repos*) python3 -c 'import json,sys; [print(json.dumps(r)) for r in json.load(open(sys.argv[1]))]' "$HOME/repos.json" ;;
      orgs/*/repos*) o=\${3#orgs/}; o=\${o%%/*}; f="$HOME/org-repos-\$o.json"
        [ ! -f "\$f" ] || python3 -c 'import json,sys; [print(json.dumps(r)) for r in json.load(open(sys.argv[1]))]' "\$f" ;;
      repos/*/issues/*/comments*) r=\${3#repos/}; r=\${r%/issues/*}; n=\${3#*/issues/}; n=\${n%%/*}; f="$HOME/comments/\$(echo "\$r" | tr / _)#\$n.json"
        [ -f "$HOME/comments-fail" ] && { echo "gh: HTTP 502: Bad Gateway" >&2; exit 1; }
        [ ! -f "\$f" ] || python3 -c 'import json,sys; [print(json.dumps(r)) for r in json.load(open(sys.argv[1]))]' "\$f" ;;
      repos/*/issues/*/events*) r=\${3#repos/}; r=\${r%/events*}; f="$HOME/events/\$(echo "\$r" | tr / _).json"
        [ ! -f "\$f" ] || python3 -c 'import json,sys; [print(json.dumps(r)) for r in json.load(open(sys.argv[1]))]' "\$f" ;;
      repos/*/issues\?*) r=\${3#repos/}; r=\${r%%/issues*}; k=\$(echo "\$r" | tr / _)
        echo "start \$r" >>"$HOME/inflight.log"; [ ! -f "$HOME/slow" ] || sleep 0.3
        echo "end \$r" >>"$HOME/inflight.log"
        [ ! -f "$HOME/issues-fail/\$k" ] || { echo "gh: HTTP 502: Bad Gateway" >&2; exit 1; }
        lbl=\$(printf '%s' "\$3" | sed -n 's/.*labels=\([^&]*\).*/\1/p')
        f="$HOME/issues/\$k.json"; [ -z "\$lbl" ] || [ ! -f "$HOME/issues-by-label/\$k/\$lbl.json" ] || f="$HOME/issues-by-label/\$k/\$lbl.json"
        [ ! -f "\$f" ] || python3 -c 'import json,sys; [print(json.dumps(r)) for r in json.load(open(sys.argv[1]))]' "\$f" ;;
      repos/*/labels*) r=\${3#repos/}; r=\${r%/labels*}; f="$HOME/labels/\$(echo "\$r" | tr / _).json"
        [ ! -f "\$f" ] || python3 -c 'import json,sys; [print(json.dumps(r)) for r in json.load(open(sys.argv[1]))]' "\$f" ;;
    esac ;;
  "api graphql")
    q=\$(printf '%s\n' "\$@" | sed -n 's/^q=//p')
    r=\$(printf '%s' "\$q" | sed -n 's/.*repo:\([^ ]*\).*/\1/p' | tr / _)
    if [ -z "\$r" ]; then cat "$HOME/search.json"
    elif [ -f "$HOME/search-repo/\$r.json" ]; then cat "$HOME/search-repo/\$r.json"
    else echo '{"data":{"search":{"issueCount":0,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}'; fi ;;
  "api -X")
    case "\$3 \$4" in
      "GET search/issues") label=\$(printf '%s' "\$*" | sed -n 's/.*label:"\([^"]*\)".*/\1/p'); cat "$HOME/search/\$label" 2>/dev/null || echo 0 ;;
      *) exit 0 ;;
    esac ;;
  *) echo "unexpected: \$*" >&2; exit 1 ;;
esac
SH
  chmod +x "$GH_BIN"
}

# repos name ... -> repo list payload (name:fork / name:archived flags allowed)
repos() {
  python3 - "$@" >"$HOME/repos.json" <<'PY'
import json, sys
out = []
for spec in sys.argv[1:]:
    name, _, flag = spec.partition(":")
    out.append({"full_name": name, "owner": {"login": name.split("/")[0]},
                "fork": flag == "fork", "archived": flag == "archived"})
print(json.dumps(out))
PY
}

# org_repos ORG name ... -> the org's repo list payload (same flags as repos)
org_repos() {
  local org="$1"; shift
  python3 - "$org" "$@" >"$HOME/org-repos-$org.json" <<'PY'
import json, sys
org, out = sys.argv[1], []
for spec in sys.argv[2:]:
    name, _, flag = spec.partition(":")
    out.append({"full_name": name, "owner": {"login": org}, "fork": flag == "fork", "archived": flag == "archived"})
print(json.dumps(out))
PY
}

# all_labels repo -> the repo already has every label the file lists for it, matching
all_labels() {
  python3 - "$REPO_ROOT/hooks" "$1" >"$HOME/labels/$(echo "$1" | tr / _).json" <<'PY'
import json, sys
import importlib.util
spec = importlib.util.spec_from_file_location("bl", sys.argv[1] + "/backlog-labels.py")
bl = importlib.util.module_from_spec(spec); spec.loader.exec_module(bl)
print(json.dumps([{"name": n, "color": l["color"], "description": l["description"]}
                  for n, l in bl.desired_labels(sys.argv[2]).items()]))
PY
}

# label_count repo -> how many labels the file lists for it
label_count() {
  python3 - "$REPO_ROOT/hooks" "$1" <<'PY'
import sys
import importlib.util
spec = importlib.util.spec_from_file_location("bl", sys.argv[1] + "/backlog-labels.py")
bl = importlib.util.module_from_spec(spec); spec.loader.exec_module(bl)
print(len(bl.desired_labels(sys.argv[2])))
PY
}

# edit_labels repo <python statement on `labels`, a list of {name,color,description}>
edit_labels() {
  python3 - "$HOME/labels/$(echo "$1" | tr / _).json" "$2" <<'PY'
import json, sys
path, code = sys.argv[1:3]
labels = json.load(open(path))
exec(code)
json.dump(labels, open(path, "w"))
PY
}

drop_label() { edit_labels "$1" "labels[:] = [l for l in labels if l['name'] != '$2']"; }
add_label() {  # repo name [color] [description]
  edit_labels "$1" "labels.append({'name': '$2', 'color': '${3:-ededed}', 'description': '${4:-}'})"
}
rename_label() {  # repo old new: the repo has `new` under its old name, with GitHub's old colour
  edit_labels "$1" "next(l for l in labels if l['name'] == '$2').update(name='$3', color='ee0701', description='old')"
}

# label_items repo label spec... -> the items carrying `label` (spec: N, or N+other,other for more labels)
label_items() {
  local repo="$1" label="$2"; shift 2
  mkdir -p "$HOME/issues-by-label/$(echo "$repo" | tr / _)"
  python3 - "$HOME/issues-by-label/$(echo "$repo" | tr / _)/$label.json" "$label" "$@" <<'PY'
import json, sys
path, label, specs = sys.argv[1], sys.argv[2], sys.argv[3:]
items = []
for spec in specs:
    number, _, others = spec.partition("+")
    names = [label] + [o for o in others.split(",") if o]
    items.append({"number": int(number), "labels": [{"name": n} for n in names]})
json.dump(items, open(path, "w"))
PY
}

writes() {
  grep -E "^api -X (POST|PATCH|DELETE)" "$HOME/gh-calls.txt" 2>/dev/null || true
}

@test "repos: non-archived non-forks, minus exclusions, plus example_app_9" {
  repos "deanjstone/argus" "other-org/example_app_2" "deanjstone/example_app_11" "deanjstone/old:archived" \
        "deanjstone/t3code:fork" "deanjstone/example_app_9:fork"
  run python3 "$SCRIPT" repos
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'deanjstone/argus\ndeanjstone/example_app_9')" ]
}

# --- the tables come from labels/labels.json (example_conf#1323) ---

@test "labels file: a missing or unreadable file stops every command with a clear error" {
  BACKLOG_LABELS_FILE="$HOME/none.json" run python3 "$SCRIPT" repos
  [ "$status" -eq 1 ]
  [[ "$output" == *"cannot read the label file $HOME/none.json"* ]]
  echo '{"version": 2}' >"$HOME/v2.json"
  BACKLOG_LABELS_FILE="$HOME/v2.json" run python3 "$SCRIPT" repos
  [ "$status" -eq 1 ]
  [[ "$output" == *"not a version 1 label file"* ]]
}

@test "labels file: a colour changed in the file is what sync plans, not a literal in the script" {
  all_labels deanjstone/argus
  sed 's/"b60205"/"111111"/' "$REPO_ROOT/labels/labels.json" >"$HOME/changed.json"
  BACKLOG_LABELS_FILE="$HOME/changed.json" run python3 "$SCRIPT" sync --repo deanjstone/argus
  [ "$status" -eq 0 ]
  [[ "$output" == *"dry-run: would fix wave:w1 in deanjstone/argus"* ]]
  [[ "$output" == *"1 fix"* ]]
}

# --- sync (example_conf#1323) ---

@test "sync: a dry run is the default; it prints the plan, writes nothing and leaves no run log" {
  run python3 "$SCRIPT" sync --repo deanjstone/argus
  [ "$status" -eq 0 ]
  [ -z "$(writes)" ]
  [ ! -e "$BACKLOG_SYNC_LOG" ]
  [[ "$output" == *"== deanjstone/argus: $(label_count deanjstone/argus) write(s)"* ]]
  [[ "$output" == *"dry-run: would create wave:w1 in deanjstone/argus"* ]]
  [[ "$output" == *"dry run: nothing written"* ]]
  [[ "$output" == *"cap 400 an hour, 0 used in the last hour"* ]]
}

@test "sync --confirm: creates every missing label with one write each, argus's areas included and example_app_6's not, each in the run log" {
  n="$(label_count deanjstone/argus)"
  run python3 "$SCRIPT" sync --repo deanjstone/argus --confirm
  [ "$status" -eq 0 ]
  [ "$(writes | grep -c '^api -X POST repos/deanjstone/argus/labels -f name=')" -eq "$n" ]
  writes | grep -qx "api -X POST repos/deanjstone/argus/labels -f name=needs:owner -f color=d876e3 -f description=Blocked right now on the owner's answer"
  writes | grep -q 'name=type:bug -f color=d73a4a'
  writes | grep -q 'name=steer:next -f color=ff7619'
  writes | grep -q 'name=area:brrr '
  ! writes | grep -q 'area:shell'
  ! writes | grep -q 'name=wave:triage'
  ! writes | grep -q 'name=mode:both'
  ! writes | grep -qE 'name=(change|agent):'
  [[ "$output" == *"$n write(s) made"* ]]
  [ "$(wc -l <"$BACKLOG_SYNC_LOG")" -eq "$n" ]
  python3 - "$BACKLOG_SYNC_LOG" <<'PY'
import json, sys
lines = [json.loads(l) for l in open(sys.argv[1])]
assert all(set(l) >= {"ts", "repo", "op", "describe", "ok"} for l in lines), lines[0]
assert lines[0]["ts"] == "2026-10-16T12:00:00Z" and lines[0]["repo"] == "deanjstone/argus" and lines[0]["op"] == "create" and lines[0]["ok"] is True, lines[0]
PY
}

@test "sync: idempotent; a repo that has every label gets no writes and no log, and a label the file does not list is reported, never touched" {
  all_labels deanjstone/argus
  add_label deanjstone/argus "dependabot-extra"
  run python3 "$SCRIPT" sync --repo deanjstone/argus --confirm
  [ "$status" -eq 0 ]
  [ -z "$(writes)" ]
  [ ! -e "$BACKLOG_SYNC_LOG" ]
  [[ "$output" == *"0 write(s) made"* ]]
  [[ "$output" == *"not in labels.json, left alone: dependabot-extra"* ]]
}

@test "sync: fixes colour and description drift in place, paced, without recreating" {
  all_labels deanjstone/argus
  sed -i 's/"b60205"/"000000"/' "$HOME/labels/deanjstone_argus.json"
  # A sitecustomize on PYTHONPATH records each sleep instead of waiting.
  mkdir -p "$HOME/pace"
  cat >"$HOME/pace/sitecustomize.py" <<'PY'
import os, time
def _sleep(seconds):
    with open(os.environ["SLEEP_LOG"], "a") as log:
        log.write(str(seconds) + "\n")
time.sleep = _sleep
PY
  PYTHONPATH="$HOME/pace" SLEEP_LOG="$HOME/sleeps.txt" BACKLOG_LABELS_PACE=0.25 run python3 "$SCRIPT" sync --repo deanjstone/argus --confirm
  [ "$status" -eq 0 ]
  [ "$(writes)" = "api -X PATCH repos/deanjstone/argus/labels/wave%3Aw1 -f color=b60205 -f description=Backlog wave: W1 (current)" ]
  # One write, one pause of the configured length; the reads before it are not paced.
  [ "$(cat "$HOME/sleeps.txt")" = "0.25" ]
}

@test "sync: an old name is renamed in place, one PATCH that carries the colour and description, no create and no per-item write" {
  all_labels deanjstone/argus
  rename_label deanjstone/argus type:bug bug
  run python3 "$SCRIPT" sync --repo deanjstone/argus --confirm
  [ "$status" -eq 0 ]
  [ "$(writes)" = "api -X PATCH repos/deanjstone/argus/labels/bug -f new_name=type:bug -f color=d73a4a -f description=A defect: something broken" ]
  [[ "$output" == *"rename bug -> type:bug in deanjstone/argus"* ]]
  [[ "$output" == *"1 rename"* ]]
}

@test "sync: both the old and the new name exist: the new label is added to the items that lack it, then the old one is deleted" {
  all_labels deanjstone/argus
  add_label deanjstone/argus bug ee0701 "Something is not working"
  label_items deanjstone/argus bug 5 6+type:bug 7
  run python3 "$SCRIPT" sync --repo deanjstone/argus --confirm
  [ "$status" -eq 0 ]
  [ "$(writes)" = "$(printf 'api -X POST repos/deanjstone/argus/issues/5/labels -f labels[]=type:bug\napi -X POST repos/deanjstone/argus/issues/7/labels -f labels[]=type:bug\napi -X DELETE repos/deanjstone/argus/labels/bug')" ]
  [[ "$output" == *"merge bug into type:bug in deanjstone/argus: 2 item write(s), 1 item(s) already have it"* ]]
  [ "$(wc -l <"$BACKLOG_SYNC_LOG")" -eq 3 ]
}

@test "sync: a retired label no item carries is deleted; one items still carry is left until --delete-used" {
  all_labels deanjstone/argus
  add_label deanjstone/argus wontfix
  add_label deanjstone/argus question
  label_items deanjstone/argus question 3
  run python3 "$SCRIPT" sync --repo deanjstone/argus --confirm
  [ "$status" -eq 0 ]
  [ "$(writes)" = "api -X DELETE repos/deanjstone/argus/labels/wontfix" ]
  [[ "$output" == *"left question in deanjstone/argus: 1 item(s) still carry it (export them, then --delete-used)"* ]]
  rm -f "$HOME/gh-calls.txt"
  run python3 "$SCRIPT" sync --repo deanjstone/argus --confirm --delete-used
  [ "$status" -eq 0 ]
  [ "$(writes | sort)" = "$(printf 'api -X DELETE repos/deanjstone/argus/labels/question\napi -X DELETE repos/deanjstone/argus/labels/wontfix')" ]
}

@test "sync --only: ops outside the list are not planned; a rename-only label is neither renamed nor created (phase 3 of example_conf#1329)" {
  all_labels deanjstone/argus
  rename_label deanjstone/argus type:bug bug
  add_label deanjstone/argus invalid
  sed -i 's/"b60205"/"000000"/' "$HOME/labels/deanjstone_argus.json"
  run python3 "$SCRIPT" sync --repo deanjstone/argus --confirm --only create,fix,delete
  [ "$status" -eq 0 ]
  [ "$(writes | sort)" = "$(printf 'api -X DELETE repos/deanjstone/argus/labels/invalid\napi -X PATCH repos/deanjstone/argus/labels/wave%%3Aw1 -f color=b60205 -f description=Backlog wave: W1 (current)')" ]
  [[ "$output" == *"0 rename"* ]]
  [[ "$output" != *"type:bug"* ]]
}

@test "sync --only delete: only the deletes are planned, creates and fixes are left for a later batch" {
  echo '[]' >"$HOME/labels/deanjstone_argus.json"
  add_label deanjstone/argus invalid
  run python3 "$SCRIPT" sync --repo deanjstone/argus --confirm --only delete
  [ "$status" -eq 0 ]
  [ "$(writes)" = "api -X DELETE repos/deanjstone/argus/labels/invalid" ]
  [[ "$output" == *"0 create"* ]]
}

@test "sync --only: an unknown op is refused with exit 2 and nothing is read" {
  run python3 "$SCRIPT" sync --repo deanjstone/argus --only create,frobnicate
  [ "$status" -eq 2 ]
  [[ "$output" == *"--only: unknown op frobnicate"* ]]
  [ ! -e "$HOME/gh-calls.txt" ]
}

@test "sync --skip-label: a retired label named is not deleted and not reported, one not named still is" {
  all_labels deanjstone/argus
  add_label deanjstone/argus wontfix
  add_label deanjstone/argus question
  add_label deanjstone/argus invalid
  label_items deanjstone/argus question 3
  run python3 "$SCRIPT" sync --repo deanjstone/argus --confirm --skip-label wontfix --skip-label question
  [ "$status" -eq 0 ]
  [ "$(writes)" = "api -X DELETE repos/deanjstone/argus/labels/invalid" ]
  [[ "$output" != *"left question"* ]]
  [[ "$output" != *"not in labels.json, left alone"* ]]
}

@test "sync: the per-hour cap stops a run with exit 4, counts the run log across runs, and a later hour resumes" {
  run python3 "$SCRIPT" sync --repo deanjstone/argus --confirm --max-writes-per-hour 3
  [ "$status" -eq 4 ]
  [ "$(writes | wc -l | tr -d ' ')" -eq 3 ]
  [[ "$output" == *"write cap reached: 3 of 3 an hour"* ]]
  [[ "$output" == *"re-run to resume"* ]]
  [ "$(wc -l <"$BACKLOG_SYNC_LOG")" -eq 3 ]

  run python3 "$SCRIPT" sync --repo deanjstone/argus --confirm --max-writes-per-hour 3
  [ "$status" -eq 4 ]
  [ "$(writes | wc -l | tr -d ' ')" -eq 3 ]
  [[ "$output" == *"cap 3 an hour, 3 used in the last hour"* ]]

  BACKLOG_NOW="2026-10-16T13:30:00Z" run python3 "$SCRIPT" sync --repo deanjstone/argus --confirm --max-writes-per-hour 3
  [ "$status" -eq 4 ]
  [ "$(writes | wc -l | tr -d ' ')" -eq 6 ]
  [ "$(wc -l <"$BACKLOG_SYNC_LOG")" -eq 6 ]
}

@test "sync: the cap defaults to 400 and BACKLOG_SYNC_MAX_PER_HOUR changes it" {
  BACKLOG_SYNC_MAX_PER_HOUR=2 run python3 "$SCRIPT" sync --repo deanjstone/argus --confirm
  [ "$status" -eq 4 ]
  [ "$(writes | wc -l | tr -d ' ')" -eq 2 ]
}

@test "sync: --confirm and --dry-run together are refused; BACKLOG_LABELS_DRY_RUN=1 beats --confirm" {
  run python3 "$SCRIPT" sync --repo deanjstone/argus --confirm --dry-run
  [ "$status" -eq 2 ]
  [ -z "$(writes)" ]
  BACKLOG_LABELS_DRY_RUN=1 run python3 "$SCRIPT" sync --repo deanjstone/argus --confirm
  [ "$status" -eq 0 ]
  [ -z "$(writes)" ]
  [[ "$output" == *"dry run: nothing written"* ]]
}

@test "sync: with no --repo it covers every non-archived repo the owner has, forks included, and no other owner's" {
  repos "deanjstone/argus" "deanjstone/t3code:fork" "deanjstone/old:archived" "other-org/example_app_2"
  run python3 "$SCRIPT" sync
  [ "$status" -eq 0 ]
  [[ "$output" == *"sync: 2 repo(s)"* ]]
  [[ "$output" == *"in deanjstone/argus"* ]]
  [[ "$output" == *"in deanjstone/t3code"* ]]
  [[ "$output" != *"deanjstone/old"* ]]
  [[ "$output" != *"example_app_2"* ]]
  [ -z "$(writes)" ]
}

@test "sync: backs off on a rate limit and resumes" {
  echo 1 >"$HOME/rate-limit"
  run python3 "$SCRIPT" sync --repo deanjstone/argus --confirm
  [ "$status" -eq 0 ]
  [[ "$output" == *"rate limited; backing off"* ]]
  [[ "$output" == *"write(s) made"* ]]
}

@test "sync: gives up with exit 3 when the rate limit persists" {
  echo 99 >"$HOME/rate-limit"
  run python3 "$SCRIPT" sync --repo deanjstone/argus --confirm
  [ "$status" -eq 3 ]
  [[ "$output" == *"re-run later to resume"* ]]
}

@test "sync: a write that GitHub refuses stops the run, is logged as failed and exits 1" {
  cat >"$HOME/bin/gh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$HOME/gh-calls.txt"
case "\$1 \$2" in
  "api --paginate") exit 0 ;;
  "api -X") echo "gh: Validation Failed (HTTP 422)" >&2; exit 1 ;;
esac
SH
  run python3 "$SCRIPT" sync --repo deanjstone/argus --confirm
  [ "$status" -eq 1 ]
  [[ "$output" == *"422"* ]]
  [ "$(wc -l <"$BACKLOG_SYNC_LOG")" -eq 1 ]
  python3 -c 'import json,sys; l=json.loads(open(sys.argv[1]).readline()); assert l["ok"] is False and "422" in l["error"], l' "$BACKLOG_SYNC_LOG"
}

@test "ensure is gone: there is one label writer" {
  run python3 "$SCRIPT" ensure
  [ "$status" -eq 2 ]
}

# --- standard labels for a new repo (config#2737) ---

@test "sync --family: a dry run of a repo with some labels missing plans only the named families' creates and renames, and writes nothing" {
  all_labels deanjstone/frontend
  drop_label deanjstone/frontend "type:feat"
  drop_label deanjstone/frontend "area:brrr"
  rename_label deanjstone/frontend "type:bug" "bug"
  run python3 "$SCRIPT" sync --repo deanjstone/frontend --only create,rename --family wave,mode,type,needs,steer
  [ "$status" -eq 0 ]
  [ -z "$(writes)" ]
  [[ "$output" == *"dry-run: would create type:feat in deanjstone/frontend"* ]]
  [[ "$output" == *"dry-run: would rename bug -> type:bug in deanjstone/frontend"* ]]
  [[ "$output" != *"area:brrr"* ]]
}

@test "sync --family --confirm: makes only the named families' missing creates and the old-name rename; no fix of a label the repo already has, no write outside the families" {
  all_labels deanjstone/frontend
  drop_label deanjstone/frontend "type:feat"
  drop_label deanjstone/frontend "area:brrr"
  rename_label deanjstone/frontend "type:bug" "bug"
  edit_labels deanjstone/frontend "next(l for l in labels if l['name'] == 'wave:later').update(color='000000')"
  run python3 "$SCRIPT" sync --repo deanjstone/frontend --confirm --only create,rename --family wave,mode,type,needs,steer
  [ "$status" -eq 0 ]
  [ "$(writes | wc -l)" -eq 2 ]
  writes | grep -q "^api -X POST repos/deanjstone/frontend/labels -f name=type:feat -f color=006b75"
  writes | grep -q "^api -X PATCH repos/deanjstone/frontend/labels/bug -f new_name=type:bug"
  ! writes | grep -q "wave:later"
  ! writes | grep -q "area:"
}

@test "sync --family: an unknown family is refused with exit 2 and nothing is read" {
  run python3 "$SCRIPT" sync --repo deanjstone/frontend --family wave,frobnicate
  [ "$status" -eq 2 ]
  [ ! -e "$HOME/gh-calls.txt" ]
}

@test "ensure-standard-labels: a repo that has every declared family label gets no writes on a second run" {
  all_labels deanjstone/frontend
  run bash "$REPO_ROOT/scripts/ensure-standard-labels.sh" deanjstone/frontend --confirm
  [ "$status" -eq 0 ]
  [ -z "$(writes)" ]
}

@test "ensure-standard-labels: a dry run by default, and one command covers the wave, mode, type, needs and steer families" {
  all_labels deanjstone/frontend
  drop_label deanjstone/frontend "wave:w1"
  drop_label deanjstone/frontend "mode:afk"
  run bash "$REPO_ROOT/scripts/ensure-standard-labels.sh" deanjstone/frontend
  [ "$status" -eq 0 ]
  [ -z "$(writes)" ]
  [[ "$output" == *"dry-run: would create wave:w1 in deanjstone/frontend"* ]]
  [[ "$output" == *"dry-run: would create mode:afk in deanjstone/frontend"* ]]
}

# --- readers and the label sweep (#570-#573) ---

# open_issue repo#n labels(csv) [created] [assignee] [open-blocker-ref] [body-suffix] [sub-issues-total] [sub-issues-completed] -> appended to search.json
open_issue() {
  python3 - "$HOME/search.json" "$@" <<'PY'
import json, sys
path, ref, labels = sys.argv[1:4]
created = sys.argv[4] if len(sys.argv) > 4 and sys.argv[4] else "2026-10-01T00:00:00Z"
assignee = sys.argv[5] if len(sys.argv) > 5 else ""
blocker = sys.argv[6] if len(sys.argv) > 6 else ""
extra_body = sys.argv[7] if len(sys.argv) > 7 else ""
sub_total = int(sys.argv[8]) if len(sys.argv) > 8 and sys.argv[8] else None
sub_done = int(sys.argv[9]) if len(sys.argv) > 9 and sys.argv[9] else 0
repo, n = ref.split("#")
data = json.load(open(path))
search = data["data"]["search"]
blocked = []
if blocker:
    brepo, bn = blocker.split("#")
    blocked = [{"number": int(bn), "state": "OPEN", "repository": {"nameWithOwner": brepo}}]
search["nodes"].append({
    "id": "I_{}_{}".format(repo.split("/")[-1], n), "number": int(n), "title": "issue " + ref, "body": "body of " + ref + extra_body,
    "url": "https://github.com/{}/issues/{}".format(repo, n), "state": "OPEN",
    "createdAt": created, "updatedAt": created, "repository": {"nameWithOwner": repo},
    "labels": {"nodes": [{"name": l} for l in labels.split(",") if l]},
    "assignees": {"nodes": [{"login": assignee}] if assignee else []},
    "author": {"login": "deanjstone"},
    "parent": None, "blockedBy": {"nodes": blocked}})
if sub_total is not None:
    search["nodes"][-1]["subIssuesSummary"] = {"total": sub_total, "completed": sub_done}
search["issueCount"] = len(search["nodes"])
json.dump(data, open(path, "w"))
PY
}

# make_claude -> a stub claude. It logs argv and the prompt, then prints
# $HOME/claude-reply.json (a claude --output-format json result) or, when
# $HOME/claude-fail exists, fails with exit 1.
make_claude() {
  mkdir -p "$HOME/bin"
  cat >"$CLAUDE_BIN" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$HOME/claude-calls.txt"
cat >>"$HOME/claude-prompts.txt"
echo "---" >>"$HOME/claude-prompts.txt"
[ -e "$HOME/claude-fail" ] && { echo "claude: boom" >&2; exit 1; }
if [ -f "$HOME/claude-reply.json" ]; then cat "$HOME/claude-reply.json"
else echo '{"type":"result","is_error":false,"structured_output":{"wave":"Later","type":"chore","reason":"no urgency"},"total_cost_usd":0.01}'; fi
SH
  chmod +x "$CLAUDE_BIN"
}

# reply WAVE REASON [TYPE] -> the stub's next answer (type defaults to chore)
reply() {
  printf '{"type":"result","is_error":false,"structured_output":{"wave":"%s","type":"%s","reason":"%s"},"total_cost_usd":0.02}' "$1" "${3:-chore}" "$2" >"$HOME/claude-reply.json"
}

# wave_events ref label:event ... -> the issue's label events (event = labeled|unlabeled)
wave_events() {
  mkdir -p "$HOME/events"
  python3 - "$@" <<'EOF3'
import json, os, sys
ref, specs = sys.argv[1], sys.argv[2:]
repo, n = ref.split("#")
events = []
for spec in specs:
    name, _, event = spec.rpartition(":")
    events.append({"event": event, "label": {"name": name}})
path = os.path.join(os.environ["HOME"], "events", "{}_issues_{}.json".format(repo.replace("/", "_"), n))
json.dump(events, open(path, "w"))
EOF3
}

claude_calls() {
  if [ -f "$HOME/claude-calls.txt" ]; then wc -l <"$HOME/claude-calls.txt" | tr -d ' '; else echo 0; fi
}

seen_ids() {
  python3 -c 'import json,sys; print(" ".join(sorted(json.load(open(sys.argv[1]))["seen"])))' "$HOME/.argus/backlog-place/state.json"
}

@test "rows: derives wave, mode and category from labels; out-of-scope repos dropped" {
  open_issue "deanjstone/argus#1" "wave:w1,mode:afk,wayfinder:map"
  open_issue "deanjstone/argus#2" "wave:held,mode:hitl"
  open_issue "deanjstone/example_app_11#3" "wave:w1,mode:afk"
  run python3 "$SCRIPT" rows
  [ "$status" -eq 0 ]
  python3 - "$output" <<'PY'
import json, sys
rows = {r["number"]: r for r in json.loads(sys.argv[1])}
assert sorted(rows) == [1, 2], rows
assert (rows[1]["wave"], rows[1]["mode"], rows[1]["category"]) == ("W1", "AFK", "Wayfinder Map")
assert (rows[2]["wave"], rows[2]["mode"]) == ("Held", "HITL")
assert "body" not in rows[1]
PY
}

@test "rows: conflicting wave labels read as the least takeable; two modes read as none" {
  open_issue "deanjstone/argus#1" "wave:w1,wave:held,mode:afk,mode:hitl"
  run python3 "$SCRIPT" rows
  python3 -c 'import json,sys; r=json.loads(sys.argv[1])[0]; assert (r["wave"], r["mode"]) == ("Held", ""), r' "$output"
}

@test "rows: a combined search over the cap falls back to one search per repo (example_conf#1889)" {
  repos "deanjstone/argus" "deanjstone/exhosta"
  mkdir -p "$HOME/search-repo"
  open_issue "deanjstone/argus#1" "wave:w1,mode:afk"
  cp "$HOME/search.json" "$HOME/search-repo/deanjstone_argus.json"
  echo '{"data":{"search":{"issueCount":0,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}' >"$HOME/search.json"
  open_issue "deanjstone/exhosta#2" "wave:w2,mode:hitl"
  cp "$HOME/search.json" "$HOME/search-repo/deanjstone_exhosta.json"
  echo '{"data":{"search":{"issueCount":1006,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}' >"$HOME/search.json"
  run --separate-stderr python3 "$SCRIPT" rows
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"repo by repo"* ]]
  python3 -c 'import json,sys; r=json.loads(sys.argv[1]); assert sorted((x["repo"], x["number"]) for x in r) == [("deanjstone/argus", 1), ("deanjstone/exhosta", 2)], r' "$output"
}

@test "rows: a single repo over the cap splits by created date, and fails only when one day is still capped" {
  repos "deanjstone/argus"
  mkdir -p "$HOME/search-repo"
  echo '{"data":{"search":{"issueCount":1000,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}' >"$HOME/search-repo/deanjstone_argus.json"
  echo '{"data":{"search":{"issueCount":1006,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}' >"$HOME/search.json"
  run python3 "$SCRIPT" rows
  [ "$status" -eq 1 ]
  [[ "$output" == *"cap"* ]]
  grep -q "created:" "$HOME/gh-calls.txt"
}

@test "items: item-list shape with status derived from assignment" {
  open_issue "deanjstone/argus#1" "wave:w2,mode:hitl" "" "deanjstone"
  open_issue "deanjstone/argus#2" ""
  run python3 "$SCRIPT" items
  [ "$status" -eq 0 ]
  python3 - "$output" <<'PY'
import json, sys
items = {i["content"]["number"]: i for i in json.loads(sys.argv[1])["items"]}
assert items[1]["wave"] == "W2" and items[1]["execution Mode"] == "HITL", items[1]
assert items[1]["status"] == "In Progress" and items[1]["content"]["body"] == "body of deanjstone/argus#1"
assert items[1]["content"]["repository"] == "deanjstone/argus"
assert "wave" not in items[2] and items[2]["status"] == "Todo"
PY
}

@test "queue: W1, W2, Later (unwaved and stray wave:triage read as Later, #628), then Held; oldest first within a wave" {
  open_issue "deanjstone/argus#1" "wave:later,mode:afk" "2026-01-01T00:00:00Z"
  open_issue "deanjstone/argus#2" "wave:w1,mode:afk" "2026-03-01T00:00:00Z"
  open_issue "deanjstone/argus#3" "wave:w1,mode:afk" "2026-02-01T00:00:00Z"
  open_issue "deanjstone/argus#4" "wave:held,mode:afk" "2025-01-01T00:00:00Z"
  open_issue "deanjstone/argus#5" "wave:w2,mode:hitl" "2026-01-01T00:00:00Z"
  open_issue "deanjstone/argus#6" "mode:afk" "2026-01-02T00:00:00Z"
  open_issue "deanjstone/argus#7" "wave:triage,mode:afk" "2026-01-03T00:00:00Z"
  run python3 "$SCRIPT" queue
  [ "$status" -eq 0 ]
  [ "$(cut -f5 <<<"$output" | tr '\n' ' ')" = "argus#3 argus#2 argus#5 argus#1 argus#6 argus#7 argus#4 " ]
  [[ "${lines[0]}" == "W1"$'\t'"AFK"$'\t'"Todo"$'\t'"2026-02-01"$'\t'"argus#3"* ]]
  [[ "${lines[5]}" == "Later"$'\t'"AFK"* ]]
}

@test "queue --takeable: AFK in a placed wave; never Held, HITL, blocked, claimed or maps; a stray wave:triage is Later (#628); next comes first but never makes an issue takeable (#768)" {
  open_issue "deanjstone/argus#1" "wave:w1,mode:afk"
  open_issue "deanjstone/argus#2" "wave:w1"
  open_issue "deanjstone/argus#3" "wave:held,mode:afk"
  open_issue "deanjstone/argus#4" "wave:triage,mode:afk"
  open_issue "deanjstone/argus#5" "wave:w1,mode:hitl"
  open_issue "deanjstone/argus#6" "wave:w1,mode:afk" "" "" "deanjstone/argus#99"
  open_issue "deanjstone/argus#7" "wave:w1,mode:afk" "" "deanjstone"
  open_issue "deanjstone/argus#8" "wave:w1,mode:afk,wayfinder:map"
  open_issue "deanjstone/argus#9" "wave:later,mode:afk"
  echo '{"slots":[{"issue":"deanjstone/argus#7","state":"running"}]}' >"$BACKLOG_SLOTS"
  run python3 "$SCRIPT" queue --takeable
  [ "$status" -eq 0 ]
  [ "$(cut -f5 <<<"$output" | tr '\n' ' ')" = "argus#1 argus#4 argus#9 " ]

  echo '{"data":{"search":{"issueCount":0,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}' >"$HOME/search.json"
  open_issue "deanjstone/argus#1" "wave:w1,mode:afk" "2026-01-01T00:00:00Z"
  open_issue "deanjstone/argus#2" "wave:later,mode:afk,next" "2026-03-01T00:00:00Z"
  open_issue "deanjstone/argus#3" "wave:held,mode:afk,next"
  open_issue "deanjstone/argus#4" "wave:w1,mode:hitl,next"
  open_issue "deanjstone/argus#5" "wave:w1,mode:afk,next" "" "" "deanjstone/argus#99"
  open_issue "deanjstone/argus#6" "wave:w1,mode:afk,next" "" "deanjstone"
  echo '{"slots":[{"issue":"deanjstone/argus#6","state":"parked"}]}' >"$BACKLOG_SLOTS"
  run python3 "$SCRIPT" queue --takeable
  [ "$status" -eq 0 ]
  [ "$(cut -f5 <<<"$output" | tr '\n' ' ')" = "argus#2 argus#1 " ]
}

@test "queue --takeable: a parent with open sub-issues is not takeable without wayfinder:map; one whose children are all closed, or with none, is (example_conf#1674)" {
  open_issue "deanjstone/argus#1" "wave:w1,mode:afk" "" "" "" "" 10 0
  open_issue "deanjstone/argus#2" "wave:w1,mode:afk" "" "" "" "" 3 2
  open_issue "deanjstone/argus#3" "wave:w1,mode:afk" "" "" "" "" 3 3
  open_issue "deanjstone/argus#4" "wave:w1,mode:afk" "" "" "" "" 0 0
  open_issue "deanjstone/argus#5" "wave:w1,mode:afk"
  run python3 "$SCRIPT" queue --takeable
  [ "$status" -eq 0 ]
  [ "$(cut -f5 <<<"$output" | tr '\n' ' ')" = "argus#3 argus#4 argus#5 " ]
  write_directives $'order_groups: [bug, exhosta, map_child, rest]\nmap_order: []'
  run python3 "$SCRIPT" queue --takeable --ranked
  [ "$status" -eq 0 ]
  [ "$(cut -f9 <<<"$output" | tr '\n' ' ')" = "argus#3 argus#4 argus#5 " ]
}

@test "queue --takeable: a Renovate Dependency Dashboard is never takeable, whatever its labels; the plain queue still lists it (example_conf#1660)" {
  open_issue "deanjstone/argus#1" "wave:later,mode:afk,type:chore"
  open_issue "deanjstone/argus#2" "wave:later,mode:afk,type:chore"
  open_issue "deanjstone/argus#3" "wave:later,mode:afk,type:chore"
  python3 - "$HOME/search.json" <<'PY'
import json, sys
path = sys.argv[1]
data = json.load(open(path))
nodes = data["data"]["search"]["nodes"]
nodes[0]["title"] = "Dependency Dashboard"
nodes[0]["body"] = "This issue lists Renovate updates and detected dependencies. Read the [Dependency Dashboard](https://docs.renovatebot.com/key-concepts/dashboard/) docs to learn more."
nodes[1]["title"] = "Dependency Dashboard"
nodes[1]["body"] = "A person's own notes about the dashboard of the deploy hub."
json.dump(data, open(path, "w"))
PY
  run python3 "$SCRIPT" queue --takeable
  [ "$status" -eq 0 ]
  [ "$(cut -f5 <<<"$output" | tr '\n' ' ')" = "argus#2 argus#3 " ]
  write_directives $'order_groups: [bug, exhosta, map_child, rest]\nmap_order: []'
  run python3 "$SCRIPT" queue --takeable --ranked
  [ "$status" -eq 0 ]
  [ "$(cut -f9 <<<"$output" | tr '\n' ' ')" = "argus#2 argus#3 " ]
  run python3 "$SCRIPT" queue
  [ "$status" -eq 0 ]
  [[ "$output" == *"argus#1"* ]]
}

@test "queue --takeable: loop-state's slots, not the assignee, say an issue is in progress; an assignee with no slot stays takeable (example_conf#1530)" {
  open_issue "deanjstone/argus#1" "wave:w1,mode:afk" "2026-01-01T00:00:00Z" "deanjstone"
  open_issue "deanjstone/argus#2" "wave:w1,mode:afk" "2026-01-02T00:00:00Z" "deanjstone"
  open_issue "deanjstone/argus#3" "wave:w1,mode:afk" "2026-01-03T00:00:00Z" "deanjstone"
  open_issue "deanjstone/argus#4" "wave:w1,mode:afk" "2026-01-04T00:00:00Z" "deanjstone"
  open_issue "deanjstone/argus#5" "wave:w1,mode:afk" "2026-01-05T00:00:00Z"
  python3 - "$BACKLOG_SLOTS" <<'PY'
import json, sys
states = {"deanjstone/argus#2": "parked", "deanjstone/argus#3": "ready", "deanjstone/argus#4": "awaiting_ci",
          "deanjstone/argus#5": "running"}
json.dump({"slots": [{"issue": i, "state": s} for i, s in states.items()]}, open(sys.argv[1], "w"))
PY
  run --separate-stderr python3 "$SCRIPT" queue --takeable
  [ "$status" -eq 0 ]
  [ "$(cut -f5 <<<"$output" | tr '\n' ' ')" = "argus#1 " ]
  [ -z "$stderr" ]
  write_directives ""
  run --separate-stderr python3 "$SCRIPT" queue --takeable --ranked
  [ "$status" -eq 0 ]
  [ "$(cut -f9 <<<"$output" | tr '\n' ' ')" = "argus#1 " ]
}

@test "queue --takeable: a slot on an org-moved repo still holds the issue (example_conf#1530)" {
  repos "acme-org/example_conf"
  open_issue "acme-org/example_conf#7" "wave:w1,mode:afk" "" "deanjstone"
  echo '{"slots":[{"issue":"deanjstone/example_conf#7","state":"running"}]}' >"$BACKLOG_SLOTS"
  run python3 "$SCRIPT" queue --takeable
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "queue --takeable: a slot recorded before the rename to config still holds the issue (example_conf#1405)" {
  org_repos acme-org acme-org/config
  open_issue "acme-org/config#7" "wave:w1,mode:afk" "" "deanjstone"
  # the control: with no slot the issue is listed, so the empty list below is the slot's doing
  echo '{"slots":[]}' >"$BACKLOG_SLOTS"
  run python3 "$SCRIPT" queue --takeable
  [ "$status" -eq 0 ]
  [[ "$output" == *"config#7"* ]]
  echo '{"slots":[{"issue":"acme-org/example_conf#7","state":"parked"}]}' >"$BACKLOG_SLOTS"
  run python3 "$SCRIPT" queue --takeable
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "queue --takeable: a slot list that cannot be read falls back to the assignee and says so (example_conf#1530)" {
  open_issue "deanjstone/argus#1" "wave:w1,mode:afk" "2026-01-01T00:00:00Z" "deanjstone"
  open_issue "deanjstone/argus#2" "wave:w1,mode:afk" "2026-01-02T00:00:00Z"
  export BACKLOG_SLOTS="$HOME/missing-slots.json"
  run --separate-stderr python3 "$SCRIPT" queue --takeable
  [ "$status" -eq 0 ]
  [ "$(cut -f5 <<<"$output" | tr '\n' ' ')" = "argus#2 " ]
  [[ "$stderr" == *"cannot read the slots"* ]]
  [[ "$stderr" == *"assignee"* ]]
}

@test "queue --takeable: a future Not before marker in the body leaves the issue out and the plain queue prints the date; a past one is takeable; a malformed one is reported and left out (#997)" {
  open_issue "deanjstone/argus#1" "wave:w1,mode:afk" "" "" "" $'\n\nNot before: 2026-11-04T03:27:00+11:00'
  open_issue "deanjstone/argus#2" "wave:w1,mode:afk" "" "" "" $'\nnot before: 2026-10-01'
  open_issue "deanjstone/argus#3" "wave:w1,mode:afk" "" "" "" $'\nNot before: soon'
  open_issue "deanjstone/argus#4" "wave:w1,mode:afk" "" "" "" $'\nNot before: 2026-12-01\nNot before: 2026-10-02'
  open_issue "deanjstone/argus#5" "wave:w1,mode:afk"
  export BACKLOG_NOW="2026-11-03T16:26:59Z"
  run --separate-stderr python3 "$SCRIPT" queue --takeable
  [ "$status" -eq 0 ]
  [ "$(cut -f5 <<<"$output" | tr '\n' ' ')" = "argus#2 argus#4 argus#5 " ]
  [[ "$stderr" == *"argus#3"*"Not before"* ]]
  run python3 "$SCRIPT" queue
  [[ "$output" == *"argus#1"*"not-before=2026-11-04T03:27:00+11:00"* ]]
  [[ "$output" == *"argus#3"*"not-before=invalid"* ]]
  export BACKLOG_NOW="2026-11-03T16:27:00Z"
  run --separate-stderr python3 "$SCRIPT" queue --takeable
  [ "$(cut -f5 <<<"$output" | tr '\n' ' ')" = "argus#1 argus#2 argus#4 argus#5 " ]
}

@test "queue: a next-labelled issue sorts ahead of every wave, oldest next first; next never lifts Held (#768)" {
  open_issue "deanjstone/argus#1" "wave:w1,mode:afk" "2026-01-01T00:00:00Z"
  open_issue "deanjstone/argus#2" "wave:later,mode:afk,next" "2026-03-01T00:00:00Z"
  open_issue "deanjstone/argus#3" "wave:w2,mode:afk,next" "2026-02-01T00:00:00Z"
  open_issue "deanjstone/argus#4" "wave:held,mode:afk,next" "2025-01-01T00:00:00Z"
  open_issue "deanjstone/argus#5" "wave:held,mode:afk" "2024-01-01T00:00:00Z"
  run python3 "$SCRIPT" queue
  [ "$status" -eq 0 ]
  [ "$(cut -f5 <<<"$output" | tr '\n' ' ')" = "argus#3 argus#2 argus#1 argus#5 argus#4 " ]
}

# set_issue ref json -> merge json into that node of search.json (parent, issueType, title...)
set_issue() {
  python3 - "$HOME/search.json" "$1" "$2" <<'PY'
import json, sys
path, ref, patch = sys.argv[1:4]
repo, n = ref.split("#")
data = json.load(open(path))
for node in data["data"]["search"]["nodes"]:
    if node["repository"]["nameWithOwner"] == repo and node["number"] == int(n):
        node.update(json.loads(patch))
json.dump(data, open(path, "w"))
PY
}

write_directives() {  # write_directives <extra record YAML>; BACKLOG_DIRECTIVES points at a saved directives_read result
  export BACKLOG_DIRECTIVES="$HOME/directives.json"
  directives_result "$(printf 'version: 1\nrepo_holds:\n  - repo: deanjstone/budget\n    reason: held\ntake_next: []\n%s\n' "$1")" >"$BACKLOG_DIRECTIVES"
}

@test "queue --takeable --ranked: bug, exhosta, map child in map_order, rest; held repo out; research is lane=child; next first (#1057)" {
  repos "deanjstone/argus" "deanjstone/exhosta" "deanjstone/budget" "deanjstone/frontend"
  open_issue "deanjstone/argus#1" "wave:w1,mode:afk" "2026-01-01T00:00:00Z"
  open_issue "deanjstone/argus#2" "wave:w1,mode:afk" "2026-02-01T00:00:00Z"
  open_issue "deanjstone/exhosta#3" "wave:w1,mode:afk" "2026-03-01T00:00:00Z"
  open_issue "deanjstone/argus#4" "wave:w1,mode:afk" "2026-04-01T00:00:00Z"
  open_issue "deanjstone/argus#5" "wave:w1,mode:afk" "2026-05-01T00:00:00Z"
  open_issue "deanjstone/budget#321" "wave:w1,mode:afk,bug" "2026-01-01T00:00:00Z"
  open_issue "deanjstone/argus#6" "wave:later,mode:afk,wayfinder:research" "2026-06-01T00:00:00Z"
  open_issue "deanjstone/argus#7" "wave:later,mode:afk,next" "2026-07-01T00:00:00Z"
  open_issue "deanjstone/frontend#8" "wave:w1,mode:afk" "2026-08-01T00:00:00Z"
  set_issue "deanjstone/argus#2" '{"issueType": {"name": "Bug"}}'
  set_issue "deanjstone/argus#4" '{"parent": {"number": 931, "repository": {"nameWithOwner": "deanjstone/argus"}, "labels": {"nodes": [{"name": "wayfinder:map"}]}}}'
  set_issue "deanjstone/frontend#8" '{"parent": {"number": 136, "repository": {"nameWithOwner": "deanjstone/frontend"}, "labels": {"nodes": [{"name": "wayfinder:map"}]}}}'
  set_issue "deanjstone/argus#5" '{"parent": {"number": 50, "repository": {"nameWithOwner": "deanjstone/argus"}, "labels": {"nodes": [{"name": "enhancement"}]}}}'
  write_directives $'order_groups: [bug, exhosta, map_child, rest]\nmap_order:\n  - deanjstone/frontend#136\n  - deanjstone/argus#931'
  run python3 "$SCRIPT" queue --takeable --ranked
  [ "$status" -eq 0 ]
  [ "$(cut -f1,2,3,4,9 <<<"$output" | tr '\t' ',' | tr '\n' ' ')" = "1,rest,-,slot,argus#7 2,bug,-,slot,argus#2 3,exhosta,-,slot,exhosta#3 4,map_child,0,slot,frontend#8 5,map_child,1,slot,argus#4 6,rest,-,slot,argus#1 7,rest,-,slot,argus#5 8,rest,-,child,argus#6 " ]
  [[ "$output" != *"budget#321"* ]]
}

@test "queue --takeable --ranked: a scoped budget lift marks each row lift-scope=in or out, and --within-lift-scope keeps the in rows (example_conf#1772)" {
  repos "deanjstone/argus"
  open_issue "deanjstone/argus#1" "wave:w1,mode:afk" "2026-01-01T00:00:00Z"
  open_issue "deanjstone/argus#2" "wave:w1,mode:afk" "2026-02-01T00:00:00Z"
  open_issue "deanjstone/argus#4" "wave:w1,mode:afk" "2026-04-01T00:00:00Z"
  open_issue "deanjstone/argus#5" "wave:w1,mode:afk" "2026-05-01T00:00:00Z"
  set_issue "deanjstone/argus#4" '{"parent": {"number": 931, "repository": {"nameWithOwner": "deanjstone/argus"}, "labels": {"nodes": [{"name": "wayfinder:map"}]}}}'
  set_issue "deanjstone/argus#5" '{"parent": {"number": 50, "repository": {"nameWithOwner": "deanjstone/argus"}, "labels": {"nodes": [{"name": "wayfinder:map"}]}}}'
  write_directives $'order_groups: [map_child, rest]\nmap_order: []\noverrides:\n  - {key: ignore_weekly_budget, value: true, until: "2099-01-01T00:00:00+00:00", reason: "Owner: scoped"}\n  - {key: budget_lift_scope, value: {maps: ["deanjstone/argus#931", "deanjstone/argus#940"], issues: ["deanjstone/argus#1"]}, until: "2099-01-01T00:00:00+00:00", reason: "Owner: scoped"}'
  run --separate-stderr python3 "$SCRIPT" queue --takeable --ranked
  [ "$status" -eq 0 ]
  [ "$(awk -F'\t' '{print $9 "=" $NF}' <<<"$output" | tr '\n' ' ')" = "argus#4=lift-scope=in argus#5=lift-scope=out argus#1=lift-scope=in argus#2=lift-scope=out " ]
  [[ "$stderr" == *"deanjstone/argus#940: a scoped budget lift names this map and it has no open child"* ]]
  [[ "$stderr" != *"argus#931: a scoped"* ]]
  run --separate-stderr python3 "$SCRIPT" queue --takeable --ranked --within-lift-scope
  [ "$status" -eq 0 ]
  [ "$(cut -f9 <<<"$output" | tr '\n' ' ')" = "argus#4 argus#1 " ]
}

@test "queue --takeable --ranked: with no scoped lift live there is no lift-scope column and --within-lift-scope keeps every row; it needs --ranked (example_conf#1772)" {
  repos "deanjstone/argus"
  open_issue "deanjstone/argus#1" "wave:w1,mode:afk" "2026-01-01T00:00:00Z"
  open_issue "deanjstone/argus#2" "wave:w1,mode:afk" "2026-02-01T00:00:00Z"
  write_directives $'order_groups: [map_child, rest]\nmap_order: []\noverrides:\n  - {key: budget_lift_scope, value: {issues: ["deanjstone/argus#1"]}, until: "2099-01-01T00:00:00+00:00", reason: "Owner: scope with no lift"}'
  run python3 "$SCRIPT" queue --takeable --ranked --within-lift-scope
  [ "$status" -eq 0 ]
  [ "$(cut -f9 <<<"$output" | tr '\n' ' ')" = "argus#1 argus#2 " ]
  [[ "$output" != *"lift-scope"* ]]
  run python3 "$SCRIPT" queue --takeable --within-lift-scope
  [ "$status" -eq 2 ]
  [[ "$output" == *"--within-lift-scope needs --ranked"* ]]
}

@test "queue --takeable --ranked: a priority blocker of a non-takeable priority issue stays in the class, and paused keeps it (config#2569)" {
  repos "deanjstone/argus"
  # #1 is priority (label) but mode:hitl, so not takeable; #2 is its open AFK blocker.
  # #3 is an older off-priority AFK row, so priority order must put #2 ahead of it.
  open_issue "deanjstone/argus#1" "wave:w1,mode:hitl,efficiency:orchestrator" "2026-01-01T00:00:00Z" "" "deanjstone/argus#2"
  open_issue "deanjstone/argus#2" "wave:w1,mode:afk" "2026-01-02T00:00:00Z"
  open_issue "deanjstone/argus#3" "wave:w1,mode:afk" "2026-01-01T00:00:00Z"
  write_directives $'order_groups: [bug, exhosta, map_child, rest]\nmap_order: []\npriority:\n  labels: [efficiency:orchestrator]\n  paused: true'
  run --separate-stderr python3 "$SCRIPT" queue --takeable --ranked
  [ "$status" -eq 0 ]
  [ "$(cut -f9 <<<"$output" | tr '\n' ' ')" = "argus#2 " ]
  [[ "$output" == *"priority=blocks"* ]]
  [[ "$stderr" == *"priority paused: 1 off-priority takeable row(s) left out"* ]]
  write_directives $'order_groups: [bug, exhosta, map_child, rest]\nmap_order: []\npriority:\n  labels: [efficiency:orchestrator]\n  paused: false'
  run python3 "$SCRIPT" queue --takeable --ranked
  [ "$status" -eq 0 ]
  [ "$(cut -f9 <<<"$output" | tr '\n' ' ')" = "argus#2 argus#3 " ]
  [[ "$output" == *"priority=blocks"* ]]
}

@test "queue --takeable --ranked: a takeable blocker of a blocked priority issue is kept while paused (config#2531)" {
  repos "deanjstone/argus"
  # #1 is priority (label) and AFK but blocked by the open #2, so it is not takeable; #3 is off-priority.
  open_issue "deanjstone/argus#1" "wave:w1,mode:afk,efficiency:orchestrator" "2026-01-01T00:00:00Z" "" "deanjstone/argus#2"
  open_issue "deanjstone/argus#2" "wave:w1,mode:afk" "2026-01-02T00:00:00Z"
  open_issue "deanjstone/argus#3" "wave:w1,mode:afk" "2026-01-01T00:00:00Z"
  write_directives $'order_groups: [bug, exhosta, map_child, rest]\nmap_order: []\npriority:\n  labels: [efficiency:orchestrator]\n  paused: true'
  run --separate-stderr python3 "$SCRIPT" queue --takeable --ranked
  [ "$status" -eq 0 ]
  [ "$(cut -f9 <<<"$output" | tr '\n' ' ')" = "argus#2 " ]
  [[ "$output" == *"priority=blocks"* ]]
  [[ "$stderr" == *"priority paused: 1 off-priority takeable row(s) left out"* ]]
}

@test "priority: a grandchild of a priority map is in the class through a sub-map outside the read scope; a sibling off the tree is not (config#2682)" {
  repos "deanjstone/frontend"
  # frontend#347 -> tracker#121 (sub-map, its repo is not in the read scope) -> tracker#1 (the listed map).
  open_issue "deanjstone/frontend#347" "wave:w1,mode:afk" "2026-01-01T00:00:00Z"
  open_issue "deanjstone/frontend#348" "wave:w1,mode:afk" "2026-01-02T00:00:00Z"
  open_issue "acme-org/tracker#121" "" "2026-01-01T00:00:00Z"
  set_parent "deanjstone/frontend#347" "acme-org/tracker#121" ""
  set_parent "acme-org/tracker#121" "acme-org/tracker#1" ""
  write_directives $'order_groups: [bug, exhosta, map_child, rest]\nmap_order: []\npriority:\n  maps: [acme-org/tracker#1]\n  paused: false'
  run python3 "$SCRIPT" priority deanjstone/frontend#347 deanjstone/frontend#348
  [ "$status" -eq 0 ]
  python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["priority"] == {"deanjstone/frontend#347": True, "deanjstone/frontend#348": False}, d; assert d["paused"] is False, d; assert d["reasons"]["deanjstone/frontend#347"] == "ancestor", d' "$output"
  run --separate-stderr python3 "$SCRIPT" queue --takeable --ranked
  [ "$status" -eq 0 ]
  [ "$(cut -f9 <<<"$output" | tr '\n' ' ')" = "frontend#347 frontend#348 " ]
  [[ "$output" == *"priority=ancestor"* ]]
}

@test "priority: finished maps in the priority class are listed as finished_maps, open maps and off-class maps are not (config#2728)" {
  repos "deanjstone/argus"
  # #1 is priority (label) and blocked by the finished map #2, so #2 is in the class via blocks.
  open_issue "deanjstone/argus#1" "wave:w1,mode:afk,efficiency:orchestrator" "2026-01-01T00:00:00Z" "" "deanjstone/argus#2"
  open_issue "deanjstone/argus#2" "wave:w1,mode:afk,wayfinder:map" "2026-01-02T00:00:00Z" "" "" "" 2 2
  # #3 is in the class by label but still has an open sub-issue; #4 is finished but off the class.
  open_issue "deanjstone/argus#3" "wave:w1,mode:afk,wayfinder:map,efficiency:orchestrator" "2026-01-03T00:00:00Z" "" "" "" 2 1
  open_issue "deanjstone/argus#4" "wave:w1,mode:afk,wayfinder:map" "2026-01-04T00:00:00Z" "" "" "" 1 1
  write_directives $'order_groups: [bug, exhosta, map_child, rest]\nmap_order: []\npriority:\n  labels: [efficiency:orchestrator]\n  paused: true'
  run python3 "$SCRIPT" priority deanjstone/argus#1
  [ "$status" -eq 0 ]
  python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["finished_maps"] == ["deanjstone/argus#2"], d; assert d["waiting_count"] == 0, d' "$output"
}

@test "queue --takeable --ranked --lane child lists only the research rows, --lane slot only the rest, ranks kept (example_conf#1680)" {
  repos "deanjstone/argus" "deanjstone/research"
  open_issue "deanjstone/argus#1" "wave:w1,mode:afk" "2026-01-01T00:00:00Z"
  open_issue "deanjstone/research#2" "wave:w1,mode:afk,wayfinder:research" "2026-02-01T00:00:00Z"
  open_issue "deanjstone/argus#3" "wave:w1,mode:afk,bug" "2026-03-01T00:00:00Z"
  open_issue "deanjstone/research#4" "wave:w1,mode:afk,wayfinder:research" "2026-04-01T00:00:00Z"
  write_directives $'order_groups: [bug, exhosta, map_child, rest]'
  run python3 "$SCRIPT" queue --takeable --ranked --lane child
  [ "$status" -eq 0 ]
  [ "$(cut -f1,4,9 <<<"$output" | tr '\t' ',' | tr '\n' ' ')" = "3,child,research#2 4,child,research#4 " ]
  run python3 "$SCRIPT" queue --takeable --ranked --lane slot
  [ "$status" -eq 0 ]
  [ "$(cut -f1,4,9 <<<"$output" | tr '\t' ',' | tr '\n' ' ')" = "1,slot,argus#3 2,slot,argus#1 " ]
}

comment_on() {  # comment_on <owner/repo#N> <body>...: one comment per argument
  local ref="$1"; shift
  python3 - "$HOME/comments/$(echo "${ref%#*}" | tr / _)#${ref#*#}.json" "$@" <<'PY'
import json, sys
json.dump([{"body": b, "user": {"login": "deanjstone"}} for b in sys.argv[2:]], open(sys.argv[1], "w"))
PY
}

@test "queue --ranked --lane child skips a research issue that already has a findings comment or a Resolution (example_conf#1699, #1875)" {
  repos "deanjstone/research"
  open_issue "deanjstone/research#1" "wave:w1,mode:afk,wayfinder:research" "2026-01-01T00:00:00Z"
  open_issue "deanjstone/research#2" "wave:w1,mode:afk,wayfinder:research" "2026-02-01T00:00:00Z"
  open_issue "deanjstone/research#3" "wave:w1,mode:afk,wayfinder:research" "2026-03-01T00:00:00Z"
  open_issue "deanjstone/research#4" "wave:w1,mode:afk,wayfinder:research" "2026-04-01T00:00:00Z"
  open_issue "deanjstone/research#5" "wave:w1,mode:afk,wayfinder:research" "2026-05-01T00:00:00Z"
  comment_on "deanjstone/research#1" "## Findings: Obscura against Chrome

**Verdict: adapt.**"
  comment_on "deanjstone/research#2" "A question for you" 'owner answered: "Example option", 25 Nov 2026 05:54 AEDT; re-raise only if the verdict changes.'
  comment_on "deanjstone/research#3" "Resolution: research verdict adapt."
  comment_on "deanjstone/research#4" "I looked at this and have a question" "Mentions findings in the middle of prose, not as a heading."
  write_directives $'order_groups: [bug, exhosta, map_child, rest]'
  run --separate-stderr python3 "$SCRIPT" queue --takeable --ranked --lane child
  [ "$status" -eq 0 ]
  [ "$(cut -f1,4,9 <<<"$output" | tr '\t' ',' | tr '\n' ' ')" = "2,child,research#2 4,child,research#4 5,child,research#5 " ]
  [[ "$stderr" == *"research#1: skipped"*"findings"* ]]
  [[ "$stderr" == *"research#3: skipped"*"Resolution"* ]]
  [[ "$stderr" != *"research#2: skipped"* ]]
}

@test "queue --ranked --lane child skips a research issue whose findings comment opens 'Findings from a research run' (example_conf#1900) and keeps one that only mentions findings elsewhere" {
  repos "deanjstone/research"
  open_issue "deanjstone/research#1" "wave:w1,mode:afk,wayfinder:research" "2026-01-01T00:00:00Z"
  open_issue "deanjstone/research#2" "wave:w1,mode:afk,wayfinder:research" "2026-02-01T00:00:00Z"
  open_issue "deanjstone/research#3" "wave:w1,mode:afk,wayfinder:research" "2026-03-01T00:00:00Z"
  comment_on "deanjstone/research#1" "Findings from a research run on Anthropic API credits (owner chat, 3 Dec 2026)

Verdict: adapt." "## Full thread"
  comment_on "deanjstone/research#2" "## Also bookmarked on X" "I would post a findings comment next, once the research is done."
  comment_on "deanjstone/research#3" "## Findings from a research run on Anthropic API credits" "Verdict: adopt."
  write_directives $'order_groups: [bug, exhosta, map_child, rest]'
  run --separate-stderr python3 "$SCRIPT" queue --takeable --ranked --lane child
  [ "$status" -eq 0 ]
  [ "$(cut -f1,4,9 <<<"$output" | tr '\t' ',' | tr '\n' ' ')" = "2,child,research#2 " ]
  [[ "$stderr" == *"research#1: skipped"*"findings"* ]]
  [[ "$stderr" == *"research#3: skipped"*"findings"* ]]
  [[ "$stderr" != *"research#2: skipped"* ]]
}

@test "queue --ranked --lane child lists an owner-ordered research issue whose only answer is the order to run (example_conf#1872 shape, example_conf#1875)" {
  repos "deanjstone/research"
  open_issue "deanjstone/research#1" "wave:w1,mode:afk,wayfinder:research" "2026-01-01T00:00:00Z"
  open_issue "deanjstone/research#2" "wave:w1,mode:afk,wayfinder:research" "2026-02-01T00:00:00Z"
  comment_on "deanjstone/research#1" "## Question for you

Research child now, or defer?" 'owner answered: "Example option", 1 Dec 2026 14:46 AEDT; re-raise only if the research finishes.'
  comment_on "deanjstone/research#2" "## Findings: adapt
**Verdict: adapt.**" 'owner answered: "Example option", 1 Dec 2026 09:00 AEDT; re-raise only if the verdict changes.'
  write_directives $'order_groups: [bug, exhosta, map_child, rest]'
  run --separate-stderr python3 "$SCRIPT" queue --takeable --ranked --lane child
  [ "$status" -eq 0 ]
  [ "$(cut -f1,4,9 <<<"$output" | tr '\t' ',' | tr '\n' ' ')" = "1,child,research#1 " ]
  [[ "$stderr" == *"research#2: skipped"*"findings"* ]]
  [[ "$stderr" != *"research#1: skipped"* ]]
}

@test "queue --ranked --lane child skips a review whose closing comment has no findings heading: Checkpoint 5 or Next for you (example_conf#1759)" {
  repos "deanjstone/research"
  open_issue "deanjstone/research#1" "wave:w1,mode:afk,wayfinder:research" "2026-01-01T00:00:00Z"
  open_issue "deanjstone/research#2" "wave:w1,mode:afk,wayfinder:research" "2026-02-01T00:00:00Z"
  open_issue "deanjstone/research#3" "wave:w1,mode:afk,wayfinder:research" "2026-03-01T00:00:00Z"
  comment_on "deanjstone/research#1" "## Checkpoint 1 of 5: Map

Phase 1 is done." "## Checkpoint 2 of 5: History" "## Checkpoint 3 of 5: Operations" "## Checkpoint 4 of 5: Recommendations (draft)" "## Appendix: findings below the top 15, one line each" 'Next for you: read "File now" below (9 items, about 5 minutes) and tell the owner chat which to file.

## Owner steps'
  comment_on "deanjstone/research#2" "## Checkpoint 5 of 5: Final

Done."
  comment_on "deanjstone/research#3" "## Checkpoint 1 of 5: Map" "## Checkpoint 4 of 5: Recommendations (draft)" "Next: Phase 5, not Next for you: yet"
  write_directives $'order_groups: [bug, exhosta, map_child, rest]'
  run --separate-stderr python3 "$SCRIPT" queue --takeable --ranked --lane child
  [ "$status" -eq 0 ]
  [ "$(cut -f1,4,9 <<<"$output" | tr '\t' ',' | tr '\n' ' ')" = "3,child,research#3 " ]
  [[ "$stderr" == *"research#1: skipped"*"closing"* ]]
  [[ "$stderr" == *"research#2: skipped"*"closing"* ]]
}

@test "queue --ranked --limit 1 stops at the first takeable row: comments are read in batches of 4, none past the first batch (example_conf#1902)" {
  repos "deanjstone/research"
  for n in 1 2 3 4 5 6; do
    open_issue "deanjstone/research#$n" "wave:w1,mode:afk,wayfinder:research" "2026-0$n-01T00:00:00Z"
  done
  comment_on "deanjstone/research#1" "## Findings: Obscura against Chrome"
  write_directives $'order_groups: [bug, exhosta, map_child, rest]'
  run --separate-stderr python3 "$SCRIPT" queue --takeable --ranked --lane child --limit 1
  [ "$status" -eq 0 ]
  [ "$(cut -f1,4,9 <<<"$output" | tr '\t' ',' | tr '\n' ' ')" = "2,child,research#2 " ]
  [ "$(grep -c '/comments' "$HOME/gh-calls.txt")" -eq 4 ]
}

@test "queue --ranked: a comments read that fails keeps the research row and says so; a slot-lane row is never read (example_conf#1699)" {
  repos "deanjstone/research" "deanjstone/argus"
  open_issue "deanjstone/research#1" "wave:w1,mode:afk,wayfinder:research" "2026-01-01T00:00:00Z"
  open_issue "deanjstone/argus#2" "wave:w1,mode:afk" "2026-02-01T00:00:00Z"
  touch "$HOME/comments-fail"
  write_directives $'order_groups: [bug, exhosta, map_child, rest]'
  run python3 "$SCRIPT" queue --takeable --ranked
  [ "$status" -eq 0 ]
  [[ "$output" == *"research#1"* ]]
  [[ "$output" == *"argus#2"* ]]
  [[ "$output" == *"research#1: cannot read the comments"* ]]
  [ "$(grep -c '/comments' "$HOME/gh-calls.txt")" -eq 1 ]
}

@test "queue --lane needs --ranked" {
  run python3 "$SCRIPT" queue --takeable --lane child
  [ "$status" -ne 0 ]
}

@test "queue --takeable --ranked: a exhosta moved to acme-org still ranks in the exhosta group (example_conf#1644)" {
  repos "deanjstone/argus"
  org_repos acme-org "acme-org/exhosta"
  open_issue "deanjstone/argus#1" "wave:w1,mode:afk" "2026-01-01T00:00:00Z"
  open_issue "acme-org/exhosta#2" "wave:w1,mode:afk" "2026-03-01T00:00:00Z"
  open_issue "deanjstone/argus#3" "wave:w1,mode:afk,bug" "2026-04-01T00:00:00Z"
  write_directives $'order_groups: [bug, exhosta, map_child, rest]'
  run python3 "$SCRIPT" queue --takeable --ranked
  [ "$status" -eq 0 ]
  [ "$(cut -f1,2,9 <<<"$output" | tr '\t' ',' | tr '\n' ' ')" = "1,bug,argus#3 2,exhosta,exhosta#2 3,rest,argus#1 " ]
}

@test "queue --takeable --ranked: efficiency:exhosta and efficiency:orchestrator rows rank first, oldest first, behind next (example_conf#1270)" {
  repos "deanjstone/argus" "deanjstone/exhosta" "deanjstone/example_conf"
  open_issue "deanjstone/argus#1" "wave:w1,mode:afk,bug" "2026-01-01T00:00:00Z"
  open_issue "deanjstone/exhosta#2" "wave:w1,mode:afk" "2026-01-02T00:00:00Z"
  open_issue "deanjstone/example_conf#3" "wave:later,mode:afk,efficiency:orchestrator" "2026-10-05T00:00:00Z"
  open_issue "deanjstone/argus#4" "wave:w2,mode:afk,efficiency:exhosta" "2026-10-01T00:00:00Z"
  open_issue "deanjstone/argus#5" "wave:later,mode:afk,next" "2026-10-09T00:00:00Z"
  write_directives $'order_groups: [bug, exhosta, map_child, rest]'
  run python3 "$SCRIPT" queue --takeable --ranked
  [ "$status" -eq 0 ]
  [ "$(cut -f1,9 <<<"$output" | tr '\t' ',' | tr '\n' ' ')" = "1,argus#5 2,argus#4 3,example_conf#3 4,argus#1 5,exhosta#2 " ]
}

@test "queue --takeable --label: keeps only takeable rows carrying the label, in both listings (example_conf#1270)" {
  open_issue "deanjstone/argus#1" "wave:w1,mode:afk,efficiency:orchestrator" "2026-01-01T00:00:00Z"
  open_issue "deanjstone/argus#2" "wave:w1,mode:afk" "2026-01-02T00:00:00Z"
  open_issue "deanjstone/argus#3" "wave:w1,mode:hitl,efficiency:orchestrator" "2026-01-03T00:00:00Z"
  open_issue "deanjstone/argus#4" "wave:later,mode:afk,efficiency:orchestrator" "2026-01-04T00:00:00Z" "" "deanjstone/argus#99"
  open_issue "deanjstone/argus#5" "wave:later,mode:afk,efficiency:exhosta" "2026-01-05T00:00:00Z"
  run python3 "$SCRIPT" queue --takeable --label efficiency:orchestrator
  [ "$status" -eq 0 ]
  [ "$(cut -f5 <<<"$output" | tr '\n' ' ')" = "argus#1 " ]
  run python3 "$SCRIPT" queue --label efficiency:exhosta
  [ "$(cut -f5 <<<"$output" | tr '\n' ' ')" = "argus#5 " ]
  run python3 "$SCRIPT" queue --takeable --label no-such-label
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "queue --ranked without --takeable is refused; an unreadable directives record fails (#1057)" {
  run python3 "$SCRIPT" queue --ranked
  [ "$status" -eq 2 ]
  [[ "$output" == *"--ranked needs --takeable"* ]]
  export BACKLOG_DIRECTIVES="$HOME/missing.json"
  run python3 "$SCRIPT" queue --takeable --ranked
  [ "$status" -eq 1 ]
  [[ "$output" == *"cannot read the directives"* ]]
}

@test "queue: the plain listing keeps its columns when the rows gain the ranked fields (#1057)" {
  open_issue "deanjstone/argus#1" "wave:w1,mode:afk,bug" "2026-02-01T00:00:00Z"
  open_issue "deanjstone/argus#2" "wave:w1,mode:afk" "2026-01-01T00:00:00Z"
  run python3 "$SCRIPT" queue
  [ "$output" = "W1"$'\t'"AFK"$'\t'"Todo"$'\t'"2026-01-01"$'\t'"argus#2"$'\t'"issue deanjstone/argus#2"$'\t'"blocked=0"$'\n'"W1"$'\t'"AFK"$'\t'"Todo"$'\t'"2026-02-01"$'\t'"argus#1"$'\t'"issue deanjstone/argus#1"$'\t'"blocked=0" ]
}

@test "ranked: the pure-function unit tests pass (#1057)" {
  run python3 "$REPO_ROOT/tests/test_backlog_labels_ranked.py"
  [ "$status" -eq 0 ] || { echo "$output" >&2; return 1; }
}

@test "loop gate: a stranger's issue, even with mode:afk, and a stranger's comment are never read (tracker#43)" {
  run python3 "$REPO_ROOT/tests/test_trusted_issue_authors.py"
  [ "$status" -eq 0 ] || { echo "$output" >&2; return 1; }
}

@test "sweep: unwaved issues get wave:later, never wave:triage (#628); Held counts as placed; mode and conflicts flagged" {
  all_labels deanjstone/argus
  all_labels deanjstone/example_app_9
  open_issue "deanjstone/argus#1" "mode:afk"
  open_issue "deanjstone/argus#2" "wave:held,mode:hitl"
  open_issue "deanjstone/argus#3" "wave:triage"
  open_issue "deanjstone/argus#4" "wave:w1,wave:w2,mode:afk"
  run python3 "$SCRIPT" sweep
  [ "$status" -eq 0 ]
  [ "$(writes)" = "api -X POST repos/deanjstone/argus/issues/1/labels -f labels[]=wave:later" ]
  [[ "$output" == *"✅ label-sweep — set 1 unwaved open issue(s) to wave:later"* ]]
  [[ "$output" != *"triage"* ]]
  [[ "$output" == *"⚠️ label-sweep — 1 open issue(s) with no single mode:* label: argus#3"* ]]
  [[ "$output" == *"⚠️ label-sweep — deanjstone/argus#4 has conflicting wave labels: wave:w1 wave:w2"* ]]
}

@test "sweep: an unwaved example_conf issue gets wave:later like every other repo (example_conf#1400)" {
  repos "deanjstone/argus" "deanjstone/example_conf"
  all_labels deanjstone/argus
  all_labels deanjstone/example_conf
  all_labels deanjstone/example_app_9
  open_issue "deanjstone/example_conf#1" "mode:afk"
  open_issue "deanjstone/argus#2" "mode:afk"
  run python3 "$SCRIPT" sweep
  [ "$status" -eq 0 ]
  [ "$(writes)" = "$(printf 'api -X POST repos/deanjstone/argus/issues/2/labels -f labels[]=wave:later\napi -X POST repos/deanjstone/example_conf/issues/1/labels -f labels[]=wave:later')" ]
  [[ "$output" == *"✅ label-sweep — set 2 unwaved open issue(s) to wave:later"* ]]
  [[ "$output" != *"wave:w1"* ]]
}

@test "sweep --dry-run: an unwaved example_conf issue would get wave:later (example_conf#1400)" {
  repos "deanjstone/example_conf"
  all_labels deanjstone/example_conf
  all_labels deanjstone/example_app_9
  open_issue "deanjstone/example_conf#1" "mode:afk" "2026-10-16T11:00:00Z"
  run python3 "$SCRIPT" sweep --dry-run
  [ "$status" -eq 0 ]
  [ -z "$(writes)" ]
  [[ "$output" == *"would set 1 unwaved open issue(s) to wave:later (dry run: nothing written)"* ]]
  # It files as Later like any repo, so the placement call judges it too.
  [[ "$output" == *"would keep example_conf#1 in Later"* ]]
  [ "$(claude_calls)" -eq 1 ]
}

# set_parent ref parent-ref [parent-labels] -> the issue is a sub-issue of that parent (example_conf#1399)
set_parent() {
  python3 - "$HOME/search.json" "$@" <<'PY'
import json, sys
path, ref, parent = sys.argv[1:4]
plabels = sys.argv[4] if len(sys.argv) > 4 else "wayfinder:map"
repo, n = ref.split("#")
prepo, pn = parent.split("#")
data = json.load(open(path))
for node in data["data"]["search"]["nodes"]:
    if node["repository"]["nameWithOwner"] == repo and node["number"] == int(n):
        node["parent"] = {"number": int(pn), "repository": {"nameWithOwner": prepo},
                          "labels": {"nodes": [{"name": l} for l in plabels.split(",") if l]}}
json.dump(data, open(path, "w"))
PY
}

@test "sweep: a map child takes its map's wave; a child filed with another wave is corrected with a comment (example_conf#1399)" {
  all_labels deanjstone/argus
  all_labels deanjstone/example_app_9
  open_issue "deanjstone/argus#50" "wave:w1,mode:afk,wayfinder:map"
  open_issue "deanjstone/argus#1" "wave:w2,mode:afk"
  open_issue "deanjstone/argus#2" "wave:w1,mode:afk"
  open_issue "deanjstone/argus#3" "wave:w1,wave:w2,mode:afk"
  open_issue "deanjstone/argus#4" "mode:afk"
  open_issue "deanjstone/argus#5" "wave:w3,mode:afk"
  open_issue "deanjstone/argus#6" "wave:w2,mode:afk"
  for n in 1 2 3 4; do set_parent "deanjstone/argus#$n" "deanjstone/argus#50"; done
  set_parent "deanjstone/argus#5" "deanjstone/argus#99"
  run python3 "$SCRIPT" sweep
  [ "$status" -eq 0 ]
  expected="$(printf '%s\n' \
    'api -X POST repos/deanjstone/argus/issues/1/labels -f labels[]=wave:w1' \
    'api -X DELETE repos/deanjstone/argus/issues/1/labels/wave%3Aw2' \
    'api -X POST repos/deanjstone/argus/issues/1/comments -f body=Wave corrected from W2 to W1: a child of a wayfinder map takes its map'"'"'s wave ([deanjstone/argus#50](https://github.com/deanjstone/argus/issues/50)).' \
    'api -X DELETE repos/deanjstone/argus/issues/3/labels/wave%3Aw2' \
    'api -X POST repos/deanjstone/argus/issues/3/comments -f body=Wave corrected from W2 to W1: a child of a wayfinder map takes its map'"'"'s wave ([deanjstone/argus#50](https://github.com/deanjstone/argus/issues/50)).' \
    'api -X POST repos/deanjstone/argus/issues/4/labels -f labels[]=wave:w1')"
  [ "$(writes)" = "$expected" ] || { echo "$(writes)" >&2; return 1; }
  [[ "$output" == *"✅ label-sweep — set 3 map child(ren) to their map's wave"* ]]
  [[ "$output" != *"set 1 unwaved open issue(s)"* ]]
  [ "$(claude_calls)" -eq 0 ]
}

@test "sweep: a child of a Held or Later map follows it, is not judged for placement, and --dry-run writes nothing (example_conf#1399)" {
  all_labels deanjstone/argus
  all_labels deanjstone/example_app_9
  open_issue "deanjstone/argus#50" "wave:held,mode:hitl,wayfinder:map"
  open_issue "deanjstone/argus#51" "wave:later,mode:afk,wayfinder:map"
  open_issue "deanjstone/argus#1" "wave:w1,mode:afk" "2026-10-16T11:00:00Z"
  open_issue "deanjstone/argus#2" "mode:afk" "2026-10-16T11:00:00Z"
  set_parent "deanjstone/argus#1" "deanjstone/argus#50"
  set_parent "deanjstone/argus#2" "deanjstone/argus#51"
  run python3 "$SCRIPT" sweep --dry-run
  [ "$status" -eq 0 ]
  [ -z "$(writes)" ]
  [[ "$output" == *"would set 2 map child(ren) to their map's wave (dry run: nothing written)"* ]]
  run python3 "$SCRIPT" sweep
  [ "$status" -eq 0 ]
  [[ "$(writes)" == *"issues/1/labels -f labels[]=wave:held"* ]]
  [[ "$(writes)" == *"issues/1/labels/wave%3Aw1"* ]]
  [[ "$(writes)" == *"issues/2/labels -f labels[]=wave:later"* ]]
  [ "$(claude_calls)" -eq 0 ]
}

@test "sweep: a child whose map has conflicting wave labels, or is not a map, is left alone (example_conf#1399)" {
  all_labels deanjstone/argus
  all_labels deanjstone/example_app_9
  open_issue "deanjstone/argus#50" "wave:w1,wave:w2,mode:afk,wayfinder:map"
  open_issue "deanjstone/argus#60" "wave:w1,mode:afk"
  open_issue "deanjstone/argus#1" "wave:w3,mode:afk"
  open_issue "deanjstone/argus#2" "wave:w3,mode:afk"
  set_parent "deanjstone/argus#1" "deanjstone/argus#50"
  set_parent "deanjstone/argus#2" "deanjstone/argus#60" ""
  run python3 "$SCRIPT" sweep
  [ "$status" -eq 0 ]
  [ -z "$(writes)" ]
  [[ "$output" != *"map child"* ]]
}

@test "sweep: creates no label; a repo without the wave/mode labels is reported and its unwaved issues are left alone (example_conf#1323)" {
  all_labels deanjstone/argus
  open_issue "deanjstone/example_app_9#1" "mode:afk"
  open_issue "deanjstone/argus#2" "mode:afk"
  run python3 "$SCRIPT" sweep
  [ "$status" -eq 0 ]
  [ "$(writes)" = "api -X POST repos/deanjstone/argus/issues/2/labels -f labels[]=wave:later" ]
  [ -z "$(writes | grep '/labels -f name=')" ]
  [[ "$output" == *"⚠️ label-sweep — 1 repo(s) lack the wave/mode labels, so their unwaved issues were left alone (run backlog-labels.py sync --repo R --confirm): example_app_9"* ]]
  [[ "$output" == *"✅ label-sweep — set 1 unwaved open issue(s) to wave:later"* ]]
}

# everything_under_old_names repo -> the repo has every label, the renamed ones still under their old names
everything_under_old_names() {
  all_labels "$1"
  rename_label "$1" type:bug bug
  rename_label "$1" steer:next next
}

@test "sweep: warns when a name the code reads exists in no repo, and stays quiet while the old name of a renamed one does (example_conf#1323)" {
  all_labels deanjstone/argus
  all_labels deanjstone/example_app_9
  drop_label deanjstone/argus needs:owner
  drop_label deanjstone/example_app_9 needs:owner
  run python3 "$SCRIPT" sweep
  [ "$status" -eq 0 ]
  [[ "$output" == *"⚠️ label-sweep — 1 label(s) the code reads exist in no repo: needs:owner (run backlog-labels.py sync)"* ]]

  everything_under_old_names deanjstone/argus
  everything_under_old_names deanjstone/example_app_9
  run python3 "$SCRIPT" sweep
  [ "$status" -eq 0 ]
  [[ "$output" != *"exist in no repo"* ]]
}

@test "sweep: one repo that has a name is enough; the warning is per name, not per repo" {
  all_labels deanjstone/argus
  all_labels deanjstone/example_app_9
  drop_label deanjstone/example_app_9 efficiency:exhosta
  drop_label deanjstone/example_app_9 needs:owner
  run python3 "$SCRIPT" sweep
  [[ "$output" != *"exist in no repo"* ]]
  [[ "$output" != *"lack the wave/mode labels"* ]]
}

@test "sweep: a stray mode:both reads as no mode, never as a mode of its own (#604)" {
  all_labels deanjstone/argus
  all_labels deanjstone/example_app_9
  open_issue "deanjstone/argus#1" "wave:w1,mode:both"
  run python3 "$SCRIPT" sweep
  [ "$status" -eq 0 ]
  [[ "$output" == *"⚠️ label-sweep — 1 open issue(s) with no single mode:* label: argus#1"* ]]
  [[ "$output" != *"splitting"* ]]
}

@test "sweep: writes only the unwaved issues' wave label, to stderr, and every stdout line carries a status prefix (#615)" {
  all_labels deanjstone/argus
  all_labels deanjstone/example_app_9
  open_issue "deanjstone/argus#1" "mode:afk"
  python3 "$SCRIPT" sweep >"$HOME/out.txt" 2>"$HOME/err.txt"
  [ "$(writes)" = "api -X POST repos/deanjstone/argus/issues/1/labels -f labels[]=wave:later" ]
  [ -z "$(grep -v -e '^✅' -e '^ℹ️' -e '^⚠️' -e '^❌' "$HOME/out.txt")" ]
  grep -qx "add wave:later to deanjstone/argus#1" "$HOME/err.txt"
  [ -z "$(grep -e "fixed" -e "created" "$HOME/out.txt")" ]
}

@test "sweep: a stale label colour is not its business; sync fixes drift" {
  all_labels deanjstone/argus
  all_labels deanjstone/example_app_9
  sed -i 's/"b60205"/"000000"/' "$HOME/labels/deanjstone_argus.json"
  run python3 "$SCRIPT" sweep
  [ "$status" -eq 0 ]
  [ -z "$(writes)" ]
}

@test "sweep --dry-run: would-write lines stay off stdout, every stdout line has a status prefix, and nothing is written (#615)" {
  all_labels deanjstone/argus
  all_labels deanjstone/example_app_9
  open_issue "deanjstone/argus#1" "mode:afk"
  python3 "$SCRIPT" sweep --dry-run >"$HOME/out.txt" 2>"$HOME/err.txt"
  [ -z "$(grep -v -e '^✅' -e '^ℹ️' -e '^⚠️' -e '^❌' "$HOME/out.txt")" ]
  grep -qx "dry-run: would add wave:later to deanjstone/argus#1" "$HOME/err.txt"
  [ -z "$(writes)" ]
  [ ! -e "$BACKLOG_SYNC_LOG" ]
  grep -qF "would set 1 unwaved open issue(s) to wave:later (dry run: nothing written)" "$HOME/out.txt"
}

@test "sweep: its label writes go to the run log that sync's per-hour cap counts" {
  all_labels deanjstone/argus
  all_labels deanjstone/example_app_9
  open_issue "deanjstone/argus#1" "mode:afk"
  run python3 "$SCRIPT" sweep
  [ "$(wc -l <"$BACKLOG_SYNC_LOG")" -eq 1 ]
  run python3 "$SCRIPT" sync --repo deanjstone/argus
  [[ "$output" == *"cap 400 an hour, 1 used in the last hour"* ]]
}

# ---- placement of newly filed issues (#629) ----------------------------------

new_issue() {  # ref labels -> an issue filed an hour before BACKLOG_NOW
  open_issue "$1" "$2" "2026-10-16T11:00:00Z"
}

@test "place: a new Later issue the model puts in W1 moves to W1, with its reason in the heartbeat; every heartbeat line carries a status prefix and the label writes go to stderr (#615)" {
  all_labels deanjstone/argus; all_labels deanjstone/example_app_9
  open_issue "deanjstone/argus#1" "wave:w1,mode:afk"
  new_issue "deanjstone/argus#5" "wave:later,mode:afk"
  wave_events "deanjstone/argus#5" "wave:later:labeled"
  reply W1 "login crash blocks current work" bug
  run python3 "$SCRIPT" sweep
  [ "$status" -eq 0 ]
  [ "$(claude_calls)" -eq 1 ]
  writes | grep -qxF "api -X POST repos/deanjstone/argus/issues/5/labels -f labels[]=wave:w1"
  writes | grep -qxF "api -X DELETE repos/deanjstone/argus/issues/5/labels/wave%3Alater"
  [[ "$output" == *"✅ label-sweep — placed argus#5 in W1: login crash blocks current work (type: bug)"* ]]
  [ -z "$(writes | grep 'type:')" ]
  [[ "$output" == *"ℹ️ label-sweep — judged 1 new issue(s) with sonnet, cost \$0.02"* ]]
  [ "$(seen_ids)" = "I_argus_5" ]

  new_issue "deanjstone/argus#6" "wave:later,mode:afk"
  reply W2 "next after the current bugs"
  python3 "$SCRIPT" sweep >"$HOME/out.txt" 2>"$HOME/err.txt"
  [ -z "$(grep -v -e '^✅' -e '^ℹ️' -e '^⚠️' -e '^❌' "$HOME/out.txt")" ]
  grep -qx "✅ label-sweep — placed argus#6 in W2: next after the current bugs (type: chore)" "$HOME/out.txt"
  grep -q "add wave:w2 to deanjstone/argus#6" "$HOME/err.txt"
}

@test "place: the model call is headless sonnet with no tools and a JSON schema; the prompt carries the issue and W1/W2" {
  all_labels deanjstone/argus; all_labels deanjstone/example_app_9
  open_issue "deanjstone/argus#1" "wave:w1,mode:afk"
  open_issue "deanjstone/argus#2" "wave:w2,mode:hitl"
  new_issue "deanjstone/argus#5" "wave:later,mode:afk"
  run python3 "$SCRIPT" sweep
  [ "$status" -eq 0 ]
  args="$(cat "$HOME/claude-calls.txt")"
  [[ "$args" == "-p --model sonnet --tools  "* ]]
  [[ "$args" == *"--output-format json"* ]]
  [[ "$args" == *"--json-schema "* ]]
  [[ "$args" == *"--strict-mcp-config"* ]]
  grep -q "issue deanjstone/argus#5" "$HOME/claude-prompts.txt"
  grep -q "body of deanjstone/argus#5" "$HOME/claude-prompts.txt"
  grep -q "argus#1 issue deanjstone/argus#1" "$HOME/claude-prompts.txt"
  grep -q "argus#2 issue deanjstone/argus#2" "$HOME/claude-prompts.txt"
  grep -qx "Labels: mode:afk" "$HOME/claude-prompts.txt"
  ! grep -q "wave:later" "$HOME/claude-prompts.txt"
}

@test "place: the schema and prompt ask for a type from the label file; an answer with an unknown type keeps its wave and reads as no type" {
  all_labels deanjstone/argus; all_labels deanjstone/example_app_9
  new_issue "deanjstone/argus#5" "wave:later,mode:afk"
  reply W1 "crash on start" wizardry
  run python3 "$SCRIPT" sweep
  [ "$status" -eq 0 ]
  args="$(cat "$HOME/claude-calls.txt")"
  [[ "$args" == *'"type": {"type": "string", "enum": ["bug", "build", "chore", "ci", "docs", "feat", "perf", "refactor", "revert", "security", "test"]}'* ]]
  [[ "$args" == *'"required": ["wave", "type", "reason"]'* ]]
  grep -qx -e "- bug: A defect: something broken" "$HOME/claude-prompts.txt"
  grep -qx -e "- feat: New capability" "$HOME/claude-prompts.txt"
  [[ "$output" == *"✅ label-sweep — placed argus#5 in W1: crash on start"* ]]
  [[ "$output" != *"type:"* ]]
}

@test "place: an unwaved new issue gets wave:later, then is judged; Later writes nothing more" {
  all_labels deanjstone/argus; all_labels deanjstone/example_app_9
  new_issue "deanjstone/argus#6" "mode:hitl"
  run python3 "$SCRIPT" sweep
  [ "$status" -eq 0 ]
  [ "$(writes)" = "api -X POST repos/deanjstone/argus/issues/6/labels -f labels[]=wave:later" ]
  [[ "$output" == *"ℹ️ label-sweep — kept argus#6 in Later: no urgency (type: chore)"* ]]
  [ "$(seen_ids)" = "I_argus_6" ]
}

@test "place: never moves an issue already placed: numbered wave, or a wave label ever changed" {
  all_labels deanjstone/argus; all_labels deanjstone/example_app_9
  new_issue "deanjstone/argus#7" "wave:w2,mode:afk"
  new_issue "deanjstone/argus#8" "wave:later,mode:afk"
  wave_events "deanjstone/argus#8" "wave:w1:labeled" "wave:w1:unlabeled" "wave:later:labeled"
  new_issue "deanjstone/argus#9" "wave:later,mode:afk"
  wave_events "deanjstone/argus#9" "wave:triage:labeled" "wave:triage:unlabeled" "wave:later:labeled"
  reply W1 "should never be used"
  run python3 "$SCRIPT" sweep
  [ "$status" -eq 0 ]
  [ "$(claude_calls)" -eq 0 ]
  [ -z "$(writes)" ]
  [[ "$output" != *"placed argus"* ]]
  [[ "$output" == *"ℹ️ label-sweep — 2 new issue(s) already placed by hand, not judged: argus#8, argus#9"* ]]
}

@test "place: never touches wave:held" {
  repos "deanjstone/argus" "deanjstone/budget"
  all_labels deanjstone/argus; all_labels deanjstone/budget; all_labels deanjstone/example_app_9
  new_issue "deanjstone/budget#3" "wave:held,mode:afk"
  reply W1 "should never be used"
  run python3 "$SCRIPT" sweep
  [ "$status" -eq 0 ]
  [ "$(claude_calls)" -eq 0 ]
  [ -z "$(writes)" ]
}

@test "place: an issue is judged once; a second sweep never re-places it" {
  all_labels deanjstone/argus; all_labels deanjstone/example_app_9
  new_issue "deanjstone/argus#5" "wave:later,mode:afk"
  run python3 "$SCRIPT" sweep
  [ "$(claude_calls)" -eq 1 ]
  export BACKLOG_NOW="2026-10-16T18:00:00Z"
  reply W1 "changed its mind"
  run python3 "$SCRIPT" sweep
  [ "$status" -eq 0 ]
  [ "$(claude_calls)" -eq 1 ]
  [[ "$output" != *"placed"* ]]
}

@test "place: only issues filed since the last sweep; the first run looks back 24h" {
  all_labels deanjstone/argus; all_labels deanjstone/example_app_9
  open_issue "deanjstone/argus#3" "wave:later,mode:afk" "2026-10-14T00:00:00Z"
  new_issue "deanjstone/argus#5" "wave:later,mode:afk"
  run python3 "$SCRIPT" sweep
  [ "$(claude_calls)" -eq 1 ]
  grep -q "argus#5" "$HOME/claude-prompts.txt"
  ! grep -q "issue deanjstone/argus#3" "$HOME/claude-prompts.txt"
}

@test "place: a failing model call leaves the issue in Later, reports it, and never fails the sweep" {
  all_labels deanjstone/argus; all_labels deanjstone/example_app_9
  new_issue "deanjstone/argus#5" "wave:later,mode:afk"
  touch "$HOME/claude-fail"
  run python3 "$SCRIPT" sweep
  [ "$status" -eq 0 ]
  [ -z "$(writes)" ]
  [[ "$output" == *"⚠️ label-sweep — could not judge argus#5 (claude exited 1); left in Later"* ]]
}

@test "place: invalid model output (bad wave, empty reason, not JSON, is_error) is a failure, not a placement" {
  all_labels deanjstone/argus; all_labels deanjstone/example_app_9
  new_issue "deanjstone/argus#5" "wave:later,mode:afk"
  for bad in '{"type":"result","is_error":false,"structured_output":{"wave":"W3","reason":"x"}}' \
             '{"type":"result","is_error":false,"structured_output":{"wave":"W1","reason":""}}' \
             'not json' \
             '{"type":"result","is_error":true,"result":"overloaded"}'; do
    rm -rf "$HOME/.argus" "$HOME/gh-calls.txt"
    echo "$bad" >"$HOME/claude-reply.json"
    run python3 "$SCRIPT" sweep
    [ "$status" -eq 0 ]
    [ -z "$(writes)" ]
    [[ "$output" == *"⚠️ label-sweep — could not judge argus#5"*"left in Later"* ]]
  done
}

@test "place --dry-run: prints would-be placements over the last day; writes nothing, records nothing" {
  all_labels deanjstone/argus; all_labels deanjstone/example_app_9
  new_issue "deanjstone/argus#5" "wave:later,mode:afk"
  reply W1 "security fix"
  run python3 "$SCRIPT" sweep --dry-run
  [ "$status" -eq 0 ]
  [ -z "$(writes)" ]
  [[ "$output" == *"ℹ️ label-sweep — would place argus#5 in W1: security fix (type: chore) (dry run)"* ]]
  [ ! -e "$HOME/.argus/backlog-place/state.json" ]
}

@test "place: BACKLOG_PLACE=0 turns placement off" {
  all_labels deanjstone/argus; all_labels deanjstone/example_app_9
  new_issue "deanjstone/argus#5" "wave:later,mode:afk"
  BACKLOG_PLACE=0 run python3 "$SCRIPT" sweep
  [ "$status" -eq 0 ]
  [ "$(claude_calls)" -eq 0 ]
}

# --- alias-aware readers (example_conf#1323) ---

@test "rows: an issue is a bug under bug, type:bug, the Bug issue type or a fix: title, and carries its type" {
  open_issue "deanjstone/argus#1" "wave:w1,mode:afk,bug"
  open_issue "deanjstone/argus#2" "wave:w1,mode:afk,type:bug"
  open_issue "deanjstone/argus#3" "wave:w1,mode:afk"
  set_issue "deanjstone/argus#3" '{"issueType": {"name": "Bug"}}'
  open_issue "deanjstone/argus#4" "wave:w1,mode:afk,type:feat"
  set_issue "deanjstone/argus#4" '{"title": "fix(hooks): the thing"}'
  open_issue "deanjstone/argus#5" "wave:w1,mode:afk,enhancement"
  open_issue "deanjstone/argus#6" "wave:w1,mode:afk"
  run python3 "$SCRIPT" rows
  [ "$status" -eq 0 ]
  python3 - "$output" <<'PY'
import json, sys
rows = {r["number"]: r for r in json.loads(sys.argv[1])}
assert [rows[n]["is_bug"] for n in range(1, 7)] == [True, True, True, True, False, False], rows
assert [rows[n]["type"] for n in range(1, 7)] == ["bug", "bug", "", "feat", "feat", ""], [rows[n]["type"] for n in rows]
PY
}

@test "queue --takeable --ranked: a type:bug issue ranks in the bug group like a bug-labelled one, and steer:next steers like next" {
  repos "deanjstone/argus" "deanjstone/exhosta"
  open_issue "deanjstone/exhosta#1" "wave:w1,mode:afk" "2026-01-01T00:00:00Z"
  open_issue "deanjstone/argus#2" "wave:w1,mode:afk,type:bug" "2026-02-01T00:00:00Z"
  open_issue "deanjstone/argus#3" "wave:w1,mode:afk,bug" "2026-03-01T00:00:00Z"
  open_issue "deanjstone/argus#4" "wave:later,mode:afk,steer:next" "2026-04-01T00:00:00Z"
  open_issue "deanjstone/argus#5" "wave:later,mode:afk,next" "2026-05-01T00:00:00Z"
  write_directives $'order_groups: [bug, exhosta, map_child, rest]'
  run python3 "$SCRIPT" queue --takeable --ranked
  [ "$status" -eq 0 ]
  [ "$(cut -f1,2,9 <<<"$output" | tr '\t' ',' | tr '\n' ' ')" = "1,rest,argus#4 2,rest,argus#5 3,bug,argus#2 4,bug,argus#3 5,exhosta,exhosta#1 " ]
}

@test "queue --label: asks for either name of a renamed label" {
  open_issue "deanjstone/argus#1" "wave:w1,mode:afk,next" "2026-01-01T00:00:00Z"
  open_issue "deanjstone/argus#2" "wave:w1,mode:afk,steer:next" "2026-01-02T00:00:00Z"
  open_issue "deanjstone/argus#3" "wave:w1,mode:afk" "2026-01-03T00:00:00Z"
  run python3 "$SCRIPT" queue --label next
  [ "$(cut -f5 <<<"$output" | tr '\n' ' ')" = "argus#1 argus#2 " ]
  run python3 "$SCRIPT" queue --label steer:next
  [ "$(cut -f5 <<<"$output" | tr '\n' ' ')" = "argus#1 argus#2 " ]
}

# needs-owner (example_conf#794): the decision queue comes from per-repo REST
# listings, never from the search index, which returned partial sets under load.

# issues repo number:title[:pr] ... -> that repo's issues-list payload
issues() {
  local repo="$1"; shift
  python3 - "$repo" "$@" >"$HOME/issues/$(echo "$repo" | tr / _).json" <<'PY'
import json, sys
repo, args = sys.argv[1], sys.argv[2:]
out = []
for spec in args:
    number, _, rest = spec.partition(":")
    title, _, pr = rest.partition(":")
    item = {"number": int(number), "title": title, "html_url": "https://github.com/%s/issues/%s" % (repo, number)}
    if pr == "pr":
        item["pull_request"] = {}
    out.append(item)
print(json.dumps(out))
PY
}

@test "needs-owner: lists every repo's open needs:owner issues in the gh search --json shape, sorted, pull requests dropped; covers forks and excluded repos but not archived ones; asks the REST list, never search or GraphQL" {
  repos "deanjstone/argus" "deanjstone/example_conf" "deanjstone/old:archived"
  issues deanjstone/example_conf "5:Five" "3:Three:pr"
  issues deanjstone/argus "12:Twelve"
  issues deanjstone/old "9:Nine"
  run python3 "$SCRIPT" needs-owner
  [ "$status" -eq 0 ]
  python3 - "$output" <<'PY'
import json, sys
got = json.loads(sys.argv[1])
assert got == [
    {"repository": {"nameWithOwner": "deanjstone/argus"}, "number": 12, "title": "Twelve", "url": "https://github.com/deanjstone/argus/issues/12"},
    {"repository": {"nameWithOwner": "deanjstone/example_conf"}, "number": 5, "title": "Five", "url": "https://github.com/deanjstone/example_conf/issues/5"},
], got
PY

  rm -f "$HOME/issues/deanjstone_argus.json"
  repos "deanjstone/argus" "deanjstone/example_app_11" "deanjstone/t3code:fork" "deanjstone/old:archived"
  issues deanjstone/example_app_11 "1:Excluded repo"
  issues deanjstone/t3code "2:Fork"
  issues deanjstone/old "3:Archived"
  run python3 "$SCRIPT" needs-owner
  [ "$status" -eq 0 ] || { echo "case: forks and excluded repos" >&2; return 1; }
  [ "$(python3 -c 'import json,sys; print(" ".join(sorted(i["repository"]["nameWithOwner"] for i in json.loads(sys.argv[1]))))' "$output")" = "deanjstone/example_app_11 deanjstone/t3code" ] || { echo "case: forks and excluded repos" >&2; return 1; }

  repos "deanjstone/argus"
  rm -f "$HOME/gh-calls.txt"
  run python3 "$SCRIPT" needs-owner
  [ "$status" -eq 0 ] || { echo "case: REST listing" >&2; return 1; }
  grep -qF 'repos/deanjstone/argus/issues?labels=needs%3Aowner&state=open&per_page=100' "$HOME/gh-calls.txt" || { echo "case: REST listing" >&2; return 1; }
  if grep -E 'search|graphql' "$HOME/gh-calls.txt"; then return 1; fi
}

# acme-org (example_conf#1464): repos moved to the org drop out of `user/repos` and out of
# a `user:deanjstone` search, so every reader asks both owners.

@test "needs-owner: also lists the org's repos, asked from orgs/<org>/repos, archived ones left out" {
  repos "deanjstone/argus"
  org_repos acme-org "acme-org/example_app_6" "acme-org/old:archived"
  issues deanjstone/argus "12:Twelve"
  issues acme-org/example_app_6 "519:Five nineteen"
  issues acme-org/old "9:Nine"
  rm -f "$HOME/gh-calls.txt"
  run python3 "$SCRIPT" needs-owner
  [ "$status" -eq 0 ]
  [ "$(python3 -c 'import json,sys; print(" ".join("%s#%d" % (i["repository"]["nameWithOwner"], i["number"]) for i in json.loads(sys.argv[1])))' "$output")" = "acme-org/example_app_6#519 deanjstone/argus#12" ]
  grep -qF 'orgs/acme-org/repos' "$HOME/gh-calls.txt"
  if grep -E 'search|graphql' "$HOME/gh-calls.txt"; then return 1; fi
}

@test "needs-owner: a repo the org list returns for another owner is not the org's" {
  repos "deanjstone/argus"
  python3 - >"$HOME/org-repos-acme-org.json" <<'PY'
import json
print(json.dumps([{"full_name": "someone/else", "owner": {"login": "someone"}, "fork": False, "archived": False}]))
PY
  issues someone/else "1:Not ours"
  run python3 "$SCRIPT" needs-owner
  [ "$status" -eq 0 ]
  [ "$output" = "[]" ]
}

@test "BACKLOG_ORGS names the org owners: unset is acme-org, another value replaces it, empty means none" {
  repos "deanjstone/argus"
  org_repos acme-org "acme-org/example_app_6"
  org_repos other-org "other-org/thing"
  issues acme-org/example_app_6 "1:Hl"
  issues other-org/thing "2:Other"
  issues deanjstone/argus "3:Mine"
  names() { python3 -c 'import json,sys; print(" ".join(i["repository"]["nameWithOwner"] for i in json.loads(sys.argv[1])))' "$1"; }
  run python3 "$SCRIPT" needs-owner
  [ "$(names "$output")" = "acme-org/example_app_6 deanjstone/argus" ]
  BACKLOG_ORGS="other-org" run python3 "$SCRIPT" needs-owner
  [ "$(names "$output")" = "deanjstone/argus other-org/thing" ]
  BACKLOG_ORGS="" run python3 "$SCRIPT" needs-owner
  [ "$(names "$output")" = "deanjstone/argus" ]
  BACKLOG_ORGS="acme-org other-org" run python3 "$SCRIPT" needs-owner
  [ "$(names "$output")" = "acme-org/example_app_6 deanjstone/argus other-org/thing" ]
}

@test "queue: the issue search covers the user and every org, and an org repo's issues are in scope" {
  repos "deanjstone/argus"
  org_repos acme-org "acme-org/example_app_6"
  open_issue "deanjstone/argus#1" "wave:w1,mode:afk"
  open_issue "acme-org/example_app_6#519" "wave:w1,mode:afk"
  rm -f "$HOME/gh-calls.txt"
  run python3 "$SCRIPT" queue --takeable
  [ "$status" -eq 0 ]
  grep -qF 'q=user:deanjstone user:acme-org is:issue is:open archived:false' "$HOME/gh-calls.txt"
  grep -qF 'example_app_6#519' <<<"$output"
  grep -qF 'argus#1' <<<"$output"
}

@test "queue: an org repo listed in BACKLOG_EXCLUDE_REPOS stays out of scope" {
  repos "deanjstone/argus"
  org_repos acme-org "acme-org/example_app_6"
  open_issue "acme-org/example_app_6#519" "wave:w1,mode:afk"
  BACKLOG_EXCLUDE_REPOS="acme-org/example_app_6" run python3 "$SCRIPT" queue --takeable
  [ "$status" -eq 0 ]
  if grep -qF 'example_app_6#519' <<<"$output"; then return 1; fi
}

@test "needs-owner: one repo's listing failing fails the whole run with no partial output" {
  repos "deanjstone/argus" "deanjstone/example_conf" "deanjstone/example_app_3"
  issues deanjstone/argus "12:Twelve"
  issues deanjstone/example_app_3 "10:Ten"
  touch "$HOME/issues-fail/deanjstone_example_conf"
  python3 "$SCRIPT" needs-owner >"$HOME/out" 2>"$HOME/err" && return 1
  [ ! -s "$HOME/out" ]
  grep -qF 502 "$HOME/err"
}

@test "needs-owner: no owner repos at all is a failure, not an empty queue" {
  repos
  python3 "$SCRIPT" needs-owner >"$HOME/out" 2>"$HOME/err" && return 1
  [ ! -s "$HOME/out" ]
  grep -qi 'no repos' "$HOME/err"
}

@test "needs-owner: never more than 4 gh calls in flight across repos" {
  repos $(for i in 1 2 3 4 5 6 7 8 9 10; do echo "deanjstone/r$i"; done)
  touch "$HOME/slow"
  run python3 "$SCRIPT" needs-owner
  [ "$status" -eq 0 ]
  [ "$(grep -c '^start' "$HOME/inflight.log")" -eq 10 ]
  peak=$(python3 - "$HOME/inflight.log" <<'PY'
import sys
now = peak = 0
for line in open(sys.argv[1]):
    now += 1 if line.startswith("start") else -1
    peak = max(peak, now)
print(peak)
PY
)
  [ "$peak" -ge 2 ]
  [ "$peak" -le 4 ]
}

@test "queue --takeable --ranked: one running bug slot skips a second bug and picks different-repo type:security ahead of dev work (config#1947)" {
  org_repos acme-org "acme-org/config" "acme-org/atto"
  open_issue "acme-org/config#1906" "wave:w1,mode:afk,type:bug" "2026-01-01T00:00:00Z"
  open_issue "acme-org/config#1910" "wave:w1,mode:afk,type:bug" "2026-01-02T00:00:00Z"
  open_issue "acme-org/config#1920" "wave:w1,mode:afk,type:security" "2026-01-03T00:00:00Z"
  open_issue "acme-org/atto#10" "wave:w1,mode:afk,type:feat" "2026-01-04T00:00:00Z"
  open_issue "acme-org/atto#11" "wave:w1,mode:afk,type:security" "2026-01-05T00:00:00Z"
  echo '{"slots":[{"issue":"acme-org/example_conf#1906","state":"running"}]}' >"$BACKLOG_SLOTS"
  write_directives $'order_groups: [bug, exhosta, map_child, rest]\nmap_order: []'
  run python3 "$SCRIPT" queue --takeable --ranked
  [ "$status" -eq 0 ]
  [ "$(cut -f9 <<<"$output" | tr '\n' ' ')" = "atto#11 atto#10 config#1920 " ]
  [ "$(cut -f2 <<<"$output" | head -n1)" = "security" ]
}

@test "queue --takeable --ranked: a parked or awaiting_ci bug slot does not block a bug slot (config#1947)" {
  org_repos acme-org "acme-org/config" "acme-org/atto"
  open_issue "acme-org/config#1906" "wave:w1,mode:afk,type:bug" "2026-01-01T00:00:00Z"
  open_issue "acme-org/config#1910" "wave:w1,mode:afk,type:bug" "2026-01-02T00:00:00Z"
  open_issue "acme-org/atto#11" "wave:w1,mode:afk,type:security" "2026-01-05T00:00:00Z"
  echo '{"slots":[{"issue":"acme-org/config#1906","state":"awaiting_ci"}]}' >"$BACKLOG_SLOTS"
  write_directives $'order_groups: [bug, exhosta, map_child, rest]\nmap_order: []'
  run python3 "$SCRIPT" queue --takeable --ranked
  [ "$status" -eq 0 ]
  [ "$(cut -f9 <<<"$output" | tr '\n' ' ')" = "config#1910 atto#11 " ]
}

@test "queue --takeable --ranked: a research issue labelled needs:owner is not offered, and its reason goes to stderr; a research issue without it still is (example_conf#2098)" {
  repos "deanjstone/research"
  open_issue "deanjstone/research#42" "wave:w1,mode:afk,wayfinder:research,needs:owner" "2026-06-01T00:00:00Z"
  open_issue "deanjstone/research#43" "wave:w1,mode:afk,wayfinder:research" "2026-06-02T00:00:00Z"
  write_directives $'order_groups: [bug, exhosta, map_child, rest]\nmap_order: []'
  run --separate-stderr python3 "$SCRIPT" queue --takeable --ranked
  [ "$status" -eq 0 ]
  [[ "$output" != *"research#42"* ]]
  [[ "$output" == *"research#43"* ]]
  [[ "$stderr" == *"research#42"*"needs:owner"* ]]
}

@test "queue --takeable and --takeable --ranked: a GitHub issue labelled needs:owner is not offered in any lane; one without it still is (config#2822)" {
  repos "deanjstone/argus"
  open_issue "deanjstone/argus#10" "wave:w1,mode:afk,type:bug,needs:owner" "2026-06-01T00:00:00Z"
  open_issue "deanjstone/argus#11" "wave:w1,mode:afk,type:bug" "2026-06-02T00:00:00Z"
  open_issue "deanjstone/argus#12" "wave:w1,mode:afk,wayfinder:research,needs:owner" "2026-06-03T00:00:00Z"
  write_directives $'order_groups: [bug, exhosta, map_child, rest]\nmap_order: []'
  run python3 "$SCRIPT" queue --takeable
  [ "$status" -eq 0 ]
  [[ "$output" != *"argus#10"* ]]
  [[ "$output" != *"argus#12"* ]]
  [[ "$output" == *"argus#11"* ]]
  run --separate-stderr python3 "$SCRIPT" queue --takeable --ranked
  [ "$status" -eq 0 ]
  [[ "$output" != *"argus#10"* ]]
  [[ "$output" != *"argus#12"* ]]
  [[ "$output" == *"argus#11"* ]]
  [[ "$stderr" == *"argus#12"*"needs:owner"* ]]
  run python3 "$SCRIPT" queue
  [ "$status" -eq 0 ]
  [[ "$output" == *"argus#10"* ]]
}

@test "queue --takeable --ranked: a second read with unchanged labels reuses the cached queue and rows, and a changed label invalidates it (config#2587)" {
  repos "deanjstone/argus"
  open_issue "deanjstone/argus#1" "wave:w1,mode:afk" "2026-01-01T00:00:00Z"
  open_issue "deanjstone/argus#2" "wave:w1,mode:afk" "2026-02-01T00:00:00Z"
  write_directives $'order_groups: [bug, exhosta, map_child, rest]\nmap_order: []'
  export BACKLOG_OPEN_CACHE="$HOME/open-issues.cache.json"
  export BACKLOG_QUEUE_CACHE="$HOME/queue-ranked.cache.json"
  run python3 "$SCRIPT" queue --takeable --ranked
  [ "$status" -eq 0 ]
  first_output="$output"
  [ -f "$BACKLOG_OPEN_CACHE" ]
  [ -f "$BACKLOG_QUEUE_CACHE" ]
  : > "$HOME/gh-calls.txt"
  run python3 "$SCRIPT" queue --takeable --ranked
  [ "$status" -eq 0 ]
  [ "$output" = "$first_output" ]
  grep -q "updated:>=" "$HOME/gh-calls.txt"
  ! grep -q "is:open" "$HOME/gh-calls.txt"
  python3 - "$HOME/search.json" <<'PY2'
import json, sys
path = sys.argv[1]
data = json.load(open(path))
for node in data["data"]["search"]["nodes"]:
    if node["number"] == 2:
        node["labels"]["nodes"] = [{"name": "wave:w2"}, {"name": "mode:afk"}]
        node["updatedAt"] = "2026-03-01T00:00:00Z"
json.dump(data, open(path, "w"))
PY2
  run python3 "$SCRIPT" queue --takeable --ranked
  [ "$status" -eq 0 ]
  [[ "$output" != "$first_output" ]]
  [[ "$output" == *$'W2\tAFK\tTodo'* ]]
}

@test "priority reuses the cached open issues and a changed label updates the answer (config#2587)" {
  repos "deanjstone/argus"
  open_issue "deanjstone/argus#1" "wave:w1,mode:afk" "2026-01-01T00:00:00Z"
  write_directives $'priority:\n  labels: [efficiency:orchestrator]\n  paused: false'
  export BACKLOG_OPEN_CACHE="$HOME/open-issues.cache.json"
  run python3 "$SCRIPT" priority deanjstone/argus#1
  [ "$status" -eq 0 ]
  python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["priority"] == {"deanjstone/argus#1": False}, d' "$output"
  : > "$HOME/gh-calls.txt"
  run python3 "$SCRIPT" priority deanjstone/argus#1
  [ "$status" -eq 0 ]
  grep -q "updated:>=" "$HOME/gh-calls.txt"
  ! grep -q "is:open" "$HOME/gh-calls.txt"
  python3 - "$HOME/search.json" <<'PY2'
import json, sys
path = sys.argv[1]
data = json.load(open(path))
node = data["data"]["search"]["nodes"][0]
node["labels"]["nodes"].append({"name": "efficiency:orchestrator"})
node["updatedAt"] = "2026-03-01T00:00:00Z"
json.dump(data, open(path, "w"))
PY2
  run python3 "$SCRIPT" priority deanjstone/argus#1
  [ "$status" -eq 0 ]
  python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["priority"] == {"deanjstone/argus#1": True}, d' "$output"
}

@test "priority: an issue listed in priority.issues is exempt under an active pause and the ranked queue lists it (config#2616)" {
  repos "deanjstone/argus"
  open_issue "deanjstone/argus#1" "wave:w1,mode:afk" "2026-01-01T00:00:00Z"
  open_issue "deanjstone/argus#2" "wave:w1,mode:afk" "2026-01-02T00:00:00Z"
  write_directives $'priority:\n  labels: [efficiency:orchestrator]\n  issues:\n    - deanjstone/argus#1\n  paused: true'
  run python3 "$SCRIPT" priority deanjstone/argus#1 deanjstone/argus#2
  [ "$status" -eq 0 ]
  python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["priority"] == {"deanjstone/argus#1": True, "deanjstone/argus#2": False}, d; assert d["reasons"]["deanjstone/argus#1"] == "exempt", d' "$output"
  run --separate-stderr python3 "$SCRIPT" queue --takeable --ranked
  [ "$status" -eq 0 ]
  [ "$(cut -f9 <<<"$output" | tr '\n' ' ')" = "argus#1 " ]
  [[ "$output" == *"priority=exempt"* ]]
  [[ "$stderr" == *"priority paused: 1 off-priority takeable row(s) left out"* ]]
  write_directives $'priority:\n  labels: [efficiency:orchestrator]\n  paused: true'
  run python3 "$SCRIPT" priority deanjstone/argus#1
  [ "$status" -eq 0 ]
  python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["priority"] == {"deanjstone/argus#1": False}, d' "$output"
  write_directives $'priority:\n  labels: [efficiency:orchestrator]\n  issues:\n    - {issue: "deanjstone/argus#1", until: "2000-01-01T00:00:00+00:00"}\n  paused: true'
  run python3 "$SCRIPT" priority deanjstone/argus#1
  [ "$status" -eq 0 ]
  python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["priority"] == {"deanjstone/argus#1": False}, d' "$output"
}
