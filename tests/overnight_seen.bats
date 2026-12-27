#!/usr/bin/env bats
#
# hooks/overnight_seen.py: the record of overnight dates both hosts see (example_conf#1510). exhosta reads and
# writes its own file; HSTB reaches it over ssh. The ssh command is a stub that runs the remote command
# locally against a fake home.

load test_helper.bash

setup() {
  REPO_ROOT="$(repo_root)"
  SCRIPT="$REPO_ROOT/hooks/overnight_seen.py"
  setup_fake_home
  export TICK_PREP_OVERNIGHT_SEEN="$HOME/seen"
  STUB="$(mktemp -d)"
  # ssh -o BatchMode=yes -o ConnectTimeout=5 <host> <command>: drop the five options and the host, run the command.
  printf '#!/usr/bin/env bash\nshift 5\nbash -c "$*"\n' > "$STUB/ssh"
  chmod +x "$STUB/ssh"
  export TICK_PREP_SSH="$STUB/ssh"
}

@test "overnight_seen: exhosta reads nothing from a record that does not exist yet" {
  run python3 "$SCRIPT" read --host exhosta
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "overnight_seen: add writes one key per line, mode 600, once however often it is added" {
  python3 "$SCRIPT" add --host exhosta "overnight 2026-11-25"
  python3 "$SCRIPT" add --host exhosta "overnight 2026-11-25"
  python3 "$SCRIPT" add --host exhosta "overnight 2026-11-26"
  [ "$(cat "$HOME/seen")" = $'overnight 2026-11-25\novernight 2026-11-26' ]
  [ "$(stat -c %a "$HOME/seen")" = 600 ]
  run python3 "$SCRIPT" read --host exhosta
  [ "$output" = $'overnight 2026-11-25\novernight 2026-11-26' ]
}

@test "overnight_seen: a key that is not 'overnight <date>' is refused and nothing is written" {
  run python3 "$SCRIPT" add --host exhosta 'overnight 2026-11-25"; touch /tmp/x; "'
  [ "$status" -eq 64 ]
  run python3 "$SCRIPT" add --host hstb "hello"
  [ "$status" -eq 64 ]
  [ ! -e "$HOME/seen" ]
}

@test "overnight_seen: hstb writes and reads exhosta's record over ssh" {
  python3 "$SCRIPT" add --host hstb "overnight 2026-11-25"
  python3 "$SCRIPT" add --host hstb "overnight 2026-11-25"
  [ "$(cat "$HOME/.argus/loop-wake/overnight.seen")" = "overnight 2026-11-25" ]
  run python3 "$SCRIPT" read --host hstb
  [ "$output" = "overnight 2026-11-25" ]
}

@test "overnight_seen: hstb with exhosta unreachable fails with the reason and writes nothing" {
  printf '#!/usr/bin/env bash\necho "ssh: connect to host exhosta port 22: No route" >&2\nexit 255\n' > "$STUB/ssh"
  run python3 "$SCRIPT" read --host hstb
  [ "$status" -eq 1 ]
  [[ "$output" == *"exhosta is unreachable over ssh"* ]]
  run python3 "$SCRIPT" add --host hstb "overnight 2026-11-25"
  [ "$status" -eq 1 ]
  [ ! -e "$HOME/.argus/loop-wake/overnight.seen" ]
}
