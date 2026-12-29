#!/usr/bin/env bats
#
# hooks/gh-caller.sh (example_conf#1700): the `gh` on PATH for every shell on a host. It names the caller of
# each call (a slot worker, the tick thread, the owner chat or a loop script), logs one line a call to
# ~/.argus/loop-wake/gh-calls.log, and runs a worker's or the tick thread's reads with the loop's token (the
# App's installation token, else the second token), so they stop spending the owner's quota.
# The role comes from a per-session file (hooks/gh-role-mark.py writes it) keyed by CLAUDE_CODE_SESSION_ID,
# or from the cwd for the orchestrator threads. Nothing here reaches GitHub: gh is a stub, tokens are made up.

bats_require_minimum_version 1.5.0
load test_helper.bash

setup() {
  setup_fake_home
  ROOT="$(repo_root)"
  SHIM="$ROOT/hooks/gh-caller.sh"
  unset ARGUS_CONFIG_GH_LOOP_TOKEN GH_LOOP_TOKEN_FILE GH_TOKEN GH_BIN GH_LOOP_AUTH GH_CALLER GH_CALLER_ROUTE_WRITES
  unset ARGUS_CONFIG_GH_APP_ID ARGUS_CONFIG_GH_APP_PRIVATE_KEY GH_CALLER_SHIM_ACTIVE T3CODE_THREAD_ID
  unset ARGUS_CONFIG_GH_APP_ORG_LOOP_ID ARGUS_CONFIG_GH_APP_ORG_LOOP_PRIVATE_KEY
  unset ARGUS_CONFIG_GH_APP_PERS_LOOP_ID ARGUS_CONFIG_GH_APP_PERS_LOOP_PRIVATE_KEY
  export CLAUDE_CODE_SESSION_ID=sess-1234abcd
  LOG="$HOME/.argus/loop-wake/gh-calls.log"
  ROLES="$HOME/.argus/loop-wake/roles"
  # The real gh: writes the token it saw and its arguments, answers with a made-up status.
  REAL="$BATS_TEST_TMPDIR/real"
  mkdir -p "$REAL"
  cat >"$REAL/gh" <<'SH'
#!/usr/bin/env bash
printf '%s' "${GH_TOKEN-unset}" >"$STUB_OUT.token"
printf '%s\n' "$*" >"$STUB_OUT.args"
exit "${STUB_EXIT:-0}"
SH
  chmod +x "$REAL/gh"
  export STUB_OUT="$BATS_TEST_TMPDIR/seen"
  export GH_LOOP_REAL_BIN="$REAL/gh"
}

teardown() {
  teardown_fake_home
}

seen_token() { cat "$STUB_OUT.token"; }
seen_args() { cat "$STUB_OUT.args"; }

# role_file ROLE [SESSION]: what hooks/gh-role-mark.py leaves for a session.
role_file() {
  mkdir -p "$ROLES"
  printf '%s\n' "$1" >"$ROLES/${2:-$CLAUDE_CODE_SESSION_ID}"
}

# last_field FIELD: one field of the last log line.
last_field() {
  python3 -c 'import json,sys; print(json.loads(open(sys.argv[1]).read().splitlines()[-1])[sys.argv[2]])' "$LOG" "$1"
}

@test "arguments and exit status reach the real gh unchanged" {
  STUB_EXIT=3 run bash "$SHIM" issue view 5 -R acme/widgets --json title
  [ "$status" -eq 3 ]
  [ "$(seen_args)" = "issue view 5 -R acme/widgets --json title" ]
}

@test "no role file and an ordinary cwd: the owner, logged, never routed" {
  ARGUS_CONFIG_GH_LOOP_TOKEN=loop-tok GH_TOKEN=owner-tok run bash "$SHIM" issue list -R acme/widgets
  [ "$status" -eq 0 ]
  [ "$(seen_token)" = owner-tok ]
  [ "$(last_field caller)" = owner ]
  [ "$(last_field auth)" = login ]
  [ "$(last_field cmd)" = "issue list" ]
}

@test "a worker's read runs with the loop token and is logged as worker, auth loop-token" {
  role_file worker
  ARGUS_CONFIG_GH_LOOP_TOKEN=loop-tok GH_TOKEN=owner-tok run bash "$SHIM" run list -R acme/widgets
  [ "$status" -eq 0 ]
  [ "$(seen_token)" = loop-tok ]
  [ "$(last_field caller)" = worker ]
  [ "$(last_field auth)" = loop-token ]
}

@test "a worker with no loop token configured keeps the login and says so" {
  role_file worker
  GH_TOKEN=owner-tok run bash "$SHIM" pr view 9 -R acme/widgets
  [ "$(seen_token)" = owner-tok ]
  [ "$(last_field caller)" = worker ]
  [ "$(last_field auth)" = login ]
}

@test "reads that route: view, list, checks, status, diff, watch, search, api GET and a graphql query" {
  role_file worker
  export ARGUS_CONFIG_GH_LOOP_TOKEN=loop-tok
  local call
  for call in "issue view 1" "issue list" "pr view 2" "pr list" "pr checks 2" "pr status" "pr diff 2" \
    "run list" "run view 3" "run watch 3" "search issues foo" "repo view acme/widgets" \
    "api repos/acme/widgets/issues" "api repos/acme/widgets/pulls --paginate" \
    "api graphql -f query=query{viewer{login}}" "release list"; do
    rm -f "$STUB_OUT.token"
    # shellcheck disable=SC2086
    bash "$SHIM" $call
    [ "$(seen_token)" = loop-tok ] || { echo "not routed: $call" >&2; return 1; }
  done
}

@test "writes keep the login: merge, comment, edit, create, close, api POST and graphql mutation" {
  role_file worker
  export ARGUS_CONFIG_GH_LOOP_TOKEN=loop-tok GH_TOKEN=owner-tok
  local call
  for call in "pr merge 2 --rebase --delete-branch" "issue comment 1 --body-file f" "issue edit 1 --add-label x" \
    "pr create --draft" "issue close 1" "pr ready 2" "run rerun 3" "api -X POST repos/acme/widgets/issues/1/assignees" \
    "api --method=DELETE repos/acme/widgets/git/refs/heads/x" "api repos/acme/widgets/issues -f title=t" \
    "api repos/acme/widgets/issues -F body=@f" "api graphql -f query=mutation{x}" "unknowncmd foo"; do
    rm -f "$STUB_OUT.token"
    # shellcheck disable=SC2086
    bash "$SHIM" $call
    [ "$(seen_token)" = owner-tok ] || { echo "routed a write: $call" >&2; return 1; }
  done
}

@test "GH_CALLER_ROUTE_WRITES=1 routes a worker's write too" {
  role_file worker
  ARGUS_CONFIG_GH_LOOP_TOKEN=loop-tok GH_TOKEN=owner-tok GH_CALLER_ROUTE_WRITES=1 run bash "$SHIM" pr merge 2 --rebase
  [ "$(seen_token)" = loop-tok ]
}

@test "the tick thread (cwd ~/aquila/opsmgr) is routed, the owner chat (cwd ~/aquila) is not" {
  mkdir -p "$HOME/aquila/opsmgr"
  export ARGUS_CONFIG_GH_LOOP_TOKEN=loop-tok GH_TOKEN=owner-tok
  (cd "$HOME/aquila/opsmgr" && bash "$SHIM" issue list)
  [ "$(seen_token)" = loop-tok ]
  [ "$(last_field caller)" = tick ]
  (cd "$HOME/aquila" && bash "$SHIM" issue list)
  [ "$(seen_token)" = owner-tok ]
  [ "$(last_field caller)" = owner ]
}

# lease_holder THREAD: the direction lease holder's T3 thread (what the tick writes; example_conf#1812).
lease_holder() {
  mkdir -p "$HOME/.argus/loop-wake"
  printf '%s\n' "$1" >"$HOME/.argus/loop-wake/direction.thread"
}

@test "the lease holder's thread is the tick wherever it runs (example_conf#1858)" {
  mkdir -p "$HOME/aquila"
  lease_holder thread-tick-1
  export ARGUS_CONFIG_GH_LOOP_TOKEN=loop-tok GH_TOKEN=owner-tok
  (cd "$HOME/aquila" && T3CODE_THREAD_ID=thread-tick-1 bash "$SHIM" issue list)
  [ "$(seen_token)" = loop-tok ]
  [ "$(last_field caller)" = tick ]
}

@test "a thread in ~/aquila that is not the lease holder stays the owner (example_conf#1858)" {
  mkdir -p "$HOME/aquila"
  lease_holder thread-tick-1
  export ARGUS_CONFIG_GH_LOOP_TOKEN=loop-tok GH_TOKEN=owner-tok
  (cd "$HOME/aquila" && T3CODE_THREAD_ID=thread-owner-2 bash "$SHIM" issue list)
  [ "$(seen_token)" = owner-tok ]
  [ "$(last_field caller)" = owner ]
}

@test "no lease file and no thread id in ~/aquila stays the owner (example_conf#1858)" {
  mkdir -p "$HOME/aquila"
  export ARGUS_CONFIG_GH_LOOP_TOKEN=loop-tok GH_TOKEN=owner-tok
  (cd "$HOME/aquila" && T3CODE_THREAD_ID=thread-owner-2 bash "$SHIM" issue list)
  [ "$(last_field caller)" = owner ]
  [ "$(seen_token)" = owner-tok ]
}

@test "a worker role file wins over the lease holder (example_conf#1858)" {
  mkdir -p "$HOME/aquila"
  lease_holder thread-tick-1
  role_file worker
  (cd "$HOME/aquila" && T3CODE_THREAD_ID=thread-tick-1 ARGUS_CONFIG_GH_LOOP_TOKEN=loop-tok bash "$SHIM" issue list)
  [ "$(last_field caller)" = worker ]
}

@test "a worker role file wins over the cwd" {
  mkdir -p "$HOME/aquila/opsmgr"
  role_file worker
  (cd "$HOME/aquila/opsmgr" && ARGUS_CONFIG_GH_LOOP_TOKEN=loop-tok bash "$SHIM" issue list)
  [ "$(last_field caller)" = worker ]
}

@test "another session's role file does not leak: this session is still the owner" {
  role_file worker some-other-session
  GH_TOKEN=owner-tok ARGUS_CONFIG_GH_LOOP_TOKEN=loop-tok run bash "$SHIM" issue list
  [ "$(seen_token)" = owner-tok ]
  [ "$(last_field caller)" = owner ]
}

@test "GH_CALLER overrides the role, an unknown value is ignored" {
  ARGUS_CONFIG_GH_LOOP_TOKEN=loop-tok GH_CALLER=worker run bash "$SHIM" issue list
  [ "$(last_field caller)" = worker ]
  [ "$(seen_token)" = loop-tok ]
  GH_CALLER='x"y' run bash "$SHIM" issue list
  [ "$(last_field caller)" = owner ]
}

@test "a loop script that already sourced gh-loop-env.sh is logged as script and its token is left alone" {
  role_file worker
  GH_LOOP_AUTH=app GH_TOKEN=minted-tok run bash "$SHIM" issue list
  [ "$(seen_token)" = minted-tok ]
  [ "$(last_field caller)" = script ]
  [ "$(last_field auth)" = app ]
}

@test "with the App configured a worker's read is run through gh-loop.sh and the minted token" {
  role_file worker
  local stub="$BATS_TEST_TMPDIR/appstub"
  mkdir -p "$stub"
  cat >"$stub/gh-app-token.sh" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in --configured) exit 0 ;; esac
printf 'minted-for-%s' "$1"
SH
  cp "$ROOT/hooks/gh-caller.sh" "$ROOT/hooks/gh-loop.sh" "$ROOT/hooks/gh-loop-env.sh" "$stub/"
  GH_TOKEN=owner-tok run bash "$stub/gh-caller.sh" issue view 1 -R acme/widgets
  [ "$status" -eq 0 ]
  [ "$(seen_token)" = minted-for-acme ]
  [ "$(last_field auth)" = app ]
}

@test "auth, config, version and help are passed through unlogged and unrouted" {
  role_file worker
  export ARGUS_CONFIG_GH_LOOP_TOKEN=loop-tok GH_TOKEN=owner-tok
  local call
  for call in "auth status" "config get editor" "--version" "version" "help" "extension list"; do
    rm -f "$STUB_OUT.token"
    # shellcheck disable=SC2086
    bash "$SHIM" $call
    [ "$(seen_token)" = owner-tok ] || { echo "routed: $call" >&2; return 1; }
  done
  [ ! -e "$LOG" ]
}

@test "the log line names the command, never the arguments, and holds no token" {
  role_file worker
  ARGUS_CONFIG_GH_LOOP_TOKEN=loop-secret-tok GH_TOKEN=owner-secret-tok \
    run bash "$SHIM" api repos/acme/widgets/issues/1 --jq .body
  run cat "$LOG"
  [[ "$output" != *secret* ]]
  [[ "$output" != *widgets* ]]
  [ "$(last_field cmd)" = api ]
  [ "$(last_field session)" = sess-123 ]
}

@test "one line a call, in the order made, each valid JSON with a UTC time" {
  bash "$SHIM" issue list
  bash "$SHIM" pr view 1
  [ "$(wc -l <"$LOG")" -eq 2 ]
  run python3 -c '
import json, re, sys
rows = [json.loads(l) for l in open(sys.argv[1])]
assert [r["cmd"] for r in rows] == ["issue list", "pr view"], rows
assert all(re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ", r["at"]) for r in rows), rows
' "$LOG"
  [ "$status" -eq 0 ]
}

@test "the log is private (mode 600) and trimmed past its cap" {
  GH_CALLS_LOG_LINES=20 bash "$SHIM" issue list
  [ "$(stat -c %a "$LOG")" = 600 ]
  local i
  for i in $(seq 1 60); do GH_CALLS_LOG_LINES=20 bash "$SHIM" pr view "$i"; done
  [ "$(wc -l <"$LOG")" -le 40 ]
  [ "$(last_field cmd)" = "pr view" ]
}

@test "a log that cannot be written never stops the call" {
  mkdir -p "$HOME/.argus/loop-wake"
  printf 'x' >"$HOME/.argus/loop-wake/blocker"
  GH_CALLS_LOG="$HOME/.argus/loop-wake/blocker/gh-calls.log" STUB_EXIT=4 run bash "$SHIM" issue list
  [ "$status" -eq 4 ]
  [ "$(seen_args)" = "issue list" ]
}

@test "installed as gh on PATH it finds the real gh and does not call itself" {
  unset GH_LOOP_REAL_BIN
  mkdir -p "$BATS_TEST_TMPDIR/shimbin"
  ln -s "$SHIM" "$BATS_TEST_TMPDIR/shimbin/gh"
  PATH="$BATS_TEST_TMPDIR/shimbin:$REAL:$PATH" run gh issue list -R acme/widgets
  [ "$status" -eq 0 ]
  [ "$(seen_args)" = "issue list -R acme/widgets" ]
  [ "$(wc -l <"$LOG")" -eq 1 ]
}

@test "with no real gh anywhere it says so and exits 127" {
  unset GH_LOOP_REAL_BIN
  mkdir -p "$BATS_TEST_TMPDIR/shimbin"
  ln -s "$SHIM" "$BATS_TEST_TMPDIR/shimbin/gh"
  PATH="$BATS_TEST_TMPDIR/shimbin:/nonexistent" run /bin/bash "$BATS_TEST_TMPDIR/shimbin/gh" issue list
  [ "$status" -eq 127 ]
  [[ "$output" == *"no real gh"* ]]
}
