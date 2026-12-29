#!/usr/bin/env bats
#
# hooks/loop-wake.sh (example_conf#778) asks loop-state's POST /wake/check
# (argus#831) whether a tick needs a model turn, and sends the orchestrator's tick
# prompt only when it does. The orchestrator is one thread holding both roles
# (example_conf#801), so the direction run asks about both and the script has no
# other shape (example_conf#1046). Every external is a stub: curl answers from a fixture and
# records the request, t3 records each send, gh serves the per-repo needs:owner
# listings (its search index answers empty, as it did on 2026-10-23, example_conf#794),
# budget-signals and hostname print fixed answers. The AFK directives are loop-state's
# record (example_conf#1154): the same curl stub answers the directives_read call on /mcp
# from $STUB/directives.json. The deploy copy is a local
# clone of a local bare repo whose backlog-labels.py runs the real needs-owner
# listing against the gh stub. Nothing here reaches loop-state, T3 or GitHub.

load loop_wake_helper.bash

@test "posts each role's gathered inputs: its own token, the one thread, directives version, needs:owner, window, and takeable for afk only" {
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(sort -u "$STUB/urls")" = "https://loop-state.test:3791/wake/check" ]
  [ "$(posted)" = "afk,direction" ]
  [ -f "$STUB/auth_ok" ]
  [ -f "$STUB/auth_direction_ok" ]
  local role
  for role in afk direction; do
    [ "$(body_of $role role)" = "\"$role\"" ]
    [ "$(body_of $role host)" = '"hstb"' ]
    [ "$(body_of $role thread_id)" = '"thread-direction-hstb"' ]
    [ "$(body_of $role directives_version)" = '"7"' ]
    [ "$(body_of $role needs_owner)" = '["deanjstone/argus#12", "deanjstone/example_conf#5"]' ]
    [ "$(body_of $role window_used_percent)" = '42' ]
  done
  [ "$(body_of afk takeable)" = '2' ]
  [ "$(body_of direction takeable)" = '"<absent>"' ]
  # Exactly the contract's fields: the server refuses any other with a 400.
  [ "$(keys_of afk)" = "directives_version host host_gates_ok needs_owner role takeable thread_id window_used_percent" ]
  [ "$(keys_of direction)" = "directives_version host needs_owner role thread_id window_used_percent" ]
}

@test "the inputs are gathered once, from the direction workspace, and the needs:owner set comes from the per-repo listing, never the search index (#794)" {
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(grep -c '^api --paginate user/repos' "$STUB/gh.log")" -eq 1 ]
  [ "$(grep -c . "$STUB/budget.log")" -eq 1 ]
  grep -qx -- "--cwd $HOME/aquila/opsmgr" "$STUB/budget.log"
  if grep -q '^search' "$STUB/gh.log"; then return 1; fi
}

@test "omits window_used_percent when budget-signals has none" {
  echo '{"window_used_percent": null, "errors": ["usage: 401"]}' > "$STUB/budget.json"
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(body_of afk window_used_percent)" = '"<absent>"' ]
  [ "$(body_of direction window_used_percent)" = '"<absent>"' ]
}

@test "reads the directives from loop-state in one request, with the afk token off the command line, and writes no directives file (#1154)" {
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(sort -u "$STUB/mcp_urls")" = "https://loop-state.test:3791/mcp" ]
  [ "$(grep -c . "$STUB/mcp_calls")" -eq 1 ]
  [ -f "$STUB/mcp_auth_afk" ]
  [ ! -e "$STUB/token_on_cmdline" ]
  [ ! -e "$HOME/.argus/directives.md" ]
  [ "$(body_of direction directives_version)" = '"7"' ]
}

@test "the directives come from loop-state, not from main, and the deploy copy stays at deploy (#1133, #1154)" {
  NEXT="$(mktemp -d)"
  git clone -q "$ORIGIN" "$NEXT/c"
  printf 'changed on main\n' > "$NEXT/c/envs/wsl2/afk/directives.md"
  git -C "$NEXT/c" -c user.email=t@t -c user.name=t commit -qam bump
  git -C "$NEXT/c" push -q origin main
  directives $'version: 8\nmax_slots: 3'
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(body_of direction directives_version)" = '"8"' ]
  [ "$(git -C "$HOME/deploy" rev-parse HEAD)" = "$(git -C "$ORIGIN" rev-parse deploy)" ]
  [ "$(git -C "$HOME/deploy" rev-parse HEAD)" != "$(git -C "$NEXT/c" rev-parse HEAD)" ]
  [ -z "$(git -C "$HOME/deploy" branch --show-current)" ]
}

@test "unreachable loop-state or no directives in it fails the run once, wakes nothing and posts nothing (#1154)" {
  touch "$STUB/curl_fails_mcp"
  "$SCRIPT" direction > "$STUB/out" 2>&1 && return 1
  grep -q 'could not be read from loop-state' "$STUB/out"
  [ ! -e "$STUB/roles_posted" ]
  [ ! -s "$STUB/t3.log" ]
  [ "$(grep -c . "$STUB/notify.log")" -eq 1 ]
  rm "$STUB/curl_fails_mcp"
  rm -f "$HOME/.argus/loop-wake/direction.failing"
  echo '{"directives": null}' > "$STUB/directives.json"
  "$SCRIPT" direction > "$STUB/out" 2>&1 && return 1
  grep -q 'directives: null' "$STUB/out"
  [ ! -s "$STUB/t3.log" ]
}

@test "moves a deploy copy that drifted onto main back to deploy" {
  NEXT="$(mktemp -d)"
  git clone -q "$ORIGIN" "$NEXT/c"
  printf 'changed on main\n' > "$NEXT/c/envs/wsl2/afk/directives.md"
  git -C "$NEXT/c" -c user.email=t@t -c user.name=t commit -qam bump
  git -C "$NEXT/c" push -q origin main
  git -C "$HOME/deploy" fetch -q origin
  git -C "$HOME/deploy" merge -q --ff-only origin/main
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(git -C "$HOME/deploy" rev-parse HEAD)" = "$(git -C "$ORIGIN" rev-parse deploy)" ]
}

@test "both roles quiet sends nothing, pushes nothing and exits 0" {
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(posted)" = "afk,direction" ]
  [ ! -s "$STUB/t3.log" ]
  [ ! -s "$STUB/notify.log" ]
  grep -q 'no wake' "$STUB/out"
}

@test "a wake for only the afk role, only the direction role, or both sends exactly one tick prompt, and both roles' inputs are written" {
  echo '{"wake": true, "reason": "free_slot", "recorded": false}' > "$STUB/answer.afk.json"
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(grep -c . "$STUB/t3.log")" -eq 1 ]
  [ "$(cat "$STUB/t3.log")" = "thread send thread-direction-hstb $DIRECTION_PROMPT" ]
  python3 - "$HOME/.argus/loop-wake" <<'PY'
import json, os, sys
d = sys.argv[1]
a = json.load(open(os.path.join(d, "afk.json")))
r = json.load(open(os.path.join(d, "direction.json")))
assert a["answer"]["reason"] == "free_slot", a
assert a["takeable"] == 2 and a["slot_cap"] == 3, a
assert r["answer"]["reason"] == "quiet", r
assert "takeable" not in r and "slot_cap" not in r, r
for v in (a, r):
    assert v["directives_version"] == "7", v
    assert v["needs_owner"] == ["deanjstone/argus#12", "deanjstone/example_conf#5"], v
    assert v["window_used_percent"] == 42 and v["errors"] == ["transcript: none"], v
    assert v["thread_id"] == "thread-direction-hstb" and v["gathered_at"].endswith("Z"), v
PY

  : > "$STUB/t3.log"
  rm "$STUB/answer.afk.json"
  echo '{"wake": true, "reason": "changed:needs_owner", "recorded": false}' > "$STUB/answer.direction.json"
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(cat "$STUB/t3.log")" = "thread send thread-direction-hstb $DIRECTION_PROMPT" ] || { echo "case: direction role only" >&2; return 1; }

  : > "$STUB/t3.log"
  rm "$STUB/answer.direction.json"
  answer '{"wake": true, "reason": "heartbeat", "recorded": false}'
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(grep -c . "$STUB/t3.log")" -eq 1 ] || { echo "case: both roles" >&2; return 1; }
  grep -q 'woke thread-direction-hstb' "$STUB/out" || { echo "case: both roles" >&2; return 1; }
}

@test "the tick prompt the client sends is the orchestrator charter's own, and the script carries no afk tick prompt" {
  grep -qxF -- "$DIRECTION_PROMPT" "$REPO_ROOT/envs/wsl2/charters/orchestrator.md"
  grep -qF -- "$DIRECTION_PROMPT" "$SCRIPT"
  if grep -qF 'afk-tick' "$SCRIPT"; then return 1; fi
}

@test "the run needs no merged marker, and a leftover one changes nothing" {
  answer '{"wake": true, "reason": "heartbeat", "recorded": false}'
  [ ! -e "$HOME/.argus/loop-wake/merged" ]
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(posted)" = "afk,direction" ]
  cp "$STUB/t3.log" "$STUB/t3.first"; : > "$STUB/t3.log"; rm "$STUB/roles_posted"
  touch "$HOME/.argus/loop-wake/merged"
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(posted)" = "afk,direction" ]
  cmp "$STUB/t3.first" "$STUB/t3.log"
}

@test "on exhosta it posts host exhosta and wakes this host's standby thread, and LOOP_WAKE_HOST overrides the hostname" {
  echo exhosta > "$STUB/hostname.out"
  echo 'thread-direction-standby' > "$HOME/.argus/loop-wake/direction.thread"
  answer '{"wake": true, "reason": "failover", "recorded": false}'
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(body_of afk host)" = '"exhosta"' ]
  [ "$(body_of direction host)" = '"exhosta"' ]
  [ "$(body_of afk thread_id)" = '"thread-direction-standby"' ]
  [ "$(cat "$STUB/t3.log")" = "thread send thread-direction-standby $DIRECTION_PROMPT" ]

  LOOP_WAKE_HOST=hstb "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(body_of afk host)" = '"hstb"' ]
  [ "$(body_of direction host)" = '"hstb"' ]
}

@test "never puts either token on a command line, in the saved state or in its output" {
  answer '{"wake": true, "reason": "heartbeat", "recorded": false}'
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ -f "$STUB/auth_ok" ]
  [ -f "$STUB/auth_direction_ok" ]
  [ ! -e "$STUB/token_on_cmdline" ]
  if grep -rqF "$TOKEN" "$HOME/.argus/loop-wake" "$STUB/out"; then return 1; fi
  if grep -rqF "$DIRECTION_TOKEN" "$HOME/.argus/loop-wake" "$STUB/out"; then return 1; fi
}

@test "a failed loop-state call pushes once, does not wake, and pushes nothing more until it recovers" {
  touch "$STUB/curl_fails"
  "$SCRIPT" direction > "$STUB/out" 2>&1 && return 1
  "$SCRIPT" direction > "$STUB/out2" 2>&1 && return 1
  [ ! -s "$STUB/t3.log" ]
  [ "$(grep -c . "$STUB/notify.log")" -eq 1 ]
  grep -q '^error' "$STUB/notify.log"
  grep -q 'loop-state' "$STUB/notify.log"
  [ -e "$HOME/.argus/loop-wake/direction.failing" ]
  # Recovery: the next good poll clears the failure, and a later failure pushes again.
  rm "$STUB/curl_fails"
  "$SCRIPT" direction > "$STUB/out3" 2>&1
  [ ! -e "$HOME/.argus/loop-wake/direction.failing" ]
  touch "$STUB/curl_fails"
  "$SCRIPT" direction > "$STUB/out4" 2>&1 && return 1
  [ "$(grep -c . "$STUB/notify.log")" -eq 2 ]
}

@test "a push command that itself fails adds one log line, and one that works adds none" {
  touch "$STUB/curl_fails"
  "$SCRIPT" direction > "$STUB/out_ok" 2>&1 && return 1
  [ "$(grep -c . "$STUB/notify.log")" -eq 1 ]
  rm "$HOME/.argus/loop-wake/direction.failing"
  touch "$STUB/notify_fails"
  "$SCRIPT" direction > "$STUB/out_broken" 2>&1 && return 1
  [ "$(grep -c . "$STUB/notify.log")" -eq 2 ]
  [ "$(grep -c . "$STUB/out_broken")" -eq $(( $(grep -c . "$STUB/out_ok") + 1 )) ]
}

@test "a non-2xx answer fails the run: no wake, one push naming the status, and no retry when the 400 names no unknown key" {
  echo 400 > "$STUB/http_code"
  answer '{"error": "unknown field"}'
  "$SCRIPT" direction > "$STUB/out" 2>&1 && return 1
  [ ! -s "$STUB/t3.log" ]
  [ "$(grep -c . "$STUB/notify.log")" -eq 1 ]
  grep -q '400' "$STUB/notify.log"
  # One post per role, none repeated.
  [ "$(grep -c . "$STUB/roles_posted")" -eq 2 ]
}

@test "a failed needs:owner listing pushes once and never posts or wakes" {
  touch "$STUB/gh_fails"
  "$SCRIPT" direction > "$STUB/out" 2>&1 && return 1
  [ ! -e "$STUB/urls" ]
  [ ! -s "$STUB/t3.log" ]
  [ "$(grep -c . "$STUB/notify.log")" -eq 1 ]
  grep -q 'gh' "$STUB/notify.log"
}

@test "one repo's listing failing posts no shrunken set for either role: one push, nothing posted or woken (#794)" {
  answer '{"wake": true, "reason": "needs_owner_changed", "recorded": false}'
  touch "$STUB/issues_fail_deanjstone_example_conf"
  "$SCRIPT" direction > "$STUB/out" 2>&1 && return 1
  [ ! -e "$STUB/urls" ]
  [ ! -s "$STUB/t3.log" ]
  [ "$(grep -c . "$STUB/notify.log")" -eq 1 ]
  grep -q 'needs:owner' "$STUB/notify.log"
  grep -q '502' "$STUB/notify.log"
}

@test "a failed deploy-copy fetch pushes once and never posts" {
  git -C "$HOME/deploy" remote set-url origin "$HOME/no-such-origin.git"
  "$SCRIPT" direction > "$STUB/out" 2>&1 && return 1
  [ ! -e "$STUB/urls" ]
  [ "$(grep -c . "$STUB/notify.log")" -eq 1 ]
  grep -q 'deploy copy' "$STUB/notify.log"
}

@test "a failed t3 send pushes once" {
  answer '{"wake": true, "reason": "free_slot", "recorded": false}'
  touch "$STUB/t3_fails"
  "$SCRIPT" direction > "$STUB/out" 2>&1 && return 1
  "$SCRIPT" direction > "$STUB/out2" 2>&1 && return 1
  [ "$(grep -c . "$STUB/notify.log")" -eq 1 ]
  grep -q 't3' "$STUB/notify.log"
}

@test "no thread file, and a missing token of either role, are each a failure: one push, nothing posted" {
  rm "$HOME/.argus/loop-wake/direction.thread"
  "$SCRIPT" direction > "$STUB/out" 2>&1 && return 1
  [ ! -e "$STUB/urls" ]
  grep -q 'direction.thread' "$STUB/notify.log"
  echo 'thread-direction-hstb' > "$HOME/.argus/loop-wake/direction.thread"

  local role
  for role in afk direction; do
    rm -f "$HOME/.argus/loop-wake/direction.failing"
    : > "$STUB/notify.log"
    mv "$HOME/.argus/loop-state/$role.token" "$STUB/$role.token.away"
    "$SCRIPT" direction > "$STUB/out" 2>&1 && return 1
    [ ! -e "$STUB/urls" ] || { echo "case: no $role token" >&2; return 1; }
    grep -q "$role.token" "$STUB/notify.log" || { echo "case: no $role token" >&2; return 1; }
    mv "$STUB/$role.token.away" "$HOME/.argus/loop-state/$role.token"
  done
}

@test "the afk post failing while direction wakes still sends the tick, then pushes once and exits 1" {
  touch "$STUB/curl_fails_afk"
  echo '{"wake": true, "reason": "heartbeat", "recorded": false}' > "$STUB/answer.direction.json"
  "$SCRIPT" direction > "$STUB/out" 2>&1 && return 1
  "$SCRIPT" direction > "$STUB/out2" 2>&1 && return 1
  [ "$(grep -c . "$STUB/t3.log")" -eq 2 ]
  [ "$(grep -c . "$STUB/notify.log")" -eq 1 ]
  grep -q 'afk' "$STUB/notify.log"
  grep -q 'loop-state' "$STUB/notify.log"
}

@test "a failing post with no wake sends nothing and pushes once" {
  touch "$STUB/curl_fails_direction"
  "$SCRIPT" direction > "$STUB/out" 2>&1 && return 1
  [ ! -s "$STUB/t3.log" ]
  [ "$(grep -c . "$STUB/notify.log")" -eq 1 ]
  grep -q 'direction' "$STUB/notify.log"
}

@test "--dry-run prints both bodies, weekly fields included, and posts, sends and writes nothing" {
  budget 61.5 "\"$RESETS\"" 1.2
  "$SCRIPT" direction --dry-run > "$STUB/out" 2>&1
  [ ! -e "$STUB/urls" ]
  [ ! -s "$STUB/t3.log" ]
  [ ! -s "$STUB/notify.log" ]
  [ ! -e "$HOME/.argus/loop-wake/direction.json" ]
  [ ! -e "$HOME/.argus/loop-wake/afk.json" ]
  grep -q '"role": "direction"' "$STUB/out"
  grep -q '"role": "afk"' "$STUB/out"
  grep -q '"thread_id": "thread-direction-hstb"' "$STUB/out"
  grep -q '"takeable": 2' "$STUB/out"
  grep -q '"weekly_used_percent": 61.5' "$STUB/out"
  grep -q "\"weekly_resets_at\": \"$RESETS\"" "$STUB/out"
  if grep -qF "$TOKEN" "$STUB/out"; then return 1; fi
  if grep -qF "$DIRECTION_TOKEN" "$STUB/out"; then return 1; fi
}

@test "any argument but direction is a usage error: nothing posted, sent or pushed (afk is no longer a run)" {
  local arg
  for arg in afk worker ""; do
    local code=0
    "$SCRIPT" $arg > "$STUB/out" 2>&1 || code=$?
    [ "$code" -eq 64 ] || { echo "case: '$arg' exited $code" >&2; return 1; }
    grep -q 'usage: loop-wake.sh direction' "$STUB/out" || { echo "case: '$arg'" >&2; return 1; }
  done
  "$SCRIPT" direction --bogus > "$STUB/out" 2>&1 && return 1
  [ ! -e "$STUB/urls" ]
  [ ! -s "$STUB/t3.log" ]
  [ ! -s "$STUB/notify.log" ]
}

# The units: a template per host, owner-enabled, never enabled by the installer.
@test "both hosts ship loop-wake@ units marked owner-enables, at their cadence" {
  local host dir
  for pair in wsl2:hstb homelab:exhosta; do
    env="${pair%%:*}"
    host="${pair##*:}"
    dir="$REPO_ROOT/envs/$env/systemd/user"
    grep -qx '# argus-install: owner-enables' "$dir/loop-wake@.timer"
    grep -qx 'ExecStart=%h/repos/agent-loop/hooks/loop-wake.sh %i' "$dir/loop-wake@.service"
    grep -qx "Environment=LOOP_WAKE_HOST=$host" "$dir/loop-wake@.service"
    grep -qx 'Type=oneshot' "$dir/loop-wake@.service"
  done
  grep -qx 'OnCalendar=\*:05/10' "$REPO_ROOT/envs/wsl2/systemd/user/loop-wake@.timer"
  grep -qx 'OnCalendar=\*:00/10' "$REPO_ROOT/envs/homelab/systemd/user/loop-wake@.timer"
}

@test "the installer links the loop-wake units on both hosts and enables neither" {
  # shellcheck source=/dev/null
  source "$REPO_ROOT/scripts/lib.sh"
  export DRY_RUN=0 SYSTEMCTL_LOG="$STUB/systemctl.log"
  printf '#!/usr/bin/env bash\necho "$*" >> "%s"\n' "$SYSTEMCTL_LOG" > "$STUB/systemctl"
  chmod +x "$STUB/systemctl"
  local host
  for pair in wsl2:hstb homelab:exhosta; do
    env="${pair%%:*}"
    host="${pair##*:}"
    install_systemd_user_units "$REPO_ROOT/envs/$env/systemd/user" "$HOME/units-$host" > "$STUB/install-$host.out"
    [ -L "$HOME/units-$host/loop-wake@.service" ]
    [ -L "$HOME/units-$host/loop-wake@.timer" ]
  done
  if grep -q 'enable.*loop-wake' "$SYSTEMCTL_LOG"; then return 1; fi
  if grep -q 'start.*loop-wake' "$SYSTEMCTL_LOG"; then return 1; fi
}

# budget-signals reports the weekly figures; loop-wake posts them to /wake/check
# (argus#862). The slot cap it writes is the directives' max_slots, whatever the pace:
# the weekly_pace_cap that lowered it was retired in directives version 10, and
# loop-state's budget ladder lowers the cap itself.

@test "weekly: the figures are posted to /wake/check and saved with the pace" {
  budget 61.5 "\"$RESETS\"" 1.2
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(body_of afk weekly_used_percent)" = '61.5' ]
  [ "$(body_of afk weekly_resets_at)" = "\"$RESETS\"" ]
  [ "$(python3 -c 'import json,sys; print(" ".join(sorted(json.load(open(sys.argv[1])))))' "$STUB/body.afk.json")" \
    = "directives_version host host_gates_ok needs_owner role takeable thread_id weekly_resets_at weekly_used_percent window_used_percent" ]
  python3 - "$HOME/.argus/loop-wake/afk.json" <<'PY'
import json, sys
s = json.load(open(sys.argv[1]))
assert s["weekly_used_percent"] == 61.5 and s["weekly_resets_at"] == "2026-10-27T00:00:00+00:00" and s["weekly_pace"] == 1.2, s
PY

  # A JSON true is not a pace.
  budget 61.5 "\"$RESETS\"" true
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(python3 -c 'import json,sys; print("weekly_pace" in json.load(open(sys.argv[1])))' "$HOME/.argus/loop-wake/afk.json")" = False ]
}

@test "weekly: both roles' bodies carry them, and only the afk file saves a slot cap" {
  budget 61.5 "\"$RESETS\"" 1.2
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(body_of afk weekly_used_percent)" = '61.5' ]
  [ "$(body_of afk weekly_resets_at)" = "\"$RESETS\"" ]
  [ "$(body_of direction weekly_used_percent)" = '61.5' ]
  [ "$(body_of direction weekly_resets_at)" = "\"$RESETS\"" ]
  [ "$(python3 -c 'import json,sys; print("slot_cap" in json.load(open(sys.argv[1])))' "$HOME/.argus/loop-wake/direction.json")" = False ]
}

@test "weekly: the saved files carry the reset as a finished Sydney string and the body does not (example_conf#1589)" {
  budget 61.5 '"2026-11-25T20:59:59Z"' 1.2
  "$SCRIPT" direction > "$STUB/out" 2>&1
  for role in afk direction; do
    [ "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["weekly_resets_at_local"])' "$HOME/.argus/loop-wake/$role.json")" = "Thu 26 Nov 2026, 07:59 AEDT" ]
    [ "$(body_of $role weekly_resets_at_local)" = '"<absent>"' ]
  done
  budget 61.5 null null
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(python3 -c 'import json,sys; print("weekly_resets_at_local" in json.load(open(sys.argv[1])))' "$HOME/.argus/loop-wake/afk.json")" = False ]
}

@test "weekly: neither weekly field is posted when the used percent or the reset time is unreadable (the server wants both or neither)" {
  budget null "\"$RESETS\"" null
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(body_of afk weekly_used_percent)" = '"<absent>"' ]
  [ "$(body_of afk weekly_resets_at)" = '"<absent>"' ]

  budget 61.5 null null
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(body_of afk weekly_used_percent)" = '"<absent>"' ] || { echo "case: reset time unreadable" >&2; return 1; }
  [ "$(body_of afk weekly_resets_at)" = '"<absent>"' ] || { echo "case: reset time unreadable" >&2; return 1; }
}

@test "weekly: a live ignore_weekly_budget override posts neither weekly field and saves no pace, an expired one posts them (example_conf#1573)" {
  budget 61.5 "\"$RESETS\"" 1.2
  directives $'version: 12\nmax_slots: 3\noverrides:\n  - {key: ignore_weekly_budget, value: true, until: "2099-01-01T00:00:00+11:00", reason: "Owner: ignore the weekly ladder"}'
  "$SCRIPT" direction > "$STUB/out" 2>&1
  for role in afk direction; do
    [ "$(body_of $role weekly_used_percent)" = '"<absent>"' ]
    [ "$(body_of $role weekly_resets_at)" = '"<absent>"' ]
  done
  [ "$(python3 -c 'import json,sys; s=json.load(open(sys.argv[1])); print([k for k in s if k.startswith("weekly")])' "$HOME/.argus/loop-wake/afk.json")" = "[]" ]
  [ "$(body_of afk window_used_percent)" = '42' ]

  directives $'version: 12\nmax_slots: 3\noverrides:\n  - {key: ignore_weekly_budget, value: true, until: "2020-01-01T00:00:00+11:00", reason: "Owner: ignore the weekly ladder"}'
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(body_of afk weekly_used_percent)" = '61.5' ]
}

@test "takeable_exempt: the afk body carries the count of takeable efficiency:orchestrator rows when there are some, the direction body never, and the saved afk file keeps it (example_conf#1270)" {
  printf 'W1\tAFK\tTodo\t2026-10-01\targus#1\tone\tblocked=0\n' > "$STUB/queue_exempt.tsv"
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(body_of afk takeable)" = '2' ]
  [ "$(body_of afk takeable_exempt)" = '1' ]
  [ "$(body_of direction takeable_exempt)" = '"<absent>"' ]
  [ "$(keys_of afk)" = "directives_version host host_gates_ok needs_owner role takeable takeable_exempt thread_id window_used_percent" ]
  python3 -c 'import json,sys; assert json.load(open(sys.argv[1]))["takeable_exempt"] == 1' "$HOME/.argus/loop-wake/afk.json"
}

@test "takeable_exempt: no takeable efficiency:orchestrator row leaves the field out, so the body is the contract's old one (example_conf#1270)" {
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(body_of afk takeable_exempt)" = '"<absent>"' ]
  [ "$(keys_of afk)" = "directives_version host host_gates_ok needs_owner role takeable thread_id window_used_percent" ]
}

@test "takeable_exempt: a loop-state that predates it answers 400, so the run posts again without it and carries on (example_conf#1270)" {
  printf 'W1\tAFK\tTodo\t2026-10-01\targus#1\tone\tblocked=0\n' > "$STUB/queue_exempt.tsv"
  echo '{"error": "✖ Unrecognized key: \"takeable_exempt\""}' > "$STUB/reject_exempt"
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(grep -c . "$STUB/roles_posted")" -eq 3 ]
  [ "$(body_of afk takeable_exempt)" = '"<absent>"' ]
  [ "$(body_of afk takeable)" = '2' ]
  grep -q 'does not know takeable_exempt yet (afk)' "$STUB/out"
}

@test "takeable_exempt: the label listing failing fails the run, so a short count is never posted (example_conf#1270)" {
  touch "$STUB/label_fails"
  "$SCRIPT" direction > "$STUB/out" 2>&1 && return 1
  grep -q 'the takeable efficiency:orchestrator queue failed' "$STUB/out"
  [ ! -e "$STUB/roles_posted" ]
}

@test "weekly: a loop-state that predates the fields answers 400, so the run posts again without them and carries on" {
  budget 61.5 "\"$RESETS\"" 1.2
  echo '{"error": "✖ Unrecognized keys: \"weekly_used_percent\", \"weekly_resets_at\""}' > "$STUB/reject_weekly"
  answer '{"wake": true, "reason": "free_slot", "recorded": false}'
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(grep -c . "$STUB/roles_posted")" -eq 4 ]
  [ "$(body_of direction weekly_used_percent)" = '"<absent>"' ]
  [ "$(body_of afk weekly_used_percent)" = '"<absent>"' ]
  [ "$(body_of afk weekly_resets_at)" = '"<absent>"' ]
  [ "$(body_of afk window_used_percent)" = '42' ]
  [ "$(body_of afk takeable)" = '2' ]
  [ "$(cat "$STUB/t3.log")" = "thread send thread-direction-hstb $DIRECTION_PROMPT" ]
  [ ! -s "$STUB/notify.log" ]
  python3 - "$HOME/.argus/loop-wake/afk.json" <<'PY'
import json, sys
s = json.load(open(sys.argv[1]))
assert s["answer"]["reason"] == "free_slot" and s["weekly_pace"] == 1.2, s
PY
  # The retry keeps the token off the command line.
  [ -f "$STUB/auth_ok" ]
  [ ! -e "$STUB/token_on_cmdline" ]
}

@test "weekly: a 400 that is not about unknown keys still fails the run, posting once" {
  budget 61.5 "\"$RESETS\"" 1.2
  echo 400 > "$STUB/http_code"
  answer '{"error": "weekly_used_percent must be between 0 and 100"}'
  "$SCRIPT" direction > "$STUB/out" 2>&1 && return 1
  [ "$(grep -c . "$STUB/roles_posted")" -eq 2 ]
  [ "$(grep -c . "$STUB/notify.log")" -eq 1 ]
  [ ! -s "$STUB/t3.log" ]
}

@test "slot_cap: max_slots holds whatever the weekly pace, readable or not (loop-state's ladder does the lowering)" {
  directives "$V5"
  budget 90 "\"$RESETS\"" 2.5
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(saved_cap)" = 2 ] || { echo "case: pace 2.5" >&2; return 1; }

  budget 2 "\"$RESETS\"" null
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(saved_cap)" = 2 ] || { echo "case: first hour of the week, pace null" >&2; return 1; }

  : > "$STUB/budget.json"
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(saved_cap)" = 2 ] || { echo "case: budget-signals printing nothing" >&2; return 1; }

  echo '{"window_used_percent": 42, "pressure": "normal", "errors": ["transcript: none"]}' > "$STUB/budget.json"
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(saved_cap)" = 2 ] || { echo "case: budget-signals predating the weekly fields" >&2; return 1; }
}

@test "slot_cap: a record without max_slots gives no slot cap at all" {
  directives 'version: 6'
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(saved_cap)" = '"<absent>"' ]
}

@test "slot_cap: the afk file carries the effective cap and the direction file none" {
  directives "$V5"
  budget 70 "\"$RESETS\"" 1.2
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(saved_cap)" = 2 ]
  [ "$(python3 -c 'import json,sys; print("slot_cap" in json.load(open(sys.argv[1])))' "$HOME/.argus/loop-wake/direction.json")" = False ]
  [ "$(body_of afk weekly_used_percent)" = 70 ]
  [ "$(body_of direction weekly_used_percent)" = 70 ]
}
