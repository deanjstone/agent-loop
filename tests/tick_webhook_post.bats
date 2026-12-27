load test_helper.bash

# example_conf#1536: hooks/tick-webhook-post.sh, the step /report-to-aquila runs after
# slot_report to wake the orchestrator tick by POSTing its webhook. Exit 0 = posted (the
# skill then sends no thread message); any non-zero exit = send the [afk-nudge] instead.
# The URL is a secret: these tests use a fake one and assert it never reaches argv or output.

setup() {
  REPO_ROOT="$(repo_root)"
  SCRIPT="$REPO_ROOT/hooks/tick-webhook-post.sh"
  setup_fake_home
  STUB="$(mktemp -d)"
  export PATH="$STUB:$PATH"
  FAKE_URL="https://webhook.test/hook/SECRETTOKEN0123456789"
  mkdir -p "$HOME/.argus/loop-wake"
  URL_FILE="$HOME/.argus/loop-wake/tick-webhook.url"
  # A curl stub: records argv and the --config stdin, prints the HTTP code from $STUB/code.
  cat >"$STUB/curl" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$STUB/curl.argv"
cat >>"$STUB/curl.stdin"
if [ -e "$STUB/curl_fails" ]; then exit 7; fi
printf '%s' "\$(cat "$STUB/code" 2>/dev/null || echo 202)"
SH
  chmod +x "$STUB/curl"
  # A t3 stub for the tick thread's run state (config#2585): prints $STUB/t3_output, or fails when
  # $STUB/t3_fail exists. The default is an idle thread.
  cat >"$STUB/t3" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$STUB/t3.argv"
if [ -e "$STUB/t3_fail" ]; then exit 1; fi
if [ -s "$STUB/t3_output" ]; then cat "$STUB/t3_output"; else printf '%s' '{"thread":{"activeRunId":null,"status":"idle"}}'; fi
SH
  chmod +x "$STUB/t3"
}

teardown() {
  teardown_fake_home
  rm -rf "$STUB"
}

@test "file present: POSTs {issue, outcome} to the URL read from the file and exits 0" {
  printf '%s\n' "$FAKE_URL" >"$URL_FILE"
  chmod 600 "$URL_FILE"
  run bash "$SCRIPT" acme-org/example_conf#1536 complete
  [ "$status" -eq 0 ]
  [ -s "$STUB/curl.argv" ]
  grep -qF -- "$FAKE_URL" "$STUB/curl.stdin"
  body="$(sed -n 's/.*--data //p' "$STUB/curl.argv")"
  [ "$(jq -r .issue <<<"$body")" = "acme-org/example_conf#1536" ]
  [ "$(jq -r .outcome <<<"$body")" = "complete" ]
}

@test "the URL never reaches the command line or the output" {
  printf '%s\n' "$FAKE_URL" >"$URL_FILE"
  run bash "$SCRIPT" acme-org/example_conf#1536 complete
  [ "$status" -eq 0 ]
  ! grep -qF -- "SECRETTOKEN" "$STUB/curl.argv"
  [[ "$output" != *SECRETTOKEN* ]]
}

@test "file absent: exits 3 with no POST, so the skill sends the afk-nudge" {
  run bash "$SCRIPT" acme-org/example_conf#1536 complete
  [ "$status" -eq 3 ]
  [ ! -e "$STUB/curl.argv" ]
}

@test "empty file counts as absent" {
  : >"$URL_FILE"
  run bash "$SCRIPT" acme-org/example_conf#1536 complete
  [ "$status" -eq 3 ]
  [ ! -e "$STUB/curl.argv" ]
}

@test "a non-2xx answer exits 4 and does not echo the URL" {
  printf '%s\n' "$FAKE_URL" >"$URL_FILE"
  printf '500' >"$STUB/code"
  run bash "$SCRIPT" acme-org/example_conf#1536 failed
  [ "$status" -eq 4 ]
  [[ "$output" == *500* ]]
  [[ "$output" != *SECRETTOKEN* ]]
}

@test "curl failing outright exits 4" {
  printf '%s\n' "$FAKE_URL" >"$URL_FILE"
  : >"$STUB/curl_fails"
  run bash "$SCRIPT" acme-org/example_conf#1536 complete
  [ "$status" -eq 4 ]
  [[ "$output" != *SECRETTOKEN* ]]
}

@test "a URL that could break the curl config is refused, exit 4, nothing sent" {
  printf 'https://webhook.test/x"\nurl = "https://evil.test\n' >"$URL_FILE"
  run bash "$SCRIPT" acme-org/example_conf#1536 complete
  [ "$status" -eq 4 ]
  [ ! -e "$STUB/curl.argv" ]
}

@test "missing arguments is a usage error (exit 2)" {
  run bash "$SCRIPT" only-one
  [ "$status" -eq 2 ]
}

@test "TICK_WEBHOOK_FILE moves the URL file" {
  other="$HOME/elsewhere.url"
  printf '%s\n' "$FAKE_URL" >"$other"
  TICK_WEBHOOK_FILE="$other" run bash "$SCRIPT" acme-org/example_conf#1536 complete
  [ "$status" -eq 0 ]
  grep -qF -- "$FAKE_URL" "$STUB/curl.stdin"
}

# example_conf#1569: at most one tick run active or queued. A wake that finds one merges into it
# instead of POSTing another run. State files in the loop-wake directory: tick-queued (a wake was
# posted and no tick has started), tick-running (set by tick-read.sh at the start of a tick, cleared
# by `tick-read.sh --end`), tick-wake.merged (one line per wake that merged).

state() { echo "$HOME/.argus/loop-wake/$1"; }
fresh_marker() { date +%s > "$(state "$1")"; }
aged_marker() { echo $(( $(date +%s) - $2 )) > "$(state "$1")"; }
posts() { [ -e "$STUB/curl.argv" ] && grep -c . "$STUB/curl.argv" || echo 0; }

@test "wake merge: a post marks a tick queued, and the next wake merges into it with no second POST" {
  printf '%s\n' "$FAKE_URL" >"$URL_FILE"
  run bash "$SCRIPT" owner/repo#1 complete
  [ "$status" -eq 0 ]
  [ -s "$(state tick-queued)" ]
  run bash "$SCRIPT" owner/repo#2 complete
  [ "$status" -eq 0 ]
  [[ "$output" == *merged* ]]
  [ "$(posts)" -eq 1 ]
  [ "$(grep -c . "$(state tick-wake.merged)")" -eq 1 ]
}

@test "wake merge: several wakes in a burst post exactly one run" {
  printf '%s\n' "$FAKE_URL" >"$URL_FILE"
  for n in 1 2 3 4 5 6 7; do bash "$SCRIPT" owner/repo#$n complete; done
  [ "$(posts)" -eq 1 ]
  [ "$(grep -c . "$(state tick-wake.merged)")" -eq 6 ]
}

@test "wake merge: a tick that is running absorbs the wake, recorded for its end-of-tick re-check" {
  printf '%s\n' "$FAKE_URL" >"$URL_FILE"
  fresh_marker tick-running
  run bash "$SCRIPT" owner/repo#1 complete
  [ "$status" -eq 0 ]
  [ "$(posts)" -eq 0 ]
  [ "$(grep -c . "$(state tick-wake.merged)")" -eq 1 ]
}

@test "wake merge: a queued marker older than ten minutes is stale and the wake posts" {
  printf '%s\n' "$FAKE_URL" >"$URL_FILE"
  aged_marker tick-queued 700
  run bash "$SCRIPT" owner/repo#1 complete
  [ "$status" -eq 0 ]
  [ "$(posts)" -eq 1 ]
  [ ! -e "$(state tick-wake.merged)" ]
}

@test "wake merge: a running marker older than thirty minutes is stale and the wake posts" {
  printf '%s\n' "$FAKE_URL" >"$URL_FILE"
  aged_marker tick-running 1900
  run bash "$SCRIPT" owner/repo#1 complete
  [ "$status" -eq 0 ]
  [ "$(posts)" -eq 1 ]
}

@test "wake merge: with no webhook URL, a wake that finds a tick active still exits 0, so no nudge queues another run" {
  fresh_marker tick-queued
  run bash "$SCRIPT" owner/repo#1 complete
  [ "$status" -eq 0 ]
  [[ "$output" == *merged* ]]
}

@test "wake merge: with no webhook URL and nothing active, exit 3 still asks for the nudge and marks it queued" {
  run bash "$SCRIPT" owner/repo#1 complete
  [ "$status" -eq 3 ]
  [ -s "$(state tick-queued)" ]
}

@test "wake merge: a failed POST leaves no queued marker, so the retry is not merged away" {
  printf '%s\n' "$FAKE_URL" >"$URL_FILE"
  echo 500 >"$STUB/code"
  run bash "$SCRIPT" owner/repo#1 complete
  [ "$status" -eq 4 ]
  [ ! -e "$(state tick-queued)" ]
}

# example_conf#1682: an owner relay is a webhook POST too, so the tick runs in a fresh session
# instead of a thread send resuming one long-lived session. The text is durable in
# <state>/owner-relay.queue (the schedule's coalesceKey may merge two POSTs into one run, so a body
# is never the only copy); the POST body carries no text.

@test "relay: queues the text as one JSON line and POSTs {source: owner-relay} with no text in the body" {
  printf '%s\n' "$FAKE_URL" >"$URL_FILE"
  run bash "$SCRIPT" --relay "directives: stop at 17:00; expected_version: 4"
  [ "$status" -eq 0 ]
  queue="$HOME/.argus/loop-wake/owner-relay.queue"
  [ "$(wc -l <"$queue")" -eq 1 ]
  [ "$(jq -r .text "$queue")" = "directives: stop at 17:00; expected_version: 4" ]
  [ -n "$(jq -r .at "$queue")" ]
  body="$(sed -n 's/.*--data //p' "$STUB/curl.argv")"
  [ "$(jq -r .source <<<"$body")" = "owner-relay" ]
  [ "$(jq -r 'has("text")' <<<"$body")" = "false" ]
  ! grep -qF -- "SECRETTOKEN" "$STUB/curl.argv"
}

@test "relay: with no webhook URL the text is still queued and exit 3 asks for the thread send" {
  run bash "$SCRIPT" --relay "handover give"
  [ "$status" -eq 3 ]
  [ "$(jq -r .text "$HOME/.argus/loop-wake/owner-relay.queue")" = "handover give" ]
  [ ! -e "$STUB/curl.argv" ]
}

@test "relay: a failed POST exits 4 and keeps the text queued" {
  printf '%s\n' "$FAKE_URL" >"$URL_FILE"
  printf '500' >"$STUB/code"
  run bash "$SCRIPT" --relay "handover take"
  [ "$status" -eq 4 ]
  [ "$(jq -r .text "$HOME/.argus/loop-wake/owner-relay.queue")" = "handover take" ]
}

@test "relay: a tick already queued or running absorbs the wake, but the text is queued and nothing is posted" {
  printf '%s\n' "$FAKE_URL" >"$URL_FILE"
  date +%s >"$HOME/.argus/loop-wake/tick-running"
  run bash "$SCRIPT" --relay "park slot"
  [ "$status" -eq 5 ]
  [ ! -e "$STUB/curl.argv" ]
  [ -s "$HOME/.argus/loop-wake/tick-wake.merged" ]
  [ "$(jq -r .text "$HOME/.argus/loop-wake/owner-relay.queue")" = "park slot" ]
}

@test "relay: two relays append two lines, and text with quotes and newlines survives as one entry" {
  printf '%s\n' "$FAKE_URL" >"$URL_FILE"
  run bash "$SCRIPT" --relay 'first "quoted"'
  rm -f "$HOME/.argus/loop-wake/tick-queued"
  run bash "$SCRIPT" --relay $'second\nline'
  queue="$HOME/.argus/loop-wake/owner-relay.queue"
  [ "$(wc -l <"$queue")" -eq 2 ]
  [ "$(jq -sr '.[0].text' "$queue")" = 'first "quoted"' ]
  [ "$(jq -sr '.[1].text' "$queue")" = $'second\nline' ]
}

@test "relay: an empty text or a missing text is a usage error and queues nothing" {
  run bash "$SCRIPT" --relay
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" --relay ""
  [ "$status" -eq 2 ]
  [ ! -e "$HOME/.argus/loop-wake/owner-relay.queue" ]
}

# example_conf#1838: an owner answer removes needs:owner on GitHub, but the tick reads the needs:owner set
# from direction.json and afk.json for up to 15 minutes, so a parked slot stayed parked (step 13b never saw
# the label gone). The wake leaves a marker; scripts/tick-read.sh re-lists needs:owner once when it finds it.
@test "an owner-answered wake leaves the needs-owner.stale marker (example_conf#1838)" {
  printf '%s\n' "$FAKE_URL" >"$URL_FILE"
  run bash "$SCRIPT" acme-org/example_conf#1812 owner-answered
  [ "$status" -eq 0 ]
  [ -e "$HOME/.argus/loop-wake/needs-owner.stale" ]
}

@test "an owner relay leaves the needs-owner.stale marker (example_conf#1838)" {
  printf '%s\n' "$FAKE_URL" >"$URL_FILE"
  run bash "$SCRIPT" --relay "answer on 1812"
  [ "$status" -eq 0 ]
  [ -e "$HOME/.argus/loop-wake/needs-owner.stale" ]
}

@test "the marker is written when the URL file is absent, so a failed POST loses nothing (example_conf#1838)" {
  run bash "$SCRIPT" acme-org/example_conf#1812 owner-answered
  [ "$status" -eq 3 ]
  [ -e "$HOME/.argus/loop-wake/needs-owner.stale" ]
}

@test "the marker is written when the wake merges into a tick already running (example_conf#1838)" {
  printf '%s\n' "$FAKE_URL" >"$URL_FILE"
  date +%s >"$HOME/.argus/loop-wake/tick-running"
  run bash "$SCRIPT" acme-org/example_conf#1812 owner-answered
  [ "$status" -eq 0 ]
  [[ "$output" == *merged* ]]
  [ -e "$HOME/.argus/loop-wake/needs-owner.stale" ]
}

@test "a slot_report wake leaves no needs-owner.stale marker (example_conf#1838)" {
  printf '%s\n' "$FAKE_URL" >"$URL_FILE"
  run bash "$SCRIPT" acme-org/example_conf#1536 complete
  [ "$status" -eq 0 ]
  [ ! -e "$HOME/.argus/loop-wake/needs-owner.stale" ]
}

# example_conf#1863: a running marker can outlive its tick (a run that died without `tick-read.sh --end`).
# A relay merged into it would wait for a reader that never comes, so the helper exits 5 and the
# owner chat sends one thread send instead. The text stays queued either way.

@test "relay merged into a running marker exits 5, queues the text, and posts nothing" {
  printf '%s\n' "$FAKE_URL" >"$URL_FILE"
  fresh_marker tick-running
  run bash "$SCRIPT" --relay "directives: stop at 17:00"
  [ "$status" -eq 5 ]
  [[ "$output" == *merged* ]]
  [ "$(posts)" -eq 0 ]
  queue="$HOME/.argus/loop-wake/owner-relay.queue"
  [ "$(jq -r .text "$queue")" = "directives: stop at 17:00" ]
}

@test "relay merged into a queued marker still exits 0: the queued run will read the relay" {
  printf '%s\n' "$FAKE_URL" >"$URL_FILE"
  fresh_marker tick-queued
  run bash "$SCRIPT" --relay "handover give"
  [ "$status" -eq 0 ]
  [ "$(posts)" -eq 0 ]
}

@test "non-relay wake merged into a running marker still exits 0 (only relays need the thread-send fallback)" {
  printf '%s\n' "$FAKE_URL" >"$URL_FILE"
  fresh_marker tick-running
  run bash "$SCRIPT" owner/repo#1 complete
  [ "$status" -eq 0 ]
}

# config#2585: a fallback thread send steers into an active tick run instead of queueing behind it.
# The helper prints the send mode from the tick thread's run state (`t3 thread show`, the CLI of
# t3_thread_read) for the id in <state>/direction.thread: steer while a run is active, queue when
# the thread is idle or its state cannot be read (never lose the relay).

thread_id() { printf '%s\n' "$1" >"$HOME/.argus/loop-wake/direction.thread"; }
t3_active() { printf '%s' '{"thread":{"activeRunId":"run-1","status":"running"}}' >"$STUB/t3_output"; }
t3_idle() { printf '%s' '{"thread":{"activeRunId":null,"status":"idle"}}' >"$STUB/t3_output"; }

@test "send mode (exit 5): an active tick thread prints steer" {
  printf '%s\n' "$FAKE_URL" >"$URL_FILE"
  fresh_marker tick-running
  thread_id "thread-project-abc"
  t3_active
  run bash "$SCRIPT" --relay "steer me"
  [ "$status" -eq 5 ]
  [[ "$output" == *"send mode: steer"* ]]
  [[ "$output" != *"send mode: queue"* ]]
  grep -qF 'thread show thread-project-abc --messages 0 --json' "$STUB/t3.argv"
  [ "$(jq -r .text "$HOME/.argus/loop-wake/owner-relay.queue")" = "steer me" ]
}

@test "send mode (exit 5): an idle tick thread prints queue" {
  printf '%s\n' "$FAKE_URL" >"$URL_FILE"
  fresh_marker tick-running
  thread_id "thread-project-abc"
  t3_idle
  run bash "$SCRIPT" --relay "queue me"
  [ "$status" -eq 5 ]
  [[ "$output" == *"send mode: queue"* ]]
}

@test "send mode (exit 5): an unreadable tick thread prints queue, never loses the relay" {
  printf '%s\n' "$FAKE_URL" >"$URL_FILE"
  fresh_marker tick-running
  thread_id "thread-project-abc"
  t3_active
  : >"$STUB/t3_fail"
  run bash "$SCRIPT" --relay "queue me"
  [ "$status" -eq 5 ]
  [[ "$output" == *"send mode: queue"* ]]
  [ "$(jq -r .text "$HOME/.argus/loop-wake/owner-relay.queue")" = "queue me" ]
}

@test "send mode (exit 5): a missing direction.thread prints queue" {
  printf '%s\n' "$FAKE_URL" >"$URL_FILE"
  fresh_marker tick-running
  t3_active
  run bash "$SCRIPT" --relay "queue me"
  [ "$status" -eq 5 ]
  [[ "$output" == *"send mode: queue"* ]]
}

@test "send mode (exit 3): an active tick thread prints steer" {
  thread_id "thread-project-abc"
  t3_active
  run bash "$SCRIPT" --relay "steer me"
  [ "$status" -eq 3 ]
  [[ "$output" == *"send mode: steer"* ]]
  [ "$(jq -r .text "$HOME/.argus/loop-wake/owner-relay.queue")" = "steer me" ]
}

@test "send mode (exit 3): an idle tick thread prints queue" {
  thread_id "thread-project-abc"
  t3_idle
  run bash "$SCRIPT" --relay "queue me"
  [ "$status" -eq 3 ]
  [[ "$output" == *"send mode: queue"* ]]
}

@test "send mode (exit 3): an unreadable or absent thread state prints queue" {
  thread_id "thread-project-abc"
  : >"$STUB/t3_fail"
  run bash "$SCRIPT" acme-org/config#2585 complete
  [ "$status" -eq 3 ]
  [[ "$output" == *"send mode: queue"* ]]
  rm -f "$STUB/t3_fail" "$HOME/.argus/loop-wake/direction.thread" "$HOME/.argus/loop-wake/tick-queued"
  t3_active
  run bash "$SCRIPT" --relay "queue me"
  [ "$status" -eq 3 ]
  [[ "$output" == *"send mode: queue"* ]]
}

@test "send mode (exit 4): the failed POST still prints steer for an active tick thread" {
  printf '%s\n' "$FAKE_URL" >"$URL_FILE"
  printf '500' >"$STUB/code"
  thread_id "thread-project-abc"
  t3_active
  run bash "$SCRIPT" --relay "steer me"
  [ "$status" -eq 4 ]
  [[ "$output" == *"send mode: steer"* ]]
}

@test "send mode (exit 4): a curl failure with an unreadable thread state prints queue" {
  printf '%s\n' "$FAKE_URL" >"$URL_FILE"
  : >"$STUB/curl_fails"
  thread_id "thread-project-abc"
  : >"$STUB/t3_fail"
  run bash "$SCRIPT" acme-org/config#2585 complete
  [ "$status" -eq 4 ]
  [[ "$output" == *"send mode: queue"* ]]
}

@test "steer-sent records a relay handed over by steer so the queue read skips it" {
  run bash "$SCRIPT" --steer-sent "directives: stop at 17:00"
  [ "$status" -eq 0 ]
  steered="$HOME/.argus/loop-wake/owner-relay.steered"
  [ "$(jq -r .text "$steered")" = "directives: stop at 17:00" ]
  [ -n "$(jq -r .at "$steered")" ]
}

@test "steer-sent with an empty text is a usage error (exit 2)" {
  run bash "$SCRIPT" --steer-sent ""
  [ "$status" -eq 2 ]
  [ ! -e "$HOME/.argus/loop-wake/owner-relay.steered" ]
}
