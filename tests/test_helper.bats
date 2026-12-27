load test_helper.bash

# wait_for_server_port: how the bats fake servers are waited on at start-up
# (deanjstone/example_conf#836). The old wait counted 200 sleeps of 0.05 s, so
# a loaded runner ran out of "time" long before 10 s of wall clock had passed.

setup() {
  setup_fake_home
  PORT_FILE="$HOME/port"
  ERR_FILE="$HOME/stderr"
  : >"$ERR_FILE"
}

teardown() {
  [[ -n "${STUB_PID:-}" ]] && kill "$STUB_PID" 2>/dev/null || true
  teardown_fake_home
}

# A stub server: sleeps $1 seconds, then writes its port file.
start_slow_stub() {
  bash -c 'sleep "$1"; echo 4242 >"$2"' _ "$1" "$PORT_FILE" >/dev/null 2>&1 3>&- &
  STUB_PID=$!
}

@test "wait_for_server_port returns at once when the port file is already there" {
  echo 4242 >"$PORT_FILE"
  sleep 30 3>&- & STUB_PID=$!
  run wait_for_server_port "$PORT_FILE" "$STUB_PID" "$ERR_FILE" "stub"
  [ "$status" -eq 0 ]
}

@test "wait_for_server_port waits for a server that is slow to write its port" {
  start_slow_stub 2
  run wait_for_server_port "$PORT_FILE" "$STUB_PID" "$ERR_FILE" "stub"
  [ "$status" -eq 0 ]
  [ -s "$PORT_FILE" ]
}

@test "wait_for_server_port fails at once, with the server's stderr, when it has died" {
  bash -c 'echo "boom: address in use" >&2; exit 3' 2>"$ERR_FILE" 3>&- &
  STUB_PID=$!
  local started=$SECONDS
  SERVER_START_TIMEOUT=30 run wait_for_server_port "$PORT_FILE" "$STUB_PID" "$ERR_FILE" "stub"
  [ "$status" -ne 0 ]
  [[ "$output" == *"stub exited before it was ready"* ]]
  [[ "$output" == *"boom: address in use"* ]]
  [ $((SECONDS - started)) -lt 5 ]
}

@test "wait_for_server_port gives up on a server that never writes its port, naming the budget" {
  sleep 30 3>&- & STUB_PID=$!
  SERVER_START_TIMEOUT=1 run wait_for_server_port "$PORT_FILE" "$STUB_PID" "$ERR_FILE" "stub"
  [ "$status" -ne 0 ]
  [[ "$output" == *"stub did not start within 1s"* ]]
}

# assert_fake_home (example_conf#1621): a helper that writes under $HOME/.argus must refuse when
# HOME is the real home, not the directory setup_fake_home made.

@test "assert_fake_home passes in a setup_fake_home directory" {
  run assert_fake_home
  [ "$status" -eq 0 ]
}

@test "assert_fake_home refuses a HOME that is not the fake one, and says so" {
  local real="$BATS_TEST_TMPDIR/real-home"
  mkdir -p "$real"
  HOME="$real" run assert_fake_home
  [ "$status" -ne 0 ]
  [[ "$output" == *"refusing: HOME"* ]]
}

@test "assert_fake_home refuses when setup_fake_home never ran" {
  local kept="$FAKE_HOME"
  unset FAKE_HOME
  run assert_fake_home
  FAKE_HOME="$kept"
  [ "$status" -ne 0 ]
}

@test "assert_fake_home refuses a fake home outside the temp root" {
  local kept="$FAKE_HOME"
  FAKE_HOME="/home/someone/real"
  HOME="$FAKE_HOME" run assert_fake_home
  FAKE_HOME="$kept"
  [ "$status" -ne 0 ]
}

@test "the loop_wake setup writes no token or thread file when HOME is real" {
  local real="$BATS_TEST_TMPDIR/real-home"
  mkdir -p "$real"
  run bash -c '
    load_root="$1"
    load() { source "$load_root/tests/$1"; }   # bats `load`, which a bare bash lacks
    load loop_wake_helper.bash
    setup_fake_home() { FAKE_HOME=$(mktemp -d); }   # a setup that leaves HOME untouched
    export LOOP_WAKE_FIXTURE="$2/none"
    HOME="$3" setup
  ' _ "$(repo_root)" "$BATS_TEST_TMPDIR" "$real"
  [ "$status" -ne 0 ]
  [[ "$output" == *"refusing: HOME"* ]]
  [ ! -e "$real/.argus" ]
  [ ! -e "$real/deploy" ]
}

@test "the briefings fake writes no token when HOME is real" {
  local real="$BATS_TEST_TMPDIR/real-home"
  mkdir -p "$real"
  HOME="$real" run use_shared_fake_briefings_api
  [ "$status" -ne 0 ]
  [ ! -e "$real/.argus" ]
}

# example_conf#1853: a late writer under the fake home (a detached git gc in a bare remote)
# made `rm -rf` fail with "Directory not empty" and red the whole run.
@test "teardown_fake_home removes the home while a late writer is still adding files" {
  mkdir -p "$FAKE_HOME/remote.git/objects"
  ( for i in $(seq 1 40); do : >"$FAKE_HOME/remote.git/objects/late-$i" 2>/dev/null; sleep 0.01; done ) &
  local writer=$!
  local keep="$FAKE_HOME"
  rm() { sleep 0.05; command rm "$@"; }
  run teardown_fake_home
  unset -f rm
  wait "$writer" 2>/dev/null || true
  [ "$status" -eq 0 ]
  [ ! -e "$keep" ]
  FAKE_HOME=""
}
