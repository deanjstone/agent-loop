#!/usr/bin/env bats
#
# scripts/heavy-lock.sh (example_conf#1488): one host-wide lock so only one full local
# check runs at a time. Three overlapping scripts/check.sh runs on 19 Nov 2026 made
# systemd-oomd kill five agent scopes. The lock file, the memory-pressure file and the
# timeouts are all env-overridable, so these tests never touch the real host lock or
# /proc/pressure/memory.

load test_helper.bash

setup() {
  LOCK_SCRIPT="$(repo_root)/scripts/heavy-lock.sh"
  export HEAVY_LOCK_FILE="$BATS_TEST_TMPDIR/heavy.lock"
  export HEAVY_LOCK_PSI_FILE="$BATS_TEST_TMPDIR/psi"
  export HEAVY_LOCK_IO_FILE="$BATS_TEST_TMPDIR/io"
  export HEAVY_LOCK_POLL=0.1
  unset HEAVY_LOCK_HELD HEAVY_LOCK_TIMEOUT HEAVY_LOCK_PSI_MAX HEAVY_LOCK_IO_MAX
  psi 0.00
  io 0.00
}

# psi <avg60>: write a /proc/pressure/memory-shaped file.
psi() {
  printf 'some avg10=0.00 avg60=%s avg300=0.00 total=1\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=1\n' "$1" >"$HEAVY_LOCK_PSI_FILE"
}

# io <full avg60>: write a /proc/pressure/io-shaped file (example_conf#1761: a worker's pnpm
# install held homelab's disk at 98% IO pressure and the ops hub stopped answering).
io() {
  printf 'some avg10=0.00 avg60=0.00 avg300=0.00 total=1\nfull avg10=0.00 avg60=%s avg300=0.00 total=1\n' "$1" >"$HEAVY_LOCK_IO_FILE"
}

@test "heavy-lock.sh runs the command and returns its exit status" {
  run bash "$LOCK_SCRIPT" bash -c 'echo ran; exit 7'
  [ "$status" -eq 7 ]
  [[ "$output" == *"ran"* ]]
}

@test "heavy-lock.sh with no command is a usage error" {
  run bash "$LOCK_SCRIPT"
  [ "$status" -eq 2 ]
  [[ "$output" == *"usage:"* ]]
}

@test "two concurrent runs serialise: their critical sections never overlap" {
  log="$BATS_TEST_TMPDIR/order.log"
  stub="$BATS_TEST_TMPDIR/stub.sh"
  cat >"$stub" <<'STUB'
#!/usr/bin/env bash
echo "start $1" >>"$ORDER_LOG"
sleep 1
echo "end $1" >>"$ORDER_LOG"
STUB
  export ORDER_LOG="$log"
  bash "$LOCK_SCRIPT" bash "$stub" A &
  first=$!
  bash "$LOCK_SCRIPT" bash "$stub" B &
  second=$!
  wait "$first"
  wait "$second"
  # Whichever got the lock first finished before the other started.
  [ "$(wc -l <"$log")" -eq 4 ]
  [ "$(sed -n 1p "$log" | cut -d' ' -f1)" = start ]
  [ "$(sed -n 2p "$log" | cut -d' ' -f1)" = end ]
  [ "$(sed -n 1p "$log" | cut -d' ' -f2)" = "$(sed -n 2p "$log" | cut -d' ' -f2)" ]
  [ "$(sed -n 3p "$log" | cut -d' ' -f1)" = start ]
  [ "$(sed -n 4p "$log" | cut -d' ' -f1)" = end ]
}

@test "a run that cannot get the lock before the timeout exits 75 without running the command" {
  marker="$BATS_TEST_TMPDIR/ran"
  bash "$LOCK_SCRIPT" sleep 2 &
  holder=$!
  sleep 0.5
  HEAVY_LOCK_TIMEOUT=1 run bash "$LOCK_SCRIPT" touch "$marker"
  [ "$status" -eq 75 ]
  [[ "$output" == *"timed out"* ]]
  [ ! -e "$marker" ]
  wait "$holder"
}

@test "a run waits while memory some avg60 is at or above the limit, then runs once it drops" {
  psi 12.50
  ( sleep 1; psi 0.50 ) &
  start=$SECONDS
  run bash "$LOCK_SCRIPT" echo ran
  [ "$status" -eq 0 ]
  [[ "$output" == *"waiting"* ]]
  [[ "$output" == *"ran"* ]]
  [ $((SECONDS - start)) -ge 1 ]
}

@test "memory pressure that never clears times out with exit 75" {
  psi 10.00
  HEAVY_LOCK_TIMEOUT=1 run bash "$LOCK_SCRIPT" echo ran
  [ "$status" -eq 75 ]
  [[ "$output" == *"timed out"* ]]
  [[ "$output" != *$'\nran'* ]]
}

@test "HEAVY_LOCK_PSI_MAX moves the limit" {
  psi 12.50
  HEAVY_LOCK_PSI_MAX=20 run bash "$LOCK_SCRIPT" echo ran
  [ "$status" -eq 0 ]
  [[ "$output" == *"ran"* ]]
}

@test "a missing pressure file does not block the run" {
  rm -f "$HEAVY_LOCK_PSI_FILE"
  run bash "$LOCK_SCRIPT" echo ran
  [ "$status" -eq 0 ]
}

@test "a nested run (HEAVY_LOCK_HELD set) passes straight through, so a check cannot deadlock on itself" {
  bash "$LOCK_SCRIPT" sleep 2 &
  holder=$!
  sleep 0.5
  HEAVY_LOCK_HELD=1 HEAVY_LOCK_TIMEOUT=1 run bash "$LOCK_SCRIPT" echo nested
  [ "$status" -eq 0 ]
  [[ "$output" == *"nested"* ]]
  wait "$holder"
}

@test "the command runs with HEAVY_LOCK_HELD=1 so a nested call knows the lock is held" {
  run bash "$LOCK_SCRIPT" bash -c 'echo "held=$HEAVY_LOCK_HELD"'
  [ "$status" -eq 0 ]
  [[ "$output" == *"held=1"* ]]
}

@test "the lock is released when the command ends" {
  bash "$LOCK_SCRIPT" true
  HEAVY_LOCK_TIMEOUT=1 run bash "$LOCK_SCRIPT" echo again
  [ "$status" -eq 0 ]
}

@test "the default lock is under /run/user/<uid> when that exists" {
  unset HEAVY_LOCK_FILE
  if [ ! -d "/run/user/$(id -u)" ]; then skip "no /run/user/$(id -u) here"; fi
  grep -q '/run/user/' "$LOCK_SCRIPT"
  grep -q 'heavy.lock' "$LOCK_SCRIPT"
}

@test "with no /run/user/<uid> the lock falls back to a temp file instead of failing" {
  unset HEAVY_LOCK_FILE
  HEAVY_LOCK_RUN_DIR="$BATS_TEST_TMPDIR/no-such-dir" TMPDIR="$BATS_TEST_TMPDIR" run bash "$LOCK_SCRIPT" echo ran
  [ "$status" -eq 0 ]
  [[ "$output" == *"ran"* ]]
  [ -e "$BATS_TEST_TMPDIR/heavy-lock-$(id -u).lock" ]
}

# The memory cap (example_conf#1654): the lock keeps two checks from overlapping, but one
# check on its own took ~3 GB of an 8 GB homelab and made the kernel OOM killer take the
# worker's whole scope, t3-threads-reporter and runner-watchdog with it. The locked command
# now runs in a transient user scope with MemoryMax, so an over-limit check dies alone.
# HEAVY_LOCK_SYSTEMD_RUN names the launcher; these tests point it at a stub that logs its
# arguments and runs the command after `--`.

# stub_systemd_run <exit status of the probe>: write the stub and point the lock at it.
stub_systemd_run() {
  SD_LOG="$BATS_TEST_TMPDIR/systemd-run.log"
  export SD_LOG SD_PROBE_STATUS="$1"
  cat >"$BATS_TEST_TMPDIR/systemd-run" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$SD_LOG"
args=("$@")
for i in "${!args[@]}"; do
  if [ "${args[$i]}" = -- ]; then
    rest=("${args[@]:$((i + 1))}")
    break
  fi
done
if [ "${rest[0]:-}" = true ]; then
  exit "$SD_PROBE_STATUS"
fi
exec "${rest[@]}"
STUB
  chmod +x "$BATS_TEST_TMPDIR/systemd-run"
  export HEAVY_LOCK_SYSTEMD_RUN="$BATS_TEST_TMPDIR/systemd-run"
}

@test "the command runs in a user scope capped at MemoryMax=3G by default, with no swap" {
  stub_systemd_run 0
  unset HEAVY_LOCK_MEMORY_MAX
  run bash "$LOCK_SCRIPT" bash -c 'echo ran'
  [ "$status" -eq 0 ]
  [[ "$output" == *"ran"* ]]
  grep -q -- '--user --scope' "$SD_LOG"
  grep -q -- 'MemoryMax=3G' "$SD_LOG"
  grep -q -- 'MemorySwapMax=0' "$SD_LOG"
}

@test "HEAVY_LOCK_MEMORY_MAX moves the cap" {
  stub_systemd_run 0
  HEAVY_LOCK_MEMORY_MAX=1500M run bash "$LOCK_SCRIPT" echo ran
  [ "$status" -eq 0 ]
  grep -q -- 'MemoryMax=1500M' "$SD_LOG"
}

@test "HEAVY_LOCK_MEMORY_MAX=0 runs the command with no scope at all" {
  stub_systemd_run 0
  HEAVY_LOCK_MEMORY_MAX=0 run bash "$LOCK_SCRIPT" echo ran
  [ "$status" -eq 0 ]
  [[ "$output" == *"ran"* ]]
  [ ! -e "$SD_LOG" ]
}

@test "a host with no user scope support (the probe fails) runs the command uncapped and says so" {
  stub_systemd_run 1
  unset HEAVY_LOCK_MEMORY_MAX
  run bash "$LOCK_SCRIPT" bash -c 'echo ran; exit 3'
  [ "$status" -eq 3 ]
  [[ "$output" == *"ran"* ]]
  [[ "$output" == *"no memory cap"* ]]
}

@test "a missing systemd-run runs the command uncapped" {
  export HEAVY_LOCK_SYSTEMD_RUN="$BATS_TEST_TMPDIR/no-such-systemd-run"
  unset HEAVY_LOCK_MEMORY_MAX
  run bash "$LOCK_SCRIPT" echo ran
  [ "$status" -eq 0 ]
  [[ "$output" == *"ran"* ]]
}

@test "the capped command's exit status comes back unchanged" {
  stub_systemd_run 0
  run bash "$LOCK_SCRIPT" bash -c 'exit 7'
  [ "$status" -eq 7 ]
}

@test "a SIGKILLed command (exit 137) is reported as probably the memory cap, with the status kept" {
  stub_systemd_run 0
  run bash "$LOCK_SCRIPT" bash -c 'kill -9 $$'
  [ "$status" -eq 137 ]
  [[ "$output" == *"memory cap"* ]]
  [[ "$output" == *"HEAVY_LOCK_MEMORY_MAX"* ]]
}

@test "a nested run (HEAVY_LOCK_HELD set) starts no second scope" {
  stub_systemd_run 0
  HEAVY_LOCK_HELD=1 run bash "$LOCK_SCRIPT" echo nested
  [ "$status" -eq 0 ]
  [ ! -e "$SD_LOG" ]
}

@test "with the real systemd-run the command's cgroup carries the memory.max we asked for" {
  unset HEAVY_LOCK_SYSTEMD_RUN
  command -v systemd-run >/dev/null 2>&1 || skip "no systemd-run here"
  systemd-run --user --scope --quiet -p MemoryMax=512M true >/dev/null 2>&1 || skip "no user systemd scope here"
  HEAVY_LOCK_MEMORY_MAX=512M run bash "$LOCK_SCRIPT" bash -c 'cat "/sys/fs/cgroup$(cut -d: -f3 /proc/self/cgroup)/memory.max"'
  [ "$status" -eq 0 ]
  [[ "$output" == *"536870912"* ]]
}

# The holder's name and a shorter wait (example_conf#1733). The lock stalled workers' local
# checks for 30+ minutes on 23 and 25 Nov 2026, and the waiter said only "another heavy command
# is running", so nobody could tell a long check from a stuck one. A holder now writes its pid,
# repo, command, session and start time beside the lock; a waiter prints them in its first line.

# start_holder <seconds>: a heavy-lock.sh run in a repo directory called holder-repo, holding
# the lock for <seconds>. Sets holder (its pid, which heavy-lock.sh records as the holder pid).
start_holder() {
  mkdir -p "$BATS_TEST_TMPDIR/holder-repo"
  (cd "$BATS_TEST_TMPDIR/holder-repo" && HEAVY_LOCK_SESSION=thread-abc123 exec bash "$LOCK_SCRIPT" sleep "$1") &
  holder=$!
  sleep 0.5
}

@test "a waiter's first line names the holder: pid, repo, command, session and start time" {
  start_holder 2
  run bash "$LOCK_SCRIPT" echo ran
  wait "$holder"
  [ "$status" -eq 0 ]
  first=$(grep -m1 "waiting for the host lock" <<<"$output")
  [[ "$first" == *"pid $holder"* ]]
  [[ "$first" == *"holder-repo"* ]]
  [[ "$first" == *"sleep 2"* ]]
  [[ "$first" == *"thread-abc123"* ]]
  [[ "$first" =~ since\ [0-9]{4}-[0-9]{2}-[0-9]{2} ]]
}

@test "the waiter says how long it will wait: the default is 900 s, well under an hour" {
  start_holder 2
  run bash "$LOCK_SCRIPT" echo ran
  wait "$holder"
  [ "$status" -eq 0 ]
  [[ "$output" == *"giving up after 900s"* ]]
}

@test "a waiter reports how long it has waited at every notice interval" {
  start_holder 2
  HEAVY_LOCK_NOTICE=1 run bash "$LOCK_SCRIPT" echo ran
  wait "$holder"
  [ "$status" -eq 0 ]
  [[ "$output" =~ still\ waiting.*waited\ [1-9][0-9]*s ]]
  [[ "$output" == *"pid $holder"* ]]
}

@test "the timeout exits 75 with the holder named and the fix spelled out" {
  marker="$BATS_TEST_TMPDIR/ran"
  start_holder 2
  HEAVY_LOCK_TIMEOUT=1 run bash "$LOCK_SCRIPT" touch "$marker"
  wait "$holder"
  [ "$status" -eq 75 ]
  [ ! -e "$marker" ]
  [[ "$output" == *"timed out after 1s"* ]]
  [[ "$output" == *"pid $holder"* ]]
  [[ "$output" == *"holder-repo"* ]]
  [[ "$output" == *"kill -0 $holder"* ]]
  [[ "$output" == *"HEAVY_LOCK_TIMEOUT"* ]]
}

@test "a holder file whose pid is gone does not hide a live lock: the waiter says the holder is gone" {
  true &
  dead=$!
  wait "$dead"
  printf 'pid=%s\nrepo=old-repo\ncommand=old command\nsession=old\nstarted=2026-01-01T00:00:00Z\n' "$dead" >"$HEAVY_LOCK_FILE.holder"
  flock "$HEAVY_LOCK_FILE" sleep 2 &
  other=$!
  sleep 0.5
  HEAVY_LOCK_TIMEOUT=1 run bash "$LOCK_SCRIPT" echo ran
  wait "$other"
  [ "$status" -eq 75 ]
  [[ "$output" == *"pid $dead"* ]]
  [[ "$output" == *"is gone"* ]]
  [[ "$output" == *"fuser"* ]]
}

@test "a lock held with no holder file (an older heavy-lock.sh, or a plain flock) is reported as unknown" {
  rm -f "$HEAVY_LOCK_FILE.holder"
  flock "$HEAVY_LOCK_FILE" sleep 2 &
  other=$!
  sleep 0.5
  HEAVY_LOCK_TIMEOUT=1 run bash "$LOCK_SCRIPT" echo ran
  wait "$other"
  [ "$status" -eq 75 ]
  [[ "$output" == *"holder unknown"* ]]
}

@test "a memory-pressure timeout also exits 75 and names HEAVY_LOCK_PSI_MAX as the knob" {
  psi 10.00
  HEAVY_LOCK_TIMEOUT=1 run bash "$LOCK_SCRIPT" echo ran
  [ "$status" -eq 75 ]
  [[ "$output" == *"timed out after 1s"* ]]
  [[ "$output" == *"HEAVY_LOCK_PSI_MAX"* ]]
}

@test "the holder file names this run while it holds the lock, and is gone once it ends" {
  mkdir -p "$BATS_TEST_TMPDIR/holder-repo"
  cd "$BATS_TEST_TMPDIR/holder-repo"
  run bash "$LOCK_SCRIPT" bash -c 'cat "$HEAVY_LOCK_FILE.holder"'
  [ "$status" -eq 0 ]
  [[ "$output" == *"pid="* ]]
  [[ "$output" == *"repo=holder-repo"* ]]
  [[ "$output" == *"command=bash -c"* ]]
  [ ! -e "$HEAVY_LOCK_FILE.holder" ]
}

@test "a background process the command leaves behind does not keep the lock" {
  run bash "$LOCK_SCRIPT" bash -c 'sleep 6 >/dev/null 2>&1 & echo started'
  [ "$status" -eq 0 ]
  HEAVY_LOCK_TIMEOUT=2 run bash "$LOCK_SCRIPT" echo ran
  [ "$status" -eq 0 ]
  [[ "$output" == *"ran"* ]]
  [[ "$output" != *"waiting for the host lock"* ]]
}

@test "a killed holder (SIGKILL) frees the lock: the next run starts at once" {
  start_holder 7
  kill -9 "$holder"
  wait "$holder" || true
  HEAVY_LOCK_TIMEOUT=2 run bash "$LOCK_SCRIPT" echo ran
  [ "$status" -eq 0 ]
  [[ "$output" == *"ran"* ]]
  [[ "$output" != *"waiting for the host lock"* ]]
}

@test "a run waits while IO full avg60 is at or above the limit, then runs once it drops (example_conf#1761)" {
  io 90.00
  ( sleep 1; io 2.00 ) &
  start=$SECONDS
  run bash "$LOCK_SCRIPT" echo ran
  [ "$status" -eq 0 ]
  [[ "$output" == *"waiting for IO pressure to drop"* ]]
  [[ "$output" == *"ran"* ]]
  [ $((SECONDS - start)) -ge 1 ]
}

@test "IO pressure that never clears times out with exit 75 and runs nothing" {
  io 90.00
  marker="$BATS_TEST_TMPDIR/ran"
  HEAVY_LOCK_TIMEOUT=1 run bash "$LOCK_SCRIPT" touch "$marker"
  [ "$status" -eq 75 ]
  [[ "$output" == *"IO pressure"* ]]
  [[ "$output" == *"timed out"* ]]
  [ ! -e "$marker" ]
}

@test "HEAVY_LOCK_IO_MAX moves the IO limit, and 0 turns the IO gate off" {
  io 45.00
  HEAVY_LOCK_IO_MAX=60 run bash "$LOCK_SCRIPT" echo ran
  [ "$status" -eq 0 ]
  [[ "$output" == *"ran"* ]]
  io 99.00
  HEAVY_LOCK_IO_MAX=0 run bash "$LOCK_SCRIPT" echo ran
  [ "$status" -eq 0 ]
  [[ "$output" == *"ran"* ]]
}

@test "IO some avg60 alone does not block: the gate reads the full line" {
  printf 'some avg10=99.00 avg60=99.00 avg300=0.00 total=1\nfull avg10=0.00 avg60=1.00 avg300=0.00 total=1\n' >"$HEAVY_LOCK_IO_FILE"
  run bash "$LOCK_SCRIPT" echo ran
  [ "$status" -eq 0 ]
  [[ "$output" == *"ran"* ]]
}

@test "a missing IO pressure file does not block the run" {
  rm -f "$HEAVY_LOCK_IO_FILE"
  run bash "$LOCK_SCRIPT" echo ran
  [ "$status" -eq 0 ]
}
