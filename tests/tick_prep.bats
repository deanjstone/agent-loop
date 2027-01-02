#!/usr/bin/env bats
#
# hooks/tick-prep.py (example_conf#1263, review #1258 R2) runs the routine tick steps
# before any model wakes and writes a work order the tick reads in place of repeating
# them: the wave-check listing, the map auto-close listing. The T3 updater is not run here (example_conf#1286).
# Every external is a stub: the backlog reader prints a rows fixture, gh answers the
# per-map sub-issue summary, and the T3 updater is a stub that must never be called. Nothing here
# reaches GitHub or T3.

load test_helper.bash

# link_env LABEL STATUS EXPIRES-AT: what `t3 environment list --json` prints for one linked environment.
link_env() {
  printf '[{"environmentId":"e1","label":"%s","urls":["https://homelab.example:3773"],"access":"full-access","linkedAt":"2026-10-31T08:44:50.289Z","expiresAt":"%s","lastReachedAt":"2026-11-09T03:59:00.000Z","lastError":%s,"status":"%s"}]\n' \
    "$1" "$3" "$([ "$2" = reachable ] && echo null || echo '"connect ETIMEDOUT"')" "$2" > "$STUB/t3env.json"
}

setup() {
  REPO_ROOT="$(repo_root)"
  SCRIPT="$REPO_ROOT/hooks/tick-prep.py"
  setup_fake_home
  export AGENT_LOOP_SETTINGS="$HOME/settings.env"
  cat > "$AGENT_LOOP_SETTINGS" <<EOF
AGENT_LOOP_GH_OWNER=deanjstone
AGENT_LOOP_GH_ORG=acme-org
AGENT_LOOP_CONFIG_REPO_OLD=acme-org/example_conf
AGENT_LOOP_CONFIG_REPO_NEW=acme-org/config
ARGUS_CONFIG_DIRNAME=example_conf
AGENT_LOOP_HUB_REPO=acme-org/example_hub
AGENT_LOOP_PROMOTION_REPOS_PATH=apps/example_hub/promotion-repos.txt
AGENT_LOOP_MEMORY_REPO=deanjstone/example_memory
TICK_PREP_CAPTURE_DIR=$HOME/example_memory/00.INBOX
EOF
  STUB="$(mktemp -d)"
  STATE="$STUB/state"
  mkdir -p "$STATE"
  NOW="2026-11-09T04:00:00Z"
  echo "2026-11-08T00:00:00Z" > "$STATE/hygiene.last"
  # No open alerts by default, so no test reaches for homelab's copy over ssh (config#2009).
  echo '{"alerts": {}, "read_at": "2026-11-09T03:00:00+00:00"}' > "$STUB/security-alerts-empty.json"
  export TICK_PREP_SECURITY_ALERTS="$STUB/security-alerts-empty.json"

  cat > "$STUB/card-push" <<'EOF'
#!/usr/bin/env bash
cat >/dev/null
exit 0
EOF
  chmod +x "$STUB/card-push"
  export TICK_PREP_CARD_PUSH="$STUB/card-push"
  cat > "$STUB/backlog" <<EOF
#!/usr/bin/env bash
[ "\$1" = rows ] || { echo "unexpected: \$*" >&2; exit 2; }
[ ! -f "$STUB/rows_fail" ] || { echo "gh: boom" >&2; exit 1; }
cat "$STUB/rows.json"
EOF
  export STUB
  cat > "$STUB/gh" <<'EOF'
#!/usr/bin/env bash
# `gh api rate_limit` costs no core quota (example_conf#1610): it answers from rate.json (5000 left when
# absent) and logs to rate.log, so the gh.log assertions below count only the reads that spend quota.
if [ "$1 $2" = "api rate_limit" ]; then
  echo "$*" >> "$STUB/rate.log"
  echo "${GH_TOKEN-unset}" >> "$STUB/token.log"
  [ ! -f "$STUB/rate.fail" ] || { echo "HTTP 502" >&2; exit 1; }
  if [ -f "$STUB/rate.json" ]; then cat "$STUB/rate.json"; else echo '{"resources":{"core":{"limit":5000,"remaining":5000,"reset":1762663020}}}'; fi
  exit 0
fi
echo "$*" >> "$STUB/gh.log"
echo "${GH_TOKEN-unset}" >> "$STUB/token.log"
[ ! -f "$STUB/gh_fail" ] || { echo "HTTP 502" >&2; exit 1; }
slug() { echo "$1" | tr / _; }
case "$1 $2" in
  "api graphql")
    # The deploy repos' heads (example_conf#1726), derived from the same fixtures the REST reads use, so every
    # unflagged test below runs through the batched read: archived-<repo>, main-<repo>.json (.fail: no main),
    # compare-<repo>-deploy.json (.fail with deploy-<repo>.fail: no deploy branch; .fail alone: deploy exists
    # but cannot be compared). graphql.fail, or graphql-<owner>.fail for one owner, answers HTTP 502.
    echo "$*" >> "$STUB/graphql.log"
    [ ! -f "$STUB/graphql.fail" ] || { echo "HTTP 502" >&2; exit 1; }
    for f in "$STUB"/graphql-*.fail; do
      [ -e "$f" ] || continue
      o=${f##*/graphql-}; o=${o%.fail}
      case "$*" in *"owner: \"$o\""*) echo "HTTP 502" >&2; exit 1 ;; esac
    done
    case "$*" in
      *"pullRequest(number:"*)
        o=$(printf '%s' "$*" | sed -n 's/.*owner: "\([^"]*\)".*/\1/p' | head -n1)
        n=$(printf '%s' "$*" | sed -n 's/.*name: "\([^"]*\)".*/\1/p' | head -n1)
        f="$STUB/prbatch-$(printf '%s_%s' "$o" "$n" | tr / _).json"
        if [ -f "$f" ]; then cat "$f"; else echo '{"data":{"repository":{}}}'; fi
        exit 0 ;;
    esac
    python3 - "${4#query=}" <<'PY2'
import json, os, re, sys
stub, query = os.environ["STUB"], sys.argv[1]
def has(name): return os.path.exists(os.path.join(stub, name))
def load(name): return json.load(open(os.path.join(stub, name)))
out = {}
for alias, owner, name in re.findall(r'(\w+): repository\(owner: "([^"]+)", name: "([^"]+)"\)', query):
    k = (owner + "/" + name).replace("/", "_")
    node = {"isArchived": has("archived-" + k), "main": None, "deploy": None}
    if has("main-%s.json" % k) and not has("main-%s.fail" % k):
        node["main"] = {"target": {"oid": load("main-%s.json" % k)["commit"]["sha"]}}
    if has("compare-%s-deploy.json" % k) and not has("compare-%s-deploy.fail" % k):
        compare = load("compare-%s-deploy.json" % k)
        node["deploy"] = {"target": {"oid": "d" * 40},
                          "compare": {"status": compare["status"].upper(), "aheadBy": compare.get("ahead_by", 0), "behindBy": 0}}
    elif has("compare-%s-deploy.fail" % k) and has("deploy-%s.json" % k) and not has("deploy-%s.fail" % k):
        node["deploy"] = {"target": {"oid": "d" * 40}, "compare": None}
    out[alias] = node
print(json.dumps({"data": out}))
PY2
    ;;
  "api repos/"*/commits/*/check-runs*)
    r="${2#repos/}"; repo="${r%%/commits/*}"; rest="${r#*/commits/}"; sha="${rest%%/*}"
    k=$(slug "$repo")-$sha
    [ ! -f "$STUB/checks-$k.fail" ] || { echo "HTTP 502" >&2; exit 1; }
    if [ -f "$STUB/checks-$k.json" ]; then cat "$STUB/checks-$k.json"; else echo '{"check_runs":[]}'; fi ;;
  "api repos/"*/commits/*)
    r="${2#repos/}"; k=$(slug "${r%%/commits/*}")-${r##*/commits/}
    [ ! -f "$STUB/commit-$k.fail" ] || { echo "HTTP 404" >&2; exit 1; }
    cat "$STUB/commit-$k.txt" ;;
  "api repos/"*/branches/deploy)
    k=$(slug "$(echo "${2#repos/}" | sed 's#/branches/deploy$##')")
    [ ! -f "$STUB/deploy-$k.fail" ] || { echo "HTTP 404" >&2; exit 1; }
    [ ! -f "$STUB/deploy-$k.502" ] || { echo "HTTP 502" >&2; exit 1; }
    cat "$STUB/deploy-$k.json" ;;
  "api repos/"*/branches/main)
    k=$(slug "$(echo "${2#repos/}" | sed 's#/branches/main$##')")
    [ ! -f "$STUB/main-$k.fail" ] || { echo "HTTP 404" >&2; exit 1; }
    cat "$STUB/main-$k.json" ;;
  "api repos/acme-org/example_hub/contents/"*)
    [ ! -f "$STUB/promo-contents.fail" ] || { echo "HTTP 404" >&2; exit 1; }
    cat "$STUB/promo-contents.json" ;;
  "api repos/"*/issues/*/dependencies/blocked_by)
    r="${2#repos/}"; k=$(slug "${r%%/issues/*}")-$(echo "$r" | sed 's#.*/issues/\([0-9]*\)/.*#\1#')
    echo "$*" >> "$STUB/blockers.log"
    [ ! -f "$STUB/blockers-$k.fail" ] || { echo "HTTP 502" >&2; exit 1; }
    if [ -f "$STUB/blockers-$k.json" ]; then cat "$STUB/blockers-$k.json"; else echo '[]'; fi ;;
  "api repos/"*/compare/*)
    rest=${2#repos/}; range=${rest#*/compare/}
    k=$(slug "${rest%%/compare/*}")-${range%%...*}
    [ ! -f "$STUB/compare-$k.fail" ] || { echo "HTTP 404" >&2; exit 1; }
    cat "$STUB/compare-$k.json" ;;
  "pr view")
    echo "$*" >> "$STUB/prview.log"
    k=$(slug "$3")
    case "$*" in
      *"--json statusCheckRollup"*)
        [ ! -f "$STUB/prchecks-$k.fail" ] || { echo "HTTP 502" >&2; exit 1; }
        cat "$STUB/prchecks-$k.json" ;;
      *)
        [ ! -f "$STUB/prview-$k.fail" ] || { echo "HTTP 502" >&2; exit 1; }
        if [ -f "$STUB/prview-$k.json" ]; then cat "$STUB/prview-$k.json"; else echo '{"state":"OPEN"}'; fi ;;
    esac ;;
  "pr list")
    case "$*" in
      *"--state merged"*)
        echo "$*" >> "$STUB/prlist-merged.log"
        k=$(slug "$4")
        [ ! -f "$STUB/merged-prs-$k.fail" ] || { echo "HTTP 502" >&2; exit 1; }
        if [ -f "$STUB/merged-prs-$k.json" ]; then cat "$STUB/merged-prs-$k.json"; else echo '[]'; fi
        exit 0 ;;
      *"--state open"*"--search"*)
        k=$(slug "$4")
        [ -f "$STUB/open-prs-$k.json" ] && { cat "$STUB/open-prs-$k.json"; exit 0; } ;;
    esac
    [ ! -f "$STUB/consolidation-pr.fail" ] || { echo "HTTP 502" >&2; exit 1; }
    if [ -f "$STUB/consolidation-pr.json" ]; then cat "$STUB/consolidation-pr.json"; else echo '[]'; fi ;;
  "api repos/deanjstone/example_memory/contents/"*)
    [ ! -f "$STUB/manifest.fail" ] || { echo "HTTP 404" >&2; exit 1; }
    cat "$STUB/manifest.b64" ;;
  "api user/starred"*)
    [ ! -f "$STUB/starred.fail" ] || { echo "HTTP 502" >&2; exit 1; }
    cat "$STUB/starred.json" ;;
  "issue edit")
    [ ! -f "$STUB/edit-$(slug "$5")-$3.fail" ] || { echo "HTTP 403" >&2; exit 1; }
    : ;;
  "issue comment")
    for a in "$@"; do [ "$prev" = --body-file ] && cat "$a" >> "$STUB/comments.log"; prev=$a; done ;;
  "issue list")
    echo "$*" >> "$STUB/issue-list.log"
    case "$*" in
      *"number,url,title,comments"*)
        [ ! -f "$STUB/hygiene-batch.fail" ] || { echo "HTTP 502" >&2; exit 1; }
        if [ -f "$STUB/hygiene-batch.json" ]; then cat "$STUB/hygiene-batch.json"; else echo '[]'; fi
        exit 0 ;;
      *"number,url,title,labels,updatedAt"*)
        [ ! -f "$STUB/hygiene-open.fail" ] || { echo "HTTP 502" >&2; exit 1; }
        if [ -f "$STUB/hygiene-open.json" ]; then cat "$STUB/hygiene-open.json"; else echo '[]'; fi
        exit 0 ;;
    esac
    [ ! -f "$STUB/pause-issues.fail" ] || { echo "HTTP 502" >&2; exit 1; }
    if [ -f "$STUB/pause-issues.json" ]; then cat "$STUB/pause-issues.json"; else echo '[]'; fi ;;
  "run list")
    k=$(slug "$4")-$6
    [ ! -f "$STUB/runs-$k.fail" ] || { echo "HTTP 502" >&2; exit 1; }
    cat "$STUB/runs-$k.json" ;;
  "issue view")
    k=$(slug "$5")-$3
    [ ! -f "$STUB/issue-$k.fail" ] || { echo "HTTP 404" >&2; exit 1; }
    cat "$STUB/issue-$k.json" ;;
  "repo list")
    [ ! -f "$STUB/repolist.fail" ] || { echo "HTTP 502" >&2; exit 1; }
    if [ -f "$STUB/repolist-$3.json" ]; then cat "$STUB/repolist-$3.json"; else cat "$STUB/repolist.json"; fi ;;
  "api repos/"*)
    if [[ "$2" =~ ^repos/[^/]+/[^/]+$ ]]; then
      if [ -f "$STUB/archived-$(slug "${2#repos/}")" ]; then echo true; else echo false; fi
      exit 0
    fi
    k=$(slug "$2")
    [ ! -f "$STUB/summary$k.fail" ] || { cat "$STUB/summary$k.fail" >&2; exit 1; }
    cat "$STUB/summary$k.json" ;;
  *) echo "unexpected: $*" >&2; exit 2 ;;
esac
EOF
  cat > "$STUB/slots" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$STUB/slots.log"
[ ! -f "$STUB/slots_fail" ] || { echo "loop-state unreachable" >&2; exit 1; }
case "\$1 \$2" in
  "--slots awaiting_ci") cat "$STUB/slots.json" ;;
  "--slots running") if [ -f "$STUB/slots-running.json" ]; then cat "$STUB/slots-running.json"; else echo '{"slots":[]}'; fi ;;
  "--slots all") if [ -f "$STUB/slots-all.json" ]; then cat "$STUB/slots-all.json"; else echo '{"slots":[]}'; fi ;;
  "--slots parked") if [ -f "$STUB/slots-parked.json" ]; then cat "$STUB/slots-parked.json"; else echo '{"slots":[]}'; fi ;;
  *) echo "unexpected: \$*" >&2; exit 2 ;;
esac
EOF
  cat > "$STUB/t3-update" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$STUB/t3-update.log"
[ ! -f "$STUB/t3_fail" ] || { echo "boom" >&2; exit 1; }
cat "$STUB/t3-update.out"
EOF
  cat > "$STUB/health" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$STUB/health.log"
k=\$(echo "\$1" | tr / _)
echo "start \$1 \$(date +%s.%N)" >> "$STUB/health.span"
sleep "\$(cat "$STUB/health.sleep" 2>/dev/null || echo 0)"
echo "end \$1 \$(date +%s.%N)" >> "$STUB/health.span"
if [ -f "$STUB/health-\$k.out" ]; then cat "$STUB/health-\$k.out"; else echo "HEALTH: ok"; fi
[ ! -f "$STUB/health-\$k.err" ] || cat "$STUB/health-\$k.err" >&2
exit "\$(cat "$STUB/health-\$k.code" 2>/dev/null || echo 0)"
EOF
  cat > "$STUB/t3" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$STUB/t3.log"
[ ! -f "$STUB/t3env_fail" ] || { echo "t3: no server" >&2; exit 1; }
if [ -f "$STUB/t3env.ok_after" ] && [ "$(wc -l < "$STUB/t3.log")" -ge "$(cat "$STUB/t3env.ok_after")" ]; then
  cat "$STUB/t3env.ok.json"
else
  cat "$STUB/t3env.json"
fi
EOF
  cat > "$STUB/t3-stale" <<'EOF2'
#!/usr/bin/env bash
echo "$*" >> "$STUB/t3-stale.log"
[ ! -f "$STUB/t3_stale_fail" ] || { echo "boom" >&2; exit 1; }
cat "$STUB/t3-stale.out"
EOF2
  # settings_drift (example_conf#1345): a checker and an ssh that find every live file in sync.
  cat > "$STUB/sync-settings" <<'EOF3'
#!/usr/bin/env bash
echo "$*" >> "$STUB/sync-settings.log"
echo "Already in sync — no write needed."
EOF3
  cat > "$STUB/ssh" <<'EOF3'
#!/usr/bin/env bash
echo "$*" >> "$STUB/ssh.log"
echo "Already in sync — no write needed."
EOF3
  chmod +x "$STUB/slots" "$STUB/backlog" "$STUB/gh" "$STUB/t3-update" "$STUB/health" "$STUB/t3" "$STUB/t3-stale" "$STUB/sync-settings" "$STUB/ssh"
  export TICK_PREP_SYNC_SETTINGS="$STUB/sync-settings" TICK_PREP_SSH="$STUB/ssh" TICK_PREP_GHOST_PACE=0
  export TICK_PREP_OVERNIGHT_FROM_HOUR=24   # the overnight step is off except in its own tests (ov_fixture)
  echo '{"host":"wsl2","active":"0.1.8","channel":"nightly","newest":"0.1.8","behind_days":0,"threshold_days":3,"stale":false}' > "$STUB/t3-stale.out"
  echo '{"flags":[]}' > "$STUB/promotion-flags"
  link_env homelab reachable 2026-11-30T08:44:50.289Z
  echo '[]' > "$STUB/rows.json"
  echo '{"slots":[]}' > "$STUB/slots.json"
  echo 'nothing to do: already on 0.1.8' > "$STUB/t3-update.out"
  export TICK_PREP_BACKLOG="$STUB/backlog" TICK_PREP_GH="$STUB/gh" TICK_PREP_T3_UPDATE="$STUB/t3-update"
  export TICK_PREP_TRUNK_HEALTH="$STUB/health"
  export TICK_PREP_T3_STALE="$STUB/t3-stale" TICK_PREP_SLOTS="$STUB/slots"
  echo '# no promotion repos' > "$STUB/promotion-repos.txt"
  export TICK_PREP_PROMOTION_REPOS="$STUB/promotion-repos.txt"
  export TICK_PREP_T3="$STUB/t3" NOTICE_BOARD_URL="file://$STUB" NOTICE_BOARD_TOKEN=fixture-token
  echo "86400.00 170000.00" > "$STUB/uptime"
  export TICK_PREP_UPTIME_FILE="$STUB/uptime" TICK_PREP_LINK_RETRY_EVERY_S=0.01
  unset LOOP_WAKE_HOST NOTICE_BOARD_TOKEN_FILE
}

teardown() { teardown_fake_home; }

# row REPO NUMBER CREATED WAVE LABELS-JSON TITLE
row() {
  printf '{"repo":"%s","number":%s,"title":"%s","url":"https://github.com/%s/issues/%s","created_at":"%s","wave":"%s","labels":%s}' \
    "$1" "$2" "$6" "$1" "$2" "$3" "$4" "$5"
}

run_prep() {
  run python3 "$SCRIPT" --state-dir "$STATE" --now "$NOW" --out "$STUB/order.json"
}

field() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(eval(sys.argv[2], {}, {"d": d}))' "$STUB/order.json" "$1"; }

@test "a quiet backlog writes a work order that needs no model" {
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["reasons"]')" = "[]" ]
  [ "$(field 'd["wave_check"]["issues"]')" = "[]" ]
  [ "$(field 'd["map_close"]["candidates"]')" = "[]" ]
  [ "$(field 'd["errors"]')" = "[]" ]
  [ "$(field 'd["gathered_at"]')" = "$NOW" ]
}

@test "wave check lists issues filed since the recorded time, skipping held and older ones" {
  echo "2026-11-09T01:00:00Z" > "$STATE/wave-check.since"
  echo "[$(row deanjstone/argus 10 2026-11-09T02:00:00Z W1 '["wave:w1","mode:afk"]' new-one),\
$(row deanjstone/argus 11 2026-11-08T23:00:00Z W2 '["wave:w2"]' older),\
$(row deanjstone/homelab 12 2026-11-09T03:00:00Z Held '["wave:held"]' held-one)]" > "$STUB/rows.json"
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["wave_check"]["since"]')" = "2026-11-09T01:00:00Z" ]
  [ "$(field 'd["wave_check"]["now"]')" = "$NOW" ]
  [ "$(field '[i["ref"] for i in d["wave_check"]["issues"]]')" = "['deanjstone/argus#10']" ]
  [ "$(field 'd["wave_check"]["issues"][0]["wave"]')" = "W1" ]
  [ "$(field 'd["needs_model"]')" = True ]
  [ "$(field 'd["reasons"]')" = "['wave_check']" ]
}

@test "wave check with no since file looks back 24 hours" {
  echo "[$(row deanjstone/argus 10 2026-11-08T05:00:00Z W1 '[]' inside),\
$(row deanjstone/argus 11 2026-11-08T03:00:00Z W1 '[]' outside)]" > "$STUB/rows.json"
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["wave_check"]["since"]')" = "2026-11-08T04:00:00Z" ]
  [ "$(field '[i["ref"] for i in d["wave_check"]["issues"]]')" = "['deanjstone/argus#10']" ]
}

@test "wave check caps the list and counts what it left for the next tick" {
  python3 - "$STUB/rows.json" <<'PY'
import json, sys
rows = [{"repo": "deanjstone/argus", "number": n, "title": "t%d" % n, "url": "u", "created_at": "2026-11-09T02:%02d:00Z" % n,
         "wave": "W1", "labels": []} for n in range(15)]
json.dump(rows, open(sys.argv[1], "w"))
PY
  echo "2026-11-09T01:00:00Z" > "$STATE/wave-check.since"
  run_prep
  [ "$(field 'len(d["wave_check"]["issues"])')" = 10 ]
  [ "$(field 'd["wave_check"]["truncated"]')" = 5 ]
  [ "$(field 'd["wave_check"]["issues"][0]["ref"]')" = "deanjstone/argus#0" ]
}

@test "a title is cut to 120 characters so the work order stays small" {
  long=$(python3 -c 'print("x" * 400)')
  echo "2026-11-09T01:00:00Z" > "$STATE/wave-check.since"
  echo "[$(row deanjstone/argus 10 2026-11-09T02:00:00Z W1 '[]' "$long")]" > "$STUB/rows.json"
  run_prep
  [ "$(field 'len(d["wave_check"]["issues"][0]["title"])')" = 120 ]
}

# ── W1 cap and top-up (example_conf#1398) ─────────────────────────────────────
# With `w1_cap` in the directives (--directives FILE), wave_check counts the actionable W1 issues
# (unblocked, not a map child, no future `Not before`), marks a new W1 filing `over_cap` when W1 is
# already full (a bug, an incident or a steer:next issue stays), and proposes up to 5 of the oldest
# actionable W2 issues as `topup` while W1 has room. NOW is 2026-11-09T04:00:00Z.

# cap_rows: stdin lines "WAVE NUMBER CREATED [JSON]" become $STUB/rows.json, one deanjstone/argus row
# each; the JSON merges over the defaults (an AFK feat, unblocked, no parent, no marker).
cap_rows() {
  python3 -c '
import json, sys
rows = []
for line in sys.stdin:
    parts = line.split(None, 3)
    if not parts:
        continue
    wave, number, created = parts[:3]
    row = {"repo": "deanjstone/argus", "number": int(number), "title": "t" + number, "url": "u", "created_at": created,
           "wave": wave, "labels": ["wave:" + wave.lower()], "mode": "AFK", "type": "feat", "is_bug": False,
           "category": "", "parent_is_map": False, "not_before": None, "blocked_by": [], "open_sub_issues": 0}
    row.update(json.loads(parts[3]) if len(parts) > 3 else {})
    rows.append(row)
json.dump(rows, open(sys.argv[1], "w"))
' "$STUB/rows.json"
}

cap_directives() {
  echo "{\"directives\":{\"version\":1,\"set_at\":\"2026-11-01T00:00:00Z\",\"record\":{\"max_slots\":2,\"trunk_repos\":[],\"w1_cap\":$1}}}" > "$STUB/directives.json"
}

run_cap() {
  run python3 "$SCRIPT" --state-dir "$STATE" --now "$NOW" --out "$STUB/order.json" --directives "$STUB/directives.json"
}

@test "with no w1_cap the wave check carries no cap, no over_cap and no topup" {
  echo "2026-11-09T01:00:00Z" > "$STATE/wave-check.since"
  cap_rows <<'EOF'
W1 1 2026-10-01T00:00:00Z
W1 2 2026-11-09T02:00:00Z
W2 3 2026-10-02T00:00:00Z
EOF
  echo '{"directives":{"version":1,"record":{"max_slots":2,"trunk_repos":[]}}}' > "$STUB/directives.json"
  run_cap
  [ "$status" -eq 0 ]
  [ "$(field '"cap" in d["wave_check"] or "topup" in d["wave_check"]')" = False ]
  [ "$(field '"over_cap" in d["wave_check"]["issues"][0]')" = False ]
}

@test "a new W1 filing is over_cap when W1 already holds the cap of actionable issues" {
  echo "2026-11-09T01:00:00Z" > "$STATE/wave-check.since"
  cap_directives 3
  cap_rows <<'EOF'
W1 1 2026-10-01T00:00:00Z
W1 2 2026-10-02T00:00:00Z
W1 3 2026-10-03T00:00:00Z
W1 4 2026-11-09T02:00:00Z
EOF
  run_cap
  [ "$status" -eq 0 ]
  [ "$(field 'd["wave_check"]["cap"]')" = "{'limit': 3, 'actionable': 4, 'overflow': 1, 'free': 0}" ]
  [ "$(field '[(i["ref"], i["over_cap"]) for i in d["wave_check"]["issues"]]')" = "[('deanjstone/argus#4', True)]" ]
  [ "$(field 'd["wave_check"]["topup"]')" = "[]" ]
}

@test "a new W1 filing under the cap is not over_cap, and the filings that fill it are taken in created order" {
  echo "2026-11-09T01:00:00Z" > "$STATE/wave-check.since"
  cap_directives 3
  cap_rows <<'EOF'
W1 1 2026-10-01T00:00:00Z
W1 5 2026-11-09T03:00:00Z
W1 4 2026-11-09T02:00:00Z
W1 6 2026-11-09T02:30:00Z
EOF
  run_cap
  [ "$(field '[(i["ref"].split("#")[1], i["over_cap"]) for i in d["wave_check"]["issues"]]')" = "[('4', False), ('6', False), ('5', True)]" ]
  [ "$(field 'd["wave_check"]["cap"]["overflow"]')" = 1 ]
}

@test "a bug, a steer:next issue or an incident stays in W1 at the cap and still counts toward it" {
  echo "2026-11-09T01:00:00Z" > "$STATE/wave-check.since"
  cap_directives 2
  cap_rows <<'EOF'
W1 1 2026-10-01T00:00:00Z
W1 2 2026-10-02T00:00:00Z
W1 3 2026-11-09T02:00:00Z {"type":"bug","labels":["wave:w1","type:bug"]}
W1 4 2026-11-09T02:01:00Z {"is_bug":true}
W1 5 2026-11-09T02:02:00Z {"labels":["wave:w1","steer:next"]}
W1 6 2026-11-09T02:03:00Z {"labels":["wave:w1","incident"]}
W1 7 2026-11-09T02:04:00Z
EOF
  run_cap
  [ "$(field '[(i["ref"].split("#")[1], i["over_cap"]) for i in d["wave_check"]["issues"]]')" = "[('3', False), ('4', False), ('5', False), ('6', False), ('7', True)]" ]
  [ "$(field 'd["wave_check"]["cap"]["actionable"]')" = 7 ]
  [ "$(field 'd["wave_check"]["cap"]["free"]')" = 0 ]
}

@test "blocked issues, map children, future Not before and non-W1 rows are not actionable and never over_cap" {
  echo "2026-11-09T01:00:00Z" > "$STATE/wave-check.since"
  cap_directives 2
  cap_rows <<'EOF'
W1 1 2026-10-01T00:00:00Z {"blocked_by":[{"repo":"deanjstone/argus","number":99,"state":"OPEN"}]}
W1 2 2026-10-02T00:00:00Z {"parent_is_map":true}
W1 3 2026-10-03T00:00:00Z {"not_before":"2026-12-01T00:00:00Z"}
W2 4 2026-10-04T00:00:00Z
Held 5 2026-10-05T00:00:00Z {"labels":["wave:held"]}
W1 6 2026-10-06T00:00:00Z {"blocked_by":[{"repo":"deanjstone/argus","number":98,"state":"CLOSED"}]}
W1 7 2026-11-09T02:00:00Z {"blocked_by":[{"repo":"deanjstone/argus","number":99,"state":"OPEN"}]}
W1 8 2026-11-09T02:01:00Z {"parent_is_map":true}
W1 9 2026-11-09T02:02:00Z
EOF
  run_cap
  [ "$(field 'd["wave_check"]["cap"]')" = "{'limit': 2, 'actionable': 2, 'overflow': 0, 'free': 0}" ]
  [ "$(field '[(i["ref"].split("#")[1], i["over_cap"]) for i in d["wave_check"]["issues"]]')" = "[('7', False), ('8', False), ('9', False)]" ]
}

@test "a Not before date that has passed, or a malformed one, is read as the backlog reader reads it" {
  echo "2026-11-09T01:00:00Z" > "$STATE/wave-check.since"
  cap_directives 5
  cap_rows <<'EOF'
W1 1 2026-10-01T00:00:00Z {"not_before":"2026-11-01T00:00:00Z"}
W1 2 2026-10-02T00:00:00Z {"not_before":"soon"}
W1 3 2026-10-03T00:00:00Z {"not_before":"2026-11-09"}
W1 4 2026-10-04T00:00:00Z {"not_before":"2026-11-10"}
EOF
  run_cap
  [ "$(field 'd["wave_check"]["cap"]["actionable"]')" = 2 ]
}

@test "top-up proposes the oldest actionable W2 issues to fill W1, at most 5 a pass" {
  cap_directives 20
  cap_rows <<'EOF'
W1 1 2026-10-01T00:00:00Z
W2 20 2026-10-09T00:00:00Z
W2 21 2026-10-03T00:00:00Z
W2 22 2026-10-02T00:00:00Z {"blocked_by":[{"repo":"deanjstone/argus","number":99,"state":"OPEN"}]}
W2 23 2026-10-04T00:00:00Z {"parent_is_map":true}
W2 24 2026-10-05T00:00:00Z
W2 25 2026-10-06T00:00:00Z
W2 26 2026-10-07T00:00:00Z
W2 27 2026-10-08T00:00:00Z
W2 28 2026-10-10T00:00:00Z
W3 29 2026-09-01T00:00:00Z
EOF
  run_cap
  [ "$status" -eq 0 ]
  [ "$(field '[t["ref"].split("#")[1] for t in d["wave_check"]["topup"]]')" = "['21', '24', '25', '26', '27']" ]
  [ "$(field 'd["wave_check"]["cap"]["free"]')" = 19 ]
  [ "$(field 'd["reasons"]')" = "['wave_check']" ]
  [ "$(field 'd["needs_model"]')" = True ]
}

@test "top-up proposes no more than the room W1 has, counting what the over_cap filings leave" {
  echo "2026-11-09T01:00:00Z" > "$STATE/wave-check.since"
  cap_directives 4
  cap_rows <<'EOF'
W1 1 2026-10-01T00:00:00Z
W1 2 2026-10-02T00:00:00Z
W1 3 2026-10-03T00:00:00Z
W2 20 2026-10-04T00:00:00Z
W2 21 2026-10-05T00:00:00Z
W2 22 2026-10-06T00:00:00Z
EOF
  run_cap
  [ "$(field 'd["wave_check"]["cap"]["free"]')" = 1 ]
  [ "$(field '[t["ref"].split("#")[1] for t in d["wave_check"]["topup"]]')" = "['20']" ]
}

@test "no top-up while W1 is at the cap, and no wake for a quiet backlog" {
  cap_directives 2
  cap_rows <<'EOF'
W1 1 2026-10-01T00:00:00Z
W1 2 2026-10-02T00:00:00Z
W2 20 2026-10-04T00:00:00Z
EOF
  run_cap
  [ "$(field 'd["wave_check"]["topup"]')" = "[]" ]
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["reasons"]')" = "[]" ]
}

@test "an issue proposed for top-up is not proposed again, and is after 7 days; --no-state records nothing" {
  cap_directives 20
  cap_rows <<'EOF'
W2 20 2026-10-01T00:00:00Z
W2 21 2026-10-02T00:00:00Z
EOF
  run python3 "$SCRIPT" --state-dir "$STATE" --now "$NOW" --out "$STUB/order.json" --directives "$STUB/directives.json" --no-state
  [ "$(field 'len(d["wave_check"]["topup"])')" = 2 ]
  [ ! -e "$STATE/wave-topup.seen" ]
  run_cap
  [ "$(field 'len(d["wave_check"]["topup"])')" = 2 ]
  [ -e "$STATE/wave-topup.seen" ]
  run_cap
  [ "$(field 'd["wave_check"]["topup"]')" = "[]" ]
  [ "$(field 'd["needs_model"]')" = False ]
  NOW="2026-11-17T04:00:00Z" run_cap
  [ "$(field 'len(d["wave_check"]["topup"])')" = 2 ]
}

@test "a thread that does not hold direction records no top-up proposals" {
  cap_directives 20
  cap_rows <<'EOF'
W2 20 2026-10-01T00:00:00Z
EOF
  echo '{"answer":{"reason":"primary_alive"}}' > "$STATE/direction.json"
  run_cap
  [ "$(field 'len(d["wave_check"]["topup"])')" = 1 ]
  [ ! -e "$STATE/wave-topup.seen" ]
}

@test "a map whose sub-issues are all closed is a close candidate" {
  echo "[$(row deanjstone/example_conf 50 2026-10-01T00:00:00Z W1 '["wayfinder:map","wave:w1"]' done-map),\
$(row deanjstone/example_conf 51 2026-10-01T00:00:00Z W1 '["wayfinder:map"]' open-map),\
$(row deanjstone/example_conf 52 2026-10-01T00:00:00Z W1 '["wayfinder:map"]' empty-map),\
$(row deanjstone/example_conf 53 2026-10-01T00:00:00Z W1 '["mode:afk"]' not-a-map)]" > "$STUB/rows.json"
  echo '{"sub_issues_summary":{"total":3,"completed":3,"percent_completed":100}}' > "$STUB/summaryrepos_deanjstone_example_conf_issues_50.json"
  echo '{"sub_issues_summary":{"total":3,"completed":2,"percent_completed":66}}' > "$STUB/summaryrepos_deanjstone_example_conf_issues_51.json"
  echo '{"sub_issues_summary":{"total":0,"completed":0,"percent_completed":0}}' > "$STUB/summaryrepos_deanjstone_example_conf_issues_52.json"
  echo "2026-11-09T03:00:00Z" > "$STATE/wave-check.since"
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field '[c["ref"] for c in d["map_close"]["candidates"]]')" = "['deanjstone/example_conf#50']" ]
  [ "$(field 'd["map_close"]["candidates"][0]["children"]')" = 3 ]
  [ "$(field 'd["reasons"]')" = "['map_close']" ]
  [ "$(field 'd["needs_model"]')" = True ]
  ! grep -q '#53' "$STUB/gh.log"
}

# map_fixture N BODY SUMMARY-TOTAL SUMMARY-COMPLETED: a deanjstone/argus wayfinder:map row and the
# issue JSON gh returns for it (example_conf#1460).
map_fixture() {
  echo "[$(row deanjstone/argus "$1" 2026-10-01T00:00:00Z W1 '["wayfinder:map"]' a-map)]" > "$STUB/rows.json"
  python3 - "$STUB" "$1" "$2" "$3" "$4" <<'PY'
import json, sys
stub, number, body, total, completed = sys.argv[1:6]
json.dump({"body": body, "sub_issues_summary": {"total": int(total), "completed": int(completed)}},
          open("%s/summaryrepos_deanjstone_argus_issues_%s.json" % (stub, number), "w"))
PY
}

# issue_fixture REPO N STATE: the issue JSON gh returns for a referenced issue.
issue_fixture() {
  python3 - "$STUB" "$1" "$2" "$3" <<'PY'
import json, sys
stub, repo, number, state = sys.argv[1:5]
json.dump({"number": int(number), "state": state, "repository_url": "https://api.github.com/repos/" + repo},
          open("%s/summaryrepos_%s_issues_%s.json" % (stub, repo.replace("/", "_"), number), "w"))
PY
}

@test "a map whose body names an open issue that is not one of its sub-issues is held back (example_conf#1460)" {
  map_fixture 3 "Part of this map: #4 and the closed #5." 12 12
  issue_fixture deanjstone/argus 4 open
  issue_fixture deanjstone/argus 5 closed
  echo '[]' > "$STUB/summaryrepos_deanjstone_argus_issues_3_sub_issues.json"
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["map_close"]["candidates"]')" = "[]" ]
  [ "$(field '[h["ref"] for h in d["map_close"]["held"]]')" = "['deanjstone/argus#3']" ]
  [ "$(field 'd["map_close"]["held"][0]["open"]')" = "['deanjstone/argus#4']" ]
  [ "$(field 'd["needs_model"]')" = False ]
}

@test "a map whose open named issue is one of its sub-issues stays a close candidate" {
  map_fixture 3 "Children: #4, https://github.com/deanjstone/argus/issues/4." 1 1
  issue_fixture deanjstone/argus 4 closed
  echo '[[{"number":4,"repository_url":"https://api.github.com/repos/deanjstone/argus"}]]' > "$STUB/summaryrepos_deanjstone_argus_issues_3_sub_issues.json"
  run_prep
  [ "$(field '[c["ref"] for c in d["map_close"]["candidates"]]')" = "['deanjstone/argus#3']" ]
  [ "$(field 'd["map_close"]["held"]')" = "[]" ]
}

@test "an open named issue that is a sub-issue does not hold the map (same-repo and owner/repo forms)" {
  map_fixture 3 "Open child #4 and deanjstone/argus#4 and https://github.com/deanjstone/argus/issues/4." 1 1
  issue_fixture deanjstone/argus 4 open
  echo '[[{"number":4,"repository_url":"https://api.github.com/repos/deanjstone/argus"}]]' > "$STUB/summaryrepos_deanjstone_argus_issues_3_sub_issues.json"
  run_prep
  [ "$(field '[c["ref"] for c in d["map_close"]["candidates"]]')" = "['deanjstone/argus#3']" ]
}

@test "an open issue in another repo named by owner/repo#N or a URL holds the map" {
  map_fixture 3 "Blocked by deanjstone/homelab#7 and see https://github.com/deanjstone/frontend/issues/9." 2 2
  issue_fixture deanjstone/homelab 7 closed
  issue_fixture deanjstone/frontend 9 open
  echo '[]' > "$STUB/summaryrepos_deanjstone_argus_issues_3_sub_issues.json"
  run_prep
  [ "$(field 'd["map_close"]["candidates"]')" = "[]" ]
  [ "$(field 'd["map_close"]["held"][0]["open"]')" = "['deanjstone/frontend#9']" ]
}

@test "a body reference that does not exist (404) is ignored and a pull request is not an open issue" {
  map_fixture 3 "Stale #526, PR #80 and the map itself #3." 1 1
  echo 'gh: Not Found (HTTP 404)' > "$STUB/summaryrepos_deanjstone_argus_issues_526.fail"
  python3 - "$STUB" <<'PY'
import json, sys
json.dump({"number": 80, "state": "open", "pull_request": {"url": "u"}, "repository_url": "https://api.github.com/repos/deanjstone/argus"},
          open(sys.argv[1] + "/summaryrepos_deanjstone_argus_issues_80.json", "w"))
PY
  run_prep
  [ "$(field '[c["ref"] for c in d["map_close"]["candidates"]]')" = "['deanjstone/argus#3']" ]
  [ "$(grep -c 'repos/deanjstone/argus/issues/3$' "$STUB/gh.log")" = 1 ]
}

@test "a body reference gh cannot read for another reason holds the map and names the error" {
  map_fixture 3 "Open work: #4." 1 1
  echo 'gh: HTTP 502' > "$STUB/summaryrepos_deanjstone_argus_issues_4.fail"
  run_prep
  [ "$(field 'd["map_close"]["candidates"]')" = "[]" ]
  [ "$(field 'd["map_close"]["held"][0]["ref"]')" = "deanjstone/argus#3" ]
  [ "$(field 'any("deanjstone/argus#3" in e and "#4" in e for e in d["errors"])')" = True ]
}

@test "a map close pass is capped at 5 candidates" {
  python3 - "$STUB" <<'PY'
import json, sys
stub = sys.argv[1]
rows = []
for n in range(7):
    rows.append({"repo": "deanjstone/argus", "number": 100 + n, "title": "m", "url": "u", "created_at": "2026-10-01T00:00:00Z",
                 "wave": "W1", "labels": ["wayfinder:map"]})
    json.dump({"sub_issues_summary": {"total": 1, "completed": 1}}, open("%s/summaryrepos_deanjstone_argus_issues_%d.json" % (stub, 100 + n), "w"))
json.dump(rows, open(stub + "/rows.json", "w"))
PY
  run_prep
  [ "$(field 'len(d["map_close"]["candidates"])')" = 5 ]
  [ "$(field 'd["map_close"]["truncated"]')" = 2 ]
}

@test "map_close reads a map's sub-issue counts and body from the backlog rows, with no per-map issue read (config#2587)" {
  python3 - "$STUB/rows.json" <<'PY'
import json, sys
rows = [{"repo": "deanjstone/argus", "number": 50, "title": "m", "url": "u", "created_at": "2026-10-01T00:00:00Z",
         "wave": "W1", "labels": ["wayfinder:map"], "sub_issues_total": 3, "sub_issues_completed": 3,
         "body": "No issue refs here."}]
json.dump(rows, open(sys.argv[1], "w"))
PY
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field '[c["ref"] for c in d["map_close"]["candidates"]]')" = "['deanjstone/argus#50']" ]
  [ "$(field 'd["map_close"]["candidates"][0]["children"]')" = 3 ]
  ! grep -q 'repos/deanjstone/argus/issues/50' "$STUB/gh.log"
}

@test "map_close caches its result on unchanged map inputs, so a second read returns the same part without reading the map again (config#2587)" {
  map_fixture 50 "No issue refs." 3 3
  echo "2026-11-09T01:00:00Z" > "$STATE/wave-check.since"
  run_prep
  [ "$status" -eq 0 ]
  first="$(field 'd["map_close"]')"
  [ "$(field '[c["ref"] for c in d["map_close"]["candidates"]]')" = "['deanjstone/argus#50']" ]
  [ "$(grep -c 'repos/deanjstone/argus/issues/50' "$STUB/gh.log")" = 1 ]
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["map_close"]')" = "$first" ]
  [ "$(grep -c 'repos/deanjstone/argus/issues/50' "$STUB/gh.log")" = 1 ]
}

@test "the work order carries no T3 update step and never runs the updater (example_conf#1286)" {
  echo 'would run: /home/x/t3 update 0.1.9 --channel nightly --yes' > "$STUB/t3-update.out"
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field '"t3_update" in d')" = False ]
  [ "$(field 'd["needs_model"]')" = False ]
  [ ! -e "$STUB/t3-update.log" ]
}

@test "a failed step reports its error, keeps the other steps and does not fail the run" {
  touch "$STUB/rows_fail"
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field '"error" in d["wave_check"]')" = True ]
  [ "$(field '"error" in d["map_close"]')" = True ]
  [ "$(field 'len(d["errors"])')" = 1 ]
  [ "$(field 'd["needs_model"]')" = False ]
}

@test "a failed map summary read names the map and leaves the other maps judged" {
  echo "[$(row deanjstone/argus 60 2026-10-01T00:00:00Z W1 '["wayfinder:map"]' map-a)]" > "$STUB/rows.json"
  touch "$STUB/gh_fail"
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["map_close"]["candidates"]')" = "[]" ]
  [ "$(field 'any("deanjstone/argus#60" in e for e in d["errors"])')" = True ]
}

@test "the work order is mode 600 and the run reads no state it does not own" {
  run_prep
  [ "$(stat -c %a "$STUB/order.json")" = 600 ]
  [ ! -e "$STATE/wave-check.since" ]
}

@test "a work order for a busy tick stays under 3k tokens" {
  python3 - "$STUB" <<'PY'
import json, sys
stub = sys.argv[1]
rows = [{"repo": "deanjstone/argus", "number": n, "title": "x" * 200, "url": "https://github.com/deanjstone/argus/issues/%d" % n,
         "created_at": "2026-11-09T02:00:00Z", "wave": "W1", "labels": ["wave:w1", "mode:afk", "wayfinder:task"]} for n in range(30)]
json.dump(rows, open(stub + "/rows.json", "w"))
PY
  echo "2026-11-09T01:00:00Z" > "$STATE/wave-check.since"
  run_prep
  # about 4 bytes a token: 12000 bytes
  [ "$(stat -c %s "$STUB/order.json")" -lt 12000 ]
}

@test "a bad flag is a usage error" {
  run python3 "$SCRIPT" --bogus
  [ "$status" -eq 2 ]
}

# ── trunk health (example_conf#1275, reworked by example_conf#1778) ──────────
# tick-prep runs scripts/trunk-health.sh for every active repo (the owner's and each org's
# non-archived, non-fork repos pushed within 14 days, one `gh repo list` each) when it is handed
# --directives FILE (the saved directives_read result), and puts a verdict per repo in the work
# order. Every repo is branch + PR (example_conf#1763), so every window is the last 14 days and the
# record's `trunk_repos` and `pr_flow_repos` are not read. NOW is 2026-11-09T04:00:00Z, so 14 days
# ago is 2026-10-26T04:00:00Z.

# active REPO...: the directives record (no repo lists) and the repos `gh repo list` answers,
# each pushed on 2026-11-08.
active() {
  python3 - "$STUB" "$@" <<'PYEOF'
import json, sys
stub, repos = sys.argv[1], sys.argv[2:]
entry = {"version": 5, "set_at": "2026-11-07T00:00:00Z", "set_by": None, "source": "owner", "reason": "fixture",
         "record": {"max_slots": 2}}
json.dump({"directives": entry}, open(stub + "/directives.json", "w"))
json.dump([{"nameWithOwner": r, "pushedAt": "2026-11-08T00:00:00Z"} for r in repos], open(stub + "/repolist.json", "w"))
PYEOF
}

run_trunk() {
  run python3 "$SCRIPT" --state-dir "$STATE" --now "$NOW" --out "$STUB/order.json" --directives "$STUB/directives.json"
}

health_line() { grep -E "^$1 " "$STUB/health.log"; }

@test "with no --directives the work order has no trunk_health entry and nothing is run" {
  run_prep
  [ "$(field '"trunk_health" in d')" = False ]
  [ ! -e "$STUB/health.log" ]
}

@test "no active repo is an empty trunk_health and runs nothing" {
  active
  run_trunk
  [ "$status" -eq 0 ]
  [ "$(field 'd["trunk_health"]')" = "[]" ]
  [ ! -e "$STUB/health.log" ]
}

@test "trunk health: an ok repo is checked from 14 days ago" {
  active deanjstone/frontend
  run_trunk
  [ "$status" -eq 0 ]
  [ "$(health_line deanjstone/frontend)" = "deanjstone/frontend 2026-10-26T04:00:00Z" ]
  [ "$(field 'd["trunk_health"]')" = "[{'repo': 'deanjstone/frontend', 'verdict': 'ok', 'since': '2026-10-26T04:00:00Z', 'line': 'HEALTH: ok'}]" ]
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["errors"]')" = "[]" ]
}

@test "trunk health: HEALTH fail wakes the model, names the criterion and carries the report" {
  active deanjstone/argus deanjstone/budget
  printf 'Trunk health: deanjstone/argus\nforce-pushes to main: 1\nHEALTH: fail force-push\n' > "$STUB/health-deanjstone_argus.out"
  echo 1 > "$STUB/health-deanjstone_argus.code"
  run_trunk
  [ "$status" -eq 0 ]
  [ "$(field '[(e["repo"], e["verdict"]) for e in d["trunk_health"]]')" = "[('deanjstone/argus', 'fail'), ('deanjstone/budget', 'ok')]" ]
  [ "$(field 'd["trunk_health"][0]["criterion"]')" = "force-push" ]
  [ "$(field 'd["trunk_health"][0]["line"]')" = "HEALTH: fail force-push" ]
  [ "$(field 'd["trunk_health"][0]["report"].splitlines()[0]')" = "Trunk health: deanjstone/argus" ]
  [ "$(field '"report" in d["trunk_health"][1]')" = False ]
  [ "$(field 'd["needs_model"]')" = True ]
  [ "$(field 'd["reasons"]')" = "['trunk_health']" ]
}

@test "trunk health: exit 2 is no verdict, goes to errors and wakes nothing" {
  active deanjstone/budget
  echo 2 > "$STUB/health-deanjstone_budget.code"
  : > "$STUB/health-deanjstone_budget.out"
  echo "trunk-health: gh api repos/x failed: HTTP 502" > "$STUB/health-deanjstone_budget.err"
  run_trunk
  [ "$status" -eq 0 ]
  [ "$(field 'd["trunk_health"][0]["verdict"]')" = none ]
  [ "$(field 'd["trunk_health"][0]["line"]')" = "trunk-health: gh api repos/x failed: HTTP 502" ]
  [ "$(field 'any("deanjstone/budget" in e and "HTTP 502" in e for e in d["errors"])')" = True ]
  [ "$(field 'd["needs_model"]')" = False ]
}

@test "trunk health: output without a HEALTH line is no verdict even at exit 0" {
  active deanjstone/budget
  echo "something else" > "$STUB/health-deanjstone_budget.out"
  run_trunk
  [ "$(field 'd["trunk_health"][0]["verdict"]')" = none ]
  [ "$(field 'len(d["errors"])')" = 1 ]
}

@test "trunk health: an unreadable directives file is one error and the other steps still run" {
  echo 'not json' > "$STUB/directives.json"
  run_trunk
  [ "$status" -eq 0 ]
  [ "$(field '"error" in d["trunk_health"]')" = True ]
  [ "$(field 'len(d["errors"])')" = 1 ]
}

# ── one pause issue per pause (example_conf#1722) ────────────────────────────
# A fail entry looks for the open needs:owner pause issue of that repo and criterion in
# example_conf, so a tick on either host comments there instead of filing a second one. The
# per-host trunk-health.seen file cannot tell: each host starts with none.

# pause_issues JSON: the open needs:owner issues of example_conf that `gh issue list` answers.
# An issue with no author in the fixture is the owner's.
pause_issues() { jq -c 'map({author: {login: "deanjstone"}} + .)' <<<"$1" > "$STUB/pause-issues.json"; }

fail_budget() {
  active deanjstone/budget
  printf 'Trunk health: deanjstone/budget\ndeploy-run failures: 1\nHEALTH: fail broken-deploy\n' > "$STUB/health-deanjstone_budget.out"
  echo 1 > "$STUB/health-deanjstone_budget.code"
}

@test "pause issue: an open issue for the repo and criterion is named and the fail is no longer new" {
  fail_budget
  pause_issues '[{"number":1715,"url":"https://github.com/acme-org/example_conf/issues/1715","title":"needs:owner: trunk-health paused budget","body":"Repo acme-org/budget failed the broken deploy check."}]'
  run_trunk
  [ "$status" -eq 0 ]
  [ "$(field 'd["trunk_health"][0]["pause_issue"]["number"]')" = 1715 ]
  [ "$(field 'd["trunk_health"][0]["pause_issue"]["url"]')" = "https://github.com/acme-org/example_conf/issues/1715" ]
  [ "$(field 'd["trunk_health"][0]["new"]')" = False ]
  [ "$(field 'd["needs_model"]')" = False ]
  grep -q -- '-R acme-org/example_conf' "$STUB/issue-list.log"
  grep -q -- '--label needs:owner' "$STUB/issue-list.log"
}

@test "pause issue: an issue opened by an untrusted author does not count as the pause" {
  fail_budget
  pause_issues '[{"number":1715,"author":{"login":"mallory"},"url":"https://github.com/acme-org/example_conf/issues/1715","title":"needs:owner: trunk-health paused budget","body":"Repo acme-org/budget failed the broken deploy check."}]'
  run_trunk
  [ "$status" -eq 0 ]
  [ "$(field 'd["trunk_health"][0].get("pause_issue")')" = None ]
}

@test "pause issue: the lowest-numbered of several duplicates is the one named" {
  fail_budget
  pause_issues '[{"number":1718,"url":"u18","title":"Trunk health pause: budget broken deploy","body":"trunk-health deanjstone/budget"},{"number":1715,"url":"u15","title":"budget paused","body":"trunk-health: deanjstone/budget broken-deploy"}]'
  run_trunk
  [ "$(field 'd["trunk_health"][0]["pause_issue"]["number"]')" = 1715 ]
}

@test "pause issue: the marker line matches whatever the title says" {
  fail_budget
  pause_issues '[{"number":1730,"url":"u","title":"anything at all","body":"x\ntrunk-health-pause: deanjstone/budget broken-deploy\ny"}]'
  run_trunk
  [ "$(field 'd["trunk_health"][0]["pause_issue"]["number"]')" = 1730 ]
}

@test "pause issue: an issue for another repo, another criterion or no trunk-health mention does not match" {
  fail_budget
  pause_issues '[{"number":1,"url":"u","title":"t","body":"trunk-health deanjstone/bapp_7 broken-deploy"},{"number":2,"url":"u","title":"t","body":"trunk-health deanjstone/budget force-push"},{"number":3,"url":"u","title":"t","body":"deanjstone/budget broken-deploy"},{"number":4,"url":"u","title":"t","body":"trunk-health deanjstone/budget-extra broken-deploy"}]'
  run_trunk
  [ "$(field '"pause_issue" in d["trunk_health"][0]')" = False ]
  [ "$(field 'd["trunk_health"][0]["new"]')" = True ]
  [ "$(field 'd["reasons"]')" = "['trunk_health']" ]
}

@test "pause issue: no open issue leaves the fail new and waking" {
  fail_budget
  run_trunk
  [ "$(field '"pause_issue" in d["trunk_health"][0]')" = False ]
  [ "$(field 'd["trunk_health"][0]["new"]')" = True ]
  [ "$(field 'd["needs_model"]')" = True ]
}

@test "pause issue: a lookup that fails is one error and the fail still wakes" {
  fail_budget
  touch "$STUB/pause-issues.fail"
  run_trunk
  [ "$status" -eq 0 ]
  [ "$(field 'd["trunk_health"][0]["new"]')" = True ]
  [ "$(field 'any("pause issue" in e for e in d["errors"])')" = True ]
  [ "$(field 'd["needs_model"]')" = True ]
}

@test "pause issue: an ok repo makes no issue lookup" {
  active deanjstone/budget
  run_trunk
  [ ! -e "$STUB/issue-list.log" ] || ! grep -q -- '--label needs:owner' "$STUB/issue-list.log"
}

# ── every repo is checked (example_conf#1185, example_conf#1763, example_conf#1778) ──────
# Every repo is branch + PR, so the set is every active repo of the owner's and the orgs': the repo
# lists of the directives record (`trunk_repos`, `pr_flow_repos`) are not read, and every window is
# the last 14 days.

# plain_record SET_AT PR_FLOW_REPOS_JSON: a record, with a pr_flow_repos list unless it is null.
plain_record() {
  python3 - "$STUB" "$1" "$2" <<'PYEOF'
import json, sys
stub, set_at, flow = sys.argv[1], sys.argv[2], json.loads(sys.argv[3])
record = {"max_slots": 2}
if flow is not None:
    record["pr_flow_repos"] = flow
entry = {"version": 9, "set_at": set_at, "set_by": None, "source": "owner", "reason": "fixture", "record": record}
json.dump({"directives": entry}, open(stub + "/directives.json", "w"))
PYEOF
}

# repolist NAME@PUSHED_AT...: what `gh repo list` answers
repolist() {
  python3 - "$STUB" "$@" <<'PYEOF'
import json, sys
stub, specs = sys.argv[1], sys.argv[2:]
json.dump([{"nameWithOwner": n, "pushedAt": t} for n, _, t in (x.partition("@") for x in specs)], open(stub + "/repolist.json", "w"))
PYEOF
}

@test "every repo is checked from 14 days ago, and pr_flow_repos exempts none (example_conf#1778)" {
  plain_record 2026-11-12T00:00:00Z '["deanjstone/budget","deanjstone/example_app_1"]'
  repolist "deanjstone/argus@2026-11-08T00:00:00Z" "deanjstone/budget@2026-11-08T00:00:00Z" \
    "deanjstone/example_app_1@2026-11-08T00:00:00Z" "deanjstone/bapp_7@2026-11-01T00:00:00Z"
  run_trunk
  [ "$status" -eq 0 ]
  [ "$(field '[e["repo"] for e in d["trunk_health"]]')" = "['deanjstone/argus', 'deanjstone/bapp_7', 'deanjstone/budget', 'deanjstone/example_app_1']" ]
  [ "$(field '{e["since"] for e in d["trunk_health"]}')" = "{'2026-10-26T04:00:00Z'}" ]
  [ "$(health_line deanjstone/budget)" = "deanjstone/budget 2026-10-26T04:00:00Z" ]
  grep -q '^repo list deanjstone --no-archived --source ' "$STUB/gh.log"
}

@test "a record that still lists trunk_repos is not read: the listed repo and its join time change nothing (example_conf#1423)" {
  python3 - "$STUB" <<'PYEOF'
import json, sys
entry = {"version": 9, "set_at": "2026-11-12T00:00:00Z", "set_by": None, "source": "owner", "reason": "fixture",
         "record": {"max_slots": 2, "trunk_repos": ["deanjstone/gone"]}}
json.dump({"directives": entry}, open(sys.argv[1] + "/directives.json", "w"))
PYEOF
  repolist "deanjstone/argus@2026-11-08T00:00:00Z"
  run_trunk
  [ "$status" -eq 0 ]
  [ "$(field '[e["repo"] for e in d["trunk_health"]]')" = "['deanjstone/argus']" ]
  [ "$(field 'd["trunk_health"][0]["since"]')" = "2026-10-26T04:00:00Z" ]
  [ ! -e "$STATE/trunk-joins.json" ]
}

@test "trunk everywhere: the acme-org org's active repos are checked too (example_conf#1464)" {
  plain_record 2026-11-12T00:00:00Z '["deanjstone/budget"]'
  repolist "deanjstone/argus@2026-11-08T00:00:00Z" "deanjstone/budget@2026-11-08T00:00:00Z"
  python3 - "$STUB" <<'PYEOF'
import json, sys
json.dump([{"nameWithOwner": "acme-org/example_app_6", "pushedAt": "2026-11-08T00:00:00Z"},
           {"nameWithOwner": "acme-org/stale", "pushedAt": "2026-10-01T00:00:00Z"}],
          open(sys.argv[1] + "/repolist-acme-org.json", "w"))
PYEOF
  run_trunk
  [ "$status" -eq 0 ]
  [ "$(field '[e["repo"] for e in d["trunk_health"]]')" = "['acme-org/example_app_6', 'deanjstone/argus', 'deanjstone/budget']" ]
  grep -q '^repo list deanjstone --no-archived --source ' "$STUB/gh.log"
  grep -q '^repo list acme-org --no-archived --source ' "$STUB/gh.log"
}

@test "trunk everywhere: TICK_PREP_ORGS replaces the org list, and an empty value means none" {
  plain_record 2026-11-12T00:00:00Z 'null'
  repolist "deanjstone/argus@2026-11-08T00:00:00Z"
  echo '[{"nameWithOwner": "other-org/thing", "pushedAt": "2026-11-08T00:00:00Z"}]' > "$STUB/repolist-other-org.json"
  echo '[{"nameWithOwner": "acme-org/example_app_6", "pushedAt": "2026-11-08T00:00:00Z"}]' > "$STUB/repolist-acme-org.json"
  TICK_PREP_ORGS="other-org" run_trunk
  [ "$(field '[e["repo"] for e in d["trunk_health"]]')" = "['deanjstone/argus', 'other-org/thing']" ]
  TICK_PREP_ORGS="" run_trunk
  [ "$(field '[e["repo"] for e in d["trunk_health"]]')" = "['deanjstone/argus']" ]
}

@test "trunk everywhere: an org whose repo list cannot be read is one error and runs no check" {
  plain_record 2026-11-12T00:00:00Z 'null'
  repolist "deanjstone/argus@2026-11-08T00:00:00Z"
  : > "$STUB/repolist.fail"
  run_trunk
  [ "$status" -eq 0 ]
  [ "$(field 'len(d["errors"])')" = 1 ]
  [ ! -e "$STUB/health.log" ]
}

@test "trunk everywhere: a repo not pushed in 14 days is not checked, and no join cache is written" {
  plain_record 2026-11-12T00:00:00Z 'null'
  repolist "deanjstone/argus@2026-11-08T00:00:00Z" "deanjstone/old@2026-10-01T00:00:00Z"
  run_trunk
  [ "$(field '[e["repo"] for e in d["trunk_health"]]')" = "['deanjstone/argus']" ]
  [ ! -e "$STATE/trunk-joins.json" ]
}

@test "trunk everywhere: a failing repo still wakes the model" {
  plain_record 2026-11-12T00:00:00Z '[]'
  repolist "deanjstone/argus@2026-11-08T00:00:00Z"
  echo "HEALTH: fail reds" > "$STUB/health-deanjstone_argus.out"
  echo 1 > "$STUB/health-deanjstone_argus.code"
  run_trunk
  [ "$(field 'd["needs_model"]')" = True ]
  [ "$(field 'd["trunk_health"][0]["verdict"]')" = fail ]
}

@test "trunk everywhere: a repo list that cannot be read is one error and runs no check" {
  plain_record 2026-11-12T00:00:00Z '[]'
  touch "$STUB/repolist.fail"
  run_trunk
  [ "$status" -eq 0 ]
  [ "$(field 'd["trunk_health"]["error"]')" = "trunk_health: gh exited 1: HTTP 502" ]
  [ ! -e "$STUB/health.log" ]
}

@test "trunk health: at most 4 checks run at once" {
  active r/a r/b r/c r/d r/e r/f r/g r/h
  echo 0.4 > "$STUB/health.sleep"
  run_trunk
  [ "$(wc -l < "$STUB/health.log")" -eq 8 ]
  peak=$(python3 - "$STUB/health.span" <<'PYEOF'
import sys
events = []
for line in open(sys.argv[1]):
    kind, _, stamp = line.split()
    events.append((float(stamp), 1 if kind == "start" else -1))
level = peak = 0
for _, delta in sorted(events):
    level += delta
    peak = max(peak, level)
print(peak)
PYEOF
)
  [ "$peak" -le 4 ]
  [ "$peak" -ge 2 ]
}

@test "trunk health: a fail already seen with the same line does not wake the model again" {
  active deanjstone/budget
  printf 'HEALTH: fail force-push\n' > "$STUB/health-deanjstone_budget.out"
  echo 1 > "$STUB/health-deanjstone_budget.code"
  echo '{"deanjstone/budget": "HEALTH: fail force-push"}' > "$STATE/trunk-health.seen"
  run_trunk
  [ "$(field 'd["trunk_health"][0]["verdict"]')" = fail ]
  [ "$(field 'd["trunk_health"][0]["new"]')" = False ]
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["reasons"]')" = "[]" ]
}

@test "trunk health: a fail with a different criterion than the one seen is new" {
  active deanjstone/budget
  printf 'HEALTH: fail broken-deploy\n' > "$STUB/health-deanjstone_budget.out"
  echo 1 > "$STUB/health-deanjstone_budget.code"
  echo '{"deanjstone/budget": "HEALTH: fail force-push"}' > "$STATE/trunk-health.seen"
  run_trunk
  [ "$(field 'd["trunk_health"][0]["new"]')" = True ]
  [ "$(field 'd["reasons"]')" = "['trunk_health']" ]
}

@test "trunk health: HEALTH soft (exit 3) is its own verdict, with the criterion and report, and wakes the model once" {
  active deanjstone/argus deanjstone/budget
  printf 'Trunk health: deanjstone/argus\nmerges since the 3rd red (reverts left out): 0\nHEALTH: soft 3-reds-in-one-day 2026-11-08\n' > "$STUB/health-deanjstone_argus.out"
  echo 3 > "$STUB/health-deanjstone_argus.code"
  run_trunk
  [ "$status" -eq 0 ]
  [ "$(field '[(e["repo"], e["verdict"]) for e in d["trunk_health"]]')" = "[('deanjstone/argus', 'soft'), ('deanjstone/budget', 'ok')]" ]
  [ "$(field 'd["trunk_health"][0]["criterion"]')" = "3-reds-in-one-day 2026-11-08" ]
  [ "$(field 'd["trunk_health"][0]["line"]')" = "HEALTH: soft 3-reds-in-one-day 2026-11-08" ]
  [ "$(field 'd["trunk_health"][0]["new"]')" = True ]
  [ "$(field 'd["trunk_health"][0]["report"].splitlines()[1]')" = "merges since the 3rd red (reverts left out): 0" ]
  [ "$(field 'd["reasons"]')" = "['trunk_health']" ]
  [ "$(field '"errors" in d and d["errors"] == []')" = True ]
}

@test "trunk health: a soft pause already seen with the same line does not wake the model again" {
  active deanjstone/budget
  printf 'HEALTH: soft 3-reds-in-one-day 2026-11-08\n' > "$STUB/health-deanjstone_budget.out"
  echo 3 > "$STUB/health-deanjstone_budget.code"
  echo '{"deanjstone/budget": "HEALTH: soft 3-reds-in-one-day 2026-11-08"}' > "$STATE/trunk-health.seen"
  run_trunk
  [ "$(field 'd["trunk_health"][0]["verdict"]')" = soft ]
  [ "$(field 'd["trunk_health"][0]["new"]')" = False ]
  [ "$(field 'd["reasons"]')" = "[]" ]
}

@test "trunk health: the 4th red after a soft pause is a new fail" {
  active deanjstone/budget
  printf 'HEALTH: fail 4-reds-in-one-day 2026-11-08\n' > "$STUB/health-deanjstone_budget.out"
  echo 1 > "$STUB/health-deanjstone_budget.code"
  echo '{"deanjstone/budget": "HEALTH: soft 3-reds-in-one-day 2026-11-08"}' > "$STATE/trunk-health.seen"
  run_trunk
  [ "$(field 'd["trunk_health"][0]["verdict"]')" = fail ]
  [ "$(field 'd["trunk_health"][0]["criterion"]')" = "4-reds-in-one-day 2026-11-08" ]
  [ "$(field 'd["trunk_health"][0]["new"]')" = True ]
  [ "$(field 'd["reasons"]')" = "['trunk_health']" ]
}

@test "trunk health: a work order with 12 failing repos stays small" {
  active r/a r/b r/c r/d r/e r/f r/g r/h r/i r/j r/k r/l
  for r in a b c d e f g h i j k l; do
    python3 -c 'print("Trunk health: r/x\n" + "detail line\n" * 400 + "HEALTH: fail force-push")' > "$STUB/health-r_$r.out"
    echo 1 > "$STUB/health-r_$r.code"
  done
  run_trunk
  [ "$(stat -c %s "$STUB/order.json")" -lt 12000 ]
}

# ── flag watch (example_conf#1276) ────────────────────────────────────────────
# tick-prep reads the open promotion flags from the notice board's route (GET /promotion-flags with
# the device token; the tests point NOTICE_BOARD_URL at a file), compares them with the previous
# <state>/flags.last, asks gh whether `deploy` has reached each flag that is gone, and writes
# flags.last itself. The work order carries flags: {open, promoted, decision_queue_lines,
# decision_queue_keys}. A promotion wakes the model only through promoted_followup: a promoted flag
# whose issue has an owner step waiting, once per flag (wake.seen promoted_followup holds the keys
# already handed over; example_conf#1351). Approval alone wakes nothing.

SHA_A=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
SHA_B=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
SHA_C=cccccccccccccccccccccccccccccccccccccccc

# open_flags 'REPO SHA ISSUE NOTE' ...: the board's answer. ISSUE is `-` for none.
open_flags() {
  python3 - "$STUB/promotion-flags" "$@" <<'PYEOF'
import json, sys
flags = []
for number, spec in enumerate(sys.argv[2:], 1):
    repo, sha, issue, note = spec.split(" ", 3)
    flags.append({"id": number, "repo": repo, "sha": sha, "shortSha": sha[:7], "note": note,
                  "issue": None if issue == "-" else issue, "author": "agent@wsl2", "authorThread": "t",
                  "raisedAt": "2026-11-09T03:00:00.000Z", "card": "https://hub.example/promotions/" + repo})
json.dump({"flags": flags}, open(sys.argv[1], "w"))
PYEOF
}

# last_flags FLAGS-JSON PROMOTED-JSON: a previous flags.last.
last_flags() {
  printf '{"read_at": "2026-11-09T03:00:00Z", "flags": %s, "promoted": %s}\n' "$1" "${2:-[]}" > "$STATE/flags.last"
}

prev_flag() { printf '{"repo": "%s", "sha": "%s", "raised_at": "2026-11-09T02:00:00Z", "issue": null, "note": "n"}' "$1" "$2"; }

deploy_at() { printf '{"commit": {"sha": "%s"}}\n' "$3" > "$STUB/deploy-$(echo "$1" | tr / _).json"; }

compare_says() { printf '{"status": "%s"}\n' "$3" > "$STUB/compare-$(echo "$1" | tr / _)-$2.json"; }

lastfield() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(eval(sys.argv[2], {}, {"d": d}))' "$STATE/flags.last" "$1"; }

@test "flags: an open flag with no earlier record is a baseline: listed, recorded, nothing promoted, no wake" {
  open_flags "deanjstone/example_conf $SHA_A example_conf/1263 PR 1278"
  deploy_at deanjstone/example_conf x "$SHA_B"
  compare_says deanjstone/example_conf "$SHA_A" behind
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field '[(f["repo"], f["short_sha"], f["raised_at"], f["card"]) for f in d["flags"]["open"]]')" = "[('deanjstone/example_conf', 'aaaaaaa', '2026-11-09T03:00:00.000Z', 'https://hub.example/promotions/deanjstone/example_conf')]" ]
  [ "$(field 'd["flags"]["promoted"]')" = "[]" ]
  [ "$(field 'd["flags"]["decision_queue_lines"]')" = "[]" ]
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["errors"]')" = "[]" ]
  [ "$(lastfield '[(f["repo"], f["sha"], f["raised_at"], f["issue"], f["note"]) for f in d["flags"]]')" = "[('deanjstone/example_conf', '$SHA_A', '2026-11-09T03:00:00.000Z', 'example_conf/1263', 'PR 1278')]" ]
  [ "$(lastfield 'd["promoted"]')" = "[]" ]
  [ "$(lastfield 'd["read_at"]')" = "$NOW" ]
}

@test "flags: a missing flags.last is a baseline with no error" {
  run_prep
  [ "$(field 'd["flags"]["open"]')" = "[]" ]
  [ "$(field 'd["errors"]')" = "[]" ]
  [ "$(lastfield 'd["flags"]')" = "[]" ]
}

@test "flags: tick-prep runs the card-push helper once with the open flags for a new card (config#2584)" {
  last_flags "[]"
  open_flags "deanjstone/argus $SHA_A - new"
  deploy_at deanjstone/argus x "$SHA_B"
  compare_says deanjstone/argus "$SHA_A" behind
  cat > "$STUB/card-push-record" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" > "$STUB/card-push.args"
cat > "$STUB/card-push.stdin"
exit 0
EOF
  chmod +x "$STUB/card-push-record"
  export TICK_PREP_CARD_PUSH="$STUB/card-push-record"
  run_prep
  [ "$status" -eq 0 ]
  [ -f "$STUB/card-push.args" ]
  grep -qF -- "--state-dir $STATE" "$STUB/card-push.args"
  grep -qF -- "--now $NOW" "$STUB/card-push.args"
  [ "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print([(f["repo"], f["card_kind"]) for f in d])' "$STUB/card-push.stdin")" = "[('deanjstone/argus', 'new')]" ]
}

@test "flags: a non-holder host and a dry run run no card push (config#2584)" {
  last_flags "[]"
  open_flags "deanjstone/argus $SHA_A - new"
  deploy_at deanjstone/argus x "$SHA_B"
  compare_says deanjstone/argus "$SHA_A" behind
  printf '{"answer":{"reason":"primary_alive"}}\n' > "$STATE/direction.json"
  cat > "$STUB/card-push-record" <<'EOF'
#!/usr/bin/env bash
touch "$STUB/card-push.ran"
cat >/dev/null
exit 0
EOF
  chmod +x "$STUB/card-push-record"
  export TICK_PREP_CARD_PUSH="$STUB/card-push-record"
  run_prep
  [ "$status" -eq 0 ]
  [ ! -e "$STUB/card-push.ran" ]
  rm -f "$STATE/direction.json"
  run python3 "$SCRIPT" --state-dir "$STATE" --now "$NOW" --out "$STUB/order.json" --no-state
  [ "$status" -eq 0 ]
  [ ! -e "$STUB/card-push.ran" ]
}

@test "flags: an unreadable flags.last is a baseline, reported once, and is rewritten" {
  echo '{not json' > "$STATE/flags.last"
  open_flags "deanjstone/argus $SHA_A - x"
  deploy_at deanjstone/argus x "$SHA_B"
  compare_says deanjstone/argus "$SHA_A" behind
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'len(d["errors"])')" = 1 ]
  [ "$(field '"flags.last" in d["errors"][0]')" = True ]
  [ "$(field 'd["flags"]["promoted"]')" = "[]" ]
  [ "$(lastfield 'len(d["flags"])')" = 1 ]
}

@test "flags: a flag still open at the same SHA is checked against deploy and stays open while deploy is behind it" {
  last_flags "[$(prev_flag deanjstone/argus $SHA_A)]"
  open_flags "deanjstone/argus $SHA_A - n"
  deploy_at deanjstone/argus x "$SHA_B"
  compare_says deanjstone/argus "$SHA_A" behind
  run_prep
  [ "$(field 'd["flags"]["promoted"]')" = "[]" ]
  [ "$(field 'len(d["flags"]["open"])')" = 1 ]
  [ "$(field 'd["errors"]')" = "[]" ]
}

@test "flags: a flag gone whose repo's deploy is identical to its SHA is promoted, and never wakes the model" {
  last_flags "[$(prev_flag deanjstone/argus $SHA_A)]"
  deploy_at deanjstone/argus x "$SHA_A"
  compare_says deanjstone/argus "$SHA_A" identical
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field '[(p["repo"], p["short_sha"], p["seen_at"]) for p in d["flags"]["promoted"]]')" = "[('deanjstone/argus', 'aaaaaaa', '$NOW')]" ]
  [ "$(field 'd["flags"]["open"]')" = "[]" ]
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["reasons"]')" = "[]" ]
  [ "$(lastfield 'd["flags"]')" = "[]" ]
  [ "$(lastfield '[(p["repo"], p["sha"], p["seen_at"]) for p in d["promoted"]]')" = "[('deanjstone/argus', '$SHA_A', '$NOW')]" ]
  grep -qx "api repos/deanjstone/argus/branches/deploy" "$STUB/gh.log"
  grep -qx "api repos/deanjstone/argus/compare/$SHA_A...$SHA_A" "$STUB/gh.log"
}

@test "flags: a flag replaced by a newer one is promoted at the SHA deploy reached when deploy is ahead of the old SHA" {
  last_flags "[$(prev_flag deanjstone/argus $SHA_A)]"
  open_flags "deanjstone/argus $SHA_C - newer"
  deploy_at deanjstone/argus x "$SHA_B"
  compare_says deanjstone/argus "$SHA_A" ahead
  run_prep
  [ "$(field '[p["short_sha"] for p in d["flags"]["promoted"]]')" = "['bbbbbbb']" ]
  [ "$(field '[f["short_sha"] for f in d["flags"]["open"]]')" = "['ccccccc']" ]
  [ "$(lastfield '[f["sha"] for f in d["flags"]]')" = "['$SHA_C']" ]
}

@test "flags: a flag replaced and approved between two polls records the approved SHA, not the replaced one (example_conf#1441)" {
  last_flags "[$(prev_flag deanjstone/argus $SHA_A)]"
  open_flags
  deploy_at deanjstone/argus x "$SHA_B"
  compare_says deanjstone/argus "$SHA_A" ahead
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field '[(p["repo"], p["short_sha"]) for p in d["flags"]["promoted"]]')" = "[('deanjstone/argus', 'bbbbbbb')]" ]
  [ "$(lastfield '[(p["repo"], p["sha"]) for p in d["promoted"]]')" = "[('deanjstone/argus', '$SHA_B')]" ]
  [ "$(lastfield 'd["flags"]')" = "[]" ]
}

@test "flags: a flag gone while deploy is behind its SHA was withdrawn: dropped, not promoted" {
  last_flags "[$(prev_flag deanjstone/argus $SHA_A)]"
  deploy_at deanjstone/argus x "$SHA_B"
  compare_says deanjstone/argus "$SHA_A" behind
  run_prep
  [ "$(field 'd["flags"]["promoted"]')" = "[]" ]
  [ "$(field 'd["flags"]["open"]')" = "[]" ]
  [ "$(field 'd["errors"]')" = "[]" ]
  [ "$(lastfield 'd["flags"]')" = "[]" ]
  [ "$(lastfield 'd["promoted"]')" = "[]" ]
}

# A flag raised after the earlier card on its repo was withdrawn is a new card, and a SHA that replaces a standing
# card is not (config#2474). 17 Dec 2026: a config flag was raised at 13:12 after the earlier one was withdrawn at
# about 12:20, the tick treated it as a replacement, and the owner was never told.
@test "flags: a flag raised after the previous card on its repo was withdrawn is a new card that wakes the model once (config#2474)" {
  last_flags "[]"
  open_flags "acme-org/config $SHA_C - d5b00a5"
  deploy_at acme-org/config x "$SHA_B"
  compare_says acme-org/config "$SHA_C" behind
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["flags"]["open"][0]["card_kind"]')" = "new" ]
  [ "$(field 'd["flags"]["open"][0]["new"]')" = True ]
  [ "$(field 'd["flags"]["open"][0]["key"]')" = "acme-org/config $SHA_C 2026-11-09T03:00:00.000Z" ]
  [ "$(field 'd["reasons"]')" = "['flag_new']" ]
  [ "$(field 'd["needs_model"]')" = True ]
  [ "$(lastfield 'd["flags"][0]["card_kind"]')" = "new" ]
}

@test "flags: a new card stays new on later polls but wakes only until its key is handed over" {
  last_flags "[]"
  open_flags "acme-org/config $SHA_C - d5b00a5"
  deploy_at acme-org/config x "$SHA_B"
  compare_says acme-org/config "$SHA_C" behind
  run_prep
  key=$(field 'd["flags"]["open"][0]["key"]')
  echo "{\"flag_new\": [\"$key\"]}" > "$STATE/wake.seen"
  run_prep
  [ "$(field 'd["flags"]["open"][0]["card_kind"]')" = "new" ]
  [ "$(field 'd["flags"]["open"][0]["new"]')" = False ]
  [ "$(field 'd["needs_model"]')" = False ]
}

@test "flags: a SHA that replaces a standing card on its repo is a replacement and wakes nothing (config#2474)" {
  last_flags "[$(prev_flag deanjstone/argus $SHA_A)]"
  open_flags "deanjstone/argus $SHA_C - newer"
  deploy_at deanjstone/argus x "$SHA_B"
  compare_says deanjstone/argus "$SHA_A" behind
  run_prep
  [ "$(field 'd["flags"]["open"][0]["card_kind"]')" = "replacement" ]
  [ "$(field 'd["flags"]["open"][0]["new"]')" = False ]
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["reasons"]')" = "[]" ]
}

@test "flags: a flag on a first pass with no flags.last, or one already open, is standing and wakes nothing (config#2474)" {
  open_flags "deanjstone/argus $SHA_A - x"
  deploy_at deanjstone/argus x "$SHA_B"
  compare_says deanjstone/argus "$SHA_A" behind
  run_prep
  [ "$(field 'd["flags"]["open"][0]["card_kind"]')" = "standing" ]
  [ "$(field 'd["needs_model"]')" = False ]
  run_prep
  [ "$(field 'd["flags"]["open"][0]["card_kind"]')" = "standing" ]
  [ "$(field 'd["reasons"]')" = "[]" ]
}

@test "flags: a flag gone while deploy has diverged from its SHA was withdrawn too" {
  last_flags "[$(prev_flag deanjstone/argus $SHA_A)]"
  deploy_at deanjstone/argus x "$SHA_B"
  compare_says deanjstone/argus "$SHA_A" diverged
  run_prep
  [ "$(field 'd["flags"]["promoted"]')" = "[]" ]
  [ "$(lastfield 'd["flags"]')" = "[]" ]
}

@test "flags: an open flag whose SHA deploy already holds is dropped from open and recorded as promoted (example_conf#1713)" {
  open_flags "deanjstone/frontend $SHA_A - n"
  deploy_at deanjstone/frontend x "$SHA_A"
  compare_says deanjstone/frontend "$SHA_A" identical
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["flags"]["open"]')" = "[]" ]
  [ "$(field '[(p["repo"], p["short_sha"]) for p in d["flags"]["promoted"]]')" = "[('deanjstone/frontend', 'aaaaaaa')]" ]
  [ "$(field 'd["errors"]')" = "[]" ]
  [ "$(lastfield 'd["flags"]')" = "[]" ]
  [ "$(lastfield '[p["sha"] for p in d["promoted"]]')" = "['$SHA_A']" ]
  grep -qx "api repos/deanjstone/frontend/branches/deploy" "$STUB/gh.log"
}

@test "flags: an open flag deploy is ahead of is dropped, and a flag still ahead of deploy stays open (example_conf#1713)" {
  open_flags "deanjstone/frontend $SHA_A - old" "deanjstone/argus $SHA_C - new"
  deploy_at deanjstone/frontend x "$SHA_B"
  compare_says deanjstone/frontend "$SHA_A" ahead
  deploy_at deanjstone/argus x "$SHA_B"
  compare_says deanjstone/argus "$SHA_C" behind
  run_prep
  [ "$(field '[f["repo"] for f in d["flags"]["open"]]')" = "['deanjstone/argus']" ]
  [ "$(field '[(p["repo"], p["short_sha"]) for p in d["flags"]["promoted"]]')" = "[('deanjstone/frontend', 'bbbbbbb')]" ]
  [ "$(lastfield '[f["repo"] for f in d["flags"]]')" = "['deanjstone/argus']" ]
  [ "$(field 'd["flags"]["open"][0].get("unverified", False)')" = False ]
}

@test "flags: an open flag whose deploy cannot be read stays open, marked unverified, with one error (example_conf#1713)" {
  open_flags "deanjstone/frontend $SHA_A - n"
  : > "$STUB/deploy-deanjstone_frontend.502"
  run_prep
  [ "$(field '[f["repo"] for f in d["flags"]["open"]]')" = "['deanjstone/frontend']" ]
  [ "$(field 'd["flags"]["open"][0]["unverified"]')" = True ]
  [ "$(field 'len(d["errors"])')" = 1 ]
  [ "$(lastfield '[f["repo"] for f in d["flags"]]')" = "['deanjstone/frontend']" ]
}

@test "flags: an open flag on a repo with no deploy branch stays open, unverified, with no error line" {
  open_flags "deanjstone/frontend $SHA_A - n"
  : > "$STUB/deploy-deanjstone_frontend.fail"
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field '[f["repo"] for f in d["flags"]["open"]]')" = "['deanjstone/frontend']" ]
  [ "$(field 'd["flags"]["open"][0].get("unverified", False)')" = False ]
  [ "$(field 'len(d["errors"])')" = 0 ]
  [ "$(lastfield '[f["repo"] for f in d["flags"]]')" = "['deanjstone/frontend']" ]
}

@test "flags: two open flags on one repo read its deploy branch once (example_conf#1713)" {
  open_flags "deanjstone/frontend $SHA_A - a" "deanjstone/frontend $SHA_C - c"
  deploy_at deanjstone/frontend x "$SHA_B"
  compare_says deanjstone/frontend "$SHA_A" behind
  compare_says deanjstone/frontend "$SHA_C" behind
  run_prep
  [ "$(grep -c 'branches/deploy' "$STUB/gh.log")" = 1 ]
  [ "$(field 'len(d["flags"]["open"])')" = 2 ]
}

@test "flags: a gh failure keeps the entry in flags.last for the next pass, promotes nothing and says so" {
  last_flags "[$(prev_flag deanjstone/argus $SHA_A), $(prev_flag deanjstone/homelab $SHA_B)]"
  deploy_at deanjstone/argus x "$SHA_A"
  : > "$STUB/compare-deanjstone_argus-$SHA_A.fail"
  deploy_at deanjstone/homelab x "$SHA_B"
  compare_says deanjstone/homelab "$SHA_B" identical
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field '[p["repo"] for p in d["flags"]["promoted"]]')" = "['deanjstone/homelab']" ]
  [ "$(field 'd["flags"]["open"]')" = "[]" ]
  [ "$(lastfield '[f["repo"] for f in d["flags"]]')" = "['deanjstone/argus']" ]
  [ "$(field 'len(d["errors"])')" = 1 ]
  [ "$(field '"deanjstone/argus" in d["errors"][0]')" = True ]
}

@test "flags: a deploy lookup failure keeps the entry too" {
  last_flags "[$(prev_flag deanjstone/argus $SHA_A)]"
  : > "$STUB/deploy-deanjstone_argus.502"
  run_prep
  [ "$(lastfield '[f["repo"] for f in d["flags"]]')" = "['deanjstone/argus']" ]
  [ "$(field 'd["flags"]["promoted"]')" = "[]" ]
  [ "$(field 'len(d["errors"])')" = 1 ]
}

@test "flags: a promoted entry is kept for 24 hours and then dropped" {
  last_flags "[]" '[{"repo": "deanjstone/argus", "sha": "'$SHA_A'", "seen_at": "2026-11-08T05:00:00Z", "issue": null, "note": "fresh"},
    {"repo": "deanjstone/homelab", "sha": "'$SHA_B'", "seen_at": "2026-11-08T03:59:59Z", "issue": null, "note": "stale"}]'
  run_prep
  [ "$(field '[p["repo"] for p in d["flags"]["promoted"]]')" = "['deanjstone/argus']" ]
  [ "$(lastfield '[p["repo"] for p in d["promoted"]]')" = "['deanjstone/argus']" ]
}

@test "flags: a SHA kept short in an earlier record still matches the open flag's full SHA" {
  last_flags "[$(prev_flag deanjstone/argus aaaaaaa)]"
  open_flags "deanjstone/argus $SHA_A - n"
  deploy_at deanjstone/argus x "$SHA_B"
  compare_says deanjstone/argus "$SHA_A" behind
  run_prep
  [ "$(field 'd["flags"]["promoted"]')" = "[]" ]
  [ "$(field 'len(d["flags"]["open"])')" = 1 ]
}

@test "flags: the order shows the newest 15 promoted entries and cuts each note to 80 characters" {
  python3 - "$STATE/flags.last" <<'PYEOF'
import json, sys
promoted = [{"repo": "deanjstone/r%d" % n, "sha": "%040x" % n, "seen_at": "2026-11-09T03:%02d:00Z" % n, "issue": None, "note": "n" * 300}
            for n in range(20)]
json.dump({"read_at": "2026-11-09T03:00:00Z", "flags": [], "promoted": promoted}, open(sys.argv[1], "w"))
PYEOF
  run_prep
  [ "$(field 'len(d["flags"]["promoted"])')" = 15 ]
  [ "$(field 'd["flags"]["promoted"][0]["repo"]')" = deanjstone/r19 ]
  [ "$(field 'len(d["flags"]["promoted"][0]["note"])')" = 80 ]
  [ "$(lastfield 'len(d["promoted"])')" = 20 ]
}

@test "flags: a board that cannot be read is one error, flags.last stays as it was and the other steps run" {
  last_flags "[$(prev_flag deanjstone/argus $SHA_A)]"
  before=$(cat "$STATE/flags.last")
  rm "$STUB/promotion-flags"
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field '"error" in d["flags"]')" = True ]
  [ "$(field 'len(d["errors"])')" = 1 ]
  [ "$(field '"flags" in d["errors"][0]')" = True ]
  [ "$(cat "$STATE/flags.last")" = "$before" ]
  [ "$(field '"wave_check" in d and "t3_link" in d')" = True ]
}

@test "flags: a board answer that is not a flag list is an error too" {
  echo '{"flags": "nope"}' > "$STUB/promotion-flags"
  run_prep
  [ "$(field '"error" in d["flags"]')" = True ]
  [ ! -e "$STATE/flags.last" ]
}

@test "flags: no device token is an error naming the token, and nothing is written" {
  unset NOTICE_BOARD_TOKEN
  run_prep
  [ "$(field '"token" in d["flags"]["error"]')" = True ]
  [ ! -e "$STATE/flags.last" ]
}

@test "flags: --no-state reads and compares but writes no flags.last" {
  open_flags "deanjstone/argus $SHA_A - n"
  run python3 "$SCRIPT" --state-dir "$STATE" --now "$NOW" --out "$STUB/order.json" --no-state
  [ "$status" -eq 0 ]
  [ "$(field 'len(d["flags"]["open"])')" = 1 ]
  [ ! -e "$STATE/flags.last" ]
}

@test "flags: the request carries the device token as a bearer header, and the token file is the fallback" {
  cat > "$STUB/srv.py" <<'PYEOF'
import http.server, json, sys
class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        open(sys.argv[2], "w").write("%s\n%s\n" % (self.path, self.headers.get("Authorization")))
        body = json.dumps({"flags": []}).encode()
        self.send_response(200); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def log_message(self, *args): pass
server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
open(sys.argv[1], "w").write(str(server.server_port))
server.serve_forever()
PYEOF
  python3 "$STUB/srv.py" "$STUB/port" "$STUB/request" 2>"$STUB/srv.err" &
  pid=$!
  wait_for_server_port "$STUB/port" "$pid" "$STUB/srv.err" "board stub"
  export NOTICE_BOARD_URL="http://127.0.0.1:$(cat "$STUB/port")"
  unset NOTICE_BOARD_TOKEN
  mkdir -p "$HOME/.argus/sample_board"
  echo "file-token" > "$HOME/.argus/sample_board/token"
  run_prep
  kill "$pid"
  [ "$status" -eq 0 ]
  [ "$(sed -n 1p "$STUB/request")" = /promotion-flags ]
  [ "$(sed -n 2p "$STUB/request")" = "Bearer file-token" ]
  [ "$(field 'd["errors"]')" = "[]" ]
}

# board_stub: a board on a free local port; the port goes to $STUB/port, the request path to $STUB/request.
board_stub() {
  cat > "$STUB/srv.py" <<'PYEOF'
import http.server, json, sys
class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        open(sys.argv[2], "w").write("%s\n" % self.path)
        body = json.dumps({"flags": []}).encode()
        self.send_response(200); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def log_message(self, *args): pass
server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
open(sys.argv[1], "w").write(str(server.server_port))
server.serve_forever()
PYEOF
  python3 "$STUB/srv.py" "$STUB/port" "$STUB/request" 2>"$STUB/srv.err" &
  BOARD_PID=$!
  wait_for_server_port "$STUB/port" "$BOARD_PID" "$STUB/srv.err" "board stub"
}

@test "flags: on homelab with no URL variable and no private-value file, the local board is read (example_conf#1462)" {
  board_stub
  unset NOTICE_BOARD_URL ARGUS_CONFIG_TAILNET_HOST_HOMELAB
  export TICK_PREP_LOCAL_BOARD_URL="http://127.0.0.1:$(cat "$STUB/port")"
  [ ! -e "$HOME/.argus/private/ARGUS_CONFIG_TAILNET_HOST_HOMELAB" ]
  run python3 "$SCRIPT" --state-dir "$STATE" --now "$NOW" --out "$STUB/order.json" --host homelab
  kill "$BOARD_PID"
  [ "$status" -eq 0 ]
  [ "$(cat "$STUB/request")" = /promotion-flags ]
  [ "$(field '"error" in d["flags"]')" = False ]
  [ "$(field 'd["errors"]')" = "[]" ]
}

@test "flags: on homelab the private value still wins over the local board" {
  board_stub
  unset NOTICE_BOARD_URL
  export ARGUS_CONFIG_TAILNET_HOST_HOMELAB=unreachable.example.invalid
  export TICK_PREP_LOCAL_BOARD_URL="http://127.0.0.1:$(cat "$STUB/port")"
  run python3 "$SCRIPT" --state-dir "$STATE" --now "$NOW" --out "$STUB/order.json" --host homelab
  kill "$BOARD_PID"
  [ "$status" -eq 0 ]
  [ ! -e "$STUB/request" ]
  [ "$(field '"could not be read" in d["flags"]["error"]')" = True ]
}

@test "flags: on wsl2 with no URL variable and no private-value file, the error names the missing value and the local board is not tried" {
  board_stub
  unset NOTICE_BOARD_URL ARGUS_CONFIG_TAILNET_HOST_HOMELAB
  export TICK_PREP_LOCAL_BOARD_URL="http://127.0.0.1:$(cat "$STUB/port")"
  run python3 "$SCRIPT" --state-dir "$STATE" --now "$NOW" --out "$STUB/order.json" --host wsl2
  kill "$BOARD_PID"
  [ "$status" -eq 0 ]
  [ ! -e "$STUB/request" ]
  [ "$(field '"no sample_board URL" in d["flags"]["error"]')" = True ]
}

@test "flags: a promoted flag whose issue is open with needs:owner becomes a decision queue line" {
  last_flags "[$(prev_flag deanjstone/bapp_7 $SHA_A)]"
  deploy_at deanjstone/bapp_7 x "$SHA_A"
  compare_says deanjstone/bapp_7 "$SHA_A" identical
  python3 - "$STATE/flags.last" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1])); d["flags"][0]["issue"] = "deanjstone/bapp_7#84"; json.dump(d, open(sys.argv[1], "w"))
PYEOF
  echo '{"state": "OPEN", "labels": [{"name": "needs:owner"}, {"name": "mode:hitl"}]}' > "$STUB/issue-deanjstone_bapp_7-84.json"
  run_prep
  [ "$(field 'd["flags"]["decision_queue_lines"]')" = "['bapp_7 aaaaaaa promoted; bapp_7/84 can go ahead']" ]
  grep -qx "issue view 84 -R deanjstone/bapp_7 --json state,labels" "$STUB/gh.log"
}

@test "flags: an issue its note names counts, and one that is closed or has no needs:owner adds no line" {
  last_flags "[]" '[{"repo": "deanjstone/example_app_6", "sha": "'$SHA_A'", "seen_at": "2026-11-09T02:00:00Z", "issue": "deanjstone/example_app_6#440", "note": "unblocks example_app_6/441"}]'
  echo '{"state": "CLOSED", "labels": [{"name": "needs:owner"}]}' > "$STUB/issue-deanjstone_example_app_6-440.json"
  echo '{"state": "OPEN", "labels": [{"name": "needs:owner"}]}' > "$STUB/issue-deanjstone_example_app_6-441.json"
  run_prep
  [ "$(field 'd["flags"]["decision_queue_lines"]')" = "['example_app_6 $(printf %.7s $SHA_A) promoted; example_app_6/441 can go ahead']" ]
  echo '{"state": "OPEN", "labels": [{"name": "wave:w1"}]}' > "$STUB/issue-deanjstone_example_app_6-441.json"
  run_prep
  [ "$(field 'd["flags"]["decision_queue_lines"]')" = "[]" ]
}

@test "flags: an issue that cannot be read adds an error and no line" {
  last_flags "[]" '[{"repo": "deanjstone/example_app_6", "sha": "'$SHA_A'", "seen_at": "2026-11-09T02:00:00Z", "issue": "deanjstone/example_app_6#440", "note": ""}]'
  : > "$STUB/issue-deanjstone_example_app_6-440.fail"
  run_prep
  [ "$(field 'd["flags"]["decision_queue_lines"]')" = "[]" ]
  [ "$(field 'len(d["errors"])')" = 1 ]
}

# queue_for REPO QUEUE-JSON: set the hub's `queue` field on an open flag fixture.
queue_for() {
  python3 - "$STUB/promotion-flags" "$1" "$2" <<'PYEOF'
import json, sys
path, repo, queue = sys.argv[1], sys.argv[2], json.loads(sys.argv[3])
data = json.load(open(path))
for flag in data["flags"]:
    if flag["repo"] == repo:
        flag["queue"] = queue
json.dump(data, open(path, "w"))
PYEOF
}

@test "flags: an approved flag queued in the hub is listed in flags.queued, never as unapproved (config#1518)" {
  open_flags "acme-org/argus $SHA_A argus/1 ready"
  deploy_at acme-org/argus x "$SHA_C"
  compare_says acme-org/argus "$SHA_A" behind
  queue_for acme-org/argus '{"state":"queued","targetSha":"'$SHA_A'","shortSha":"aaaaaaa","approvedAt":"2026-11-09T03:45:00.000Z","behind":{"repo":"acme-org/config","shortSha":"ccccccc","reason":"running"}}'
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field '[(q["repo"], q["short_sha"], q["approved_at"], q["behind"], q["waiting_since"]) for q in d["flags"]["queued"]]')" = "[('acme-org/argus', 'aaaaaaa', '2026-11-09T03:45:00.000Z', {'repo': 'acme-org/config', 'short_sha': 'ccccccc', 'reason': 'running'}, '2026-11-09T03:45:00.000Z')]" ]
  [ "$(field '[f["repo"] for f in d["flags"]["open"]]')" = "['acme-org/argus']" ]
  [ "$(field 'd["flags"]["queued"][0]["new"]')" = False ]
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["reasons"]')" = "[]" ]
}

@test "flags: a queued flag waiting over 30 minutes wakes the model once with promotion_queued (config#1518)" {
  open_flags "acme-org/argus $SHA_A argus/1 ready"
  deploy_at acme-org/argus x "$SHA_C"
  compare_says acme-org/argus "$SHA_A" behind
  queue_for acme-org/argus '{"state":"queued","targetSha":"'$SHA_A'","shortSha":"aaaaaaa","approvedAt":"2026-11-09T03:20:00.000Z","behind":null}'
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["flags"]["queued"][0]["behind"]')" = None ]
  [ "$(field 'd["flags"]["queued"][0]["key"]')" = "acme-org/argus $SHA_A" ]
  [ "$(field 'd["flags"]["queued"][0]["new"]')" = True ]
  [ "$(field 'd["needs_model"]')" = True ]
  [ "$(field 'd["reasons"]')" = "['promotion_queued']" ]
  echo '{"promotion_queued": ["acme-org/argus '$SHA_A'"]}' > "$STATE/wake.seen"
  run_prep
  [ "$(field 'd["flags"]["queued"][0]["new"]')" = False ]
  [ "$(field 'd["reasons"]')" = "[]" ]
}

@test "flags: only a queued flag whose SHA is the approved target is listed; other queue states are not queued (config#1518)" {
  open_flags "acme-org/argus $SHA_A argus/1 ready"
  deploy_at acme-org/argus x "$SHA_C"
  compare_says acme-org/argus "$SHA_A" behind
  queue_for acme-org/argus '{"state":"queued","targetSha":"'$SHA_B'","shortSha":"bbbbbbb","approvedAt":"2026-11-09T03:20:00.000Z","behind":null}'
  run_prep
  [ "$(field 'd["flags"]["queued"]')" = "[]" ]
  queue_for acme-org/argus '{"state":"failed","sha":"'$SHA_A'","shortSha":"aaaaaaa","run":{"name":"Deploy","url":"u","conclusion":"failure"}}'
  run_prep
  [ "$(field 'd["flags"]["queued"]')" = "[]" ]
  [ "$(field 'd["needs_model"]')" = False ]
}

@test "flags: a queued flag that deploy already reached is promoted, not queued (config#1518)" {
  open_flags "acme-org/argus $SHA_A argus/1 ready"
  deploy_at acme-org/argus x "$SHA_A"
  compare_says acme-org/argus "$SHA_A" identical
  queue_for acme-org/argus '{"state":"queued","targetSha":"'$SHA_A'","shortSha":"aaaaaaa","approvedAt":"2026-11-09T03:20:00.000Z","behind":null}'
  run_prep
  [ "$(field 'd["flags"]["queued"]')" = "[]" ]
  [ "$(field '[p["repo"] for p in d["flags"]["promoted"]]')" = "['acme-org/argus']" ]
}

# ── promoted_followup wake (example_conf#1351) ────────────────────────────────

# followup_flag REPO SHA ISSUE: a promoted flag on ISSUE, with ISSUE open and needs:owner.
followup_flag() {
  last_flags "[$(prev_flag "$1" "$2")]"
  deploy_at "$1" x "$2"
  compare_says "$1" "$2" identical
  python3 - "$STATE/flags.last" "$3" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1])); d["flags"][0]["issue"] = sys.argv[2]; json.dump(d, open(sys.argv[1], "w"))
PYEOF
  number="${3##*#}"; slug="$(echo "${3%%#*}" | tr / _)"
  echo '{"state": "OPEN", "labels": [{"name": "needs:owner"}]}' > "$STUB/issue-$slug-$number.json"
}

@test "promoted_followup: a promotion whose issue has needs:owner wakes the model with that reason" {
  followup_flag acme-org/example_hub "$SHA_A" acme-org/example_hub#11
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["needs_model"]')" = True ]
  [ "$(field 'd["reasons"]')" = "['promoted_followup']" ]
  [ "$(field 'd["flags"]["decision_queue_keys"]')" = "['acme-org/example_hub $SHA_A']" ]
}

@test "promoted_followup: a promotion with no needs:owner issue wakes nothing" {
  followup_flag deanjstone/example_conf "$SHA_A" deanjstone/example_conf#1351
  echo '{"state": "OPEN", "labels": [{"name": "wave:w1"}]}' > "$STUB/issue-deanjstone_example_conf-1351.json"
  run_prep
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["reasons"]')" = "[]" ]
  [ "$(field 'd["flags"]["decision_queue_keys"]')" = "[]" ]
}

@test "promoted_followup: a promotion with no issue at all wakes nothing" {
  last_flags "[$(prev_flag deanjstone/example_conf $SHA_A)]"
  deploy_at deanjstone/example_conf x "$SHA_A"
  compare_says deanjstone/example_conf "$SHA_A" identical
  run_prep
  [ "$(field 'd["needs_model"]')" = False ]
}

@test "promoted_followup: a flag already handed over with a wake wakes nothing again, but its line still shows" {
  followup_flag acme-org/example_hub "$SHA_A" acme-org/example_hub#11
  echo '{"promoted_followup": ["acme-org/example_hub '$SHA_A'"]}' > "$STATE/wake.seen"
  run_prep
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["reasons"]')" = "[]" ]
  [ "$(field 'd["flags"]["decision_queue_lines"]')" = "['example_hub aaaaaaa promoted; example_hub/11 can go ahead']" ]
}

@test "promoted_followup: a newer flag wakes again when only an older one was handed over" {
  followup_flag acme-org/example_hub "$SHA_B" acme-org/example_hub#11
  echo '{"promoted_followup": ["acme-org/example_hub '$SHA_A'"]}' > "$STATE/wake.seen"
  run_prep
  [ "$(field 'd["reasons"]')" = "['promoted_followup']" ]
}

@test "promoted_followup: an unreadable wake.seen is read as empty, so the flag wakes" {
  followup_flag acme-org/example_hub "$SHA_A" acme-org/example_hub#11
  echo 'garbage' > "$STATE/wake.seen"
  run_prep
  [ "$(field 'd["reasons"]')" = "['promoted_followup']" ]
}

@test "promoted_followup: a wake.seen whose promoted_followup is not a list is read as empty" {
  followup_flag acme-org/example_hub "$SHA_A" acme-org/example_hub#11
  echo '{"promoted_followup": "x"}' > "$STATE/wake.seen"
  run_prep
  [ "$(field 'd["reasons"]')" = "['promoted_followup']" ]
}

# ── T3 link expiry (example_conf#1276) ────────────────────────────────────────
# `t3 environment list --json` is read-only. The homelab link is ok while it is listed and its
# expiresAt is ahead; an expired or missing link sets needs_model (reason t3_link). The link renews
# itself (example_conf#1600), so there is no renew_due state: a link close to expiry is still ok.
# Each problem wakes the model once: <state>/wake.seen holds the problem the last woken order carried.

@test "t3 link: a link with weeks to run is ok and wakes nothing" {
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["t3_link"]["ok"]')" = True ]
  [ "$(field 'd["t3_link"]["expires_at"]')" = 2026-11-30T08:44:50Z ]
  [ "$(field '"renew_due" in d["t3_link"]')" = False ]
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(cat "$STUB/t3.log")" = "environment list --json" ]
}

@test "t3 link: an expired link is not ok and needs the model" {
  link_env homelab reachable 2026-11-09T03:59:59.000Z
  run_prep
  [ "$(field 'd["t3_link"]["ok"]')" = False ]
  [ "$(field 'd["t3_link"]["expires_at"]')" = 2026-11-09T03:59:59Z ]
  [ "$(field 'd["t3_link"]["problem"]')" = expired ]
  [ "$(field 'd["needs_model"]')" = True ]
  [ "$(field 'd["reasons"]')" = "['t3_link']" ]
}

@test "t3 link: a missing link is not ok, has no expiry and needs the model" {
  echo '[]' > "$STUB/t3env.json"
  run_prep
  [ "$(field 'd["t3_link"]["ok"]')" = False ]
  [ "$(field 'd["t3_link"]["expires_at"]')" = None ]
  [ "$(field 'd["t3_link"]["problem"]')" = missing ]
  [ "$(field 'd["reasons"]')" = "['t3_link']" ]
}

@test "t3 link: another environment's link does not count as homelab" {
  link_env laptop reachable 2026-11-30T08:44:50.289Z
  run_prep
  [ "$(field 'd["t3_link"]["problem"]')" = missing ]
}

@test "t3 link: inside 7 days it is still ok, with no renew_due field and no wake" {
  link_env homelab reachable 2026-11-16T04:00:00.000Z
  run_prep
  [ "$(field 'd["t3_link"]["ok"]')" = True ]
  [ "$(field '"renew_due" in d["t3_link"]')" = False ]
  [ "$(field '"problem" in d["t3_link"]')" = False ]
  [ "$(field 'd["reasons"]')" = "[]" ]
}

@test "t3 link: a problem already handed over with a wake wakes nothing again, but still shows" {
  echo '{"t3_link": "expired"}' > "$STATE/wake.seen"
  link_env homelab reachable 2026-11-09T03:59:59.000Z
  run_prep
  [ "$(field 'd["t3_link"]["problem"]')" = expired ]
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["reasons"]')" = "[]" ]
}

@test "t3 link: a different problem than the one seen wakes again" {
  echo '{"t3_link": "missing"}' > "$STATE/wake.seen"
  link_env homelab reachable 2026-11-09T03:59:59.000Z
  run_prep
  [ "$(field 'd["reasons"]')" = "['t3_link']" ]
}

@test "t3 link: an unreachable but unexpired link is ok, with the last error in errors and no wake" {
  link_env homelab unreachable 2026-11-30T08:44:50.289Z
  run_prep
  [ "$(field 'd["t3_link"]["ok"]')" = True ]
  [ "$(field 'd["t3_link"]["reachable"]')" = False ]
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'len(d["errors"])')" = 1 ]
  [ "$(field '"ETIMEDOUT" in d["errors"][0]')" = True ]
}

# ── the first tick after a boot (example_conf#1641) ───────────────────────────
# WSL2 comes up before its tailnet and T3 server do: on 23 Nov 2026 the 09:36 tick, 9 minutes after
# a 09:27 boot, recorded "homelab is not reachable" and the link answered by 09:45. Inside the boot
# window an unreachable, unexpired link is re-read for up to TICK_PREP_LINK_RETRY_S, then still
# reported as an error line but marked transient after boot, with no wake. Outside it, as before.

@test "t3 link after boot: a link that answers on the third read is reachable, with no error" {
  echo "60.00 100.00" > "$STUB/uptime"
  link_env homelab unreachable 2026-11-30T08:44:50.289Z
  printf '[{"label":"homelab","expiresAt":"2026-11-30T08:44:50.289Z","status":"reachable","lastError":null}]\n' > "$STUB/t3env.ok.json"
  echo 3 > "$STUB/t3env.ok_after"
  run_prep
  [ "$(field 'd["t3_link"]["reachable"]')" = True ]
  [ "$(field 'd["errors"]')" = "[]" ]
  [ "$(wc -l < "$STUB/t3.log")" -eq 3 ]
}

@test "t3 link after boot: a link that never answers is an error marked transient after boot, with no wake" {
  echo "540.00 900.00" > "$STUB/uptime"
  link_env homelab unreachable 2026-11-30T08:44:50.289Z
  TICK_PREP_LINK_RETRY_S=0.05 run_prep
  [ "$(field 'd["t3_link"]["reachable"]')" = False ]
  [ "$(field 'd["t3_link"]["transient_after_boot"]')" = True ]
  [ "$(field 'len(d["errors"])')" = 1 ]
  [ "$(field '"transient after boot" in d["errors"][0] and "ETIMEDOUT" in d["errors"][0] and "9 min" in d["errors"][0]')" = True ]
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(wc -l < "$STUB/t3.log")" -gt 1 ]
}

@test "t3 link after boot: the retry stops at TICK_PREP_LINK_RETRY_S" {
  echo "60.00 100.00" > "$STUB/uptime"
  link_env homelab unreachable 2026-11-30T08:44:50.289Z
  start=$(date +%s)
  TICK_PREP_LINK_RETRY_S=2 TICK_PREP_LINK_RETRY_EVERY_S=1 run_prep
  elapsed=$(( $(date +%s) - start ))
  [ "$elapsed" -ge 2 ]
  [ "$elapsed" -lt 20 ]
}

@test "t3 link long after boot: an unreachable link is read once and is a plain error, not transient" {
  link_env homelab unreachable 2026-11-30T08:44:50.289Z
  run_prep
  [ "$(wc -l < "$STUB/t3.log")" -eq 1 ]
  [ "$(field '"transient_after_boot" in d["t3_link"]')" = False ]
  [ "$(field '"transient" in d["errors"][0]')" = False ]
}

@test "t3 link after boot: an expired link is not retried and still needs the model" {
  echo "60.00 100.00" > "$STUB/uptime"
  link_env homelab unreachable 2026-11-09T03:59:59.000Z
  run_prep
  [ "$(field 'd["t3_link"]["problem"]')" = expired ]
  [ "$(wc -l < "$STUB/t3.log")" -eq 1 ]
}

@test "t3 link after boot: a t3 that fails is retried, then a step error marked transient after boot" {
  echo "120.00 100.00" > "$STUB/uptime"
  : > "$STUB/t3env_fail"
  TICK_PREP_LINK_RETRY_S=0.05 run_prep
  [ "$status" -eq 0 ]
  [ "$(field '"error" in d["t3_link"] and "transient after boot" in d["t3_link"]["error"]')" = True ]
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(wc -l < "$STUB/t3.log")" -gt 1 ]
}

@test "t3 link after boot: an unreadable uptime file reads as long after boot" {
  rm "$STUB/uptime"
  link_env homelab unreachable 2026-11-30T08:44:50.289Z
  run_prep
  [ "$(wc -l < "$STUB/t3.log")" -eq 1 ]
  [ "$(field 'len(d["errors"])')" = 1 ]
}

@test "t3 link: a failing t3 is a step error, not an expired link, and wakes nothing" {
  : > "$STUB/t3env_fail"
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field '"error" in d["t3_link"] and "ok" not in d["t3_link"]')" = True ]
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'len(d["errors"])')" = 1 ]
}

@test "t3 link: an answer that is not JSON is a step error" {
  echo 'homelab reachable' > "$STUB/t3env.json"
  run_prep
  [ "$(field '"error" in d["t3_link"]')" = True ]
  [ "$(field 'd["needs_model"]')" = False ]
}

@test "t3 link: on the homelab standby the step is skipped and t3 is not run" {
  run python3 "$SCRIPT" --state-dir "$STATE" --now "$NOW" --out "$STUB/order.json" --host homelab
  [ "$status" -eq 0 ]
  [ "$(field 'd["t3_link"]')" = "{'skipped': 'homelab'}" ]
  [ ! -e "$STUB/t3.log" ]
}

# ── hygiene due (example_conf#1276, catch-up #1445) ───────────────────────────
# Due on the first poll after the most recent Wednesday or Sunday 10:00 Sydney when <state>/hygiene.last
# is missing, unreadable or older than that slot, so a missed day catches up on the next eligible poll
# (Sun 15 Nov 2026 was skipped and the next pass was a week away). Never due inside the 00:30-05:00
# Sydney quiet window. It wakes the model once per 6 hours at most (wake.seen hygiene_woke_at), so a
# gated tick does not wake every poll. Only the thread that holds the direction lease starts it, on
# either host (example_conf#1355).
# Wednesday 11 Nov 2026 10:00 AEDT is 2026-11-10T23:00:00Z; Sunday 15 Nov is 2026-11-14T23:00:00Z.
# Wednesday 7 Apr 2027 10:00 AEST (daylight saving over) is 2027-04-07T00:00:00Z.

run_hygiene() {
  NOW="$1"
  run_prep
  [ "$status" -eq 0 ]
}

@test "hygiene: a Wednesday at 10:00 Sydney with no hygiene.last is due and wakes the model" {
  run_hygiene 2026-11-10T23:00:00Z
  [ "$(field 'd["hygiene_due"]')" = True ]
  [ "$(field 'd["reasons"]')" = "['hygiene_due']" ]
  [ "$(field 'd["needs_model"]')" = True ]
}

@test "hygiene: 09:59 Sydney on a Wednesday is not due yet when Sunday's pass ran" {
  echo "2026-11-07T23:05:00Z" > "$STATE/hygiene.last"
  run_hygiene 2026-11-10T22:59:59Z
  [ "$(field 'd["hygiene_due"]')" = False ]
  [ "$(field 'd["reasons"]')" = "[]" ]
}

@test "hygiene: a Sunday at 10:00 Sydney is due, and late on a Wednesday still is" {
  run_hygiene 2026-11-14T23:00:00Z
  [ "$(field 'd["hygiene_due"]')" = True ]
  run_hygiene 2026-11-11T12:59:00Z
  [ "$(field 'd["hygiene_due"]')" = True ]
}

@test "hygiene: other days are not due once the most recent Wednesday or Sunday pass has run" {
  echo "2026-11-11T01:08:59Z" > "$STATE/hygiene.last"
  for now in 2026-11-11T23:30:00Z 2026-11-12T23:30:00Z 2026-11-13T23:30:00Z 2026-11-14T22:00:00Z; do
    run_hygiene "$now"
    [ "$(field 'd["hygiene_due"]')" = False ]
  done
  echo "2026-11-14T23:05:00Z" > "$STATE/hygiene.last"
  for now in 2026-11-15T22:00:00Z 2026-11-16T23:30:00Z 2026-11-17T22:59:00Z; do
    run_hygiene "$now"
    [ "$(field 'd["hygiene_due"]')" = False ]
  done
}

@test "hygiene: last run Wednesday, now Monday 09:00 after a missed Sunday: due (#1445)" {
  echo "2026-11-11T01:08:59Z" > "$STATE/hygiene.last"
  run_hygiene 2026-11-15T22:00:00Z
  [ "$(TZ=Australia/Sydney date -d 2026-11-15T22:00:00Z +%a\ %H:%M)" = "Mon 09:00" ]
  [ "$(field 'd["hygiene_due"]')" = True ]
  [ "$(field 'd["reasons"]')" = "['hygiene_due']" ]
  [ "$(field 'd["needs_model"]')" = True ]
}

@test "hygiene: a missed Sunday stays due on Tuesday and Thursday until a run is recorded" {
  echo "2026-11-11T01:08:59Z" > "$STATE/hygiene.last"
  run_hygiene 2026-11-16T23:30:00Z
  [ "$(field 'd["hygiene_due"]')" = True ]
  echo "2026-11-16T23:45:00Z" > "$STATE/hygiene.last"
  run_hygiene 2026-11-17T10:00:00Z
  [ "$(field 'd["hygiene_due"]')" = False ]
}

@test "hygiene: a missed pass is not due inside the 00:30-05:00 Sydney quiet window, and is due either side of it" {
  echo "2026-11-11T01:08:59Z" > "$STATE/hygiene.last"
  run_hygiene 2026-11-15T13:29:59Z
  [ "$(field 'd["hygiene_due"]')" = True ]
  run_hygiene 2026-11-15T13:30:00Z
  [ "$(field 'd["hygiene_due"]')" = False ]
  run_hygiene 2026-11-15T17:59:59Z
  [ "$(field 'd["hygiene_due"]')" = False ]
  run_hygiene 2026-11-15T18:00:00Z
  [ "$(field 'd["hygiene_due"]')" = True ]
}

@test "hygiene: a run at 10:00 Sydney on the slot itself counts, one second before does not" {
  echo "2026-11-10T22:59:59Z" > "$STATE/hygiene.last"
  run_hygiene 2026-11-10T23:30:00Z
  [ "$(field 'd["hygiene_due"]')" = True ]
  echo "2026-11-10T23:00:00Z" > "$STATE/hygiene.last"
  run_hygiene 2026-11-10T23:30:00Z
  [ "$(field 'd["hygiene_due"]')" = False ]
}

@test "hygiene: a missing hygiene.last is due on any day outside the quiet window" {
  run_hygiene 2026-11-12T23:30:00Z
  [ "$(field 'd["hygiene_due"]')" = True ]
}

@test "hygiene: the Sydney day, not the UTC day, decides: Tuesday 23:00Z is already Wednesday" {
  run_hygiene 2026-11-10T22:00:00Z
  [ "$(field 'd["hygiene_due"]')" = False ]
  run_hygiene 2026-11-10T23:30:00Z
  [ "$(field 'd["hygiene_due"]')" = True ]
}

@test "hygiene: outside daylight saving the 10:00 is AEST" {
  echo "2027-04-04T00:05:00Z" > "$STATE/hygiene.last"
  run_hygiene 2027-04-06T23:59:59Z
  [ "$(field 'd["hygiene_due"]')" = False ]
  run_hygiene 2027-04-07T00:00:00Z
  [ "$(field 'd["hygiene_due"]')" = True ]
}

@test "hygiene: a hygiene.last after the most recent slot is not due; before it is" {
  echo "2026-11-10T23:00:00Z" > "$STATE/hygiene.last"
  run_hygiene 2026-11-10T23:00:00Z
  [ "$(field 'd["hygiene_due"]')" = False ]
  echo "2026-11-10T22:59:59Z" > "$STATE/hygiene.last"
  run_hygiene 2026-11-10T23:00:00Z
  [ "$(field 'd["hygiene_due"]')" = True ]
}

@test "hygiene: an unreadable hygiene.last counts as missing" {
  echo "yesterday" > "$STATE/hygiene.last"
  run_hygiene 2026-11-10T23:00:00Z
  [ "$(field 'd["hygiene_due"]')" = True ]
}

@test "hygiene: due but already woken for in the last 6 hours: still due, no new wake" {
  echo '{"hygiene_woke_at": "2026-11-10T17:00:01Z"}' > "$STATE/wake.seen"
  run_hygiene 2026-11-10T23:00:00Z
  [ "$(field 'd["hygiene_due"]')" = True ]
  [ "$(field 'd["needs_model"]')" = False ]
  echo '{"hygiene_woke_at": "2026-11-10T17:00:00Z"}' > "$STATE/wake.seen"
  run_hygiene 2026-11-10T23:00:00Z
  [ "$(field 'd["reasons"]')" = "['hygiene_due']" ]
}

# example_conf#1355: the rule follows the direction lease, not the host. The last answer loop-wake saved
# for the role (<state>/direction.json, `answer.reason`) says whether this host's thread holds it: a quiet
# primary_alive or not_holder means it does not. A missing or unreadable record counts as holding, and
# loop-wake still sends a non-holder no tick.
direction_answer() {
  jq -n --arg reason "$1" '{role: "direction", answer: {wake: false, reason: $reason, recorded: false}}' > "$STATE/direction.json"
}

run_hygiene_on() {
  run python3 "$SCRIPT" --state-dir "$STATE" --now 2026-11-10T23:00:00Z --out "$STUB/order.json" --host "$1"
  [ "$status" -eq 0 ]
}

@test "hygiene: a homelab thread that holds direction is due on the same conditions as the primary" {
  direction_answer 'changed:slot_reported'
  run_hygiene_on homelab
  [ "$(field 'd["hygiene_due"]')" = True ]
  [ "$(field 'd["reasons"]')" = "['hygiene_due']" ]
  [ "$(field 'd["needs_model"]')" = True ]
}

@test "hygiene: a homelab thread with no saved direction answer yet is read as holding it" {
  run_hygiene_on homelab
  [ "$(field 'd["hygiene_due"]')" = True ]
}

@test "hygiene: a homelab standby told primary_alive is not due" {
  direction_answer primary_alive
  run_hygiene_on homelab
  [ "$(field 'd["hygiene_due"]')" = False ]
  [ "$(field 'd["needs_model"]')" = False ]
}

@test "hygiene: a thread told not_holder is not due on either host" {
  direction_answer not_holder
  for host in homelab wsl2; do
    run_hygiene_on "$host"
    [ "$(field 'd["hygiene_due"]')" = False ]
    [ "$(field 'd["reasons"]')" = "[]" ]
  done
}

@test "hygiene: a homelab holder is not due after a pass that ran or before the slot" {
  direction_answer 'changed:slot_reported'
  echo "2026-11-10T23:05:00Z" > "$STATE/hygiene.last"
  run_hygiene_on homelab
  [ "$(field 'd["hygiene_due"]')" = False ]
  echo "2026-11-07T23:05:00Z" > "$STATE/hygiene.last"
  run python3 "$SCRIPT" --state-dir "$STATE" --now 2026-11-10T22:59:59Z --out "$STUB/order.json" --host homelab
  [ "$status" -eq 0 ]
  [ "$(field 'd["hygiene_due"]')" = False ]
  run python3 "$SCRIPT" --state-dir "$STATE" --now 2026-11-10T23:00:00Z --out "$STUB/order.json" --host homelab
  [ "$(field 'd["hygiene_due"]')" = True ]
}

@test "hygiene: an unreadable wake.seen is read as empty" {
  echo 'garbage' > "$STATE/wake.seen"
  run_hygiene 2026-11-10T23:00:00Z
  [ "$(field 'd["reasons"]')" = "['hygiene_due']" ]
}


# t3_stale (example_conf#1287): hooks/t3-stale.py measures how far behind its channel this host's T3 is.
# A line goes into `errors` and nothing else: never a reason, never needs_model.
@test "a host past the threshold adds one error line and wakes no model" {
  echo '{"host":"wsl2","active":"0.1.8-nightly.20261106.100","channel":"nightly","newest":"0.1.8-nightly.20261107.110","behind_days":4,"threshold_days":3,"stale":true,"line":"t3 stale: wsl2 0.1.8-nightly.20261106.100 is 4 days behind 0.1.8-nightly.20261107.110"}' > "$STUB/t3-stale.out"
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["errors"]')" = "['t3 stale: wsl2 0.1.8-nightly.20261106.100 is 4 days behind 0.1.8-nightly.20261107.110']" ]
  [ "$(field 'd["t3_stale"]["behind_days"]')" = 4 ]
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["reasons"]')" = "[]" ]
}

@test "a host within the threshold adds no error line" {
  run_prep
  [ "$(field 'd["errors"]')" = "[]" ]
  [ "$(field 'd["t3_stale"]["stale"]')" = False ]
}

@test "a staleness check that cannot measure is one error line and wakes no model" {
  echo '{"host":"wsl2","error":"t3 stale: cannot read releases of pingdotgg/t3code (gh exited 1: HTTP 502)"}' > "$STUB/t3-stale.out"
  run_prep
  [ "$(field 'd["errors"]')" = "['t3 stale: cannot read releases of pingdotgg/t3code (gh exited 1: HTTP 502)']" ]
  [ "$(field 'd["needs_model"]')" = False ]
}

@test "a staleness check that fails or prints no JSON is an error line and the other steps still run" {
  touch "$STUB/t3_stale_fail"
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'len(d["errors"])')" = 1 ]
  [ "$(field 'd["errors"][0].startswith("t3 stale: ")')" = True ]
  [ "$(field '"wave_check" in d and "t3_link" in d')" = True ]
  rm -f "$STUB/t3_stale_fail"
  echo 'not json' > "$STUB/t3-stale.out"
  run_prep
  [ "$(field 'len(d["errors"])')" = 1 ]
  [ "$(field 'd["needs_model"]')" = False ]
}

@test "the staleness check runs on the homelab standby too, told its host and the state directory" {
  run python3 "$SCRIPT" --state-dir "$STATE" --now "$NOW" --host homelab --out "$STUB/order.json"
  [ "$status" -eq 0 ]
  grep -q -- "--host homelab" "$STUB/t3-stale.log"
  grep -q -- "--state-dir $STATE" "$STUB/t3-stale.log"
  grep -q -- "--now $NOW" "$STUB/t3-stale.log"
  ! grep -q -- "--no-state" "$STUB/t3-stale.log"
}

@test "a dry run passes --no-state to the staleness check" {
  run python3 "$SCRIPT" --state-dir "$STATE" --now "$NOW" --no-state --out "$STUB/order.json"
  grep -q -- "--no-state" "$STUB/t3-stale.log"
}

# ── awaiting_ci wake (example_conf#1379) ──────────────────────────────────────
# A slot in awaiting_ci whose checks have all finished wakes the model once per slot and ref,
# with the verdict in the work order. A pending check, or runs that have not started, wakes nothing.

TRUNK_SHA="f234c3c0a1b2c3d4e5f60718293a4b5c6d7e8f90"
AWAIT_PR="https://github.com/deanjstone/argus/pull/77"

# slot ISSUE HOST CI-REF: one awaiting_ci slot as slot_list prints it.
slot() {
  printf '{"issue":"%s","thread_id":"thr-%s","state":"awaiting_ci","host":"%s","started_at":"2026-11-09T01:00:00Z","updated_at":"2026-11-09T02:00:00Z","note":"waiting","pending_approvals":0,"budget_exempt":false,"ci_ref":"%s","report":null}' \
    "$1" "${1##*#}" "$2" "$3"
}
slots() { echo "{\"slots\":[$(IFS=,; echo "$*")]}" > "$STUB/slots.json"; }
pr_checks() { printf '{"statusCheckRollup":%s}\n' "$2" > "$STUB/prchecks-$(echo "$1" | tr / _).json"; }
trunk_runs() { echo "$3" > "$STUB/runs-$(echo "$1" | tr / _)-$2.json"; }

@test "awaiting_ci: a PR whose checks all passed wakes the model with that reason and a green verdict" {
  slots "$(slot deanjstone/argus#10 wsl2 "$AWAIT_PR")"
  pr_checks "$AWAIT_PR" '[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"https://x/1"},{"__typename":"CheckRun","name":"lint","status":"COMPLETED","conclusion":"SKIPPED","detailsUrl":"https://x/2"}]'
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["needs_model"]')" = True ]
  [ "$(field 'd["reasons"]')" = "['awaiting_ci_done']" ]
  [ "$(field 'd["awaiting_ci"]["waiting"]')" = 0 ]
  [ "$(field 'd["awaiting_ci"]["done"][0]["issue"]')" = "deanjstone/argus#10" ]
  [ "$(field 'd["awaiting_ci"]["done"][0]["ci_ref"]')" = "$AWAIT_PR" ]
  [ "$(field 'd["awaiting_ci"]["done"][0]["result"]')" = green ]
  [ "$(field 'd["awaiting_ci"]["done"][0]["new"]')" = True ]
  [ "$(field 'd["awaiting_ci"]["done"][0]["key"]')" = "deanjstone/argus#10 $AWAIT_PR" ]
  [ "$(field 'd["errors"]')" = "[]" ]
}

@test "awaiting_ci: a homelab slot is skipped by default on wsl2" {
  slots "$(slot deanjstone/argus#11 homelab "$AWAIT_PR")"
  pr_checks "$AWAIT_PR" '[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"u"}]'
  run_prep
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["awaiting_ci"]["done"]')" = "[]" ]
}

@test "awaiting_ci: TICK_PREP_SLOT_HOSTS widens the hosts, so the lease holder sees a finished homelab slot" {
  slots "$(slot deanjstone/argus#11 homelab "$AWAIT_PR")"
  pr_checks "$AWAIT_PR" '[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"u"}]'
  TICK_PREP_SLOT_HOSTS="wsl2,homelab" run_prep
  [ "$(field 'd["reasons"]')" = "['awaiting_ci_done']" ]
  [ "$(field 'd["awaiting_ci"]["done"][0]["issue"]')" = "deanjstone/argus#11" ]
}

@test "awaiting_ci: a PR with one pending check wakes nothing and counts as waiting" {
  slots "$(slot deanjstone/argus#10 wsl2 "$AWAIT_PR")"
  pr_checks "$AWAIT_PR" '[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"u"},{"__typename":"CheckRun","name":"lint","status":"IN_PROGRESS","conclusion":"","detailsUrl":"u"}]'
  run_prep
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["reasons"]')" = "[]" ]
  [ "$(field 'd["awaiting_ci"]["waiting"]')" = 1 ]
  [ "$(field 'd["awaiting_ci"]["done"]')" = "[]" ]
}

@test "awaiting_ci: a PR with a failed check is done and red, naming the failing job" {
  slots "$(slot deanjstone/argus#10 wsl2 "$AWAIT_PR")"
  pr_checks "$AWAIT_PR" '[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"FAILURE","detailsUrl":"https://x/9"},{"__typename":"CheckRun","name":"lint","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"u"},{"__typename":"CheckRun","name":"old","status":"COMPLETED","conclusion":"CANCELLED","detailsUrl":"https://x/8"}]'
  run_prep
  [ "$(field 'd["reasons"]')" = "['awaiting_ci_done']" ]
  [ "$(field 'd["awaiting_ci"]["done"][0]["result"]')" = red ]
  [ "$(field '[f["name"] for f in d["awaiting_ci"]["done"][0]["failing"]]')" = "['test', 'old']" ]
  [ "$(field 'd["awaiting_ci"]["done"][0]["failing"][0]["url"]')" = "https://x/9" ]
}

@test "awaiting_ci: two same-named runs where an earlier run failed and a later one passed are red (config#2187)" {
  slots "$(slot deanjstone/argus#10 wsl2 "$AWAIT_PR")"
  pr_checks "$AWAIT_PR" '[{"__typename":"CheckRun","name":"Light checks and Bats tests","status":"COMPLETED","conclusion":"FAILURE","detailsUrl":"https://x/fail"},{"__typename":"CheckRun","name":"Light checks and Bats tests","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"https://x/pass"}]'
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["reasons"]')" = "['awaiting_ci_done']" ]
  [ "$(field 'd["awaiting_ci"]["done"][0]["result"]')" = red ]
  [ "$(field 'd["awaiting_ci"]["done"][0]["failing"]')" = "[{'name': 'Light checks and Bats tests', 'url': 'https://x/fail'}]" ]
  grep -qF "pr view $AWAIT_PR --json statusCheckRollup" "$STUB/gh.log"
  ! grep -q '^pr checks' "$STUB/gh.log"
}

@test "awaiting_ci: a cancelled run superseded by a same-named passing run is green (config#2206)" {
  slots "$(slot deanjstone/argus#10 wsl2 "$AWAIT_PR")"
  pr_checks "$AWAIT_PR" '[{"__typename":"CheckRun","name":"Lint","status":"COMPLETED","conclusion":"CANCELLED","detailsUrl":"https://x/cancel"},{"__typename":"CheckRun","name":"Lint","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"https://x/pass"}]'
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["awaiting_ci"]["done"][0]["result"]')" = green ]
  [ "$(field 'd["awaiting_ci"]["done"][0]["failing"]')" = "[]" ]
}

@test "awaiting_ci: a lone cancelled run with no same-named run is still red (config#2206)" {
  slots "$(slot deanjstone/argus#10 wsl2 "$AWAIT_PR")"
  pr_checks "$AWAIT_PR" '[{"__typename":"CheckRun","name":"Lint","status":"COMPLETED","conclusion":"CANCELLED","detailsUrl":"https://x/cancel"}]'
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["awaiting_ci"]["done"][0]["result"]')" = red ]
}

@test "awaiting_ci: commit StatusContext entries report pending, failure and success (config#2187)" {
  slots "$(slot deanjstone/argus#10 wsl2 "$AWAIT_PR")"
  pr_checks "$AWAIT_PR" '[{"__typename":"StatusContext","context":"ci/deploy","state":"PENDING","targetUrl":"https://x/p"}]'
  run_prep
  [ "$(field 'd["awaiting_ci"]["waiting"]')" = 1 ]
  [ "$(field 'd["awaiting_ci"]["done"]')" = "[]" ]
  pr_checks "$AWAIT_PR" '[{"__typename":"StatusContext","context":"ci/deploy","state":"FAILURE","targetUrl":"https://x/f"},{"__typename":"StatusContext","context":"ci/deploy","state":"SUCCESS","targetUrl":"https://x/s"}]'
  run_prep
  [ "$(field 'd["awaiting_ci"]["done"][0]["result"]')" = red ]
  [ "$(field 'd["awaiting_ci"]["done"][0]["failing"]')" = "[{'name': 'ci/deploy', 'url': 'https://x/f'}]" ]
  pr_checks "$AWAIT_PR" '[{"__typename":"StatusContext","context":"ci/deploy","state":"SUCCESS","targetUrl":"https://x/s"}]'
  run_prep
  [ "$(field 'd["awaiting_ci"]["done"][0]["result"]')" = green ]
}

@test "awaiting_ci: a PR with no checks yet wakes nothing" {
  slots "$(slot deanjstone/argus#10 wsl2 "$AWAIT_PR")"
  pr_checks "$AWAIT_PR" '[]'
  run_prep
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["awaiting_ci"]["waiting"]')" = 1 ]
}

@test "awaiting_ci: batched PR read reports red when a same-named run failed (config#2187)" {
  export TICK_PREP_PR_BATCH=1
  slots "$(slot deanjstone/argus#10 wsl2 "$AWAIT_PR")"
  cat > "$STUB/prbatch-deanjstone_argus.json" <<'EOF'
{"data":{"repository":{
  "p0":{"state":"OPEN","statusCheckRollup":{"contexts":{"pageInfo":{"hasNextPage":false},"nodes":[
    {"__typename":"CheckRun","name":"Lint","status":"COMPLETED","conclusion":"FAILURE","detailsUrl":"https://x/fail"},
    {"__typename":"CheckRun","name":"Lint","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"https://x/pass"}]}}}
}}}
EOF
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["awaiting_ci"]["done"][0]["result"]')" = red ]
  [ "$(field 'd["awaiting_ci"]["done"][0]["failing"]')" = "[{'name': 'Lint', 'url': 'https://x/fail'}]" ]
}

@test "awaiting_ci: two PRs on one repo are read in one batched query, with no per-PR checks or view call (config#2587)" {
  export TICK_PREP_PR_BATCH=1
  pr2="https://github.com/deanjstone/argus/pull/78"
  merge_slot=$(slot deanjstone/argus#11 wsl2 "$pr2" | python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); d["merge_on_green"]=True; print(json.dumps(d))')
  slots "$(slot deanjstone/argus#10 wsl2 "$AWAIT_PR")" "$merge_slot"
  cat > "$STUB/prbatch-deanjstone_argus.json" <<'EOF'
{"data":{"repository":{
  "p0":{"state":"OPEN","statusCheckRollup":{"contexts":{"pageInfo":{"hasNextPage":false},"nodes":[
    {"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"https://x/1"}]}}},
  "p1":{"state":"MERGED","statusCheckRollup":{"contexts":{"pageInfo":{"hasNextPage":false},"nodes":[
    {"__typename":"CheckRun","name":"lint","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"https://x/2"}]}}}
}}}
EOF
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field '[r["issue"] for r in d["awaiting_ci"]["done"]]')" = "['deanjstone/argus#10', 'deanjstone/argus#11']" ]
  [ "$(field '[r["result"] for r in d["awaiting_ci"]["done"]]')" = "['green', 'merged']" ]
  grep -q 'pullRequest(number: 77)' "$STUB/graphql.log"
  ! grep -q 'pr checks' "$STUB/gh.log"
  ! grep -q 'pr view' "$STUB/gh.log"
}

@test "awaiting_ci: a trunk SHA whose push runs all completed green wakes the model, read in the slot's repo" {
  slots "$(slot deanjstone/example_conf#1373 wsl2 "$TRUNK_SHA")"
  trunk_runs deanjstone/example_conf "$TRUNK_SHA" '[{"databaseId":1,"name":"Lint","status":"completed","conclusion":"success","url":"https://r/1"}]'
  run_prep
  [ "$(field 'd["reasons"]')" = "['awaiting_ci_done']" ]
  [ "$(field 'd["awaiting_ci"]["done"][0]["result"]')" = green ]
  grep -qF "run list --repo deanjstone/example_conf --commit $TRUNK_SHA --json databaseId,name,status,conclusion,url" "$STUB/gh.log"
}

@test "awaiting_ci: a trunk SHA with a run still in progress or queued wakes nothing" {
  slots "$(slot deanjstone/example_conf#1373 wsl2 "$TRUNK_SHA")"
  trunk_runs deanjstone/example_conf "$TRUNK_SHA" '[{"databaseId":1,"name":"Lint","status":"completed","conclusion":"success","url":"u"},{"databaseId":2,"name":"Release","status":"in_progress","conclusion":"","url":"u"}]'
  run_prep
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["awaiting_ci"]["waiting"]')" = 1 ]
  trunk_runs deanjstone/example_conf "$TRUNK_SHA" '[{"databaseId":2,"name":"Release","status":"queued","conclusion":"","url":"u"}]'
  run_prep
  [ "$(field 'd["needs_model"]')" = False ]
}

@test "awaiting_ci: a bare trunk SHA with no runs is an error on the entry, not silent pending (example_conf#1438)" {
  slots "$(slot deanjstone/example_conf#1373 wsl2 "$TRUNK_SHA")"
  trunk_runs deanjstone/example_conf "$TRUNK_SHA" '[]'
  run_prep
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["awaiting_ci"]["waiting"]')" = 1 ]
  [ "$(field 'len(d["errors"])')" = 1 ]
  [[ "$(field 'd["errors"][0]')" == "awaiting_ci deanjstone/example_conf#1373: "* ]]
  [[ "$(field 'd["errors"][0]')" == *"owner/repo@sha"* ]]
}

SHORT_SHA="${TRUNK_SHA:0:7}"

# commit_expands REPO SHORT FULL: the commits API answers a short SHA with its full one.
commit_expands() { echo "$3" > "$STUB/commit-$(echo "$1" | tr / _)-$2.txt"; }

@test "awaiting_ci: a short-SHA ref is expanded to the full SHA before its runs are listed (example_conf#1531)" {
  slots "$(slot deanjstone/example_conf#1373 wsl2 "$SHORT_SHA")"
  commit_expands deanjstone/example_conf "$SHORT_SHA" "$TRUNK_SHA"
  trunk_runs deanjstone/example_conf "$TRUNK_SHA" '[{"databaseId":1,"name":"Lint","status":"completed","conclusion":"success","url":"u"}]'
  run_prep
  [ "$(field 'd["reasons"]')" = "['awaiting_ci_done']" ]
  [ "$(field 'd["awaiting_ci"]["done"][0]["result"]')" = green ]
  [ "$(field 'd["awaiting_ci"]["done"][0]["ci_ref"]')" = "$SHORT_SHA" ]
  [ "$(field 'd["errors"]')" = "[]" ]
}

@test "awaiting_ci: a short-SHA ref whose runs are still going waits, with no error (example_conf#1531)" {
  slots "$(slot deanjstone/example_conf#1373 wsl2 "$SHORT_SHA")"
  commit_expands deanjstone/example_conf "$SHORT_SHA" "$TRUNK_SHA"
  trunk_runs deanjstone/example_conf "$TRUNK_SHA" '[{"databaseId":2,"name":"Lint","status":"in_progress","conclusion":"","url":"u"}]'
  run_prep
  [ "$(field 'd["awaiting_ci"]["waiting"]')" = 1 ]
  [ "$(field 'd["errors"]')" = "[]" ]
}

@test "awaiting_ci: an owner/repo@short-sha ref is expanded in that repo (example_conf#1531)" {
  slots "$(slot acme-org/example_hub#33 wsl2 "deanjstone/example_app_8@$SHORT_SHA")"
  commit_expands deanjstone/example_app_8 "$SHORT_SHA" "$TRUNK_SHA"
  trunk_runs deanjstone/example_app_8 "$TRUNK_SHA" '[{"databaseId":1,"name":"CI","status":"completed","conclusion":"success","url":"u"}]'
  run_prep
  [ "$(field 'd["awaiting_ci"]["done"][0]["result"]')" = green ]
}

@test "awaiting_ci: a short SHA that does not expand says short SHA in the error, not another-repo (example_conf#1531)" {
  slots "$(slot deanjstone/example_conf#1373 wsl2 "$SHORT_SHA")"
  run_prep
  [ "$(field 'd["awaiting_ci"]["waiting"]')" = 1 ]
  [ "$(field 'len(d["errors"])')" = 1 ]
  [[ "$(field 'd["errors"][0]')" == "awaiting_ci deanjstone/example_conf#1373: "* ]]
  [[ "$(field 'd["errors"][0]')" == *"short SHA"* ]]
  [[ "$(field 'd["errors"][0]')" == *"git rev-parse HEAD"* ]]
  [[ "$(field 'd["errors"][0]')" != *"another repo"* ]]
}

@test "awaiting_ci: a full-SHA ref is never expanded (no commits API call) (example_conf#1531)" {
  slots "$(slot deanjstone/example_conf#1373 wsl2 "$TRUNK_SHA")"
  trunk_runs deanjstone/example_conf "$TRUNK_SHA" '[{"databaseId":1,"name":"Lint","status":"completed","conclusion":"success","url":"u"}]'
  run_prep
  ! grep -q "/commits/" "$STUB/gh.log"
}

@test "awaiting_ci: an owner/repo@sha ref is read in that repo, not the issue's (example_conf#1438)" {
  slots "$(slot acme-org/example_hub#33 wsl2 "deanjstone/example_app_8@$TRUNK_SHA")"
  trunk_runs deanjstone/example_app_8 "$TRUNK_SHA" '[{"databaseId":1,"name":"CI","status":"completed","conclusion":"success","url":"https://r/1"}]'
  run_prep
  [ "$(field 'd["reasons"]')" = "['awaiting_ci_done']" ]
  [ "$(field 'd["awaiting_ci"]["done"][0]["result"]')" = green ]
  [ "$(field 'd["awaiting_ci"]["done"][0]["ci_ref"]')" = "deanjstone/example_app_8@$TRUNK_SHA" ]
  [ "$(field 'd["awaiting_ci"]["done"][0]["key"]')" = "acme-org/example_hub#33 deanjstone/example_app_8@$TRUNK_SHA" ]
  [ "$(field 'd["errors"]')" = "[]" ]
  grep -qF "run list --repo deanjstone/example_app_8 --commit $TRUNK_SHA --json databaseId,name,status,conclusion,url" "$STUB/gh.log"
  ! grep -qF "run list --repo acme-org/example_hub" "$STUB/gh.log"
}

@test "awaiting_ci: an owner/repo@sha ref with a failed run is red, and one still running waits (example_conf#1438)" {
  slots "$(slot acme-org/example_hub#33 wsl2 "deanjstone/example_app_8@$TRUNK_SHA")"
  trunk_runs deanjstone/example_app_8 "$TRUNK_SHA" '[{"databaseId":1,"name":"CI","status":"completed","conclusion":"failure","url":"https://r/1"}]'
  run_prep
  [ "$(field 'd["awaiting_ci"]["done"][0]["result"]')" = red ]
  [ "$(field '[f["name"] for f in d["awaiting_ci"]["done"][0]["failing"]]')" = "['CI']" ]
  trunk_runs deanjstone/example_app_8 "$TRUNK_SHA" '[{"databaseId":2,"name":"CI","status":"in_progress","conclusion":"","url":"u"}]'
  run_prep
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["awaiting_ci"]["waiting"]')" = 1 ]
}

@test "awaiting_ci: an owner/repo@sha ref with no runs yet wakes nothing and is no error (CI not started)" {
  slots "$(slot acme-org/example_hub#33 wsl2 "deanjstone/example_app_8@$TRUNK_SHA")"
  trunk_runs deanjstone/example_app_8 "$TRUNK_SHA" '[]'
  run_prep
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["awaiting_ci"]["waiting"]')" = 1 ]
  [ "$(field 'd["errors"]')" = "[]" ]
}

@test "awaiting_ci: a malformed owner/repo@sha ref is an error and leaves the slot waiting (example_conf#1438)" {
  slots "$(slot acme-org/example_hub#33 wsl2 "example_app_8@$TRUNK_SHA")"
  run_prep
  [ "$(field 'd["awaiting_ci"]["waiting"]')" = 1 ]
  [ "$(field 'len(d["errors"])')" = 1 ]
  [[ "$(field 'd["errors"][0]')" == "awaiting_ci acme-org/example_hub#33: "* ]]
}

@test "awaiting_ci: a trunk SHA with a failed run is red and names it" {
  slots "$(slot deanjstone/example_conf#1373 wsl2 "$TRUNK_SHA")"
  trunk_runs deanjstone/example_conf "$TRUNK_SHA" '[{"databaseId":1,"name":"Lint","status":"completed","conclusion":"failure","url":"https://r/1"},{"databaseId":3,"name":"CI","status":"completed","conclusion":"cancelled","url":"https://r/3"},{"databaseId":4,"name":"Docs","status":"completed","conclusion":"skipped","url":"u"}]'
  run_prep
  [ "$(field 'd["awaiting_ci"]["done"][0]["result"]')" = red ]
  [ "$(field '[f["name"] for f in d["awaiting_ci"]["done"][0]["failing"]]')" = "['Lint', 'CI']" ]
}

@test "awaiting_ci: a slot already handed over with a wake wakes nothing again, but its result still shows" {
  slots "$(slot deanjstone/argus#10 wsl2 "$AWAIT_PR")"
  pr_checks "$AWAIT_PR" '[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"u"}]'
  echo '{"awaiting_ci_done": ["deanjstone/argus#10 '"$AWAIT_PR"'"]}' > "$STATE/wake.seen"
  run_prep
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["awaiting_ci"]["done"][0]["new"]')" = False ]
  [ "$(field 'd["awaiting_ci"]["done"][0]["result"]')" = green ]
}

@test "awaiting_ci: the same slot on a new ref wakes again" {
  slots "$(slot deanjstone/example_conf#1373 wsl2 "$TRUNK_SHA")"
  trunk_runs deanjstone/example_conf "$TRUNK_SHA" '[{"databaseId":1,"name":"Lint","status":"completed","conclusion":"success","url":"u"}]'
  echo '{"awaiting_ci_done": ["deanjstone/example_conf#1373 aaaaaaaa"]}' > "$STATE/wake.seen"
  run_prep
  [ "$(field 'd["reasons"]')" = "['awaiting_ci_done']" ]
}

@test "awaiting_ci: an unreadable wake.seen is read as empty, so a finished slot wakes" {
  slots "$(slot deanjstone/argus#10 wsl2 "$AWAIT_PR")"
  pr_checks "$AWAIT_PR" '[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"u"}]'
  echo 'not json' > "$STATE/wake.seen"
  run_prep
  [ "$(field 'd["reasons"]')" = "['awaiting_ci_done']" ]
}

@test "awaiting_ci: only this host's slots are read" {
  slots "$(slot deanjstone/argus#10 homelab "$AWAIT_PR")" "$(slot deanjstone/argus#11 wsl2 "$AWAIT_PR/../78")"
  pr_checks "$AWAIT_PR" '[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"u"}]'
  run python3 "$SCRIPT" --state-dir "$STATE" --now "$NOW" --host homelab --out "$STUB/order.json"
  [ "$(field '[s["issue"] for s in d["awaiting_ci"]["done"]]')" = "['deanjstone/argus#10']" ]
  [ "$(field 'd["awaiting_ci"]["waiting"]')" = 0 ]
}

@test "awaiting_ci: a read failure on one slot is an error, leaves that slot waiting and does not stop the others" {
  slots "$(slot deanjstone/argus#10 wsl2 "$AWAIT_PR")" "$(slot deanjstone/example_conf#1373 wsl2 "$TRUNK_SHA")"
  touch "$STUB/prchecks-$(echo "$AWAIT_PR" | tr / _).fail"
  trunk_runs deanjstone/example_conf "$TRUNK_SHA" '[{"databaseId":1,"name":"Lint","status":"completed","conclusion":"success","url":"u"}]'
  run_prep
  [ "$(field '[s["issue"] for s in d["awaiting_ci"]["done"]]')" = "['deanjstone/example_conf#1373']" ]
  [ "$(field 'd["awaiting_ci"]["waiting"]')" = 1 ]
  [ "$(field 'len(d["errors"])')" = 1 ]
  [[ "$(field 'd["errors"][0]')" == "awaiting_ci deanjstone/argus#10:"* ]]
}

@test "awaiting_ci: a slot list that cannot be read is an error entry and wakes nothing" {
  touch "$STUB/slots_fail"
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field '"error" in d["awaiting_ci"]')" = True ]
  [[ "$(field 'd["errors"][0]')" == "awaiting_ci: "* ]]
}

@test "awaiting_ci: a slot with no ci_ref is ignored" {
  slots '{"issue":"deanjstone/argus#10","thread_id":"t","state":"awaiting_ci","host":"wsl2","ci_ref":null}'
  run_prep
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["awaiting_ci"]["waiting"]')" = 0 ]
  [ "$(field 'd["errors"]')" = "[]" ]
}

@test "awaiting_ci: no slots means no gh call" {
  run_prep
  [ "$(field 'd["awaiting_ci"]["waiting"]')" = 0 ]
  ! grep -q "pr view\|pr checks\|run list" "$STUB/gh.log"
}

# ── unflagged: green pushes to main nobody flagged (example_conf#1428) ────────
# A deploy repo (example_hub's promotion-repos.txt) whose main is ahead of deploy, with no open flag, no
# running slot (an awaiting_ci slot holds no repo, config#2609), and the newest SHA green on every run,
# wakes the model once per repo and SHA.

UF_REPO=deanjstone/budget
UF_SHA=20c97eb0000000000000000000000000000000aa
UF_NEWER=30d08fc0000000000000000000000000000000bb
GREEN_RUN='[{"databaseId":1,"name":"Lint","status":"completed","conclusion":"success","url":"u"}]'

promo_repos() { printf '%s\n' "$@" > "$STUB/promotion-repos.txt"; }
# main_at REPO SHA AHEAD-BY [STATUS]: main's head, and what deploy...main says.
main_at() {
  k=$(echo "$1" | tr / _)
  printf '{"commit": {"sha": "%s"}}\n' "$2" > "$STUB/main-$k.json"
  printf '{"status": "%s", "ahead_by": %s}\n' "${4:-ahead}" "$3" > "$STUB/compare-$k-deploy.json"
}
# unflagged_ready: UF_REPO listed, ahead by 2 at UF_SHA, green.
unflagged_ready() {
  promo_repos "$UF_REPO"
  main_at "$UF_REPO" "$UF_SHA" 2
  trunk_runs "$UF_REPO" "$UF_SHA" "$GREEN_RUN"
}
running_slot() {
  printf '{"issue":"%s","thread_id":"t","state":"running","host":"homelab","started_at":"2026-11-09T01:00:00Z","updated_at":"2026-11-09T02:00:00Z","note":"","pending_approvals":0,"budget_exempt":false,"ci_ref":null,"report":null}' "$1"
}

@test "unflagged: a green main ahead of deploy with no flag and no slot wakes the model with that reason" {
  unflagged_ready
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["needs_model"]')" = True ]
  [ "$(field 'd["reasons"]')" = "['unflagged']" ]
  [ "$(field 'd["unflagged"]["repos"][0]["repo"]')" = "$UF_REPO" ]
  [ "$(field 'd["unflagged"]["repos"][0]["sha"]')" = "$UF_SHA" ]
  [ "$(field 'd["unflagged"]["repos"][0]["short_sha"]')" = 20c97eb ]
  [ "$(field 'd["unflagged"]["repos"][0]["ahead_by"]')" = 2 ]
  [ "$(field 'd["unflagged"]["repos"][0]["key"]')" = "$UF_REPO $UF_SHA" ]
  [ "$(field 'd["unflagged"]["repos"][0]["new"]')" = True ]
  [ "$(field 'd["errors"]')" = "[]" ]
}

@test "unflagged: comments and blank lines in the repo list are ignored" {
  printf '# the repos\n\n%s  # budget\n' "$UF_REPO" > "$STUB/promotion-repos.txt"
  main_at "$UF_REPO" "$UF_SHA" 1
  trunk_runs "$UF_REPO" "$UF_SHA" "$GREEN_RUN"
  run_prep
  [ "$(field '[r["repo"] for r in d["unflagged"]["repos"]]')" = "['$UF_REPO']" ]
}

@test "unflagged: an open flag at main's head is no candidate and no stale flag" {
  unflagged_ready
  open_flags "$UF_REPO $UF_SHA - current"
  run_prep
  [ "$(field 'd["unflagged"]["repos"]')" = "[]" ]
  [ "$(field 'd["stale_flag"]["repos"]')" = "[]" ]
  [ "$(field 'd["needs_model"]')" = False ]
}

@test "unflagged: an open flag at an older SHA than main is a stale flag" {
  unflagged_ready
  open_flags "$UF_REPO $SHA_A - older"
  deploy_at "$UF_REPO" x "$SHA_B"
  compare_says "$UF_REPO" "$SHA_A" behind
  run_prep
  [ "$(field 'd["unflagged"]["repos"]')" = "[]" ]
  [ "$(field 'd["needs_model"]')" = True ]
  [ "$(field 'd["reasons"]')" = "['stale_flag']" ]
  [ "$(field 'd["stale_flag"]["repos"][0]["repo"]')" = "$UF_REPO" ]
  [ "$(field 'd["stale_flag"]["repos"][0]["flag_sha"]')" = "$SHA_A" ]
  [ "$(field 'd["stale_flag"]["repos"][0]["short_flag_sha"]')" = "${SHA_A:0:7}" ]
  [ "$(field 'd["stale_flag"]["repos"][0]["sha"]')" = "$UF_SHA" ]
  [ "$(field 'd["stale_flag"]["repos"][0]["short_sha"]')" = 20c97eb ]
  [ "$(field 'd["stale_flag"]["repos"][0]["ahead_by"]')" = 2 ]
  [ "$(field 'd["stale_flag"]["repos"][0]["new"]')" = True ]
  [ "$(field 'd["errors"]')" = "[]" ]
  ! grep -q "repos/$UF_REPO/branches/main" "$STUB/gh.log"
  ! grep -q "repos/$UF_REPO/compare/$UF_SHA" "$STUB/gh.log"
}

@test "unflagged: a stale flag is handed over once, then still shows with new false" {
  unflagged_ready
  open_flags "$UF_REPO $SHA_A - older"
  deploy_at "$UF_REPO" x "$SHA_B"
  compare_says "$UF_REPO" "$SHA_A" behind
  echo '{"stale_flag": ["'"$UF_REPO $SHA_A $UF_SHA"'"]}' > "$STATE/wake.seen"
  run_prep
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["stale_flag"]["repos"][0]["new"]')" = False ]
}

@test "unflagged: a stale flag moves with main's head: a new replacement wakes again" {
  unflagged_ready
  open_flags "$UF_REPO $SHA_A - older"
  deploy_at "$UF_REPO" x "$SHA_B"
  compare_says "$UF_REPO" "$SHA_A" behind
  echo '{"stale_flag": ["'"$UF_REPO $SHA_A $UF_SHA"'"]}' > "$STATE/wake.seen"
  main_at "$UF_REPO" "$UF_NEWER" 4
  trunk_runs "$UF_REPO" "$UF_NEWER" "$GREEN_RUN"
  run_prep
  [ "$(field 'd["reasons"]')" = "['stale_flag']" ]
  [ "$(field 'd["stale_flag"]["repos"][0]["sha"]')" = "$UF_NEWER" ]
  [ "$(field 'd["stale_flag"]["repos"][0]["new"]')" = True ]
}

@test "unflagged: a stale flag is not read while the head is not green, nor when deploy holds main" {
  unflagged_ready
  open_flags "$UF_REPO $SHA_A - older"
  trunk_runs "$UF_REPO" "$UF_SHA" '[{"databaseId":3,"name":"Lint","status":"completed","conclusion":"failure","url":"u"}]'
  run_prep
  [ "$(field 'd["stale_flag"]["repos"]')" = "[]" ]
  [ "$(field 'd["needs_model"]')" = False ]
  trunk_runs "$UF_REPO" "$UF_SHA" "$GREEN_RUN"
  main_at "$UF_REPO" "$UF_SHA" 0 identical
  run_prep
  [ "$(field 'd["stale_flag"]["repos"]')" = "[]" ]
}

@test "unflagged: a repo with a running slot is still offered: a safe green head is flagged (example_conf#2661)" {
  unflagged_ready
  echo "{\"slots\":[$(running_slot deanjstone/budget#340)]}" > "$STUB/slots-running.json"
  run_prep
  [ "$(field '[r["repo"] for r in d["unflagged"]["repos"]]')" = "['$UF_REPO']" ]
  [ "$(field 'd["unflagged"]["repos"][0]["sha"]')" = "$UF_SHA" ]
  [ "$(field 'd["unflagged"]["repos"][0]["short_sha"]')" = 20c97eb ]
  [ "$(field 'd["unflagged"]["repos"][0]["ahead_by"]')" = 2 ]
  [ "$(field 'd["reasons"]')" = "['unflagged']" ]
}

@test "unflagged: a running slot on a flagged repo still reports a stale flag (example_conf#2661)" {
  unflagged_ready
  open_flags "$UF_REPO $SHA_A - older"
  deploy_at "$UF_REPO" x "$SHA_B"
  compare_says "$UF_REPO" "$SHA_A" behind
  echo "{\"slots\":[$(running_slot deanjstone/budget#340)]}" > "$STUB/slots-running.json"
  run_prep
  [ "$(field '[r["repo"] for r in d["stale_flag"]["repos"]]')" = "['$UF_REPO']" ]
  [ "$(field 'd["reasons"]')" = "['stale_flag']" ]
}

@test "unflagged: a repo ahead of deploy through merges, no verified close and an awaiting_ci slot wakes with a flag (config#2609)" {
  unflagged_ready
  slots "$(slot deanjstone/budget#340 homelab "$TRUNK_SHA")"
  trunk_runs deanjstone/budget "$TRUNK_SHA" '[{"databaseId":2,"name":"Lint","status":"in_progress","conclusion":null,"url":"u"}]'
  run_prep
  [ "$(field 'd["needs_model"]')" = True ]
  [ "$(field 'd["reasons"]')" = "['unflagged']" ]
  [ "$(field '[r["repo"] for r in d["unflagged"]["repos"]]')" = "['$UF_REPO']" ]
  [ "$(field 'd["unflagged"]["repos"][0]["sha"]')" = "$UF_SHA" ]
  [ "$(field 'd["unflagged"]["ahead_no_flag"][0]["repo"]')" = "$UF_REPO" ]
}

@test "unflagged: an awaiting_ci slot does not hold a repo: the running slot list is the only one read" {
  unflagged_ready
  slots "$(slot deanjstone/budget#340 homelab "$TRUNK_SHA")"
  run_prep
  ! grep -q -- "--slots awaiting_ci" "$STUB/slots.log"
  grep -q -- "--slots running" "$STUB/slots.log"
  [ "$(field 'd["unflagged"]["repos"][0]["repo"]')" = "$UF_REPO" ]
}

@test "unflagged: ahead_no_flag lists an enabled repo ahead of deploy with no flag even while checks are not green" {
  unflagged_ready
  trunk_runs "$UF_REPO" "$UF_SHA" '[{"databaseId":2,"name":"Lint","status":"in_progress","conclusion":null,"url":"u"}]'
  run_prep
  [ "$(field 'd["unflagged"]["repos"]')" = "[]" ]
  [ "$(field 'd["unflagged"]["ahead_no_flag"][0]["repo"]')" = "$UF_REPO" ]
  [ "$(field 'd["unflagged"]["ahead_no_flag"][0]["sha"]')" = "$UF_SHA" ]
  [ "$(field 'd["unflagged"]["ahead_no_flag"][0]["short_sha"]')" = 20c97eb ]
  [ "$(field 'd["unflagged"]["ahead_no_flag"][0]["ahead_by"]')" = 2 ]
}

@test "unflagged: ahead_no_flag omits a flagged repo and one level with deploy" {
  unflagged_ready
  open_flags "$UF_REPO $UF_SHA - current"
  run_prep
  [ "$(field 'd["unflagged"]["ahead_no_flag"]')" = "[]" ]
  open_flags
  main_at "$UF_REPO" "$UF_SHA" 0 identical
  run_prep
  [ "$(field 'd["unflagged"]["ahead_no_flag"]')" = "[]" ]
}

@test "unflagged: a slot in another repo does not hold this one" {
  unflagged_ready
  echo "{\"slots\":[$(running_slot deanjstone/argus#9)]}" > "$STUB/slots-running.json"
  run_prep
  [ "$(field 'd["reasons"]')" = "['unflagged']" ]
}

@test "unflagged: main level with deploy, or behind it, is not listed" {
  unflagged_ready
  main_at "$UF_REPO" "$UF_SHA" 0 identical
  run_prep
  [ "$(field 'd["unflagged"]["repos"]')" = "[]" ]
  main_at "$UF_REPO" "$UF_SHA" 0 behind
  run_prep
  [ "$(field 'd["unflagged"]["repos"]')" = "[]" ]
  [ "$(field 'd["errors"]')" = "[]" ]
}

@test "unflagged: a diverged deploy cannot be fast-forwarded: an error line, no listing" {
  unflagged_ready
  main_at "$UF_REPO" "$UF_SHA" 2 diverged
  run_prep
  [ "$(field 'd["unflagged"]["repos"]')" = "[]" ]
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'len(d["errors"])')" = 1 ]
  [[ "$(field 'd["errors"][0]')" == *"$UF_REPO"*diverged* ]]
}

@test "unflagged: an archived repo is not a candidate, and its branches are never read" {
  unflagged_ready
  touch "$STUB/archived-$(echo "$UF_REPO" | tr / _)"
  run_prep
  [ "$(field 'd["unflagged"]["repos"]')" = "[]" ]
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["errors"]')" = "[]" ]
  ! grep -q "repos/$UF_REPO/branches/main" "$STUB/gh.log"
}

@test "unflagged: a repo whose archived state cannot be read is still checked" {
  unflagged_ready
  printf '%s\n' '#!/usr/bin/env bash' 'case "$2" in repos/'"$UF_REPO"') echo "HTTP 502" >&2; exit 1 ;; esac' 'exec '"$STUB"'/gh.real "$@"' > "$STUB/gh.wrap"
  mv "$STUB/gh" "$STUB/gh.real"; cp "$STUB/gh.wrap" "$STUB/gh"; chmod +x "$STUB/gh" "$STUB/gh.real"
  run_prep
  [ "$(field 'd["unflagged"]["repos"][0]["repo"]')" = "$UF_REPO" ]
}

@test "unflagged: runs still in progress, no runs yet, or a red run list nothing" {
  unflagged_ready
  trunk_runs "$UF_REPO" "$UF_SHA" '[{"databaseId":2,"name":"Lint","status":"in_progress","conclusion":null,"url":"u"}]'
  run_prep
  [ "$(field 'd["unflagged"]["repos"]')" = "[]" ]
  trunk_runs "$UF_REPO" "$UF_SHA" '[]'
  run_prep
  [ "$(field 'd["unflagged"]["repos"]')" = "[]" ]
  trunk_runs "$UF_REPO" "$UF_SHA" '[{"databaseId":3,"name":"Lint","status":"completed","conclusion":"failure","url":"u"}]'
  run_prep
  [ "$(field 'd["unflagged"]["repos"]')" = "[]" ]
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["errors"]')" = "[]" ]
}

@test "unflagged: a SHA already handed over wakes nothing again, but still shows" {
  unflagged_ready
  echo '{"unflagged": ["'"$UF_REPO $UF_SHA"'"]}' > "$STATE/wake.seen"
  run_prep
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["unflagged"]["repos"][0]["new"]')" = False ]
}

@test "unflagged: a newer SHA on the same repo wakes again" {
  unflagged_ready
  echo '{"unflagged": ["'"$UF_REPO $UF_SHA"'"]}' > "$STATE/wake.seen"
  main_at "$UF_REPO" "$UF_NEWER" 3
  trunk_runs "$UF_REPO" "$UF_NEWER" "$GREEN_RUN"
  run_prep
  [ "$(field 'd["reasons"]')" = "['unflagged']" ]
  [ "$(field 'd["unflagged"]["repos"][0]["sha"]')" = "$UF_NEWER" ]
}

@test "unflagged: an unreadable wake.seen, or one whose unflagged is not a list, is read as empty" {
  unflagged_ready
  echo 'not json' > "$STATE/wake.seen"
  run_prep
  [ "$(field 'd["reasons"]')" = "['unflagged']" ]
  echo '{"unflagged": "x"}' > "$STATE/wake.seen"
  run_prep
  [ "$(field 'd["reasons"]')" = "['unflagged']" ]
}

@test "unflagged: a repo listed under its old and new owner names is one entry" {
  promo_repos deanjstone/example_conf acme-org/example_conf
  for r in deanjstone/example_conf acme-org/example_conf; do
    main_at "$r" "$UF_SHA" 2
    trunk_runs "$r" "$UF_SHA" "$GREEN_RUN"
  done
  run_prep
  [ "$(field 'len(d["unflagged"]["repos"])')" = 1 ]
  [ "$(field 'd["unflagged"]["repos"][0]["repo"]')" = deanjstone/example_conf ]
}

@test "unflagged: a gh failure on one repo is an error line and the others are still read" {
  promo_repos deanjstone/bapp_7 "$UF_REPO"
  main_at deanjstone/bapp_7 "$UF_NEWER" 6
  : > "$STUB/main-deanjstone_bapp_7.fail"
  main_at "$UF_REPO" "$UF_SHA" 2
  : > "$STUB/main-deanjstone_bapp_7.fail"
  trunk_runs "$UF_REPO" "$UF_SHA" "$GREEN_RUN"
  run_prep
  [ "$(field '[r["repo"] for r in d["unflagged"]["repos"]]')" = "['$UF_REPO']" ]
  [ "$(field 'len(d["errors"])')" = 1 ]
  [[ "$(field 'd["errors"][0]')" == *bapp_7* ]]
}

@test "unflagged: runs that cannot be read are an error line for that repo, nothing listed" {
  unflagged_ready
  : > "$STUB/runs-$(echo "$UF_REPO" | tr / _)-$UF_SHA.fail"
  run_prep
  [ "$(field 'd["unflagged"]["repos"]')" = "[]" ]
  [ "$(field 'len(d["errors"])')" = 1 ]
}

@test "unflagged: a repo with no deploy branch is never promoted: skipped, no error line (example_conf#1484)" {
  unflagged_ready
  k=$(echo "$UF_REPO" | tr / _)
  : > "$STUB/compare-$k-deploy.fail"
  : > "$STUB/deploy-$k.fail"
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["unflagged"]["repos"]')" = "[]" ]
  [ "$(field 'd["errors"]')" = "[]" ]
  [ "$(field 'd["reasons"]')" = "[]" ]
}

@test "unflagged: a compare 404 while deploy exists is still an error line (example_conf#1484)" {
  unflagged_ready
  k=$(echo "$UF_REPO" | tr / _)
  : > "$STUB/compare-$k-deploy.fail"
  printf '{"commit": {"sha": "%s"}}\n' "$UF_SHA" > "$STUB/deploy-$k.json"
  run_prep
  [ "$(field 'd["unflagged"]["repos"]')" = "[]" ]
  [ "$(field 'len(d["errors"])')" = 1 ]
  [[ "$(field 'd["errors"][0]')" == *budget* ]]
}

@test "unflagged: a compare 404 and an unreadable deploy lookup is an error line (example_conf#1484)" {
  unflagged_ready
  k=$(echo "$UF_REPO" | tr / _)
  : > "$STUB/compare-$k-deploy.fail"
  : > "$STUB/deploy-$k.fail"
  # a 502 on the deploy lookup is not proof the branch is missing
  printf '%s\n' '#!/usr/bin/env bash' 'case "$2" in repos/*/branches/deploy|graphql) echo "HTTP 502" >&2; exit 1 ;; esac' 'exec '"$STUB"'/gh.real "$@"' > "$STUB/gh.wrap"
  mv "$STUB/gh" "$STUB/gh.real"; mv "$STUB/gh.wrap" "$STUB/gh"; chmod +x "$STUB/gh" "$STUB/gh.real"
  run_prep
  [ "$(field 'd["unflagged"]["repos"]')" = "[]" ]
  [ "$(field 'len(d["errors"])')" = 1 ]
}

@test "unflagged: a board that cannot be read leaves the step as an error: open flags are unknown" {
  unflagged_ready
  rm "$STUB/promotion-flags"
  run_prep
  [ "$status" -eq 0 ]
  [ -n "$(field 'd["unflagged"]["error"]')" ]
  [ "$(field 'd["needs_model"]')" = False ]
}

@test "unflagged: a repo list that cannot be read is an error entry and wakes nothing" {
  unflagged_ready
  unset TICK_PREP_PROMOTION_REPOS
  : > "$STUB/promo-contents.fail"
  run_prep
  [ "$status" -eq 0 ]
  [ -n "$(field 'd["unflagged"]["error"]')" ]
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'len(d["errors"])')" = 1 ]
}

@test "unflagged: with no override, the list is read from example_hub's deploy branch through gh" {
  unflagged_ready
  unset TICK_PREP_PROMOTION_REPOS
  printf '{"content": "%s", "encoding": "base64"}\n' "$(printf '# x\n%s\n' "$UF_REPO" | base64 -w0)" > "$STUB/promo-contents.json"
  run_prep
  [ "$(field 'd["reasons"]')" = "['unflagged']" ]
  grep -q 'contents/apps/example_hub/promotion-repos.txt?ref=deploy' "$STUB/gh.log"
}

# example_conf#1585: a stale local deploy copy of example_hub listed bapp_7, not atto, and hid atto's card.
@test "unflagged: a stale local example_hub checkout never wins over the deploy branch on GitHub" {
  unflagged_ready
  unset TICK_PREP_PROMOTION_REPOS
  mkdir -p "$HOME/repos/example_hub/apps/example_hub"
  printf 'deanjstone/bapp_7\n' > "$HOME/repos/example_hub/apps/example_hub/promotion-repos.txt"
  printf '{"content": "%s", "encoding": "base64"}\n' "$(printf '%s\n' "$UF_REPO" | base64 -w0)" > "$STUB/promo-contents.json"
  run_prep
  [ "$(field '[r["repo"] for r in d["unflagged"]["repos"]]')" = "['$UF_REPO']" ]
  [ "$(field 'd["errors"]')" = "[]" ]
}

@test "unflagged: TICK_PREP_PROMOTION_REPOS still names the list file for a run that must not use gh" {
  unflagged_ready
  run_prep
  [ "$(field 'd["reasons"]')" = "['unflagged']" ]
  ! grep -q 'contents/' "$STUB/gh.log"
}

@test "unflagged: the step writes no state of its own, with or without --no-state" {
  unflagged_ready
  run_prep
  [ ! -e "$STATE/unflagged.last" ]
  [ ! -e "$STATE/wake.seen" ]
}

# compare_files REPO [PATH...]: set the changed file paths in deploy...main's compare fixture.
compare_files() {
  local repo="$1"; shift
  local k; k=$(echo "$repo" | tr / _)
  python3 - "$STUB/compare-$k-deploy.json" "$@" <<'PY'
import json, sys
path = sys.argv[1]
data = json.load(open(path))
data["files"] = [{"filename": name} for name in sys.argv[2:]]
json.dump(data, open(path, "w"))
PY
}

@test "unflagged: a CI, test or README-only deploy...main range is skipped and wakes nothing (example_conf#1554)" {
  unflagged_ready
  compare_files "$UF_REPO" .github/workflows/lint.yml tests/foo.bats README.md
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["unflagged"]["repos"]')" = "[]" ]
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["reasons"]')" = "[]" ]
  [ "$(field 'd["errors"]')" = "[]" ]
}

@test "unflagged: a range with a deployable file alongside CI, test and README still wakes the model (example_conf#1554)" {
  unflagged_ready
  compare_files "$UF_REPO" .github/workflows/lint.yml README.md scripts/deploy.sh
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["reasons"]')" = "['unflagged']" ]
  [ "$(field 'd["unflagged"]["repos"][0]["repo"]')" = "$UF_REPO" ]
  [ "$(field 'd["errors"]')" = "[]" ]
}

@test "unflagged: an empty compare files list is skipped as no deploy benefit (example_conf#1554)" {
  unflagged_ready
  compare_files "$UF_REPO"
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["unflagged"]["repos"]')" = "[]" ]
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["errors"]')" = "[]" ]
}

@test "unflagged: a range at GitHub's 300-file compare cap is treated as deployable (example_conf#1554)" {
  unflagged_ready
  k=$(echo "$UF_REPO" | tr / _)
  python3 - "$STUB/compare-$k-deploy.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
data["files"] = [{"filename": ".github/f%d.yml" % i} for i in range(300)]
json.dump(data, open(sys.argv[1], "w"))
PY
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["reasons"]')" = "['unflagged']" ]
  [ "$(field 'd["unflagged"]["repos"][0]["repo"]')" = "$UF_REPO" ]
}

@test "unflagged: an unreadable compare file list never drops a candidate (example_conf#1554)" {
  unflagged_ready
  printf '%s\n' '#!/usr/bin/env bash' 'case "$1 $2" in "api repos/"*/compare/*) echo "HTTP 502" >&2; exit 1 ;; esac' 'exec '"$STUB"'/gh.real "$@"' > "$STUB/gh.wrap"
  mv "$STUB/gh" "$STUB/gh.real"; mv "$STUB/gh.wrap" "$STUB/gh"; chmod +x "$STUB/gh" "$STUB/gh.real"
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["reasons"]')" = "['unflagged']" ]
  [ "$(field 'd["unflagged"]["repos"][0]["repo"]')" = "$UF_REPO" ]
  [ "$(field 'd["errors"]')" = "[]" ]
}

# ── approval_cleared wake (example_conf#1516) ─────────────────────────────────
# A slot parked for a tool-approval prompt (note `approval waiting in T3 thread <id>`) stayed parked
# after the prompt cleared. tick-prep reads this host's T3 state for the worker thread's pending
# runtime requests and, at 0, lists the slot and wakes the model once per park.

APPROVAL_NOTE="approval waiting in T3 thread thr-1004"

# parked ISSUE HOST NOTE UPDATED-AT: one parked slot as slot_list prints it.
parked() {
  printf '{"issue":"%s","thread_id":"thr-%s","state":"parked","host":"%s","started_at":"2026-11-09T01:00:00Z","updated_at":"%s","note":"%s","pending_approvals":0,"budget_exempt":false,"ci_ref":null,"report":null}' \
    "$1" "${1##*#}" "$2" "${4:-2026-11-09T02:00:00Z}" "$3"
}
parked_slots() { echo "{\"slots\":[$(IFS=,; echo "$*")]}" > "$STUB/slots-parked.json"; }
# t3_requests THREAD STATUS...: a T3 state DB with one runtime request per STATUS on THREAD.
t3_requests() {
  local thread="$1"; shift
  python3 - "$STUB/state.sqlite" "$thread" "$@" <<'PY'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("CREATE TABLE IF NOT EXISTS orchestration_v2_projection_runtime_requests (runtime_request_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, node_id TEXT NOT NULL, provider_turn_id TEXT, kind TEXT NOT NULL, status TEXT NOT NULL, created_at TEXT NOT NULL, resolved_at TEXT, payload_json TEXT NOT NULL)")
for i, status in enumerate(sys.argv[3:]):
    db.execute("INSERT INTO orchestration_v2_projection_runtime_requests VALUES (?,?,?,?,?,?,?,?,?)",
               ("{}-{}-{}".format(sys.argv[2], status, i), sys.argv[2], "n", None, "command", status, "2026-11-09T01:30:00Z", None, "{}"))
db.commit()
PY
  export TICK_PREP_T3_DB="$STUB/state.sqlite"
}

@test "approval_cleared: a parked approval slot whose thread has no pending request wakes the model once per park" {
  parked_slots "$(parked acme-org/example_conf#1004 wsl2 "$APPROVAL_NOTE")"
  t3_requests thr-1004 resolved resolved
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["needs_model"]')" = True ]
  [ "$(field 'd["reasons"]')" = "['approval_cleared']" ]
  [ "$(field 'd["approval_cleared"]["waiting"]')" = 0 ]
  [ "$(field 'd["approval_cleared"]["cleared"][0]["issue"]')" = "acme-org/example_conf#1004" ]
  [ "$(field 'd["approval_cleared"]["cleared"][0]["thread_id"]')" = thr-1004 ]
  [ "$(field 'd["approval_cleared"]["cleared"][0]["key"]')" = "acme-org/example_conf#1004 thr-1004 2026-11-09T02:00:00Z" ]
  [ "$(field 'd["approval_cleared"]["cleared"][0]["new"]')" = True ]
  [ "$(field 'd["errors"]')" = "[]" ]
  grep -qF -- "--slots parked" "$STUB/slots.log"
}

@test "approval_cleared: a thread with a pending request stays waiting and wakes nothing" {
  parked_slots "$(parked acme-org/example_conf#1004 wsl2 "$APPROVAL_NOTE")"
  t3_requests thr-1004 resolved pending
  run_prep
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["approval_cleared"]["waiting"]')" = 1 ]
  [ "$(field 'd["approval_cleared"]["cleared"]')" = "[]" ]
}

@test "approval_cleared: an owner-question park, another host's slot and a thread with no rows are left alone" {
  parked_slots "$(parked acme-org/example_conf#1 wsl2 "needs owner: pick a name")" \
               "$(parked acme-org/example_conf#2 homelab "$APPROVAL_NOTE")"
  t3_requests thr-other resolved
  run_prep
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["approval_cleared"]["waiting"]')" = 0 ]
  [ "$(field 'd["approval_cleared"]["cleared"]')" = "[]" ]
}

@test "approval_cleared: a key already in wake.seen is not new and does not wake again" {
  parked_slots "$(parked acme-org/example_conf#1004 wsl2 "$APPROVAL_NOTE")"
  t3_requests thr-1004 resolved
  echo '{"approval_cleared": ["acme-org/example_conf#1004 thr-1004 2026-11-09T02:00:00Z"]}' > "$STATE/wake.seen"
  run_prep
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["approval_cleared"]["cleared"][0]["new"]')" = False ]
}

@test "approval_cleared: a re-park on the same thread has a new key and wakes again" {
  parked_slots "$(parked acme-org/example_conf#1004 wsl2 "$APPROVAL_NOTE" 2026-11-09T03:00:00Z)"
  t3_requests thr-1004 resolved
  echo '{"approval_cleared": ["acme-org/example_conf#1004 thr-1004 2026-11-09T02:00:00Z"]}' > "$STATE/wake.seen"
  run_prep
  [ "$(field 'd["reasons"]')" = "['approval_cleared']" ]
}

@test "approval_cleared: an unreadable T3 state is an error on the entry, not a cleared prompt" {
  parked_slots "$(parked acme-org/example_conf#1004 wsl2 "$APPROVAL_NOTE")"
  export TICK_PREP_T3_DB="$STUB/missing.sqlite"
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field '"error" in d["approval_cleared"]')" = True ]
  [ "$(field 'len(d["errors"])')" = 1 ]
}

@test "approval_cleared: a slot list that cannot be read is an error on the entry" {
  touch "$STUB/slots_fail"
  run_prep
  [ "$(field '"error" in d["approval_cleared"]')" = True ]
}

@test "approval_cleared: no approval-parked slot never opens the T3 state" {
  export TICK_PREP_T3_DB="$STUB/missing.sqlite"
  run_prep
  [ "$(field 'd["approval_cleared"]')" = "{'waiting': 0, 'cleared': []}" ]
  [ "$(field 'd["errors"]')" = "[]" ]
}


# ── worker_failed wake (example_conf#1655) ────────────────────────────────────
# A worker killed by an OOM kill sends no wake: its T3 thread goes `failed` and its slot stays `running` until a
# model tick looks. tick-prep reads the running slots' threads (this host's T3 state, or the homelab's over ssh)
# and, for a failed one, puts an `errors` line on the order and wakes the model once per failure.

OOM="Killed: out of memory."

# t3_failed THREAD ORDINAL:STATUS... [-- ERROR]: a T3 state DB where THREAD has those provider turns, the failed ones
# each carrying a failed `error` item with ERROR.
t3_failed() {
  local thread="$1"; shift
  python3 - "$STUB/state.sqlite" "$thread" "$@" <<'PY'
import json, sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("CREATE TABLE IF NOT EXISTS orchestration_v2_projection_provider_turns (provider_turn_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, provider_thread_id TEXT NOT NULL, node_id TEXT NOT NULL, run_attempt_id TEXT, ordinal INTEGER NOT NULL, status TEXT NOT NULL, started_at TEXT, completed_at TEXT, payload_json TEXT NOT NULL)")
db.execute("CREATE TABLE IF NOT EXISTS orchestration_v2_projection_turn_items (turn_item_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, run_id TEXT, node_id TEXT, provider_thread_id TEXT, provider_turn_id TEXT, parent_item_id TEXT, ordinal INTEGER NOT NULL, type TEXT NOT NULL, status TEXT NOT NULL, updated_at TEXT NOT NULL, payload_json TEXT NOT NULL, inline_work_output INTEGER NOT NULL DEFAULT 0)")
thread, specs = sys.argv[2], sys.argv[3:]
error = "Killed: out of memory."
if "--" in specs:
    error = specs[specs.index("--") + 1]
    specs = specs[:specs.index("--")]
for spec in specs:
    ordinal, status = spec.split(":")
    done = "2026-11-09T03:{:02d}:00.000Z".format(int(ordinal))
    turn = "{}-{}".format(thread, ordinal)
    db.execute("INSERT INTO orchestration_v2_projection_provider_turns VALUES (?,?,?,?,?,?,?,?,?,?)",
               (turn, thread, "p", "n", None, int(ordinal), status, done, None if status == "running" else done, "{}"))
    if status == "failed":
        db.execute("INSERT INTO orchestration_v2_projection_turn_items VALUES (?,?,?,?,?,?,?,?,?,?,?,?,0)",
                   ("item-" + turn, thread, "r", "n", "p", turn, None, int(ordinal) * 1000, "error", "failed", done,
                    json.dumps({"failure": {"message": error}})))
db.commit()
PY
  export TICK_PREP_T3_DB="$STUB/state.sqlite"
}
# wf_slot ISSUE [HOST]: one running slot as slot_list prints it, on thread thr-<issue number>.
wf_slot() {
  printf '{"issue":"%s","thread_id":"thr-%s","state":"running","host":"%s","started_at":"2026-11-09T01:00:00Z","updated_at":"2026-11-09T02:00:00Z","note":"","pending_approvals":0,"budget_exempt":false,"ci_ref":null,"report":null}' \
    "$1" "${1##*#}" "${2:-wsl2}"
}
running_slots() { echo "{\"slots\":[$(IFS=,; echo "$*")]}" > "$STUB/slots-running.json"; }
FAILED_KEY="acme-org/example_conf#1633 thr-1633 2026-11-09T03:02:00.000Z"

@test "worker_failed: a running slot whose thread failed puts the error on the order and wakes the model once" {
  running_slots "$(wf_slot acme-org/example_conf#1633)"
  t3_failed thr-1633 1:completed 2:failed
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["needs_model"]')" = True ]
  [ "$(field 'd["reasons"]')" = "['worker_failed']" ]
  [ "$(field 'd["worker_failed"]["checked"]')" = 1 ]
  [ "$(field 'd["worker_failed"]["failed"][0]["issue"]')" = "acme-org/example_conf#1633" ]
  [ "$(field 'd["worker_failed"]["failed"][0]["thread_id"]')" = thr-1633 ]
  [ "$(field 'd["worker_failed"]["failed"][0]["host"]')" = wsl2 ]
  [ "$(field 'd["worker_failed"]["failed"][0]["error"]')" = "$OOM" ]
  [ "$(field 'd["worker_failed"]["failed"][0]["failed_at"]')" = "2026-11-09T03:02:00.000Z" ]
  [ "$(field 'd["worker_failed"]["failed"][0]["key"]')" = "$FAILED_KEY" ]
  [ "$(field 'd["worker_failed"]["failed"][0]["new"]')" = True ]
  [ "$(field 'd["errors"]')" = "['worker thr-1633 failed: $OOM']" ]
  grep -qF -- "--slots running" "$STUB/slots.log"
}

@test "worker_failed: a short launch failure (<60 s) is reported as worker_failed with short_run (config#2596)" {
  running_slots "$(wf_slot acme-org/example_conf#2596)"
  python3 - "$STUB/state.sqlite" <<'PY2'
import json, sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("CREATE TABLE IF NOT EXISTS orchestration_v2_projection_provider_turns (provider_turn_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, provider_thread_id TEXT NOT NULL, node_id TEXT NOT NULL, run_attempt_id TEXT, ordinal INTEGER NOT NULL, status TEXT NOT NULL, started_at TEXT, completed_at TEXT, payload_json TEXT NOT NULL)")
db.execute("CREATE TABLE IF NOT EXISTS orchestration_v2_projection_turn_items (turn_item_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, run_id TEXT, node_id TEXT, provider_thread_id TEXT, provider_turn_id TEXT, parent_item_id TEXT, ordinal INTEGER NOT NULL, type TEXT NOT NULL, status TEXT NOT NULL, updated_at TEXT NOT NULL, payload_json TEXT NOT NULL, inline_work_output INTEGER NOT NULL DEFAULT 0)")
db.execute("INSERT INTO orchestration_v2_projection_provider_turns VALUES (?,?,?,?,?,?,?,?,?,?)",
    ("thr-2596-1","thr-2596","p","n",None,1,"failed","2026-11-09T03:00:00.000Z","2026-11-09T03:00:01.000Z","{}"))
payload={"type":"error","status":"failed","title":"Provider error","failure":{"class":"provider_error","message":"Variant unavailable for opencode/flint-v1.1-free: low"}}
db.execute("INSERT INTO orchestration_v2_projection_turn_items VALUES (?,?,?,?,?,?,?,?,?,?,?,?,0)",
    ("item-2596","thr-2596","r","n","p","thr-2596-1",None,1000,"error","failed","2026-11-09T03:00:01.000Z",json.dumps(payload)))
db.commit()
PY2
  export TICK_PREP_T3_DB="$STUB/state.sqlite"
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["reasons"]')" = "['worker_failed']" ]
  [ "$(field 'd["worker_failed"]["failed"][0]["issue"]')" = "acme-org/example_conf#2596" ]
  [ "$(field 'd["worker_failed"]["failed"][0]["short_run"]')" = True ]
  [ "$(field 'd["worker_failed"]["failed"][0]["run_seconds"]')" = 1 ]
  [ "$(field 'd["worker_failed"]["failed"][0]["new"]')" = True ]
}

@test "worker_failed: a running slot whose thread is healthy wakes nothing" {
  running_slots "$(wf_slot acme-org/example_conf#1633)"
  t3_failed thr-1633 1:failed 2:running
  run_prep
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["worker_failed"]')" = "{'checked': 1, 'failed': []}" ]
  [ "$(field 'd["errors"]')" = "[]" ]
}

@test "worker_failed: a failure already handed to a tick is not new and wakes nothing, but its error stays on the order" {
  running_slots "$(wf_slot acme-org/example_conf#1633)"
  t3_failed thr-1633 1:failed
  echo "{\"worker_failed\": [\"acme-org/example_conf#1633 thr-1633 2026-11-09T03:01:00.000Z\"]}" > "$STATE/wake.seen"
  run_prep
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["worker_failed"]["failed"][0]["new"]')" = False ]
  [ "$(field 'd["errors"]')" = "['worker thr-1633 failed: $OOM']" ]
}

@test "worker_failed: the same thread failing again later has a new key and wakes again" {
  running_slots "$(wf_slot acme-org/example_conf#1633)"
  t3_failed thr-1633 1:failed 2:completed 3:failed
  echo "{\"worker_failed\": [\"acme-org/example_conf#1633 thr-1633 2026-11-09T03:01:00.000Z\"]}" > "$STATE/wake.seen"
  run_prep
  [ "$(field 'd["reasons"]')" = "['worker_failed']" ]
}

@test "worker_failed: a homelab slot is read over ssh when TICK_PREP_SLOT_HOSTS lists homelab" {
  running_slots "$(wf_slot acme-org/example_conf#1648 homelab)"
  cat > "$STUB/ssh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$STUB/ssh.log"
case "$*" in
  *t3-thread-failed.py*) echo '{"threads":{"thr-1648":{"failed":true,"error":"Killed: out of memory.","failed_at":"2026-11-23T07:39:41.000Z"}}}' ;;
  *) echo "Already in sync — no write needed." ;;
esac
EOF
  TICK_PREP_SLOT_HOSTS="wsl2,homelab" run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["reasons"]')" = "['worker_failed']" ]
  [ "$(field 'd["worker_failed"]["failed"][0]["host"]')" = homelab ]
  [ "$(field 'd["worker_failed"]["failed"][0]["key"]')" = "acme-org/example_conf#1648 thr-1648 2026-11-23T07:39:41.000Z" ]
  grep -E -- "BatchMode=yes .*homelab .*t3-thread-failed.py .*thr-1648" "$STUB/ssh.log"
}

@test "worker_failed: a homelab slot is left alone on a host that does not list homelab" {
  running_slots "$(wf_slot acme-org/example_conf#1648 homelab)"
  t3_failed thr-1648 1:failed
  run_prep
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["worker_failed"]["checked"]')" = 0 ]
  ! grep -q "t3-thread-failed" "$STUB/ssh.log" 2>/dev/null
}

@test "worker_failed: a host that does not answer is an errors line, not a failed worker" {
  running_slots "$(wf_slot acme-org/example_conf#1648 homelab)"
  cat > "$STUB/ssh" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *t3-thread-failed.py*) echo "ssh: connect to host homelab port 22: Connection timed out" >&2; exit 255 ;;
  *) echo "Already in sync — no write needed." ;;
esac
EOF
  TICK_PREP_SLOT_HOSTS="wsl2,homelab" run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["worker_failed"]["failed"]')" = "[]" ]
  [ "$(field 'len([e for e in d["errors"] if e.startswith("worker_failed: homelab")])')" = 1 ]
}

@test "worker_failed: an unreadable local T3 state is an errors line and wakes nothing" {
  running_slots "$(wf_slot acme-org/example_conf#1633)"
  export TICK_PREP_T3_DB="$STUB/missing.sqlite"
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'len([e for e in d["errors"] if e.startswith("worker_failed: wsl2")])')" = 1 ]
}

@test "worker_failed: no running slot never opens the T3 state" {
  export TICK_PREP_T3_DB="$STUB/missing.sqlite"
  run_prep
  [ "$(field 'd["worker_failed"]')" = "{'checked': 0, 'failed': []}" ]
  [ "$(field 'd["errors"]')" = "[]" ]
}

@test "worker_failed: a slot list that cannot be read is an error on the entry" {
  touch "$STUB/slots_fail"
  run_prep
  [ "$(field '"error" in d["worker_failed"]')" = True ]
}

@test "worker_failed: a failure line is on the order even while the rate limit is low" {
  running_slots "$(wf_slot acme-org/example_conf#1633)"
  t3_failed thr-1633 1:failed
  echo '{"resources":{"core":{"limit":5000,"remaining":10,"reset":1762663020}}}' > "$STUB/rate.json"
  run_prep
  [ "$(field 'd["reasons"]')" = "['worker_failed']" ]
}

# t3_running_opencode THREAD SESSION STARTED: a running OpenCode turn in T3 state (config#2163).
t3_running_opencode() {
  python3 - "$STUB/state.sqlite" "$1" "$2" "$3" <<'PY2'
import json, sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("CREATE TABLE IF NOT EXISTS orchestration_v2_projection_threads (thread_id TEXT PRIMARY KEY, project_id TEXT, title TEXT, default_provider TEXT, runtime_mode TEXT, interaction_mode TEXT, active_provider_thread_id TEXT, created_at TEXT, updated_at TEXT, archived_at TEXT, deleted_at TEXT, payload_json TEXT, provider_instance_id TEXT, fork_run_ids_json TEXT)")
db.execute("CREATE TABLE IF NOT EXISTS orchestration_v2_projection_provider_turns (provider_turn_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, provider_thread_id TEXT NOT NULL, node_id TEXT NOT NULL, run_attempt_id TEXT, ordinal INTEGER NOT NULL, status TEXT NOT NULL, started_at TEXT, completed_at TEXT, payload_json TEXT NOT NULL)")
db.execute("CREATE TABLE IF NOT EXISTS orchestration_v2_projection_turn_items (turn_item_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, run_id TEXT, node_id TEXT, provider_thread_id TEXT, provider_turn_id TEXT, parent_item_id TEXT, ordinal INTEGER NOT NULL, type TEXT NOT NULL, status TEXT NOT NULL, updated_at TEXT NOT NULL, payload_json TEXT NOT NULL, inline_work_output INTEGER NOT NULL DEFAULT 0)")
thread, sess, started = sys.argv[2:5]
db.execute("INSERT OR REPLACE INTO orchestration_v2_projection_threads VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
           (thread, "p", "o/r#1 t", "opencode", "full-access", "default", "pt", started, started, None, None, "{}", "opencode", None))
turn_id = "provider-turn:provider:opencode:native-turn:{}%3Aattempt%3A1".format(sess)
db.execute("INSERT INTO orchestration_v2_projection_provider_turns VALUES (?,?,?,?,?,?,?,?,?,?)",
           (turn_id, thread, "pt", "n", None, 1, "running", started, None, "{}"))
db.commit()
PY2
  export TICK_PREP_T3_DB="$STUB/state.sqlite"
}

fake_budget_signals() {
  cat > "$STUB/budget-signals" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$STUB/budget.log"
[ ! -f "$STUB/budget.fail" ] || { echo "budget-signals: write failed" >&2; exit 1; }
echo '{"provider":"opencode","out_until":"2026-11-09T04:55:03Z"}'
EOF
  chmod +x "$STUB/budget-signals"
  export TICK_PREP_BUDGET_SIGNALS="$STUB/budget-signals"
}

@test "worker_failed: a running OpenCode worker refused in opencode.log wakes the model and marks opencode out (config#2163)" {
  running_slots "$(wf_slot acme-org/config#2163)"
  t3_running_opencode thr-2163 ses_2163aaa "2026-11-09T03:55:00.000Z"
  cat > "$STUB/opencode.log" <<'EOF'
timestamp=2026-11-09T03:55:03.000Z level=ERROR run=aa11bb22 message="Failed to drain Session" cause="AI.Error: Free usage limit reached. Subscribe to OpenCode Go" role=server sessionID=ses_2163aaa
EOF
  export TICK_PREP_OPENCODE_LOG="$STUB/opencode.log"
  export TICK_PREP_OPENCODE_DB="$STUB/missing-opencode.db"
  fake_budget_signals
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["needs_model"]')" = True ]
  [ "$(field 'd["reasons"]')" = "['worker_failed']" ]
  [ "$(field 'd["worker_failed"]["failed"][0]["issue"]')" = "acme-org/config#2163" ]
  [ "$(field 'd["worker_failed"]["failed"][0]["provider"]')" = "opencode" ]
  [ "$(field 'd["worker_failed"]["failed"][0]["provider_out_until"]')" = "2026-11-09T04:55:03Z" ]
  [ "$(field 'd["worker_failed"]["failed"][0]["short_run"]')" = True ]
  [ "$(field 'd["worker_failed"]["failed"][0]["run_seconds"]')" = 3 ]
  grep -qF -- "--mark-out opencode --refused-at 2026-11-09T03:55:03.000Z --retry-after-ms 3600000" "$STUB/budget.log"
}

@test "worker_failed: uses retryAfterMs from the OpenCode refusal when present (config#2163)" {
  running_slots "$(wf_slot acme-org/config#2163)"
  t3_running_opencode thr-2163 ses_2163bbb "2026-11-09T03:55:00.000Z"
  cat > "$STUB/opencode.log" <<'EOF'
ERROR 2026-11-09T03:55:03.000Z sessionID=ses_2163bbb AI_APICallError: Free usage limit reached retryAfterMs=1800000
EOF
  export TICK_PREP_OPENCODE_LOG="$STUB/opencode.log"
  export TICK_PREP_OPENCODE_DB="$STUB/missing-opencode.db"
  fake_budget_signals
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["worker_failed"]["failed"][0]["provider_out_until"]')" = "2026-11-09T04:25:03Z" ]
  grep -qF -- "--mark-out opencode --refused-at 2026-11-09T03:55:03.000Z --retry-after-ms 1800000" "$STUB/budget.log"
}

@test "worker_failed: an already-seen refusal or --no-state does not re-mark opencode out (config#2163)" {
  running_slots "$(wf_slot acme-org/config#2163)"
  t3_running_opencode thr-2163 ses_2163ccc "2026-11-09T03:55:00.000Z"
  cat > "$STUB/opencode.log" <<'EOF'
timestamp=2026-11-09T03:55:03.000Z level=ERROR run=cc11dd22 message="Failed to drain Session" cause="AI.Error: Free usage limit reached" role=server sessionID=ses_2163ccc
EOF
  export TICK_PREP_OPENCODE_LOG="$STUB/opencode.log"
  export TICK_PREP_OPENCODE_DB="$STUB/missing-opencode.db"
  fake_budget_signals
  # Dry run (--no-state) reports provider_out_until without mutating budget-signals.
  run python3 "$SCRIPT" --state-dir "$STATE" --now "$NOW" --out "$STUB/order.json" --no-state
  [ "$status" -eq 0 ]
  [ "$(field 'd["worker_failed"]["failed"][0]["provider_out_until"]')" = "2026-11-09T04:55:03Z" ]
  [ ! -e "$STUB/budget.log" ]
  # Already seen in wake.seen does not re-mark opencode out.
  echo '{"worker_failed": ["acme-org/config#2163 thr-2163 2026-11-09T03:55:03.000Z"]}' > "$STATE/wake.seen"
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["worker_failed"]["failed"][0]["new"]')" = False ]
  [ ! -e "$STUB/budget.log" ]
}

@test "worker_failed: a budget-signals --mark-out failure records an error and still lists the refused worker (config#2163)" {
  running_slots "$(wf_slot acme-org/config#2163)"
  t3_running_opencode thr-2163 ses_2163ddd "2026-11-09T03:55:00.000Z"
  cat > "$STUB/opencode.log" <<'EOF'
timestamp=2026-11-09T03:55:03.000Z level=ERROR run=dd11ee22 message="Failed to drain Session" cause="AI.Error: Free usage limit reached" role=server sessionID=ses_2163ddd
EOF
  export TICK_PREP_OPENCODE_LOG="$STUB/opencode.log"
  export TICK_PREP_OPENCODE_DB="$STUB/missing-opencode.db"
  fake_budget_signals
  touch "$STUB/budget.fail"
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["reasons"]')" = "['worker_failed']" ]
  [ "$(field 'any("could not mark opencode out" in e for e in d["errors"])')" = True ]
}


# settings_drift (example_conf#1345): `sync-settings.sh <env> --check` for each environment this host can reach.
# Local environments run the real script against a fake HOME; the other host is a fake ssh that runs the same
# script under its own fake HOME, so a stale and an in-sync live file are real files per host. Nothing here
# reaches a real ssh or gh (forbid_network_tools).
drift_world() {
  forbid_network_tools
  unset TICK_PREP_SYNC_SETTINGS
  export TICK_PREP_SSH="$STUB/ssh"
  export WINDOWS_CLAUDE_DIR="$STUB/windows-claude"
  mkdir -p "$HOME/.claude" "$WINDOWS_CLAUDE_DIR" "$STUB/remote-wsl/.claude" "$STUB/remote-wsl/winclaude" \
    "$STUB/remote-homelab/.claude" "$STUB/remote-wsl/repos" "$STUB/remote-homelab/repos"
  ln -s "$REPO_ROOT" "$STUB/remote-wsl/repos/agent-loop"
  ln -s "$REPO_ROOT" "$STUB/remote-homelab/repos/agent-loop"
  cat > "$STUB/ssh" <<'EOF3'
#!/usr/bin/env bash
echo "$*" >> "$STUB/ssh.log"
host="${@: -2:1}"
remote="${@: -1}"
[ ! -f "$STUB/ssh-down-$host" ] || { echo "ssh: connect to host $host port 22: Connection timed out" >&2; exit 255; }
case "$host" in wsl) peer=wsl2 ;; homelab) peer=homelab ;; *) echo "unknown host $host" >&2; exit 255 ;; esac
HOME="$STUB/remote-$host" SYNC_SETTINGS_HOST="$peer" WINDOWS_CLAUDE_DIR="$STUB/remote-$host/winclaude" bash -c "$remote"
EOF3
  chmod +x "$STUB/ssh"
  export TICK_PREP_SSH_WSL2=wsl TICK_PREP_SSH_HOMELAB=homelab
}

# live_file ENV DIR sync|stale: write DIR/settings.json the way sync-settings.sh leaves it (tracked keys, then the
# live-only ones), or with a permissions block that lags the tracked one.
live_file() {
  local env_dir="$1"
  case "$1" in wsl2) env_dir=wsl2 ;; homelab) env_dir=homelab ;; esac
  mkdir -p "$2"
  jq 'del(.autoMode, .model, .effortLevel, .modelSettings) + {model: "opus", effortLevel: "high"}' "$REPO_ROOT/envs/$env_dir/settings.json" > "$2/settings.json"
  if [ "$3" = stale ]; then
    jq '.permissions = {ask: ["Bash(*deploy.sh*)"]}' "$2/settings.json" > "$2/s.tmp" && mv "$2/s.tmp" "$2/settings.json"
  fi
}

# all_in_sync HOST: every live file the given tick host can see is in sync.
all_in_sync() {
  if [ "$1" = wsl2 ]; then
    live_file wsl2 "$HOME/.claude" sync
    live_file windows "$WINDOWS_CLAUDE_DIR" sync
    live_file homelab "$STUB/remote-homelab/.claude" sync
  else
    live_file homelab "$HOME/.claude" sync
    live_file wsl2 "$STUB/remote-wsl/.claude" sync
    live_file windows "$STUB/remote-wsl/winclaude" sync
  fi
}

run_drift() {
  export SYNC_SETTINGS_HOST="$1"
  run python3 "$SCRIPT" --state-dir "$STATE" --now "$NOW" --host "$1" --out "$STUB/order.json"
}

drift_verdicts() { field '[(e["env"], e["verdict"]) for e in d["settings_drift"]]'; }

# The first poll that finds a host down records when; once it has been down past SETTINGS_UNREACHABLE_HOURS (24)
# the entries are errors again, and a poll that reaches it clears the record.
# ghost_assignments (example_conf#1530): an open AFK issue assigned to the owner with no loop-state slot, idle for
# more than 30 minutes, is unassigned with a comment.

# ghost_row REPO NUMBER ASSIGNEE UPDATED MODE
ghost_row() {
  printf '{"repo":"%s","number":%s,"title":"t","url":"u","created_at":"2026-11-01T00:00:00Z","updated_at":"%s","wave":"W1","labels":[],"mode":"%s","assignees":[%s]}' \
    "$1" "$2" "$4" "${5:-AFK}" "${3:+\"$3\"}"
}

ghost_slots() { printf '{"slots":[%s]}' "$(IFS=,; echo "$*")" > "$STUB/slots-all.json"; }

@test "ghost_assignments: an assigned AFK issue with no slot is unassigned and told why; one with a slot, a fresh assignment, an unassigned, a HITL and another person's issue are left alone" {
  echo "[$(ghost_row deanjstone/argus 1 deanjstone 2026-11-09T03:00:00Z),\
$(ghost_row deanjstone/argus 2 deanjstone 2026-11-09T03:00:00Z),\
$(ghost_row deanjstone/argus 3 deanjstone 2026-11-09T03:45:00Z),\
$(ghost_row deanjstone/argus 4 '' 2026-11-09T03:00:00Z),\
$(ghost_row deanjstone/argus 5 deanjstone 2026-11-09T03:00:00Z HITL),\
$(ghost_row deanjstone/argus 6 someone-else 2026-11-09T03:00:00Z),\
$(ghost_row acme-org/example_conf 7 deanjstone 2026-11-09T03:00:00Z)]" > "$STUB/rows.json"
  ghost_slots '{"issue":"deanjstone/argus#2","state":"parked"}'
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["ghost_assignments"]["unassigned"]')" = "['deanjstone/argus#1', 'acme-org/example_conf#7']" ]
  grep -qx "issue edit 1 -R deanjstone/argus --remove-assignee deanjstone" "$STUB/gh.log"
  grep -qx "issue edit 7 -R acme-org/example_conf --remove-assignee deanjstone" "$STUB/gh.log"
  [ "$(grep -c '^issue edit' "$STUB/gh.log")" = 2 ]
  [ "$(grep -c '^issue comment' "$STUB/gh.log")" = 2 ]
  grep -q "no loop-state slot" "$STUB/comments.log"
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["reasons"]')" = "[]" ]
  [ "$(field 'd["errors"]')" = "[]" ]
}

@test "ghost_assignments: a slot recorded before the rename to config still holds its issue (example_conf#1405)" {
  echo "[$(ghost_row acme-org/config 7 deanjstone 2026-11-09T03:00:00Z),\
$(ghost_row acme-org/config 8 deanjstone 2026-11-09T03:00:00Z)]" > "$STUB/rows.json"
  ghost_slots '{"issue":"acme-org/example_conf#7","state":"parked"}'
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["ghost_assignments"]["unassigned"]')" = "['acme-org/config#8']" ]
}

@test "ghost_assignments: a launch inside the 30-minute gap (assigned, no slot yet) is left alone; exactly 30 minutes is not yet old" {
  echo "[$(ghost_row deanjstone/argus 3 deanjstone 2026-11-09T03:45:00Z),\
$(ghost_row deanjstone/argus 4 deanjstone 2026-11-09T03:30:00Z)]" > "$STUB/rows.json"
  run_prep
  [ "$(field 'd["ghost_assignments"]["unassigned"]')" = "[]" ]
  ! grep -q '^issue edit' "$STUB/gh.log"
}

@test "ghost_assignments: at most 10 a poll, the rest counted for the next one" {
  rows=""
  for n in $(seq 1 12); do rows="$rows$(ghost_row deanjstone/argus "$n" deanjstone 2026-11-09T03:00:00Z),"; done
  echo "[${rows%,}]" > "$STUB/rows.json"
  run_prep
  [ "$(field 'len(d["ghost_assignments"]["unassigned"])')" = 10 ]
  [ "$(field 'd["ghost_assignments"]["remaining"]')" = 2 ]
  [ "$(grep -c '^issue edit' "$STUB/gh.log")" = 10 ]
}

@test "ghost_assignments: pauses between issues (TICK_PREP_GHOST_PACE seconds, default 1)" {
  echo "[$(ghost_row deanjstone/argus 1 deanjstone 2026-11-09T03:00:00Z),\
$(ghost_row deanjstone/argus 2 deanjstone 2026-11-09T03:00:00Z)]" > "$STUB/rows.json"
  export TICK_PREP_GHOST_PACE=1
  start=$(date +%s.%N)
  run_prep
  end=$(date +%s.%N)
  [ "$(python3 -c "print(1 if $end - $start >= 1 else 0)")" = 1 ]
}

@test "ghost_assignments: a slot list that cannot be read changes nothing and is an error entry" {
  echo "[$(ghost_row deanjstone/argus 1 deanjstone 2026-11-09T03:00:00Z)]" > "$STUB/rows.json"
  touch "$STUB/slots_fail"
  run_prep
  [ "$status" -eq 0 ]
  [ -n "$(field 'd["ghost_assignments"]["error"]')" ]
  ! grep -q '^issue edit' "$STUB/gh.log"
  [ "$(field 'any(e.startswith("ghost_assignments") for e in d["errors"])')" = True ]
}

@test "ghost_assignments: a failed unassign is one error line, posts no comment and does not stop the rest" {
  echo "[$(ghost_row deanjstone/argus 1 deanjstone 2026-11-09T03:00:00Z),\
$(ghost_row deanjstone/argus 2 deanjstone 2026-11-09T03:00:00Z)]" > "$STUB/rows.json"
  touch "$STUB/edit-deanjstone_argus-1.fail"
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["ghost_assignments"]["unassigned"]')" = "['deanjstone/argus#2']" ]
  [ "$(field 'len([e for e in d["errors"] if e.startswith("ghost_assignments")])')" = 1 ]
  [ "$(grep -c '^issue comment' "$STUB/gh.log")" = 1 ]
}

@test "ghost_assignments: --no-state finds ghosts but unassigns none" {
  echo "[$(ghost_row deanjstone/argus 1 deanjstone 2026-11-09T03:00:00Z)]" > "$STUB/rows.json"
  run python3 "$SCRIPT" --state-dir "$STATE" --now "$NOW" --no-state --out "$STUB/order.json"
  [ "$status" -eq 0 ]
  [ "$(field 'd["ghost_assignments"]["found"]')" = 1 ]
  [ "$(field 'd["ghost_assignments"]["unassigned"]')" = "[]" ]
  ! grep -q '^issue edit' "$STUB/gh.log"
}

@test "ghost_assignments: unreadable backlog rows leave the step an error entry and touch nothing" {
  touch "$STUB/rows_fail"
  run_prep
  [ -n "$(field 'd["ghost_assignments"]["error"]')" ]
}

# ── worker_idle wake (example_conf#1910) ──────────────────────────────────────
# A resume moves a slot back to running and sends its worker nothing, so a worker that had already ended its turn
# sat idle. tick-prep lists a running worker whose latest turn ended over 10 minutes ago, with no report and no
# pending request, and wakes the model once per thread and turn end.

IDLE_KEY="acme-org/example_conf#1633 thr-1633 2026-11-09T03:01:00.000Z"

@test "worker_idle: a running slot whose worker ended its turn 59 minutes ago wakes the model once" {
  running_slots "$(wf_slot acme-org/example_conf#1633)"
  t3_failed thr-1633 1:completed
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["needs_model"]')" = True ]
  [ "$(field 'd["reasons"]')" = "['worker_idle']" ]
  [ "$(field 'd["worker_idle"]["checked"]')" = 1 ]
  [ "$(field 'd["worker_idle"]["idle"][0]["issue"]')" = "acme-org/example_conf#1633" ]
  [ "$(field 'd["worker_idle"]["idle"][0]["idle_minutes"]')" = 59 ]
  [ "$(field 'd["worker_idle"]["idle"][0]["key"]')" = "$IDLE_KEY" ]
  [ "$(field 'd["worker_idle"]["idle"][0]["new"]')" = True ]
  [ "$(field 'd["errors"]')" = "[]" ]
}

@test "worker_idle: a turn that ended under 10 minutes ago is not idle yet" {
  running_slots "$(wf_slot acme-org/example_conf#1633)"
  t3_failed thr-1633 1:completed 55:completed
  run_prep
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["worker_idle"]')" = "{'checked': 1, 'idle': []}" ]
}

@test "worker_idle: a worker with a turn still running is not idle" {
  running_slots "$(wf_slot acme-org/example_conf#1633)"
  t3_failed thr-1633 1:completed 2:running
  run_prep
  [ "$(field 'd["worker_idle"]["idle"]')" = "[]" ]
  [ "$(field 'd["needs_model"]')" = False ]
}

@test "worker_idle: a worker with a runtime request pending (a prompt it waits on) is not idle" {
  running_slots "$(wf_slot acme-org/example_conf#1633)"
  t3_failed thr-1633 1:completed
  python3 - "$STUB/state.sqlite" <<'PY'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("CREATE TABLE orchestration_v2_projection_runtime_requests (runtime_request_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, node_id TEXT NOT NULL, provider_turn_id TEXT, kind TEXT NOT NULL, status TEXT NOT NULL, created_at TEXT NOT NULL, resolved_at TEXT, payload_json TEXT NOT NULL)")
db.execute("INSERT INTO orchestration_v2_projection_runtime_requests VALUES ('req-1','thr-1633','n',NULL,'approval','pending','2026-11-09T03:02:00.000Z',NULL,'{}')")
db.commit()
PY
  run_prep
  [ "$(field 'd["worker_idle"]["idle"]')" = "[]" ]
  [ "$(field 'd["needs_model"]')" = False ]
}

@test "worker_idle: a failed worker is worker_failed's, not worker_idle's" {
  running_slots "$(wf_slot acme-org/example_conf#1633)"
  t3_failed thr-1633 1:completed 2:failed
  run_prep
  [ "$(field 'd["reasons"]')" = "['worker_failed']" ]
  [ "$(field 'd["worker_idle"]["idle"]')" = "[]" ]
}

@test "worker_idle: a slot that is not running, or that has a report, is never listed" {
  printf '{"slots":[{"issue":"acme-org/example_conf#1633","thread_id":"thr-1633","state":"awaiting_ci","host":"wsl2","report":null},{"issue":"acme-org/example_conf#1634","thread_id":"thr-1634","state":"running","host":"wsl2","report":{"outcome":"complete"}}]}' > "$STUB/slots-running.json"
  t3_failed thr-1633 1:completed
  t3_failed thr-1634 1:completed
  run_prep
  [ "$(field 'd["worker_idle"]["idle"]')" = "[]" ]
  [ "$(field 'd["needs_model"]')" = False ]
}

@test "worker_idle: a key already handed to a tick is not new and wakes nothing" {
  running_slots "$(wf_slot acme-org/example_conf#1633)"
  t3_failed thr-1633 1:completed
  echo "{\"worker_idle\": [\"$IDLE_KEY\"]}" > "$STATE/wake.seen"
  run_prep
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["worker_idle"]["idle"][0]["new"]')" = False ]
}

@test "worker_idle: the same worker idle again after a later turn has a new key and wakes again" {
  running_slots "$(wf_slot acme-org/example_conf#1633)"
  t3_failed thr-1633 1:completed 2:completed
  echo "{\"worker_idle\": [\"$IDLE_KEY\"]}" > "$STATE/wake.seen"
  run_prep
  [ "$(field 'd["reasons"]')" = "['worker_idle']" ]
  [ "$(field 'd["worker_idle"]["idle"][0]["key"]')" = "acme-org/example_conf#1633 thr-1633 2026-11-09T03:02:00.000Z" ]
}

# ── worker_stalled (config#2128) ─────────────────────────────────────────────
# 8 Dec 2026: a worker's first turn hung in `running` after its final message, and the CI wake queued behind it
# for 19 minutes. worker_idle reads only ended turns, so tick-prep lists a running turn with no new item for 10
# minutes while another run of the thread is queued behind it.

# t3_queued THREAD COUNT: COUNT runs queued behind the thread's active run in this host's T3 state.
t3_queued() {
  python3 - "$STUB/state.sqlite" "$1" "$2" <<'PY'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("CREATE TABLE IF NOT EXISTS orchestration_v2_projection_runs (run_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, ordinal INTEGER NOT NULL, provider TEXT NOT NULL, provider_thread_id TEXT, status TEXT NOT NULL, requested_at TEXT NOT NULL, completed_at TEXT, payload_json TEXT NOT NULL)")
for i in range(int(sys.argv[3])):
    db.execute("INSERT INTO orchestration_v2_projection_runs VALUES (?,?,?,?,?,?,?,?,?)",
               ("{}-queued-{}".format(sys.argv[2], i), sys.argv[2], 100 + i, "p", "p", "queued", "2026-11-09T03:30:00Z", None, "{}"))
db.commit()
PY
  export TICK_PREP_T3_DB="$STUB/state.sqlite"
}

STALLED_KEY="acme-org/example_conf#1633 thr-1633 2026-11-09T03:02:00.000Z"

@test "worker_stalled: a running turn with no item for 58 minutes and a run queued behind it wakes the model once" {
  running_slots "$(wf_slot acme-org/example_conf#1633)"
  t3_failed thr-1633 1:completed 2:running
  t3_queued thr-1633 1
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["needs_model"]')" = True ]
  [ "$(field 'd["reasons"]')" = "['worker_stalled']" ]
  [ "$(field 'd["worker_stalled"]["checked"]')" = 1 ]
  [ "$(field 'd["worker_stalled"]["stalled"][0]["issue"]')" = "acme-org/example_conf#1633" ]
  [ "$(field 'd["worker_stalled"]["stalled"][0]["stalled_minutes"]')" = 58 ]
  [ "$(field 'd["worker_stalled"]["stalled"][0]["queued_runs"]')" = 1 ]
  [ "$(field 'd["worker_stalled"]["stalled"][0]["key"]')" = "$STALLED_KEY" ]
  [ "$(field 'd["worker_stalled"]["stalled"][0]["new"]')" = True ]
  [ "$(field 'd["worker_idle"]["idle"]')" = "[]" ]
  [ "$(field 'd["errors"]')" = "[]" ]
}

@test "worker_stalled: a running turn with nothing queued behind it is not stalled" {
  running_slots "$(wf_slot acme-org/example_conf#1633)"
  t3_failed thr-1633 1:completed 2:running
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["worker_stalled"]["stalled"]')" = "[]" ]
  [ "$(field 'd["reasons"]')" = "[]" ]
}

@test "worker_stalled: a running turn that produced an item 1 minute ago is not stalled" {
  running_slots "$(wf_slot acme-org/example_conf#1633)"
  t3_failed thr-1633 1:completed 59:running
  t3_queued thr-1633 1
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["worker_stalled"]["stalled"]')" = "[]" ]
}

@test "worker_stalled: a key already handed to a tick is not new and wakes nothing" {
  running_slots "$(wf_slot acme-org/example_conf#1633)"
  t3_failed thr-1633 1:completed 2:running
  t3_queued thr-1633 1
  echo "{\"worker_stalled\": [\"$STALLED_KEY\"]}" > "$STATE/wake.seen"
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["worker_stalled"]["stalled"][0]["new"]')" = False ]
  [ "$(field 'd["reasons"]')" = "[]" ]
}

# ── worker_idle waiting on CI (config#2130) ──────────────────────────────────
# 8 Dec 2026: a worker idle for 12 minutes was listed while its own PR watch awaited checks still IN_PROGRESS.
# A worker whose open PR for the issue has a check queued or running is waiting on CI, not idle.

WAIT_ISSUE="acme-org/config#2130"
WAIT_KEY="$WAIT_ISSUE thr-2130 2026-11-09T03:01:00.000Z"

open_pr_fixture() {
  printf '%s' "$1" > "$STUB/open-prs-acme-org_config.json"
}

@test "worker_idle: a worker whose open PR for its issue has a check still running is not idle" {
  running_slots "$(wf_slot $WAIT_ISSUE)"
  t3_failed thr-2130 1:completed
  open_pr_fixture '[{"number":547,"body":"Refs #2130\n","statusCheckRollup":[{"name":"lint","status":"COMPLETED","conclusion":"SUCCESS"},{"name":"shell-suites","status":"IN_PROGRESS","conclusion":""}]}]'
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["worker_idle"]["idle"]')" = "[]" ]
  [ "$(field 'd["worker_idle"]["checked"]')" = 1 ]
  [ "$(field 'd["errors"]')" = "[]" ]
}

@test "worker_idle: a check queued behind a legacy commit status (PENDING) also keeps the worker off the idle list" {
  running_slots "$(wf_slot $WAIT_ISSUE)"
  t3_failed thr-2130 1:completed
  open_pr_fixture '[{"number":547,"body":"Refs #2130\n","statusCheckRollup":[{"context":"deploy","state":"PENDING"}]}]'
  run_prep
  [ "$(field 'd["worker_idle"]["idle"]')" = "[]" ]
}

@test "worker_idle: an open PR whose checks have all completed does not hide the idle worker" {
  running_slots "$(wf_slot $WAIT_ISSUE)"
  t3_failed thr-2130 1:completed
  open_pr_fixture '[{"number":547,"body":"Refs #2130\n","statusCheckRollup":[{"name":"lint","status":"COMPLETED","conclusion":"SUCCESS"}]}]'
  run_prep
  [ "$(field 'd["worker_idle"]["idle"][0]["issue"]')" = "$WAIT_ISSUE" ]
}

@test "worker_idle: a running open PR that names another issue does not hide this worker" {
  running_slots "$(wf_slot $WAIT_ISSUE)"
  t3_failed thr-2130 1:completed
  open_pr_fixture '[{"number":548,"body":"Refs #21300\n","statusCheckRollup":[{"name":"lint","status":"IN_PROGRESS","conclusion":""}]}]'
  run_prep
  [ "$(field 'd["worker_idle"]["idle"][0]["issue"]')" = "$WAIT_ISSUE" ]
}

# ── worker_idle actionable rows (config#2474) ─────────────────────────────────
# 17 Dec 2026: an idle worker whose PR had merged, and another whose blocker had closed, sat on `new: false` rows
# for over an hour because the key was handed to one tick and never raised again. A row whose PR merged or whose
# blocker closed is `actionable`, and wakes again every 30 minutes until the slot is closed or the worker resumes.

ACT_ISSUE="acme-org/config#2467"
ACT_KEY="$ACT_ISSUE thr-2467 2026-11-09T03:01:00.000Z"

merged_pr_fixture() {
  printf '[{"number":2473,"mergedAt":"%s","body":"Refs #2467\\n"},{"number":2400,"mergedAt":"2026-11-09T03:30:00Z","body":"Refs #24670"}]' "$1" \
    > "$STUB/merged-prs-acme-org_config.json"
}

@test "worker_idle: a worker whose PR merged is actionable and wakes again after its key was handed over" {
  running_slots "$(wf_slot $ACT_ISSUE)"
  t3_failed thr-2467 1:completed
  merged_pr_fixture 2026-11-09T02:30:00Z
  echo "{\"worker_idle\": [\"$ACT_KEY\"]}" > "$STATE/wake.seen"
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["reasons"]')" = "['worker_idle']" ]
  [ "$(field 'd["worker_idle"]["idle"][0]["actionable"]')" = "pr_merged" ]
  [ "$(field 'd["worker_idle"]["idle"][0]["new"]')" = True ]
  [[ "$(field 'd["worker_idle"]["idle"][0]["key"]')" == "$ACT_KEY pr_merged "* ]]
  [ "$(field 'd["errors"]')" = "[]" ]
}

@test "worker_idle: an actionable row is not new again inside its 30-minute bucket, and is after it" {
  running_slots "$(wf_slot $ACT_ISSUE)"
  t3_failed thr-2467 1:completed
  merged_pr_fixture 2026-11-09T02:30:00Z
  run_prep
  key=$(field 'd["worker_idle"]["idle"][0]["key"]')
  echo "{\"worker_idle\": [\"$key\"]}" > "$STATE/wake.seen"
  run_prep
  [ "$(field 'd["worker_idle"]["idle"][0]["new"]')" = False ]
  [ "$(field 'd["needs_model"]')" = False ]
  run python3 "$SCRIPT" --state-dir "$STATE" --now "2026-11-09T04:31:00Z" --out "$STUB/order.json"
  [ "$status" -eq 0 ]
  [ "$(field 'd["worker_idle"]["idle"][0]["actionable"]')" = "pr_merged" ]
  [ "$(field 'd["worker_idle"]["idle"][0]["new"]')" = True ]
}

@test "worker_idle: a merged PR that names another issue, or merged before the slot started, is not actionable" {
  running_slots "$(wf_slot $ACT_ISSUE)"
  t3_failed thr-2467 1:completed
  merged_pr_fixture 2026-11-09T00:30:00Z
  echo "{\"worker_idle\": [\"$ACT_KEY\"]}" > "$STATE/wake.seen"
  run_prep
  [ "$(field 'd["worker_idle"]["idle"][0]["actionable"]')" = None ]
  [ "$(field 'd["worker_idle"]["idle"][0]["new"]')" = False ]
  [ "$(field 'd["needs_model"]')" = False ]
}

@test "worker_idle: a slot's PR URL is read directly" {
  running_slots "$(wf_slot $ACT_ISSUE | sed 's#"ci_ref":null#"ci_ref":"https://github.com/acme-org/config/pull/2473"#')"
  t3_failed thr-2467 1:completed
  echo '{"state":"MERGED"}' > "$STUB/prview-https:__github.com_acme-org_config_pull_2473.json"
  run_prep
  [ "$(field 'd["worker_idle"]["idle"][0]["actionable"]')" = "pr_merged" ]
  [ ! -e "$STUB/prlist-merged.log" ]
}

@test "worker_idle: a worker whose blocker closed after it went idle is actionable" {
  running_slots "$(wf_slot acme-org/config#2462)"
  t3_failed thr-2462 1:completed
  echo '[{"number":2461,"state":"closed","closed_at":"2026-11-09T03:38:00Z"}]' > "$STUB/blockers-acme-org_config-2462.json"
  echo "{\"worker_idle\": [\"acme-org/config#2462 thr-2462 2026-11-09T03:01:00.000Z\"]}" > "$STATE/wake.seen"
  run_prep
  [ "$(field 'd["reasons"]')" = "['worker_idle']" ]
  [ "$(field 'd["worker_idle"]["idle"][0]["actionable"]')" = "blocker_closed" ]
  [ "$(field 'd["worker_idle"]["idle"][0]["new"]')" = True ]
}

@test "worker_idle: a worker still waiting (a blocker open, or closed before it went idle) is not raised again" {
  running_slots "$(wf_slot acme-org/config#2462)"
  t3_failed thr-2462 1:completed
  echo "{\"worker_idle\": [\"acme-org/config#2462 thr-2462 2026-11-09T03:01:00.000Z\"]}" > "$STATE/wake.seen"
  echo '[{"number":2461,"state":"closed","closed_at":"2026-11-09T03:38:00Z"},{"number":2460,"state":"open","closed_at":null}]' > "$STUB/blockers-acme-org_config-2462.json"
  run_prep
  [ "$(field 'd["worker_idle"]["idle"][0]["actionable"]')" = None ]
  [ "$(field 'd["needs_model"]')" = False ]
  echo '[{"number":2461,"state":"closed","closed_at":"2026-11-09T02:00:00Z"}]' > "$STUB/blockers-acme-org_config-2462.json"
  run_prep
  [ "$(field 'd["worker_idle"]["idle"][0]["actionable"]')" = None ]
  [ "$(field 'd["needs_model"]')" = False ]
}

@test "worker_idle: a failed PR or blocker read is an errors line and leaves the row as it was" {
  running_slots "$(wf_slot $ACT_ISSUE)"
  t3_failed thr-2467 1:completed
  touch "$STUB/merged-prs-acme-org_config.fail" "$STUB/blockers-acme-org_config-2467.fail"
  run_prep
  [ "$(field 'd["worker_idle"]["idle"][0]["actionable"]')" = None ]
  [ "$(field 'd["worker_idle"]["idle"][0]["key"]')" = "$ACT_KEY" ]
  [ "$(field 'len([e for e in d["errors"] if e.startswith("worker_idle")])')" = 2 ]
}

# ── snoozed: the slot threads that wait (example_conf#1770) ────────────────────
# The owner decision (27 Nov 2026 ~07:37 AEDT). tick-prep lists every slot that waits, with the T3
# snooze its thread carries, and scripts/snooze-waiting-threads.sh turns that list into the plan the tick
# applies. A snoozed thread is waiting on purpose, never idle.

# all_slots SLOT...: the `--slots all` list, which the snoozed step reads once for every state.
all_slots() { echo "{\"slots\":[$(IFS=,; echo "$*")]}" > "$STUB/slots-all.json"; }
# t3_state [THREAD UNTIL]: a T3 state DB, with THREAD carrying the snooze `snoozedUntil` UNTIL when both
# are given. The host's state has to open for a slot to be listed at all, and a thread it does not know
# reads as unknown with no snooze: CI has no T3CODE_HOME, so a test that leaned on the default path passed
# only on a machine whose own state exists (example_conf#1770).
t3_state() {
  python3 - "$STUB/state.sqlite" "${1:-}" "${2:-}" <<'PY'
import json, sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("CREATE TABLE IF NOT EXISTS orchestration_v2_projection_provider_turns (provider_turn_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, provider_thread_id TEXT NOT NULL, node_id TEXT NOT NULL, run_attempt_id TEXT, ordinal INTEGER NOT NULL, status TEXT NOT NULL, started_at TEXT, completed_at TEXT, payload_json TEXT NOT NULL)")
db.execute("CREATE TABLE IF NOT EXISTS orchestration_v2_projection_threads (thread_id TEXT PRIMARY KEY, project_id TEXT, title TEXT, default_provider TEXT, runtime_mode TEXT, interaction_mode TEXT, active_provider_thread_id TEXT, created_at TEXT, updated_at TEXT, archived_at TEXT, deleted_at TEXT, payload_json TEXT, provider_instance_id TEXT, fork_run_ids_json TEXT)")
if sys.argv[2]:
    db.execute("INSERT OR REPLACE INTO orchestration_v2_projection_threads VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
               (sys.argv[2], "p", "acme-org/example_conf#1 t", None, None, None, None,
                "2026-11-09T01:00:00.000Z", "2026-11-09T02:00:00.000Z", None, None,
                json.dumps({"snoozedUntil": sys.argv[3]}), None, None))
db.commit()
PY
  export TICK_PREP_T3_DB="$STUB/state.sqlite"
}
t3_snoozed() { t3_state "$1" "$2"; }
t3_empty() { t3_state; }
ready_slot() {
  printf '{"issue":"%s","thread_id":"thr-%s","state":"ready","host":"wsl2","started_at":"2026-11-09T01:00:00Z","updated_at":"2026-11-09T02:00:00Z","note":"owner answered: https://x/1","pending_approvals":0,"budget_exempt":false,"ci_ref":null,"report":null}' \
    "$1" "${1##*#}"
}

@test "snoozed: a parked slot is never listed, so no snooze is planned for it (config#2882)" {
  t3_empty
  all_slots "$(parked acme-org/example_conf#1 wsl2 'needs owner: pick a name')"
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["reasons"]')" = "[]" ]
  [ "$(field 'd["snoozed"]["checked"]')" = 1 ]
  [ "$(field 'd["snoozed"]["slots"]')" = "[]" ]
  [ "$(field 'd["errors"]')" = "[]" ]
}

@test "snoozed: a parked slot whose thread T3 shows snoozed is not listed either (config#2882)" {
  all_slots "$(parked acme-org/example_conf#1 wsl2 'needs owner: pick a name')"
  t3_snoozed thr-1 2026-11-16T04:00:00.000Z
  run_prep
  [ "$(field 'd["snoozed"]["slots"]')" = "[]" ]
}

@test "snoozed: a blocked parked slot whose snooze came due is not listed for a re-snooze (config#2882)" {
  all_slots "$(parked acme-org/example_conf#1 wsl2 'blocked by acme-org/example_conf#2')"
  t3_snoozed thr-1 2026-11-09T03:00:00.000Z
  run_prep
  [ "$(field 'd["snoozed"]["slots"]')" = "[]" ]
}

# planned: the planner's rows for the work order just built, with the snoozes read as the tick's own.
planned() {
  jq -c '.snoozed.slots' "$STUB/order.json" |
    SNOOZE_RECORD="$STUB/snoozes.json" "$REPO_ROOT/scripts/snooze-waiting-threads.sh" --now "$NOW"
}

@test "snoozed: a ready slot is listed with its state, and the planner never resumes it (config#2243)" {
  all_slots "$(ready_slot acme-org/example_conf#1)"
  t3_snoozed thr-1 2026-11-16T04:00:00.000Z
  run_prep
  [ "$(field 'd["snoozed"]["slots"][0]["state"]')" = ready ]
  [ "$(field 'd["snoozed"]["slots"][0]["wait"]')" = none ]
  [ "$(field 'd["snoozed"]["slots"][0]["blocker_open"]')" = False ]
  [ "$(field 'd["snoozed"]["slots"][0]["snoozed"]')" = True ]
  run planned
  [ "$status" -eq 0 ]
  [ "$output" = $'keep\tthr-1\t-\tacme-org/example_conf#1\twsl2' ]
}

@test "snoozed: an approval-waiting park is not listed, so no planner row exists for it (config#2243, config#2882)" {
  t3_empty
  all_slots "$(parked acme-org/example_conf#1 wsl2 'approval waiting in T3 thread thr-1: ls')"
  run_prep
  [ "$(field 'd["snoozed"]["slots"]')" = "[]" ]
}

@test "snoozed: an awaiting_ci slot is not listed and its CI is not read (config#2882)" {
  all_slots "$(slot deanjstone/argus#10 wsl2 "$AWAIT_PR")" "$(wf_slot acme-org/example_conf#1633)"
  pr_checks "$AWAIT_PR" '[{"__typename":"CheckRun","name":"Lint","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"u"}]'
  t3_snoozed thr-10 2026-11-09T06:00:00.000Z
  run_prep
  [ "$(field 'd["snoozed"]["checked"]')" = 2 ]
  [ "$(field 'd["snoozed"]["slots"]')" = "[]" ]
}

@test "snoozed: unreadable CI for an awaiting_ci slot is not an error, because the slot is never listed (config#2882)" {
  t3_empty
  all_slots "$(slot deanjstone/argus#10 wsl2 "$AWAIT_PR")"
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["snoozed"]["slots"]')" = "[]" ]
  [ "$(field 'd["errors"]')" = "[]" ]
}

@test "snoozed: a host whose T3 state cannot be read is left out, adds no line and the other steps report the read" {
  all_slots "$(ready_slot acme-org/example_conf#1)"
  export TICK_PREP_T3_DB="$STUB/missing.sqlite"
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["snoozed"]["checked"]')" = 0 ]
  [ "$(field 'd["snoozed"]["slots"]')" = "[]" ]
  [ "$(field 'd["errors"]')" = "[]" ]
}

@test "worker_idle: a snoozed worker is waiting, not idle" {
  running_slots "$(wf_slot acme-org/example_conf#1633)"
  all_slots "$(wf_slot acme-org/example_conf#1633)"
  t3_failed thr-1633 1:completed
  t3_snoozed thr-1633 2026-11-16T04:00:00.000Z
  run_prep
  [ "$(field 'd["worker_idle"]["idle"]')" = "[]" ]
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["snoozed"]["slots"][0]["snoozed"]')" = True ]
}

# ── rate_limit: a floor under the shared gh token's core quota (example_conf#1610) ───────────────
# One token's 5,000/h REST quota is spent by every agent on the host. tick-prep reads `gh api rate_limit`
# (it costs no core quota) and, below TICK_PREP_RATE_FLOOR (default 500), skips the reads that can wait
# (map_close, trunk_health, ghost_assignments, unflagged) and says so in `rate_limit.line`. The rows,
# the flag watch and awaiting_ci still run: they are what keeps a slot moving.

# quota REMAINING [RESET]: what `gh api rate_limit` answers
quota() {
  printf '{"resources":{"core":{"limit":5000,"remaining":%s,"reset":%s}}}\n' "$1" "${2:-1762663020}" > "$STUB/rate.json"
}

# Rows and slots that give every skippable step something to do: a finished map, a ghost, a PR awaiting CI.
rate_fixture() {
  echo "[$(row deanjstone/argus 3 2026-11-01T00:00:00Z W1 '["wayfinder:map"]' map),\
$(ghost_row deanjstone/argus 9 deanjstone 2026-11-09T03:00:00Z)]" > "$STUB/rows.json"
  echo '{"sub_issues_summary":{"total":2,"completed":2},"body":""}' > "$STUB/summaryrepos_deanjstone_argus_issues_3.json"
  AWAIT_PR="https://github.com/deanjstone/argus/pull/77"
  slots "$(slot deanjstone/argus#10 wsl2 "$AWAIT_PR")"
  pr_checks "$AWAIT_PR" '[{"__typename":"CheckRun","name":"Lint","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"u"}]'
}

@test "rate_limit: with quota to spare the entry says so and every step runs" {
  rate_fixture
  quota 4000
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["rate_limit"]["remaining"]')" = 4000 ]
  [ "$(field 'd["rate_limit"]["limit"]')" = 5000 ]
  [ "$(field 'd["rate_limit"]["floor"]')" = 500 ]
  [ "$(field 'd["rate_limit"]["low"]')" = False ]
  [ "$(field '[c["ref"] for c in d["map_close"]["candidates"]]')" = "['deanjstone/argus#3']" ]
  [ "$(field 'd["ghost_assignments"]["unassigned"]')" = "['deanjstone/argus#9']" ]
  [ "$(field 'd["awaiting_ci"]["done"][0]["result"]')" = green ]
}

@test "rate_limit: below the floor map_close, trunk_health, ghost_assignments and the promotion step are skipped and the status says so" {
  rate_fixture
  plain_record 2026-11-12T00:00:00Z '[]'
  repolist "deanjstone/argus@2026-11-08T00:00:00Z"
  printf 'deanjstone/argus\n' > "$STUB/promotion-repos.txt"
  quota 120 1762663020
  run python3 "$SCRIPT" --state-dir "$STATE" --now "$NOW" --out "$STUB/order.json" --directives "$STUB/directives.json"
  [ "$status" -eq 0 ]
  [ "$(field 'd["rate_limit"]["low"]')" = True ]
  [ "$(field 'd["rate_limit"]["remaining"]')" = 120 ]
  [ "$(field 'd["map_close"]')" = "{'skipped': 'rate_limit'}" ]
  [ "$(field 'd["trunk_health"]')" = "{'skipped': 'rate_limit'}" ]
  [ "$(field 'd["ghost_assignments"]')" = "{'skipped': 'rate_limit'}" ]
  [ "$(field 'd["unflagged"]')" = "{'skipped': 'rate_limit'}" ]
  [ "$(field 'd["rate_limit"]["skipped"]')" = "['map_close', 'trunk_health', 'ghost_assignments', 'unflagged', 'stale_flag']" ]
  [[ "$(field 'd["rate_limit"]["line"]')" == "GitHub core quota low: 120 of 5000 left, resets "*" AEDT; skipped map_close, trunk_health, ghost_assignments, unflagged, stale_flag" ]]
  ! grep -q 'issues/3$\|^issue edit\|^repo list\|branches/main' "$STUB/gh.log"
  [ "$(field 'd["needs_model"]')" = True ]
  [ "$(field 'd["reasons"]')" = "['awaiting_ci_done']" ]
  [ "$(field 'd["errors"]')" = "[]" ]
}

@test "rate_limit: below the floor the rows, the flag watch and awaiting_ci still run" {
  rate_fixture
  quota 120
  run_prep
  [ "$(field '"error" in d["wave_check"]')" = False ]
  [ "$(field 'd["flags"]["open"]')" = "[]" ]
  [ "$(field 'd["awaiting_ci"]["done"][0]["result"]')" = green ]
  grep -q '^pr view .* --json statusCheckRollup' "$STUB/gh.log"
}

@test "rate_limit: exactly the floor still runs the skippable steps; one under skips them" {
  rate_fixture
  quota 500
  run_prep
  [ "$(field 'd["rate_limit"]["low"]')" = False ]
  [ "$(field 'len(d["map_close"]["candidates"])')" = 1 ]
  quota 499
  run_prep
  [ "$(field 'd["rate_limit"]["low"]')" = True ]
  [ "$(field 'd["map_close"]')" = "{'skipped': 'rate_limit'}" ]
}

@test "rate_limit: TICK_PREP_RATE_FLOOR moves the floor" {
  rate_fixture
  quota 800
  TICK_PREP_RATE_FLOOR=1000 run_prep
  [ "$(field 'd["rate_limit"]["floor"]')" = 1000 ]
  [ "$(field 'd["rate_limit"]["low"]')" = True ]
  TICK_PREP_RATE_FLOOR=0 run_prep
  [ "$(field 'd["rate_limit"]["low"]')" = False ]
}

@test "rate_limit: a quota that cannot be read is an entry error, not a skip, and the steps run" {
  rate_fixture
  touch "$STUB/rate.fail"
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field '"error" in d["rate_limit"]')" = True ]
  [ "$(field 'len(d["map_close"]["candidates"])')" = 1 ]
}

@test "rate_limit: the quota is read once per pass, with gh api rate_limit" {
  quota 4000
  run_prep
  [ "$(cat "$STUB/rate.log")" = "api rate_limit" ]
}

# ── the loop token and the quota ledger (example_conf#1698) ──────────────────────────────────────────
# The tick's gh reads use the loop's second token when the host has one (hooks/gh-loop-env.sh), so they
# spend their own 5,000/h. Each pass also appends one line to <state>/gh-quota.log: the quota it saw, the
# floor, what it skipped and how many gh calls it made, by kind. A work order keeps only the latest
# quota, so without the ledger there was no way to say afterwards whether the floor fired or who spent it.

@test "loop token: every gh call of a pass carries ARGUS_CONFIG_GH_LOOP_TOKEN as GH_TOKEN" {
  rate_fixture
  quota 4000
  ARGUS_CONFIG_GH_LOOP_TOKEN=loop-token-fixture run_prep
  [ "$status" -eq 0 ]
  [ -s "$STUB/token.log" ]
  [ "$(sort -u "$STUB/token.log")" = loop-token-fixture ]
}

@test "loop token: with none set the calls keep whatever token the caller had" {
  rate_fixture
  quota 4000
  GH_TOKEN=owner-token run_prep
  [ "$(sort -u "$STUB/token.log")" = owner-token ]
}

@test "loop token: the order never carries the token" {
  rate_fixture
  quota 4000
  ARGUS_CONFIG_GH_LOOP_TOKEN=loop-token-fixture run_prep
  ! grep -q loop-token-fixture "$STUB/order.json"
  ! grep -q loop-token-fixture "$STATE/gh-quota.log"
}

# ledger_field N EXPR: field EXPR of line N (1-based) of gh-quota.log, as `d`.
ledger_field() { python3 -c 'import json,sys; d=json.loads(open(sys.argv[1]).read().splitlines()[int(sys.argv[2])-1]); print(eval(sys.argv[3], {}, {"d": d}))' "$STATE/gh-quota.log" "$1" "$2"; }

@test "ledger: a pass appends one line with the quota, the floor and its own gh calls by kind" {
  rate_fixture
  printf '{"resources":{"core":{"limit":5000,"remaining":4000,"used":1000,"reset":1762663020}}}\n' > "$STUB/rate.json"
  run_prep
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$STATE/gh-quota.log")" -eq 1 ]
  [ "$(ledger_field 1 'd["caller"]')" = tick-prep ]
  [ "$(ledger_field 1 'd["at"]')" = "$NOW" ]
  [ "$(ledger_field 1 'd["remaining"]')" = 4000 ]
  [ "$(ledger_field 1 'd["used"]')" = 1000 ]
  [ "$(ledger_field 1 'd["floor"]')" = 500 ]
  [ "$(ledger_field 1 'd["low"]')" = False ]
  [ "$(ledger_field 1 'd["skipped"]')" = "[]" ]
  # gh.log holds every call that spends core quota (rate_limit is logged apart): the ledger counts the same ones.
  [ "$(ledger_field 1 'd["gh_calls"]')" = "$(wc -l < "$STUB/gh.log")" ]
  [ "$(ledger_field 1 'sum(d["calls"].values())')" = "$(wc -l < "$STUB/gh.log")" ]
  [ "$(ledger_field 1 'any(k.startswith("gh ") for k in d["calls"])')" = True ]
}

@test "ledger: a pass below the floor records that it skipped, which is how to see the floor fired" {
  rate_fixture
  quota 120
  run_prep
  [ "$(ledger_field 1 'd["low"]')" = True ]
  [ "$(ledger_field 1 'd["skipped"]')" = "['map_close', 'trunk_health', 'ghost_assignments', 'unflagged', 'stale_flag']" ]
  [ "$(ledger_field 1 'd["remaining"]')" = 120 ]
}

@test "ledger: each pass adds a line, and a quota that cannot be read is a line with no figures" {
  quota 4000
  run_prep
  touch "$STUB/rate.fail"
  run_prep
  [ "$(wc -l < "$STATE/gh-quota.log")" -eq 2 ]
  [ "$(ledger_field 2 '"error" in d')" = True ]
  [ "$(ledger_field 2 '"remaining" in d')" = False ]
}

@test "ledger: a dry run (--no-state) writes none" {
  quota 4000
  run python3 "$SCRIPT" --state-dir "$STATE" --now "$NOW" --out "$STUB/order.json" --no-state
  [ "$status" -eq 0 ]
  [ ! -e "$STATE/gh-quota.log" ]
}

@test "ledger: it is private and keeps to its line cap" {
  quota 4000
  for i in $(seq 1 12); do echo '{"at":"2026-11-01T00:00:00Z","caller":"old"}' >> "$STATE/gh-quota.log"; done
  TICK_PREP_LEDGER_LINES=10 run_prep
  [ "$(wc -l < "$STATE/gh-quota.log")" -le 10 ]
  [ "$(ledger_field "$(wc -l < "$STATE/gh-quota.log")" 'd["caller"]')" = tick-prep ]
  [ "$(stat -c %a "$STATE/gh-quota.log")" = 600 ]
}

# --- overnight (example_conf#1510): one wake per day, after the homelab session-tasks run -------------

OV_NOW="2026-11-24T20:00:00Z"   # 07:00 AEDT, 25 Nov 2026
OV_KEY="overnight 2026-11-25"

# ov_fixture: a finished session-tasks run, an open consolidation PR, a briefing with two flags,
# one new star and one new capture file; every source answers.
ov_fixture() {
  mkdir -p "$STUB/session-logs" "$STUB/briefings" "$STUB/inbox"
  export TICK_PREP_SESSION_LOGS="$STUB/session-logs" TICK_PREP_CAPTURE_DIR="$STUB/inbox" TICK_PREP_OVERNIGHT_FROM_HOUR=4
  cat > "$STUB/session-logs/2026-11-25.log" <<'LOG'
=== daily-briefing-collect (2026-11-25T04:01:00+11:00) ===
✅ not a heartbeat line, an earlier section

=== heartbeat (2026-11-25T04:40:00+11:00) ===
✅ t3-api — canary ok
❌ memory-consolidation — failed, see /home/example/.argus/session-tasks-daily-logs/2026-11-25.log
ℹ️ board-sweep — nothing to place
⚠️ repo-sync — ~/repos/agent-loop is 2 commit(s) behind origin/main

LOG
  echo '[{"number":412,"url":"https://github.com/deanjstone/example_memory/pull/412","createdAt":"2026-11-20T01:00:00Z"}]' > "$STUB/consolidation-pr.json"
  python3 - "$STUB/manifest.b64" <<'PY'
import base64, json, sys
entries = [{"id": "a", "state": "proposed"}, {"id": "b", "state": "needs-judgment"}, {"id": "c", "state": "applied"}, {"id": "d", "state": "rejected"}]
open(sys.argv[1], "w").write(base64.b64encode(json.dumps(entries).encode()).decode() + "\n")
PY
  cat > "$STUB/briefings/2026-11-25" <<'JSON'
{"date":"2026-11-25","ops":[{"section":"prs","title":"acme-org/config#1 open PR","url":"https://github.com/acme-org/config/pull/1","detail":null},{"section":"flagged","title":"[tool] Tool X 2.0","url":"https://example.com/x","detail":"could replace our Y"},{"section":"sessions","title":"Yesterday session","url":null,"detail":null},{"section":"flagged","title":"[paper] Paper Z","url":"https://example.com/z","detail":"matches the memory design"}],"news":"Briefing text","memories":[],"created_at":"2026-11-24T17:10:00Z","updated_at":"2026-11-24T17:10:00Z"}
JSON
  echo '[{"starred_at":"2026-11-25T01:00:00Z","repo":{"full_name":"acme/new-thing","html_url":"https://github.com/acme/new-thing","description":"a thing"}},{"starred_at":"2026-11-20T01:00:00Z","repo":{"full_name":"acme/old-thing","html_url":"https://github.com/acme/old-thing","description":"older"}}]' > "$STUB/starred.json"
  touch -d "2026-11-25T01:30:00Z" "$STUB/inbox/2026-11-25_capture-001_idea_general_something.md"
  touch -d "2026-11-20T01:30:00Z" "$STUB/inbox/2026-11-20_capture-001_idea_general_older.md"
  touch -d "2026-11-25T01:30:00Z" "$STUB/inbox/2026-11-25_article_not-a-capture.md"
  echo '{"overnight_at":"2026-11-24T00:00:00Z"}' > "$STATE/wake.seen"
}

run_overnight() { run python3 "$SCRIPT" --state-dir "$STATE" --now "${1:-$OV_NOW}" --out "$STUB/order.json" --host "${2:-homelab}"; }

@test "overnight: before 04:00 Sydney nothing is read and nothing is due" {
  ov_fixture
  run_overnight 2026-11-24T16:30:00Z
  [ "$status" -eq 0 ]
  [ "$(field 'd["overnight"]["due"]')" = False ]
  [ "$(field '"overnight" in d["reasons"]')" = False ]
  ! grep -q "pr list\|user/starred" "$STUB/gh.log"
}

@test "overnight: a finished run wakes the model once, carrying the heartbeat's failing and warning lines and the run-log path" {
  ov_fixture
  run_overnight
  [ "$status" -eq 0 ]
  [ "$(field 'd["overnight"]["due"]')" = True ]
  [ "$(field 'd["overnight"]["new"]')" = True ]
  [ "$(field 'd["overnight"]["key"]')" = "$OV_KEY" ]
  [ "$(field 'd["needs_model"]')" = True ]
  [ "$(field '"overnight" in d["reasons"]')" = True ]
  [ "$(field 'len(d["overnight"]["heartbeat"]["lines"])')" = 2 ]
  [ "$(field 'd["overnight"]["heartbeat"]["lines"][0].startswith("❌ memory-consolidation")')" = True ]
  [ "$(field 'd["overnight"]["heartbeat"]["lines"][1].startswith("⚠️ repo-sync")')" = True ]
  [ "$(field 'd["overnight"]["heartbeat"]["log"]')" = "~/.argus/session-tasks-daily-logs/2026-11-25.log" ]
  [ "$(field 'd["errors"]')" = "[]" ]
}

@test "overnight: wsl2 reads the run log over ssh to homelab" {
  ov_fixture
  cat > "$STUB/ssh" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$STUB/ssh.log"
case "\$*" in
  *session-tasks-daily-logs/2026-11-25.log*) cat "$STUB/session-logs/2026-11-25.log" ;;
  *) echo "Already in sync — no write needed." ;;
esac
EOF
  rm -f "$STUB/ssh.log"
  run_overnight "$OV_NOW" wsl2
  [ "$status" -eq 0 ]
  grep -q "BatchMode=yes" "$STUB/ssh.log"
  grep -q "homelab .*session-tasks-daily-logs/2026-11-25.log" "$STUB/ssh.log"
  [ "$(field '"overnight" in d["reasons"]')" = True ]
  [ "$(field 'len(d["overnight"]["heartbeat"]["lines"])')" = 2 ]
}

@test "overnight: a day already handed over (wake.seen) is not new, wakes nothing and reads no part" {
  ov_fixture
  echo "{\"overnight\": [\"$OV_KEY\"]}" > "$STATE/wake.seen"
  run_overnight
  [ "$(field 'd["overnight"]["due"]')" = False ]
  [ "$(field '"overnight" in d["reasons"]')" = False ]
  ! grep -q "pr list\|user/starred" "$STUB/gh.log"
}

@test "overnight: no heartbeat yet and before 09:00 is quiet: the run may still be going" {
  ov_fixture
  rm "$STUB/session-logs/2026-11-25.log"
  run_overnight 2026-11-24T21:30:00Z
  [ "$(field 'd["overnight"]["due"]')" = False ]
  [ "$(field 'd["errors"]')" = "[]" ]
  [ "$(field '"overnight" in d["reasons"]')" = False ]
}

@test "overnight: no heartbeat by 09:00 wakes once with the heartbeat part in error, for the model to do by hand" {
  ov_fixture
  rm "$STUB/session-logs/2026-11-25.log"
  run_overnight 2026-11-24T22:30:00Z
  [ "$(field 'd["overnight"]["due"]')" = True ]
  [ "$(field '"overnight" in d["reasons"]')" = True ]
  [ "$(field '"error" in d["overnight"]["heartbeat"]')" = True ]
  [ "$(field 'any(e.startswith("overnight heartbeat") for e in d["errors"])')" = True ]
  [ "$(field 'd["overnight"]["consolidation"]["pr"]')" = 412 ]
}

@test "overnight: no heartbeat at all by 12:00 stays quiet: the failure notifier owns a dead run" {
  ov_fixture
  rm "$STUB/session-logs/2026-11-25.log"
  run_overnight 2026-11-25T01:30:00Z
  [ "$(field 'd["overnight"]["due"]')" = False ]
  [ "$(field 'd["errors"]')" = "[]" ]
}

@test "overnight: an unreachable homelab is a quiet wait before 09:00 and an error after it" {
  ov_fixture
  printf '#!/usr/bin/env bash\necho "ssh: connect timed out" >&2\nexit 255\n' > "$STUB/ssh"
  run_overnight "$OV_NOW" wsl2
  [ "$(field 'd["overnight"]["due"]')" = False ]
  [ "$(field 'd["errors"]')" = "[]" ]
  run_overnight 2026-11-24T22:30:00Z wsl2
  [ "$(field 'd["overnight"]["due"]')" = True ]
  [ "$(field 'd["overnight"]["heartbeat"]["error"]')" != "" ]
}

@test "overnight: the open consolidation PR carries its number, url and open findings (proposed or needs-judgment)" {
  ov_fixture
  run_overnight
  [ "$(field 'd["overnight"]["consolidation"]["pr"]')" = 412 ]
  [ "$(field 'd["overnight"]["consolidation"]["url"]')" = "https://github.com/deanjstone/example_memory/pull/412" ]
  [ "$(field 'd["overnight"]["consolidation"]["open_findings"]')" = 2 ]
  grep -q "pr list --repo deanjstone/example_memory --head memory-consolidation --state open" "$STUB/gh.log"
}

@test "overnight: no open consolidation PR is pr null, not an error" {
  ov_fixture
  echo '[]' > "$STUB/consolidation-pr.json"
  run_overnight
  [ "$(field 'd["overnight"]["consolidation"]')" = "{'pr': None}" ]
  [ "$(field 'd["errors"]')" = "[]" ]
}

@test "overnight: a part that cannot be read is an error on that part only, and the other parts still carry" {
  ov_fixture
  touch "$STUB/manifest.fail" "$STUB/starred.fail"
  run_overnight
  [ "$(field '"error" in d["overnight"]["consolidation"]')" = True ]
  [ "$(field '"error" in d["overnight"]["stars"]')" = True ]
  [ "$(field 'len(d["overnight"]["briefing_flags"]["items"])')" = 2 ]
  [ "$(field 'len(d["overnight"]["heartbeat"]["lines"])')" = 2 ]
  [ "$(field '"overnight" in d["reasons"]')" = True ]
  [ "$(field 'len(d["errors"])')" = 2 ]
}

@test "overnight: the briefing's flagged items are read from ops rows with section flagged" {
  ov_fixture
  run_overnight
  [ "$status" -eq 0 ]
  [ "$(field 'd["overnight"]["briefing_flags"]["total"]')" = 2 ]
  [ "$(field 'd["overnight"]["briefing_flags"]["items"][0]')" = "{'title': '[tool] Tool X 2.0', 'url': 'https://example.com/x', 'reason': 'could replace our Y'}" ]
  [ "$(field 'd["overnight"]["briefing_flags"]["items"][1]')" = "{'title': '[paper] Paper Z', 'url': 'https://example.com/z', 'reason': 'matches the memory design'}" ]
  [ "$(field 'd["errors"]')" = "[]" ]
}

@test "overnight: a briefing with ops but no flagged rows returns an empty list, not an error" {
  ov_fixture
  echo '{"date":"2026-11-25","ops":[{"section":"prs","title":"open PR"}],"news":"","memories":[]}' > "$STUB/briefings/2026-11-25"
  run_overnight
  [ "$status" -eq 0 ]
  [ "$(field 'd["overnight"]["briefing_flags"]')" = "{'items': [], 'total': 0}" ]
  [ "$(field 'd["errors"]')" = "[]" ]
}

@test "overnight: a briefing with no ops list (or none for today) is an error on that part" {
  ov_fixture
  echo '{"date":"2026-11-25"}' > "$STUB/briefings/2026-11-25"
  run_overnight
  [ "$(field '"ops" in d["overnight"]["briefing_flags"]["error"]')" = True ]
  rm "$STUB/briefings/2026-11-25"
  run_overnight
  [ "$(field '"error" in d["overnight"]["briefing_flags"]')" = True ]
}

@test "overnight: stars and capture files since the last pass; older ones and non-captures are left out" {
  ov_fixture
  run_overnight
  [ "$(field '[s["repo"] for s in d["overnight"]["stars"]["repos"]]')" = "['acme/new-thing']" ]
  [ "$(field 'd["overnight"]["captures"]["files"]')" = "['2026-11-25_capture-001_idea_general_something.md']" ]
}

@test "overnight: with no earlier pass recorded the look-back is 24 hours" {
  ov_fixture
  rm "$STATE/wake.seen"
  run_overnight
  [ "$(field 'd["overnight"]["since"]')" = "2026-11-23T20:00:00Z" ]
  [ "$(field '[s["repo"] for s in d["overnight"]["stars"]["repos"]]')" = "['acme/new-thing']" ]
}

@test "overnight: a missing capture directory is an error on the captures part" {
  ov_fixture
  rm -r "$STUB/inbox"
  run_overnight
  [ "$(field '"error" in d["overnight"]["captures"]')" = True ]
  [ "$(field '"overnight" in d["reasons"]')" = True ]
}

@test "overnight: a thread that does not hold direction runs no overnight step" {
  ov_fixture
  echo '{"answer":{"reason":"primary_alive"}}' > "$STATE/direction.json"
  run_overnight
  [ "$(field 'd["overnight"]["due"]')" = False ]
  [ "$(field '"overnight" in d["reasons"]')" = False ]
  ! grep -q "pr list\|user/starred" "$STUB/gh.log"
}

@test "overnight: below the quota floor the gh parts are skipped, not read, and the order still wakes" {
  ov_fixture
  echo '{"resources":{"core":{"limit":5000,"remaining":100,"reset":1762663020}}}' > "$STUB/rate.json"
  run_overnight
  [ "$(field 'd["overnight"]["consolidation"]')" = "{'skipped': 'rate_limit'}" ]
  [ "$(field 'd["overnight"]["stars"]')" = "{'skipped': 'rate_limit'}" ]
  [ "$(field '"overnight" in d["reasons"]')" = True ]
  ! grep -q "pr list\|user/starred" "$STUB/gh.log"
}

@test "overnight: a day in the shared record (homelab's file) is not new, whichever host's wake.seen lacks it (example_conf#1510)" {
  ov_fixture
  echo "$OV_KEY" > "$STUB/overnight.seen"
  TICK_PREP_OVERNIGHT_SEEN="$STUB/overnight.seen" run_overnight
  [ "$status" -eq 0 ]
  [ "$(field 'd["overnight"]["due"]')" = False ]
  [ "$(field '"overnight" in d["reasons"]')" = False ]
  ! grep -q "pr list\|user/starred" "$STUB/gh.log"
}

@test "overnight: a day homelab already reviewed is not reviewed again by wsl2 after it reclaims the lease" {
  ov_fixture
  cat > "$STUB/ssh" <<EOF
#!/usr/bin/env bash
case "\$*" in
  *overnight.seen*) echo "$OV_KEY" ;;
  *session-tasks-daily-logs/2026-11-25.log*) cat "$STUB/session-logs/2026-11-25.log" ;;
esac
EOF
  run_overnight "$OV_NOW" wsl2
  [ "$status" -eq 0 ]
  [ "$(field 'd["overnight"]["due"]')" = False ]
  [ "$(field '"overnight" in d["reasons"]')" = False ]
  ! grep -q "pr list\|user/starred" "$STUB/gh.log"
}

@test "overnight: a shared record that cannot be reached is a quiet wait before 09:00 and an error after it" {
  ov_fixture
  printf '#!/usr/bin/env bash\necho "ssh: connect to host homelab port 22: No route" >&2\nexit 255\n' > "$STUB/ssh"
  chmod +x "$STUB/ssh"
  run_overnight "$OV_NOW" wsl2
  [ "$(field 'd["overnight"]["due"]')" = False ]
  run_overnight 2026-11-24T22:30:00Z wsl2
  [ "$(field 'd["overnight"]["due"]')" = True ]
  [ "$(field '"error" in d["overnight"]["heartbeat"]')" = True ]
}

@test "overnight: each host holding the direction lease runs the step, and neither runs it without the lease" {
  ov_fixture
  cat > "$STUB/ssh" <<EOF
#!/usr/bin/env bash
case "\$*" in
  *session-tasks-daily-logs/2026-11-25.log*) cat "$STUB/session-logs/2026-11-25.log" ;;
esac
EOF
  for host in homelab wsl2; do
    echo '{"answer":{"reason":"primary_alive"}}' > "$STATE/direction.json"
    run_overnight "$OV_NOW" "$host"
    [ "$(field 'd["overnight"]["due"]')" = False ]
    [ "$(field 'd["overnight"].get("skipped")')" = not_holder ]
    echo '{"answer":{"reason":"not_holder"}}' > "$STATE/direction.json"
    run_overnight "$OV_NOW" "$host"
    [ "$(field 'd["overnight"].get("skipped")')" = not_holder ]
    echo '{"answer":{"wake":true}}' > "$STATE/direction.json"
    run_overnight "$OV_NOW" "$host"
    [ "$(field 'd["overnight"]["due"]')" = True ]
    [ "$(field '"overnight" in d["reasons"]')" = True ]
  done
}

# example_conf#1688: a worker interrupted off an approval prompt is parked with the note `approval interrupted in T3 thread <id>`.
# Its pending count is 0 by design (the interrupt cancelled the prompt), so the cleared-prompt wake must not list it:
# only the owner's answer (needs:owner removed, charter step 13b) ends that park.
@test "approval_cleared: a slot parked by an approval interrupt is not listed as a cleared prompt (example_conf#1688)" {
  parked_slots "$(parked acme-org/example_conf#1004 wsl2 "approval interrupted in T3 thread thr-1004: rm -rf /tmp/x")"
  t3_requests thr-1004 resolved
  run_prep
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["approval_cleared"]["waiting"]')" = 0 ]
  [ "$(field 'd["approval_cleared"]["cleared"]')" = "[]" ]
}

# ── the GitHub App (example_conf#1704) ───────────────────────────────────────────────────────────────
# With an App configured every gh call of a pass carries the installation token of the owner the call names
# (hooks/gh-app-token.sh mints it, cached under ~/.argus/private); a call naming no repo uses acme-org's.

app_fixture() {
  local key="$STUB/app.pem"
  openssl genrsa -out "$key" 2048 2>/dev/null
  export ARGUS_CONFIG_GH_APP_ID=12345
  ARGUS_CONFIG_GH_APP_PRIVATE_KEY="$(cat "$key")"
  export ARGUS_CONFIG_GH_APP_PRIVATE_KEY
  export GH_APP_PRIVATE_DIR="$STUB/private"
  export GH_APP_API_URL=https://api.example.invalid
  cat > "$STUB/curl" <<'SH'
#!/usr/bin/env bash
args=("$@"); method=GET; out=""
for ((i = 0; i < ${#args[@]}; i++)); do
  case "${args[i]}" in -X) method="${args[i + 1]}" ;; -o) out="${args[i + 1]}" ;; esac
done
url="${args[${#args[@]} - 1]}"
echo "$method $url" >> "$STUB/curl.log"
case "$method $url" in
  "GET "*/app/installations*) printf '[{"id":111,"account":{"login":"acme-org"}},{"id":222,"account":{"login":"deanjstone"}}]' > "$out" ;;
  "POST "*/app/installations/*/access_tokens)
    id="${url#*/app/installations/}"; id="${id%%/*}"
    printf '{"token":"app-%s","expires_at":"%s"}' "$id" "$(date -u -d '+1 hour' +%Y-%m-%dT%H:%M:%SZ)" > "$out" ;;
esac
printf 200
SH
  chmod +x "$STUB/curl"
  export GH_APP_CURL="$STUB/curl"
  unset ARGUS_CONFIG_GH_LOOP_TOKEN GH_TOKEN
}

@test "app: each gh call carries the installation token of the repo's owner, the quota read the default owner's" {
  rate_fixture
  quota 4000
  app_fixture
  run_prep
  [ "$status" -eq 0 ]
  [ "$(sort -u "$STUB/token.log" | tr '\n' ' ')" = "app-111 app-222 " ]
  # gh.log (the calls that spend quota) and token.log (those plus the rate_limit read, first) have a line per
  # call: the quota read got acme-org's token, every repo call deanjstone/argus's owner's.
  [ "$(head -n 1 "$STUB/token.log")" = app-111 ]
  # The hygiene batch read (example_conf#1824) and the hygiene pass read (config#1616) are two acme-org
  # calls, so two app-111 lines follow the quota read.
  [ "$(tail -n +2 "$STUB/token.log" | grep -c app-111)" = 2 ]
  [ "$(tail -n +2 "$STUB/token.log" | grep -c app-222)" -gt 0 ]
}

@test "app: the ledger names the App, and the order and ledger never carry a token" {
  rate_fixture
  quota 4000
  app_fixture
  run_prep
  [ "$(ledger_field 1 'd["auth"]')" = app ]
  ! grep -q 'app-111\|app-222\|PRIVATE KEY' "$STUB/order.json" "$STATE/gh-quota.log"
}

@test "app: with no App the ledger says loop-token, or login" {
  rate_fixture
  quota 4000
  ARGUS_CONFIG_GH_LOOP_TOKEN=loop-token-fixture run_prep
  [ "$(ledger_field 1 'd["auth"]')" = loop-token ]
  run_prep
  [ "$(ledger_field 2 'd["auth"]')" = login ]
}

@test "app: an owner the App is not installed on keeps the caller's token for that call" {
  rate_fixture
  quota 4000
  app_fixture
  echo '[{"id":111,"account":{"login":"acme-org"}}]' > "$STUB/installs.json"
  sed -i 's#printf .\[{"id":111.*> "\$out" ;;#cat "$STUB/installs.json" > "$out" ;;#' "$STUB/curl"
  GH_TOKEN=owner-token run_prep
  [ "$status" -eq 0 ]
  grep -q '^owner-token$' "$STUB/token.log"
  grep -q '^app-111$' "$STUB/token.log"
}

# ── security_alerts (example_conf#1662, #1894) ───────────────────────────────
# scripts/dependabot-alerts.py writes the open high and critical Dependabot alerts to
# ~/.argus/dependabot-alerts.json (TICK_PREP_SECURITY_ALERTS here). tick-prep turns the set into ONE summary
# entry: one `CRITICAL:` line for the whole open set, keyed by the set itself, so it wakes once per change in
# the set and never pages the backlog one alert at a time (example_conf#1894).

# sec_alert KEY SEVERITY FIRST_SEEN [PACKAGE] [ISSUE]: one entry of the alerts file. ISSUE "" means no issue.
sec_alert() {
  python3 - "$1" "$2" "$3" "${4:-lodash}" "${5-https://github.com/$(echo "$1" | cut -d' ' -f1)/issues/9}" <<'PY'
import json, sys
key, severity, first, package, issue = sys.argv[1:6]
repo, ghsa = key.split(" ")
print(json.dumps({key: {"severity": severity, "package": package, "summary": "Prototype pollution", "ghsa": ghsa,
                        "repo": repo, "issue": issue or None, "first_seen": first, "last_seen": first}}))
PY
}
sec_file() { # ENTRY-JSON...: write the alerts file from the merged entries
  python3 - "$STUB/security-alerts.json" "$@" <<'PY'
import json, sys
merged = {}
for text in sys.argv[2:]:
    merged.update(json.loads(text))
json.dump({"alerts": merged, "read_at": "2026-11-09T03:00:00+00:00"}, open(sys.argv[1], "w"))
PY
  export TICK_PREP_SECURITY_ALERTS="$STUB/security-alerts.json"
}

@test "security_alerts: one new critical alert wakes the model once and carries one summary CRITICAL line" {
  sec_file "$(sec_alert 'acme/widgets GHSA-aaaa-bbbb-cccc' critical 2026-11-09T03:00:00+00:00)"
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["needs_model"]')" = True ]
  [ "$(field 'd["reasons"]')" = "['security_alert']" ]
  [ "$(field 'len(d["security_alerts"]["alerts"])')" = 1 ]
  [ "$(field 'd["security_alerts"]["alerts"][0]["key"].startswith("security-summary ")')" = True ]
  [ "$(field 'd["security_alerts"]["alerts"][0]["new"]')" = True ]
  line="$(field 'd["security_alerts"]["alerts"][0]["line"]')"
  [[ "$line" == "CRITICAL: 1 open critical/high Dependabot alert in 1 repo (lodash x1)."* ]]
  [[ "$line" != *"GHSA-aaaa-bbbb-cccc"* ]]
  [ "$(field 'd["errors"]')" = "[]" ]
}

@test "security_alerts: a backlog of 12 is one line, not one line per alert, and nothing is cut" {
  entries=()
  for i in $(seq 1 12); do entries+=("$(sec_alert "acme/widgets GHSA-aaaa-bbbb-c$(printf '%03d' "$i")" high 2026-11-09T03:00:00+00:00 handlebars)"); done
  sec_file "${entries[@]}"
  run_prep
  [ "$(field 'len(d["security_alerts"]["alerts"])')" = 1 ]
  [ "$(field 'd["security_alerts"]["truncated"]')" = 0 ]
  line="$(field 'd["security_alerts"]["alerts"][0]["line"]')"
  [[ "$line" == "CRITICAL: 12 open critical/high Dependabot alerts in 1 repo (handlebars x12)."* ]]
}

@test "security_alerts: the line counts repos, groups by package largest first, and says how many have no issue" {
  sec_file \
    "$(sec_alert 'acme/widgets GHSA-0001-aaaa-aaaa' critical 2026-11-09T03:00:00+00:00 handlebars https://github.com/acme/widgets/issues/1)" \
    "$(sec_alert 'acme/other GHSA-0002-aaaa-aaaa' high 2026-11-09T03:00:00+00:00 handlebars '')" \
    "$(sec_alert 'acme/other GHSA-0003-aaaa-aaaa' high 2026-11-09T03:00:00+00:00 tinypool '')" \
    "$(sec_alert 'acme/other GHSA-0004-aaaa-aaaa' high 2026-11-09T03:00:00+00:00 plugin-a https://github.com/acme/other/issues/4)" \
    "$(sec_alert 'acme/other GHSA-0005-aaaa-aaaa' high 2026-11-09T03:00:00+00:00 plugin-b https://github.com/acme/other/issues/5)" \
    "$(sec_alert 'acme/other GHSA-0006-aaaa-aaaa' high 2026-11-09T03:00:00+00:00 plugin-c https://github.com/acme/other/issues/6)" \
    "$(sec_alert 'acme/other GHSA-0007-aaaa-aaaa' high 2026-11-09T03:00:00+00:00 plugin-d https://github.com/acme/other/issues/7)" \
    "$(sec_alert 'acme/other GHSA-0008-aaaa-aaaa' high 2026-11-09T03:00:00+00:00 plugin-e https://github.com/acme/other/issues/8)" \
    "$(sec_alert 'acme/other GHSA-0009-aaaa-aaaa' high 2026-11-09T03:00:00+00:00 plugin-f https://github.com/acme/other/issues/9)"
  run_prep
  line="$(field 'd["security_alerts"]["alerts"][0]["line"]')"
  [[ "$line" == "CRITICAL: 9 open critical/high Dependabot alerts in 2 repos (handlebars x2, plugin-a x1, plugin-b x1, plugin-c x1, plugin-d x1, +3 more packages); 2 without a filed issue. Action: the AFK loop works the filed issues." ]]
}

@test "security_alerts: a summary already in wake.seen is listed but not new, and wakes nothing" {
  sec_file "$(sec_alert 'acme/widgets GHSA-aaaa-bbbb-cccc' high 2026-11-09T03:00:00+00:00)"
  run_prep
  key="$(field 'd["security_alerts"]["alerts"][0]["key"]')"
  echo "{\"security_alerts\": [\"$key\"]}" > "$STATE/wake.seen"
  run_prep
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["security_alerts"]["alerts"][0]["new"]')" = False ]
}

@test "security_alerts: a change in the open set is a new summary, one line again" {
  sec_file "$(sec_alert 'acme/widgets GHSA-aaaa-bbbb-cccc' high 2026-11-09T03:00:00+00:00)" \
           "$(sec_alert 'acme/widgets GHSA-aaaa-bbbb-dddd' high 2026-11-09T03:00:00+00:00)"
  run_prep
  first_key="$(field 'd["security_alerts"]["alerts"][0]["key"]')"
  echo "{\"security_alerts\": [\"$first_key\"]}" > "$STATE/wake.seen"
  sec_file "$(sec_alert 'acme/widgets GHSA-aaaa-bbbb-cccc' high 2026-11-09T03:00:00+00:00)"
  run_prep
  [ "$(field 'd["needs_model"]')" = True ]
  [ "$(field 'd["security_alerts"]["alerts"][0]["new"]')" = True ]
  [ "$(field 'd["security_alerts"]["alerts"][0]["key"]')" != "$first_key" ]
}

@test "security_alerts: an open alert first seen more than 3 days ago still counts while it is open" {
  sec_file "$(sec_alert 'acme/widgets GHSA-aaaa-bbbb-cccc' critical 2026-11-05T03:00:00+00:00)"
  run_prep
  [ "$(field 'd["needs_model"]')" = True ]
  [ "$(field 'len(d["security_alerts"]["alerts"])')" = 1 ]
  [[ "$(field 'd["security_alerts"]["alerts"][0]["line"]')" == "CRITICAL: 1 open critical/high Dependabot alert"* ]]
}

@test "security_alerts: medium and low entries in the file never reach the order" {
  sec_file "$(sec_alert 'acme/widgets GHSA-aaaa-bbbb-cccc' medium 2026-11-09T03:00:00+00:00)"
  run_prep
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field 'd["security_alerts"]["alerts"]')" = "[]" ]
}

@test "security_alerts: a missing alerts file is an error line, never an empty set" {
  export TICK_PREP_SECURITY_ALERTS="$STUB/absent.json"
  run_prep
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field '"error" in d["security_alerts"]')" = True ]
  [ "$(field 'len(d["errors"])')" = 1 ]
}

# config#2009: scripts/dependabot-alerts.py runs on homelab only, so a WSL2 tick with no local copy reads homelab's
# over ssh. A fake ssh answers the one remote `cat` and logs every call.
sec_ssh_stub() { # REMOTE-JSON-FILE: a fake ssh that cats the homelab alerts file, or fails when it is missing
  cat > "$STUB/ssh" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$STUB/ssh.log"
[ "\${!#}" = "cat ~/.argus/dependabot-alerts.json" ] || exit 0
[ -f "$1" ] || { echo "cat: no such file" >&2; exit 1; }
cat "$1"
EOF
  chmod +x "$STUB/ssh"
  export TICK_PREP_SSH="$STUB/ssh" TICK_PREP_SSH_HOMELAB=homelab
  unset TICK_PREP_SECURITY_ALERTS
}

@test "security_alerts: on wsl2 with no local copy, the alerts are read from homelab over ssh" {
  sec_file '{"CERT-1 GHSA-aaaa": {"severity": "critical", "package": "lodash", "repo": "deanjstone/argus", "issue": null, "first_seen": "2026-11-09T00:00:00+00:00", "last_seen": "2026-11-09T00:00:00+00:00"}}'
  cp "$STUB/security-alerts.json" "$STUB/remote-alerts.json"
  sec_ssh_stub "$STUB/remote-alerts.json"
  unset TICK_PREP_SECURITY_ALERTS
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["needs_model"]')" = True ]
  [ "$(field 'd["reasons"]')" = "['security_alert']" ]
  [ "$(field 'len(d["security_alerts"]["alerts"])')" = 1 ]
  [ "$(field 'd["errors"]')" = "[]" ]
  grep -q "cat ~/.argus/dependabot-alerts.json" "$STUB/ssh.log"
}

@test "security_alerts: when homelab's copy cannot be read over ssh, it is an error line and wakes nothing" {
  sec_ssh_stub "$STUB/no-such-remote.json"
  unset TICK_PREP_SECURITY_ALERTS
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field '"error" in d["security_alerts"]')" = True ]
  [ "$(field 'len(d["errors"])')" = 1 ]
  [[ "$(field 'd["errors"][0]')" == *"could not be read from homelab"* ]]
}

@test "security_alerts: on homelab, the writer's own missing file is an error line, not an empty set" {
  sec_ssh_stub "$STUB/no-such-remote.json"
  unset TICK_PREP_SECURITY_ALERTS
  export LOOP_WAKE_HOST=homelab
  run_prep
  [ "$(field '"error" in d["security_alerts"]')" = True ]
  [[ "$(field 'd["errors"]')" == *"security_alerts"* ]]
}

@test "security_alerts: an unreadable alerts file is an error on the entry and wakes nothing" {
  echo 'not json' > "$STUB/security-alerts.json"
  export TICK_PREP_SECURITY_ALERTS="$STUB/security-alerts.json"
  run_prep
  [ "$(field 'd["needs_model"]')" = False ]
  [ "$(field '"error" in d["security_alerts"]')" = True ]
  [ "$(field 'len(d["errors"])')" = 1 ]
}

# ── batched reads and conditional requests (example_conf#1726) ────────────────
# The unflagged step reads every deploy repo's main head, archived flag and deploy...main comparison in one
# GraphQL query per owner, in place of three REST calls a repo; a query that fails is read the old way, one repo
# at a time. Every unflagged test above runs through the batched read (the stub answers it from the same
# fixtures); these pin that it is the batch that ran, and that the old reads still answer when it cannot.

rest_reads() { grep -cE 'api repos/[^ ]*(branches/main|compare/)|api repos/[^/ ]+/[^/ ]+( |$)' "$STUB/gh.log" || true; }

@test "unflagged: the deploy repos' heads are one GraphQL query an owner, with no per-repo REST head read" {
  promo_repos deanjstone/budget acme-org/atto acme-org/sparky
  main_at deanjstone/budget "$UF_SHA" 2
  main_at acme-org/atto "$UF_NEWER" 0 identical
  main_at acme-org/sparky "$UF_NEWER" 3
  trunk_runs deanjstone/budget "$UF_SHA" "$GREEN_RUN"
  trunk_runs acme-org/sparky "$UF_NEWER" "$GREEN_RUN"
  run_prep
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$STUB/graphql.log")" -eq 2 ]
  # Heads (archived + branches/main) come from GraphQL; compare/ runs only for green ahead candidates (deploy benefit).
  head_reads=$(grep -cE 'api repos/[^ ]*branches/main|api repos/[^/ ]+/[^/ ]+( |$)' "$STUB/gh.log" || true)
  [ "$head_reads" -eq 0 ]
  ! grep -q "repos/acme-org/atto/compare/" "$STUB/gh.log"
  [ "$(grep -c 'api repos/[^ ]*/compare/' "$STUB/gh.log")" -eq 2 ]
  [ "$(field 'sorted([(r["repo"], r["ahead_by"], r["short_sha"]) for r in d["unflagged"]["repos"]])')" = "[('acme-org/sparky', 3, '30d08fc'), ('deanjstone/budget', 2, '20c97eb')]" ]
  [ "$(field 'd["errors"]')" = "[]" ]
}

@test "unflagged: a flagged or slot-held repo is batched too, never read the REST way" {
  promo_repos deanjstone/budget acme-org/atto
  main_at deanjstone/budget "$UF_SHA" 2
  main_at acme-org/atto "$UF_NEWER" 3
  trunk_runs deanjstone/budget "$UF_SHA" "$GREEN_RUN"
  trunk_runs acme-org/atto "$UF_NEWER" "$GREEN_RUN"
  open_flags "deanjstone/budget $SHA_A - older"
  slots_running='{"slots":[{"issue":"acme-org/atto#5","thread_id":"t","state":"running","host":"wsl2"}]}'
  echo "$slots_running" > "$STUB/slots-running.json"
  run_prep
  [ "$(grep -cE 'api repos/[^ ]*branches/main|api repos/[^/ ]+/[^/ ]+( |$)' "$STUB/gh.log" || true)" -eq 0 ]
  grep -q 'name: "budget"' "$STUB/graphql.log"
  grep -q 'name: "atto"' "$STUB/graphql.log"
  [ "$(field 'sorted([r["repo"] for r in d["unflagged"]["repos"]])')" = "['acme-org/atto']" ]
  [ "$(field '[r["repo"] for r in d["stale_flag"]["repos"]]')" = "['deanjstone/budget']" ]
}

@test "unflagged: a failed GraphQL read falls back to the REST reads and finds the same repos" {
  unflagged_ready
  : > "$STUB/graphql.fail"
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field '[r["repo"] for r in d["unflagged"]["repos"]]')" = "['$UF_REPO']" ]
  [ "$(field 'd["unflagged"]["repos"][0]["ahead_by"]')" = 2 ]
  [ "$(field 'd["errors"]')" = "[]" ]
  grep -q "repos/$UF_REPO/branches/main" "$STUB/gh.log"
}

@test "unflagged: only the owner whose query failed is read repo by repo" {
  promo_repos deanjstone/budget acme-org/atto
  main_at deanjstone/budget "$UF_SHA" 2
  main_at acme-org/atto "$UF_NEWER" 3
  trunk_runs deanjstone/budget "$UF_SHA" "$GREEN_RUN"
  trunk_runs acme-org/atto "$UF_NEWER" "$GREEN_RUN"
  : > "$STUB/graphql-deanjstone.fail"
  run_prep
  [ "$(field 'sorted(r["repo"] for r in d["unflagged"]["repos"])')" = "['acme-org/atto', 'deanjstone/budget']" ]
  grep -q "repos/deanjstone/budget/branches/main" "$STUB/gh.log"
  ! grep -q "repos/acme-org/atto/branches/main" "$STUB/gh.log"
}

@test "unflagged: a repo whose GraphQL answer has no main falls back to its REST read and its error line" {
  promo_repos deanjstone/bapp_7 "$UF_REPO"
  main_at deanjstone/bapp_7 "$UF_NEWER" 6
  : > "$STUB/main-deanjstone_bapp_7.fail"
  main_at "$UF_REPO" "$UF_SHA" 2
  : > "$STUB/main-deanjstone_bapp_7.fail"
  trunk_runs "$UF_REPO" "$UF_SHA" "$GREEN_RUN"
  run_prep
  [ "$(field '[r["repo"] for r in d["unflagged"]["repos"]]')" = "['$UF_REPO']" ]
  [ "$(field 'len(d["errors"])')" = 1 ]
  [[ "$(field 'd["errors"][0]')" == *bapp_7* ]]
  grep -q "repos/deanjstone/bapp_7/branches/main" "$STUB/gh.log"
  ! grep -q "repos/$UF_REPO/branches/main" "$STUB/gh.log"
}

@test "unflagged: a repo with no deploy branch is skipped from the batch, with no REST read at all" {
  unflagged_ready
  k=$(echo "$UF_REPO" | tr / _)
  rm "$STUB/compare-$k-deploy.json"
  run_prep
  [ "$(field 'd["unflagged"]["repos"]')" = "[]" ]
  [ "$(field 'd["errors"]')" = "[]" ]
  [ "$(rest_reads)" -eq 0 ]
}

@test "unflagged: a diverged deploy is the same error line from the batch" {
  unflagged_ready
  main_at "$UF_REPO" "$UF_SHA" 2 diverged
  run_prep
  [ "$(field 'len(d["errors"])')" = 1 ]
  [[ "$(field 'd["errors"][0]')" == *"$UF_REPO"*diverged* ]]
  [ "$(rest_reads)" -eq 0 ]
}

@test "unflagged: no repo to read, no query" {
  run_prep
  [ ! -e "$STUB/graphql.log" ]
}

@test "ledger: the HTTP requests of this pass are totalled by status, other callers and older ones left out" {
  export GH_ETAG_DIR="$STUB/etag"
  mkdir -p "$GH_ETAG_DIR"
  printf '%s\n' '{"at":"2026-11-09T03:00:00Z","caller":"tick-prep","status":200}' > "$GH_ETAG_DIR/requests.log"
  cat > "$STUB/health" <<EOF
#!/usr/bin/env bash
printf '%s\n' '{"at":"2026-11-09T04:00:01Z","caller":"tick-prep","status":200}' '{"at":"x","caller":"tick-prep","status":304}' '{"at":"x","caller":"tick-prep","status":304}' '{"at":"x","caller":"ci-watch","status":200}' >> "$GH_ETAG_DIR/requests.log"
echo "HEALTH: ok"
EOF
  echo '{"directives":{"version":1,"record":{"max_slots":2}}}' > "$STUB/directives.json"
  echo '[{"nameWithOwner":"deanjstone/argus","pushedAt":"2026-11-08T00:00:00Z"}]' > "$STUB/repolist.json"
  run python3 "$SCRIPT" --state-dir "$STATE" --now "$NOW" --out "$STUB/order.json" --directives "$STUB/directives.json"
  [ "$status" -eq 0 ]
  [ "$(ledger_field 1 'd["http"]')" = "{'200': 1, '304': 2}" ]
}

@test "ledger: a pass that made no cached request carries no http key" {
  run_prep
  [ "$(ledger_field 1 '"http" in d')" = False ]
}

# A gh that speaks `-i` and If-None-Match over the stub, put first on PATH with TICK_PREP_GH unset: the default
# command, `gh`, which is the one whose `api` GETs go through the cache.
etag_path_gh() {
  mkdir -p "$STUB/bin"
  cat > "$STUB/bin/gh" <<SH
#!/usr/bin/env bash
sent=""; headers=""; args=()
while [ \$# -gt 0 ]; do
  case "\$1" in
    -i) headers=1; shift ;;
    -H) case "\$2" in If-None-Match:*) sent="\${2#If-None-Match: }" ;; esac; shift 2 ;;
    *) args+=("\$1"); shift ;;
  esac
done
if [ -z "\$headers" ]; then exec "$STUB/gh" "\${args[@]}"; fi
body=\$("$STUB/gh" "\${args[@]}") || exit \$?
etag="W/\"\$(printf '%s' "\$body" | sha1sum | cut -c1-12)\""
echo "\${args[*]} sent=\$sent" >> "$STUB/wire.log"
if [ "\$sent" = "\$etag" ]; then printf 'HTTP/2.0 304 Not Modified\r\nEtag: %s\r\n\r\n' "\$etag"; echo "gh: HTTP 304" >&2; exit 1; fi
printf 'HTTP/2.0 200 OK\r\nEtag: %s\r\n\r\n%s' "\$etag" "\$body"
SH
  chmod +x "$STUB/bin/gh"
  export PATH="$STUB/bin:$PATH" GH_ETAG_DIR="$STUB/etag"
  unset TICK_PREP_GH
}

@test "conditional: with the default gh, a repeat poll sends If-None-Match, is answered by 304s and gives the same order" {
  unflagged_ready
  unset TICK_PREP_PROMOTION_REPOS
  printf '{"content": "%s", "encoding": "base64"}\n' "$(printf '%s\n' "$UF_REPO" | base64 -w0)" > "$STUB/promo-contents.json"
  etag_path_gh
  run_prep
  [ "$status" -eq 0 ]
  first=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); d.pop("gathered_at"); print(json.dumps(d, sort_keys=True))' "$STUB/order.json")
  grep -q 'contents/apps/example_hub/promotion-repos.txt?ref=deploy sent=$' "$STUB/wire.log"
  [ "$(ledger_field 1 'd["http"].get("304", 0)')" = 0 ]
  run_prep
  [ "$status" -eq 0 ]
  second=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); d.pop("gathered_at"); print(json.dumps(d, sort_keys=True))' "$STUB/order.json")
  [ "$second" = "$first" ]
  grep -q 'contents/apps/example_hub/promotion-repos.txt?ref=deploy sent=W/' "$STUB/wire.log"
  [ "$(ledger_field 2 'd["http"]["304"]')" -ge 1 ]
}

@test "conditional: TICK_PREP_NO_ETAG sends every api read plain" {
  unflagged_ready
  unset TICK_PREP_PROMOTION_REPOS
  printf '{"content": "%s", "encoding": "base64"}\n' "$(printf '%s\n' "$UF_REPO" | base64 -w0)" > "$STUB/promo-contents.json"
  etag_path_gh
  TICK_PREP_NO_ETAG=1 run_prep
  [ "$status" -eq 0 ]
  [ ! -e "$STUB/wire.log" ]
}

# example_conf#1726 acceptance: the same state gives the same work order and the same flags.last whether the
# repos are read one REST call at a time, in the GraphQL batch, or through the conditional-request cache (cold,
# then warm, when every read is a 304).
@test "parity: the old reads, the batch and the cache (cold and warm) write the same work order and flags.last" {
  promo_repos deanjstone/budget acme-org/atto acme-org/sparky acme-org/wiki acme-org/old
  main_at deanjstone/budget "$UF_SHA" 2
  trunk_runs deanjstone/budget "$UF_SHA" "$GREEN_RUN"
  main_at acme-org/atto "$UF_NEWER" 3
  trunk_runs acme-org/atto "$UF_NEWER" "$GREEN_RUN"
  main_at acme-org/sparky "$UF_NEWER" 0 identical
  main_at acme-org/wiki "$UF_NEWER" 1 diverged
  main_at acme-org/old "$UF_NEWER" 5
  touch "$STUB/archived-acme-org_old"
  last_flags "[$(prev_flag deanjstone/argus $SHA_A)]"
  open_flags "deanjstone/frontend $SHA_B - n"
  deploy_at deanjstone/argus x "$SHA_B"
  compare_says deanjstone/argus "$SHA_A" ahead
  deploy_at deanjstone/frontend x "$SHA_A"
  compare_says deanjstone/frontend "$SHA_B" behind
  cp -r "$STATE" "$STUB/state0"

  # one pass from the starting state: the order without its clock, and flags.last
  pass() {
    rm -rf "$STATE"; cp -r "$STUB/state0" "$STATE"
    run_prep
    [ "$status" -eq 0 ]
    python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); d.pop("gathered_at"); print(json.dumps(d, sort_keys=True))' "$STUB/order.json" > "$1.order"
    python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1])), sort_keys=True))' "$STATE/flags.last" > "$1.flags"
  }

  : > "$STUB/graphql.fail"
  TICK_PREP_NO_ETAG=1 pass "$STUB/old"
  rm "$STUB/graphql.fail"
  TICK_PREP_NO_ETAG=1 pass "$STUB/batch"
  unset TICK_PREP_PROMOTION_REPOS
  printf '{"content": "%s", "encoding": "base64"}\n' "$(cat "$STUB/promotion-repos.txt" | base64 -w0)" > "$STUB/promo-contents.json"
  etag_path_gh
  pass "$STUB/cold"
  pass "$STUB/warm"

  [ -s "$STUB/old.order" ]
  [ "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(sorted(r["repo"] for r in d["unflagged"]["repos"]))' "$STUB/order.json")" = "['acme-org/atto', 'deanjstone/budget']" ]
  cmp "$STUB/old.order" "$STUB/batch.order"
  cmp "$STUB/old.order" "$STUB/cold.order"
  cmp "$STUB/old.order" "$STUB/warm.order"
  cmp "$STUB/old.flags" "$STUB/batch.flags"
  cmp "$STUB/old.flags" "$STUB/cold.flags"
  cmp "$STUB/old.flags" "$STUB/warm.flags"
  grep -q 'sent=W/' "$STUB/wire.log"
}

# ── an answered backlog hygiene batch is applied (example_conf#1824) ─────────
# hygiene_batch JSON: the open issues of example_conf that `gh issue list --json number,url,title,comments` answers.
hygiene_batch() { printf '%s\n' "$1" > "$STUB/hygiene-batch.json"; }

# batch_issue COMMENTS-JSON: a hygiene batch issue (#1820) carrying the given comments.
batch_issue() {
  printf '[{"number":1820,"url":"https://github.com/acme-org/example_conf/issues/1820","title":"Backlog hygiene batch: 24 lines","author":{"login":"acme-org"},"comments":%s}]' "$1"
}

BATCH_POSTED='{"author":{"login":"acme-org"},"body":"Backlog hygiene batch, 24 lines.\n1. close example_conf/779","createdAt":"2026-11-29T00:05:00Z"}'
ANSWER_1000='{"author":{"login":"acme-org"},"body":"owner answered: \"Example option\", 29 Nov 2026 10:28 AEDT; re-raise only if the batch changes.","createdAt":"2026-11-29T00:28:00Z"}'
APPLIED_0040='{"author":{"login":"acme-org"},"body":"hygiene applied: acme-org/example_conf#1820\n- closed example_conf/779","createdAt":"2026-11-29T00:40:00Z"}'
APPLIED_0100='{"author":{"login":"acme-org"},"body":"hygiene applied: acme-org/example_conf#1820\n- closed example_conf/779","createdAt":"2026-11-29T01:00:00Z"}'
ANSWER_0050='{"author":{"login":"acme-org"},"body":"owner answered: \"Example option\", 29 Nov 2026 10:50 AEDT; re-raise only if the batch changes.","createdAt":"2026-11-29T00:50:00Z"}'

@test "hygiene answered: an answered batch with no applied list wakes the model once and names the batch" {
  hygiene_batch "$(batch_issue "[$BATCH_POSTED,$ANSWER_1000]")"
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'len(d["hygiene_answered"]["batches"])')" = 1 ]
  [ "$(field 'd["hygiene_answered"]["batches"][0]["issue"]')" = "acme-org/example_conf#1820" ]
  [ "$(field 'd["hygiene_answered"]["batches"][0]["answered_at"]')" = "2026-11-29T00:28:00Z" ]
  [ "$(field 'd["hygiene_answered"]["batches"][0]["new"]')" = True ]
  [ "$(field 'd["reasons"]')" = "['hygiene_answered']" ]
  [ "$(field 'd["needs_model"]')" = True ]
  grep -q -- '-R acme-org/example_conf' "$STUB/issue-list.log"
}

@test "hygiene answered: an applied list posted after the answer leaves the batch alone" {
  hygiene_batch "$(batch_issue "[$BATCH_POSTED,$ANSWER_1000,$APPLIED_0100]")"
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["hygiene_answered"]["batches"]')" = "[]" ]
  [ "$(field 'd["needs_model"]')" = False ]
}

@test "hygiene answered: an answer posted after the last applied list is applied again" {
  hygiene_batch "$(batch_issue "[$BATCH_POSTED,$ANSWER_1000,$APPLIED_0040,$ANSWER_0050]")"
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'len(d["hygiene_answered"]["batches"])')" = 1 ]
  [ "$(field 'd["hygiene_answered"]["batches"][0]["applied_at"]')" = "2026-11-29T00:40:00Z" ]
  [ "$(field 'd["hygiene_answered"]["batches"][0]["answered_at"]')" = "2026-11-29T00:50:00Z" ]
  [ "$(field 'd["needs_model"]')" = True ]
}

@test "hygiene answered: a key already handed over does not wake the model again" {
  hygiene_batch "$(batch_issue "[$BATCH_POSTED,$ANSWER_1000]")"
  printf '%s\n' '{"hygiene_answered": ["acme-org/example_conf#1820 2026-11-29T00:28:00Z"]}' > "$STATE/wake.seen"
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'len(d["hygiene_answered"]["batches"])')" = 1 ]
  [ "$(field 'd["hygiene_answered"]["batches"][0]["new"]')" = False ]
  [ "$(field 'd["needs_model"]')" = False ]
}

@test "hygiene answered: an answer on an issue that is not a hygiene batch is ignored" {
  hygiene_batch '[{"number":1812,"url":"u","title":"needs:owner: trunk-health paused budget","comments":[{"body":"owner answered: \"Wait\"","createdAt":"2026-11-29T00:28:00Z"}]}]'
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["hygiene_answered"]["batches"]')" = "[]" ]
  [ "$(field 'd["needs_model"]')" = False ]
}

@test "hygiene answered: a lookup that fails is one error and wakes nothing" {
  touch "$STUB/hygiene-batch.fail"
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'any("hygiene_answered" in e for e in d["errors"])')" = True ]
  [ "$(field '"batches" in d["hygiene_answered"]')" = False ]
  [ "$(field 'd["needs_model"]')" = False ]
}

# ── blocked flags (config#2010): an open flag whose checks are red is named blocked ──
# checks_say REPO SHA JSON: the check-runs answer for one SHA.
checks_say() { printf '%s\n' "$3" > "$STUB/checks-$(echo "$1" | tr / _)-$2.json"; }

@test "flags: an open flag with a red check is blocked, named in the order, and listed in flags-blocked.json" {
  open_flags "acme-org/homelab $SHA_A homelab/539 PR"
  deploy_at acme-org/homelab x "$SHA_B"
  compare_says acme-org/homelab "$SHA_A" behind
  checks_say acme-org/homelab "$SHA_A" '{"check_runs":[{"id":1,"name":"README guard","status":"completed","conclusion":"failure"},{"id":2,"name":"Lint","status":"completed","conclusion":"success"}]}'
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field '[f["blocked_checks"] for f in d["flags"]["open"]]')" = "[['README guard']]" ]
  [ "$(python3 -c 'import json,sys; print([(e["repo"], e["short_sha"], e["issue"], e["checks"]) for e in json.load(open(sys.argv[1]))])' "$STATE/flags-blocked.json")" = "[('acme-org/homelab', 'aaaaaaa', 'homelab/539', ['README guard'])]" ]
}

@test "flags: a check that failed and then passed on a re-run is not blocked" {
  open_flags "acme-org/homelab $SHA_A homelab/539 PR"
  deploy_at acme-org/homelab x "$SHA_B"
  compare_says acme-org/homelab "$SHA_A" behind
  checks_say acme-org/homelab "$SHA_A" '{"check_runs":[{"id":1,"name":"README guard","status":"completed","conclusion":"failure"},{"id":3,"name":"README guard","status":"completed","conclusion":"success"}]}'
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field '[f["blocked_checks"] for f in d["flags"]["open"]]')" = "[[]]" ]
  [ "$(cat "$STATE/flags-blocked.json")" = "[]" ]
}

# ── hygiene pass state (feat: hygiene label family, config#1616) ──────────────
# hygiene_pass is read from the hygiene:* label on the open batch issue, never from its comments:
# a batch the owner has answered still says hygiene:waiting until the owner-chat flow swaps it.

hygiene_open() { printf '%s\n' "$1" > "$STUB/hygiene-open.json"; }

@test "hygiene pass: no open hygiene issue means hygiene_pass is null" {
  hygiene_open '[{"number":7,"url":"https://github.com/acme-org/example_conf/issues/7","title":"Backlog hygiene batch: 3 lines, 14 Dec 2026","labels":[{"name":"needs:owner"}],"updatedAt":"2026-12-14T23:00:00Z"}]'
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["hygiene_pass"]')" = None ]
}

@test "hygiene pass: an open hygiene:waiting batch reports its state and since from updatedAt" {
  hygiene_open '[{"number":7,"url":"https://github.com/acme-org/example_conf/issues/7","title":"Backlog hygiene batch: 3 lines, 14 Dec 2026","labels":[{"name":"hygiene:waiting"},{"name":"needs:owner"}],"updatedAt":"2026-12-14T23:00:00Z"}]'
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["hygiene_pass"]["issue"]')" = "acme-org/example_conf#7" ]
  [ "$(field 'd["hygiene_pass"]["state"]')" = waiting ]
  [ "$(field 'd["hygiene_pass"]["since"]')" = "2026-12-14T23:00:00Z" ]
}

@test "hygiene pass: the state comes from the label, not from an owner answered comment" {
  hygiene_open '[{"number":7,"url":"https://github.com/acme-org/example_conf/issues/7","title":"Backlog hygiene batch: 3 lines, 14 Dec 2026","labels":[{"name":"hygiene:waiting"}],"updatedAt":"2026-12-15T01:00:00Z"}]'
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["hygiene_pass"]["state"]')" = waiting ]
}

@test "hygiene pass: hygiene:answered and hygiene:applying are reported as labelled" {
  hygiene_open '[{"number":8,"url":"https://github.com/acme-org/example_conf/issues/8","title":"Backlog hygiene batch: 2 lines, 15 Dec 2026","labels":[{"name":"hygiene:applying"}],"updatedAt":"2026-12-15T02:00:00Z"}]'
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["hygiene_pass"]["state"]')" = applying ]
  [ "$(field 'd["hygiene_pass"]["issue"]')" = "acme-org/example_conf#8" ]
}

@test "hygiene pass: a labelled issue with no hygiene:* value is not a pass" {
  hygiene_open '[{"number":9,"url":"https://github.com/acme-org/example_conf/issues/9","title":"Unrelated","labels":[{"name":"wave:w2"}],"updatedAt":"2026-12-15T02:00:00Z"}]'
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["hygiene_pass"]')" = None ]
}

@test "hygiene pass: two open passes report the most recently updated one" {
  hygiene_open '[{"number":7,"url":"https://github.com/acme-org/example_conf/issues/7","title":"a","labels":[{"name":"hygiene:waiting"}],"updatedAt":"2026-12-14T23:00:00Z"},{"number":8,"url":"https://github.com/acme-org/example_conf/issues/8","title":"b","labels":[{"name":"hygiene:answered"}],"updatedAt":"2026-12-15T02:00:00Z"}]'
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["hygiene_pass"]["issue"]')" = "acme-org/example_conf#8" ]
  [ "$(field 'd["hygiene_pass"]["state"]')" = answered ]
}

@test "hygiene pass: a failed issue list is an error on hygiene_pass, not a crash" {
  touch "$STUB/hygiene-open.fail"
  run_prep
  [ "$status" -eq 0 ]
  [ "$(field 'd["hygiene_pass"]["error"].startswith("hygiene_pass")')" = True ]
  [ "$(field 'any(e.startswith("hygiene_pass") for e in d["errors"])')" = True ]
}

@test "hygiene answered: a batch or an answer from an untrusted author wakes nothing" {
  hygiene_batch "$(batch_issue "[$BATCH_POSTED,${ANSWER_1000/acme-org/stranger}]")"
  run_prep
  [ "$(field 'd.get("hygiene_answered", {}).get("batches", [])')" = "[]" ]
}

@test "settings: missing AGENT_LOOP_GH_OWNER fails naming the key and settings file" {
  rm -f "$AGENT_LOOP_SETTINGS"
  run --separate-stderr python3 "$SCRIPT" --help
  [ "$status" -ne 0 ]
  [[ "$stderr" == *"AGENT_LOOP_PROMOTION_REPOS_PATH"* || "$stderr" == *"AGENT_LOOP_GH_OWNER"* ]]
  [[ "$stderr" == *"$AGENT_LOOP_SETTINGS"* ]]
}
