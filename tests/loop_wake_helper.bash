# Shared setup, stubs and helpers for the loop_wake*.bats files (hooks/loop-wake.sh).
# They were one file, tests/loop_wake.bats, until example_conf#1365 split it so the two
# Bats workers share its time: the file was 205 s of a 930 s suite. The tests are as they were.

# shellcheck disable=SC2034 # variables the loading .bats files read; this helper does not use them itself
load test_helper.bash
TOKEN='fake-afk-token-fixture-not-a-secret'
DIRECTION_TOKEN='direction-fixture-token-not-a-secret'
DIRECTION_PROMPT='[aquila-tick v1] Scheduled direction tick, not an owner turn. Run the tick checklist in CLAUDE.md.'


# The deploy-copy fixture is built once per file and copied per test (example_conf#1374): a bare
# origin whose seed commit sits on main and on deploy, and a clone resting detached at origin/deploy
# (example_conf#1133). Building it took two git inits, a commit, two pushes and a clone in every
# test. The seed's backlog-labels.py finds a test's stubs through LOOP_WAKE_TEST_STUB, which
# setup() exports, so one copy of it serves every test. The default directives (version 7) are
# built here too: directives_result starts a Python with PyYAML.
setup_file() {
  local root fixture seed
  root="$(repo_root)"
  fixture="$BATS_FILE_TMPDIR/loop-wake-fixture"
  seed="$fixture/seed"
  mkdir -p "$seed/envs/wsl2/afk" "$seed/hooks"
  git init -q --bare -b main "$fixture/origin.git"
  git -C "$seed" init -q -b main
  printf 'a pointer: the directives are in loop-state\n' > "$seed/envs/wsl2/afk/directives.md"
  cp "$root/hooks/directives_effective.py" "$seed/hooks/"
  cat > "$seed/hooks/backlog-labels.py" <<EOF
import os, sys
stub = os.environ["LOOP_WAKE_TEST_STUB"]
if sys.argv[1:] == ["needs-owner"]:
    os.execv(sys.executable, [sys.executable, "$root/hooks/backlog-labels.py", "needs-owner"])
if [a for a in sys.argv[1:] if a != "--no-refresh"] == ["queue", "--takeable", "--label", "efficiency:orchestrator"]:
    if os.path.exists(stub + "/label_fails"):
        sys.exit("gh: boom")
    if os.path.exists(stub + "/queue_exempt.tsv"):
        sys.stdout.write(open(stub + "/queue_exempt.tsv").read())
    sys.exit(0)
assert sys.argv[1:] == ["queue", "--takeable"], sys.argv
if os.path.exists(stub + "/queue_quota"):
    sys.stderr.write("[backlog-labels] ERROR: still rate limited after 0 retries; re-run later to resume: gh: API rate limit exceeded (HTTP 403)\\n")
    sys.exit(3)
sys.stdout.write(open(stub + "/queue.tsv").read())
EOF
  git -C "$seed" add -A
  git -C "$seed" -c user.email=t@t -c user.name=t commit -q -m seed
  git -C "$seed" push -q "$fixture/origin.git" main
  git -C "$seed" push -q "$fixture/origin.git" main:refs/heads/deploy
  git clone -q "$fixture/origin.git" "$fixture/deploy"
  git -C "$fixture/deploy" switch -q --detach origin/deploy
  rm -rf "$seed"
  directives_result $'version: 7\nmax_slots: 3' > "$fixture/directives.json"
  export LOOP_WAKE_FIXTURE="$fixture"
}


setup() {
  REPO_ROOT="$(repo_root)"
  SCRIPT="$REPO_ROOT/hooks/loop-wake.sh"
  setup_fake_home
  assert_fake_home || return 1
  STUB="$(mktemp -d)"
  export PATH="$STUB:$PATH"
  export LOOP_WAKE_NOTIFY_CMD="$STUB/notify"
  # The older tests pin one failed run as an incident; tests/loop_wake_sustained.bats runs the default of two.
  export LOOP_WAKE_SUSTAIN_RUNS=1
  export LOOP_WAKE_URL="https://loop-state.test:3791"
  unset LOOP_WAKE_HOST

  # The deploy copy and its bare origin: copies of the file's fixture. A test may push to ORIGIN or
  # move the deploy copy, and each test has its own pair.
  ORIGIN="$(mktemp -d)/origin.git"
  cp -a "$LOOP_WAKE_FIXTURE/origin.git" "$ORIGIN"
  cp -a "$LOOP_WAKE_FIXTURE/deploy" "$HOME/deploy"
  git -C "$HOME/deploy" remote set-url origin "$ORIGIN"
  export LOOP_WAKE_TEST_STUB="$STUB"
  export LOOP_WAKE_REPO="$HOME/deploy"
  printf 'W1\tAFK\tTodo\t2026-10-01\targus#1\tone\tblocked=0\nW1\tAFK\tTodo\t2026-10-02\targus#2\ttwo\tblocked=0\n' > "$STUB/queue.tsv"

  mkdir -p "$HOME/.argus/loop-state" "$HOME/.argus/loop-wake"
  printf '%s\n' "$TOKEN" > "$HOME/.argus/loop-state/afk.token"
  printf '%s\n' "$DIRECTION_TOKEN" > "$HOME/.argus/loop-state/direction.token"
  echo 'thread-direction-hstb' > "$HOME/.argus/loop-wake/direction.thread"

  echo 'HOST-HSTC' > "$STUB/hostname.out"
  cat > "$STUB/hostname" <<EOF
#!/usr/bin/env bash
cat "$STUB/hostname.out"
EOF

  echo '{"window_used_percent": 42, "pressure": "normal", "errors": ["transcript: none"]}' > "$STUB/budget.json"
  cat > "$STUB/budget-signals" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$STUB/budget.log"
cat "$STUB/budget.json"
EOF

  export GH_BIN="$STUB/gh"
  mkdir -p "$STUB/issues"
  echo '[{"full_name": "deanjstone/argus", "owner": {"login": "deanjstone"}}, {"full_name": "deanjstone/example_conf", "owner": {"login": "deanjstone"}}, {"full_name": "deanjstone/example_app_3", "owner": {"login": "deanjstone"}}]' > "$STUB/repos.json"
  echo '[{"number": 12, "title": "twelve", "html_url": "https://github.com/deanjstone/argus/issues/12"}]' > "$STUB/issues/deanjstone_argus.json"
  echo '[{"number": 5, "title": "five", "html_url": "https://github.com/deanjstone/example_conf/issues/5"}]' > "$STUB/issues/deanjstone_example_conf.json"
  echo '[]' > "$STUB/issues/deanjstone_example_app_3.json"
  cat > "$STUB/gh" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$STUB/gh.log"
[ -f "$STUB/gh_fails" ] && { echo "HTTP 502: Bad Gateway" >&2; exit 1; }
[ -f "$STUB/gh_quota" ] && { echo "gh: API rate limit already exceeded for user ID 1. (HTTP 403)" >&2; exit 1; }
case "\$1 \$2" in
  "search issues") echo '[]' ;;
  "api --paginate")
    case "\$3" in
      user/repos*) python3 -c 'import json,sys; [print(json.dumps(r)) for r in json.load(open(sys.argv[1]))]' "$STUB/repos.json" ;;
      repos/*/issues\?*) r=\${3#repos/}; r=\${r%%/issues*}; k=\$(echo "\$r" | tr / _)
        [ ! -f "$STUB/issues_fail_\$k" ] || { echo "HTTP 502: Bad Gateway" >&2; exit 1; }
        python3 -c 'import json,sys; [print(json.dumps(i)) for i in json.load(open(sys.argv[1]))]' "$STUB/issues/\$k.json" ;;
    esac ;;
  *) echo "unexpected: \$*" >&2; exit 1 ;;
esac
EOF

  # curl: record the URL, the body and whether the auth header file carries the
  # token, then answer with the fixture and its status code.
  echo '{"wake": false, "reason": "quiet", "recorded": true}' > "$STUB/answer.json"
  echo 200 > "$STUB/http_code"
  echo 202 > "$STUB/hook_code"
  cat > "$STUB/curl" <<EOF
#!/usr/bin/env bash
# The tick webhook POST (example_conf#1537) reads its URL from a curl config file (-K), so the
# secret is on no command line. The stub logs the argv, the URL from the file and the body.
case " \$* " in *" -K "*)
  cfg="" prev="" body=""
  for a in "\$@"; do
    case "\$prev" in -K) cfg="\$a" ;; --data-binary) body="\${a#@}" ;; esac
    prev="\$a"
  done
  printf '%s\n' "\$*" >> "$STUB/hook.argv"
  sed -n 's/^url = "\(.*\)"\$/\1/p' "\$cfg" >> "$STUB/hook.urls"
  cp "\$body" "$STUB/hook.body.json"
  echo x >> "$STUB/hook.calls"
  [ -f "$STUB/hook_curl_fails" ] && { echo "curl: (7) Failed to connect" >&2; exit 7; }
  # hook_code.<n> answers the n-th POST (example_conf#1639); hook_code answers the rest.
  calls=\$(grep -c . "$STUB/hook.calls")
  if [ -f "$STUB/hook_code.\$calls" ]; then cat "$STUB/hook_code.\$calls"; else cat "$STUB/hook_code"; fi
  exit 0 ;;
esac
# directives_read: a stateless POST /mcp answered from directives.json (argus#1067).
case "\$*" in */mcp\ *|*/mcp) 
  prev=""
  for a in "\$@"; do
    case "\$prev" in -H) case "\$a" in @*) grep -qxF "Authorization: Bearer $TOKEN" "\${a#@}" && touch "$STUB/mcp_auth_afk" ;; esac ;; esac
    case "\$a" in https://*|http://*) echo "\$a" >> "$STUB/mcp_urls" ;; esac
    prev="\$a"
  done
  case "\$*" in *"$TOKEN"*) touch "$STUB/token_on_cmdline" ;; esac
  echo x >> "$STUB/mcp_calls"
  [ -f "$STUB/curl_fails_mcp" ] && { echo "curl: (7) Failed to connect" >&2; exit 7; }
  python3 -c 'import json,sys; print(json.dumps({"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":open(sys.argv[1]).read()}]}}))' "$STUB/directives.json"
  printf '\\n200'
  exit 0 ;;
esac
out="" prev="" body=""
for a in "\$@"; do
  case "\$prev" in
    --data-binary) body="\${a#@}" ;;
    -H) case "\$a" in @*) grep -qxF "Authorization: Bearer $TOKEN" "\${a#@}" && touch "$STUB/auth_ok"
                            grep -qxF "Authorization: Bearer $DIRECTION_TOKEN" "\${a#@}" && touch "$STUB/auth_direction_ok" ;; esac ;;
    -o) out="\$a" ;;
  esac
  case "\$a" in https://*|http://*) echo "\$a" >> "$STUB/urls" ;; esac
  prev="\$a"
done
case "\$*" in *"$TOKEN"*) touch "$STUB/token_on_cmdline" ;; esac
# The body is kept per role; a role's answer (answer.<role>.json) and failure
# (curl_fails_<role>) override the shared ones.
role=\$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["role"])' "\$body")
cp "\$body" "$STUB/body.\$role.json"
echo "\$role" >> "$STUB/roles_posted"
cat "\$body" >> "$STUB/bodies.log"; echo >> "$STUB/bodies.log"
# reject_weekly holds the 400 body of a loop-state that predates the weekly fields.
if [ -f "$STUB/reject_weekly" ] && grep -q weekly_ "\$body"; then cp "$STUB/reject_weekly" "\$out"; echo 400; exit 0; fi
# reject_exempt is the same for a loop-state that predates takeable_exempt (argus#1171).
if [ -f "$STUB/reject_exempt" ] && grep -q takeable_exempt "\$body"; then cp "$STUB/reject_exempt" "\$out"; echo 400; exit 0; fi
# reject_reserve is the same for a loop-state that predates reserve_percent.
if [ -f "$STUB/reject_reserve" ] && grep -q reserve_percent "\$body"; then cp "$STUB/reject_reserve" "\$out"; echo 400; exit 0; fi
# The second post, the one with settled_in_script (config#2467): answer.settled.json is its answer when present,
# settled_fails makes it HTTP 500. Other posts are answered as before.
if grep -q settled_in_script "\$body"; then
  if [ -f "$STUB/settled_fails" ]; then echo '{"error": "boom"}' > "\$out"; echo 500; exit 0; fi
  if [ -f "$STUB/answer.settled.json" ]; then cp "$STUB/answer.settled.json" "\$out"; cat "$STUB/http_code"; exit 0; fi
fi
# reject_settled is the same for a loop-state that predates settled_in_script (argus#265).
if [ -f "$STUB/reject_settled" ] && grep -q settled_in_script "\$body"; then cp "$STUB/reject_settled" "\$out"; echo 400; exit 0; fi
[ -f "$STUB/curl_fails" ] && { echo "curl: (7) Failed to connect" >&2; exit 7; }
[ -f "$STUB/curl_fails_\$role" ] && { echo "curl: (7) Failed to connect" >&2; exit 7; }
if [ -f "$STUB/answer.\$role.json" ]; then cp "$STUB/answer.\$role.json" "\$out"; else cp "$STUB/answer.json" "\$out"; fi
cat "$STUB/http_code"
EOF

  cat > "$STUB/t3" <<EOF
#!/usr/bin/env bash
# thread show answers from thread_show.json (an idle thread by default) and is logged
# apart from the sends: t3.log holds one send per line (example_conf#1262).
if [ "\$1 \$2" = "thread show" ]; then
  echo "\$*" >> "$STUB/t3.show.log"
  [ -f "$STUB/t3_show_fails" ] && { echo "cannot reach the T3 server" >&2; exit 1; }
  # thread_show.after.<n>.json answers once the tick webhook has been POSTed n times (example_conf#1639);
  # thread_show.down.<n> makes thread show fail at that point, as a T3 server restarting does.
  n=\$(grep -c . "$STUB/hook.calls" 2>/dev/null || true)
  [ -f "$STUB/thread_show.down.\${n:-0}" ] && { echo "cannot reach the T3 server" >&2; exit 1; }
  if [ -f "$STUB/thread_show.after.\${n:-0}.json" ]; then cat "$STUB/thread_show.after.\${n:-0}.json"; else cat "$STUB/thread_show.json"; fi
  exit 0
fi
[ -f "$STUB/t3_fails_compact" ] && [ "\$4" = "/compact" ] && { echo "cannot send /compact" >&2; exit 1; }
printf '%s\n' "\$*" >> "$STUB/t3.log"
[ -f "$STUB/t3_fails" ] && { echo "cannot reach the T3 server" >&2; exit 1; }
exit 0
EOF
  echo '{"thread": {"threadId": "thread-direction-hstb", "status": "completed", "activeRunId": null}, "messages": []}' > "$STUB/thread_show.json"

  # The standby-thread helper (example_conf#1556): a stand-in for envs/homelab/scripts/t3-open-thread.sh. It logs
  # its arguments to open-thread.log and answers from open-thread.out (one line, as the real one prints), or by
  # default says the thread it was told to keep is live. open-thread.rc is its exit status, open-thread.err
  # what it prints on stderr.
  cat > "$STUB/open-thread" <<EOF
#!/usr/bin/env bash
printf '%s\\n' "\$*" >> "$STUB/open-thread.log"
prev="" keep=""
for a in "\$@"; do [ "\$prev" = "--keep-thread" ] && keep="\$a"; prev="\$a"; done
[ -f "$STUB/open-thread.err" ] && cat "$STUB/open-thread.err" >&2
if [ -f "$STUB/open-thread.out" ]; then cat "$STUB/open-thread.out"; else printf 'live\\tAquila\\t%s\\n' "\$keep"; fi
exit "\$(cat "$STUB/open-thread.rc" 2>/dev/null || echo 0)"
EOF
  export LOOP_WAKE_OPEN_THREAD="$STUB/open-thread"

  cat > "$STUB/notify" <<EOF
#!/usr/bin/env bash
printf '%s\t%s\n' "\$1" "\$2" >> "$STUB/notify.log"
[ -f "$STUB/notify_fails" ] && exit 1
exit 0
EOF
  # The host's gates read these, never the machine's own (example_conf#1261): a healthy /proc
  # copy, a df that answers from $STUB/df.out and a Sydney clock at midday.
  export LOOP_WAKE_PROC_DIR="$STUB/proc"
  export LOOP_WAKE_SYDNEY_TIME="12:00"
  mkdir -p "$STUB/proc/pressure"
  gate_load 1.00
  gate_io 0.00
  gate_mem 0.00
  echo ' 45%' > "$STUB/df.out"
  cat > "$STUB/df" <<EOF
#!/usr/bin/env bash
[ -f "$STUB/df_fails" ] && exit 1
printf 'Use%%\n'
cat "$STUB/df.out"
EOF
  chmod +x "$STUB"/*
  cp "$LOOP_WAKE_FIXTURE/directives.json" "$STUB/directives.json"
}


gate_load() { echo "0.50 $1 0.50 1/100 123" > "$STUB/proc/loadavg"; }

gate_io() { printf 'some avg10=0.00 avg60=0.00 avg300=0.00 total=0\nfull avg10=0.00 avg60=%s avg300=0.00 total=0\n' "$1" > "$STUB/proc/pressure/io"; }

gate_mem() { printf 'some avg10=0.00 avg60=%s avg300=0.00 total=0\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=0\n' "$1" > "$STUB/proc/pressure/memory"; }


teardown() {
  teardown_fake_home
  rm -rf "$STUB"
}


body_of() {
  python3 -c 'import json,sys; v=json.load(open(sys.argv[1])); print(json.dumps(v.get(sys.argv[2], "<absent>")))' "$STUB/body.$1.json" "$2"
}

keys_of() {
  python3 -c 'import json,sys; print(" ".join(sorted(json.load(open(sys.argv[1])))))' "$STUB/body.$1.json"
}

posted() { sort "$STUB/roles_posted" | paste -sd, -; }


answer() { echo "$1" > "$STUB/answer.json"; }


# ── Weekly pace (example_conf#834) ────────────────────────────────────────────
# The weekly reset the budget() stubs report.
RESETS='2026-10-27T00:00:00+00:00'

# directives <record as YAML, with a version: line>: loop-state's directives_read result,
# as the stub curl serves it on /mcp.
directives() {
  directives_result "$1" > "$STUB/directives.json"
}


V5='version: 5
max_slots: 2'

# budget <used> <resets_at> <pace>: budget-signals' reading, the pace "null" or a number.
budget() {
  printf '{"window_used_percent": 42, "weekly_used_percent": %s, "weekly_resets_at": %s, "weekly_pace": %s, "errors": []}\n' \
    "$1" "$2" "$3" > "$STUB/budget.json"
}


saved_cap() {
  python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1])).get("slot_cap", "<absent>")))' "$HOME/.argus/loop-wake/afk.json"
}



# ── Host caps (example_conf#975) ──────────────────────────────────────────────
# directives v8 sets top-level host_caps. /wake/check is strict and has no such field
# (argus loop-state wakeCheckBody), so it reaches the woken tick through afk.json only.

saved_host_caps() {
  python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1])).get("host_caps", "<absent>"), sort_keys=True))' "$HOME/.argus/loop-wake/$1.json"
}


# ── Compaction (example_conf#1262) ───────────────────────────────────────────
# loop-wake sends `/compact` to the direction thread at 250k context, so the charter's
# rule does not depend on a tick running: it did not fire from 22:17 to 07:35 AEDT on
# 8-9 Nov 2026 and context reached 455,264 tokens.

# context <tokens>: budget-signals' reading carrying the direction thread's context.
context() {
  echo "{\"window_used_percent\": 42, \"context_tokens\": $1, \"errors\": []}" > "$STUB/budget.json"
}

busy_thread() {
  echo '{"thread": {"threadId": "thread-direction-hstb", "status": "running", "activeRunId": "run:1"}, "messages": []}' > "$STUB/thread_show.json"
}

compact_state() { echo "$HOME/.argus/loop-wake/direction.compact"; }


# ── Compaction and ticks for a thread that holds no lease (example_conf#1279) ──
# On 9 Nov 2026 the exhosta standby, holding neither lease (loop-state answered
# primary_alive), was sent /compact three times on a figure that never moved. A thread that
# holds no lease gets no /compact and no tick, unless loop-state's answer is a wake: failover,
# standby_cadence or drain. A context figure read before the last compaction is not the
# thread's context, so it triggers no second /compact.

non_holder() {
  answer "{\"wake\": false, \"reason\": \"$1\", \"recorded\": false}"
}


# context_after <epoch-offset>: a reading of 300k taken that many seconds from now.
context_at() {
  local at
  at=$(date -u -d "@$(( $(date +%s) + $1 ))" +%Y-%m-%dT%H:%M:%SZ)
  echo "{\"window_used_percent\": 42, \"context_tokens\": 300000, \"context_at\": \"$at\", \"errors\": []}" > "$STUB/budget.json"
}


# ── host_gates_ok (example_conf#1261, argus#1167) ────────────────────────────
# The afk check carries whether a slot could start on this host now: the charter's Load, Memory
# and Disk gates and the quiet window, read without a model. false means loop-state does not
# wake the tick for a free slot. The reasons go to afk.json's errors in the charter's wording.

gates_ok() { body_of afk host_gates_ok; }

saved_errors() {
  python3 -c 'import json,sys; print("\n".join(json.load(open(sys.argv[1])).get("errors", [])))' "$HOME/.argus/loop-wake/afk.json"
}

run_wake() { "$SCRIPT" direction > "$STUB/out" 2>&1; }


# ── Script-first tick (example_conf#1263) ─────────────────────────────────────
# loop-wake runs hooks/tick-prep.py before it decides, saves its work order as
# work-order.json beside direction.json, wakes on a work order that needs the model even
# when loop-state answers quiet, and advances wave-check.since once the order has gone out.
# The stub stands in for tick-prep.py and copies a fixture work order to --out.

prep_stub() {
  cat > "$STUB/tick-prep" <<EOF2
#!/usr/bin/env python3
import json, os, shutil, sys
open("$STUB/prep.log", "a").write(" ".join(sys.argv[1:]) + "\n")
if os.path.exists("$STUB/prep_fails"):
    sys.exit("tick-prep: gh exploded")
out = sys.argv[sys.argv.index("--out") + 1]
shutil.copy("$STUB/work-order.json", out)
EOF2
  chmod +x "$STUB/tick-prep"
  export LOOP_WAKE_TICK_PREP="$STUB/tick-prep"
}


work_order() {
  echo "{\"version\":1,\"gathered_at\":\"2026-11-09T04:00:00Z\",\"needs_model\":$1,\"reasons\":$2,\"wave_check\":{\"since\":\"2026-11-09T03:00:00Z\",\"now\":\"2026-11-09T04:00:00Z\",\"issues\":[],\"truncated\":0},\"map_close\":{\"candidates\":[],\"truncated\":0},\"t3_update\":{\"would_run\":false,\"line\":\"\"},\"errors\":[]}" > "$STUB/work-order.json"
}


since_file() { echo "$HOME/.argus/loop-wake/wave-check.since"; }


# ── Trunk health in the work order (example_conf#1275) ────────────────────────
# loop-wake hands tick-prep the saved directives (--directives) and, on a dry run, --no-state;
# once the work order has gone out it records each failing repo's HEALTH line in
# trunk-health.seen, so a standing fail wakes the model once, not on every poll.

seen_file() { echo "$HOME/.argus/loop-wake/trunk-health.seen"; }


failing_order() {
  python3 - "$STUB/work-order.json" <<'PYEOF'
import json, sys
order = {"version": 1, "gathered_at": "2026-11-09T04:00:00Z", "needs_model": True, "reasons": ["trunk_health"],
         "wave_check": {"since": "2026-11-09T03:00:00Z", "now": "2026-11-09T04:00:00Z", "issues": [], "truncated": 0},
         "map_close": {"candidates": [], "truncated": 0}, "t3_update": {"would_run": False, "line": ""}, "errors": [],
         "trunk_health": [{"repo": "deanjstone/budget", "verdict": "fail", "since": "2026-11-06T00:00:00Z",
                           "line": "HEALTH: fail force-push", "criterion": "force-push", "report": "r", "new": True},
                          {"repo": "deanjstone/bapp_7", "verdict": "ok", "since": "2026-11-06T00:00:00Z", "line": "HEALTH: ok"},
                          {"repo": "deanjstone/exhosta", "verdict": "none", "since": "2026-11-06T00:00:00Z", "line": "gh 502"}]}
json.dump(order, open(sys.argv[1], "w"))
PYEOF
}


# ── Flag watch, link expiry and hygiene in the work order (example_conf#1276) ─
# loop-wake tells tick-prep which host it runs on (the T3 link and hygiene steps belong to the
# HSTB primary) and, once the order has gone out, records in wake.seen what it woke the model
# for: the link problem (so a standing one wakes once) and when a hygiene wake went out (so a
# gated tick is not woken every poll).

wake_seen_file() { echo "$HOME/.argus/loop-wake/wake.seen"; }


problem_order() {
  work_order true '["t3_link","hygiene_due"]'
  jq '.t3_link = {ok: false, expires_at: "2026-11-09T03:59:59Z", reachable: true, problem: "expired"} | .hygiene_due = true' \
    "$STUB/work-order.json" > "$STUB/order.tmp" && mv "$STUB/order.tmp" "$STUB/work-order.json"
}
