#!/usr/bin/env bats
#
# hooks/gh-app-token.sh and hooks/gh-loop.sh (example_conf#1704): the loop's own GitHub quota comes from a
# GitHub App installation token, minted from the App's private key and cached with its expiry. One token per
# owner (an installation belongs to one account), picked by the repo a `gh` call names. With no App configured
# the host's own login is used as before.
# Nothing here reaches GitHub: the key is a throwaway made in setup, curl and gh are stubs.

bats_require_minimum_version 1.5.0
load test_helper.bash

setup() {
  setup_fake_home
  ROOT="$(repo_root)"
  MINT="$ROOT/hooks/gh-app-token.sh"
  WRAP="$ROOT/hooks/gh-loop.sh"
  unset ARGUS_CONFIG_GH_APP_ID ARGUS_CONFIG_GH_APP_PRIVATE_KEY ARGUS_CONFIG_GH_LOOP_TOKEN GH_TOKEN GH_BIN
  unset ARGUS_CONFIG_GH_APP_ORG_LOOP_ID ARGUS_CONFIG_GH_APP_ORG_LOOP_PRIVATE_KEY ARGUS_CONFIG_GH_APP_PERS_LOOP_ID ARGUS_CONFIG_GH_APP_PERS_LOOP_PRIVATE_KEY
  KEY="$BATS_TEST_TMPDIR/app.pem"
  openssl genrsa -out "$KEY" 2048 2>/dev/null
  openssl rsa -in "$KEY" -pubout -out "$BATS_TEST_TMPDIR/app.pub" 2>/dev/null
  export GH_APP_PRIVATE_DIR="$HOME/.argus/private"
  export AGENT_LOOP_SETTINGS="$HOME/settings.env"
  printf 'AGENT_LOOP_GH_ORG=acme-org\nAGENT_LOOP_GH_OWNER=deanjstone\n' >"$AGENT_LOOP_SETTINGS"
  unset AGENT_LOOP_GH_ORG AGENT_LOOP_GH_OWNER
  export ARGUS_CONFIG_GH_APP_ID=12345
  export ARGUS_CONFIG_GH_APP_PRIVATE_KEY
  ARGUS_CONFIG_GH_APP_PRIVATE_KEY="$(cat "$KEY")"

  # A curl that logs each call (method, URL, the Authorization header read from the -H @file) and answers from fixtures:
  # GET /app/installations lists two installations, POST .../access_tokens returns a token that expires in $STUB_TTL s.
  STUB="$BATS_TEST_TMPDIR/stub"
  mkdir -p "$STUB"
  cat >"$STUB/curl" <<'SH'
#!/usr/bin/env bash
method=GET out="" auth=""
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  case "${args[i]}" in
    -X) method="${args[i + 1]}" ;;
    -o) out="${args[i + 1]}" ;;
    -H) case "${args[i + 1]}" in @*) auth="$(cat "${args[i + 1]#@}")" ;; esac ;;
  esac
done
url="${args[${#args[@]} - 1]}"
printf '%s %s %s\n' "$method" "$url" "$auth" >>"$STUB_DIR/curl.log"
if [ -n "${STUB_FAIL:-}" ]; then
  printf '{"message":"Bad credentials"}' >"$out"; printf '401'; exit 0
fi
case "$method $url" in
  "GET "*/app/installations*)
    printf '[{"id":111,"account":{"login":"acme-org"}},{"id":222,"account":{"login":"deanjstone"}}]' >"$out" ;;
  "POST "*/app/installations/*/access_tokens)
    id="${url#*/app/installations/}"; id="${id%%/*}"
    printf 'x\n' >>"$STUB_DIR/mint-$id.log"
    n=$(wc -l <"$STUB_DIR/mint-$id.log")
    printf 'x\n' >>"$STUB_DIR/mint.log"
    n=$((n - 1))
    exp=$(date -u -d "@$(( $(date +%s) + ${STUB_TTL:-3600} ))" +%Y-%m-%dT%H:%M:%SZ)
    printf '{"token":"ghs_inst%s_%s","expires_at":"%s"}' "$id" "$((n + 1))" "$exp" >"$out" ;;
  *) printf '{"message":"Not Found"}' >"$out"; printf '404'; exit 0 ;;
esac
printf '200'
SH
  chmod +x "$STUB/curl"
  export STUB_DIR="$STUB"
  export GH_APP_CURL="$STUB/curl"
  export GH_APP_API_URL=https://api.example.invalid
}

teardown() {
  teardown_fake_home
}

mints() { wc -l <"$STUB/mint.log" 2>/dev/null || echo 0; }

@test "configured: needs both the App id and a private key" {
  run bash "$MINT" --configured
  [ "$status" -eq 0 ]
  unset ARGUS_CONFIG_GH_APP_ID
  run bash "$MINT" --configured
  [ "$status" -ne 0 ]
  export ARGUS_CONFIG_GH_APP_ID=12345
  unset ARGUS_CONFIG_GH_APP_PRIVATE_KEY
  run bash "$MINT" --configured
  [ "$status" -ne 0 ]
}

@test "configured: the id and key are read from ~/.argus/private when the env vars are absent" {
  mkdir -p "$HOME/.argus/private"
  printf '%s\n' "$ARGUS_CONFIG_GH_APP_ID" >"$HOME/.argus/private/ARGUS_CONFIG_GH_APP_ID"
  cp "$KEY" "$HOME/.argus/private/ARGUS_CONFIG_GH_APP_PRIVATE_KEY"
  unset ARGUS_CONFIG_GH_APP_ID ARGUS_CONFIG_GH_APP_PRIVATE_KEY
  run bash "$MINT" --configured
  [ "$status" -eq 0 ]
  run bash "$MINT" acme-org
  [ "$status" -eq 0 ]
  [ "$output" = ghs_inst111_1 ]
}

@test "mint: the token is the installation of the named owner" {
  run bash "$MINT" acme-org
  [ "$status" -eq 0 ]
  [ "$output" = ghs_inst111_1 ]
  run bash "$MINT" deanjstone
  [ "$status" -eq 0 ]
  [ "$output" = ghs_inst222_1 ]
}

@test "mint: the owner match ignores case" {
  run bash "$MINT" Acme-Org
  [ "$status" -eq 0 ]
  [ "$output" = ghs_inst111_1 ]
}

@test "mint: the JWT is RS256, names the App as issuer, expires within 10 minutes and verifies against the public key" {
  run bash "$MINT" acme-org
  [ "$status" -eq 0 ]
  jwt="$(head -n 1 "$STUB/curl.log" | awk '{print $5}')"
  [ "$(awk -F. '{print NF}' <<<"$jwt")" -eq 3 ]
  pad() { local s="${1//-/+}"; s="${s//_//}"; while [ $(( ${#s} % 4 )) -ne 0 ]; do s="$s="; done; printf '%s' "$s"; }
  header="$(pad "$(cut -d. -f1 <<<"$jwt")" | base64 -d)"
  payload="$(pad "$(cut -d. -f2 <<<"$jwt")" | base64 -d)"
  [ "$(jq -r .alg <<<"$header")" = RS256 ]
  [ "$(jq -r .iss <<<"$payload")" = 12345 ]
  now="$(date +%s)"
  [ "$(jq -r .exp <<<"$payload")" -le $((now + 600)) ]
  [ "$(jq -r .exp <<<"$payload")" -gt "$now" ]
  [ "$(jq -r .iat <<<"$payload")" -le "$now" ]
  pad "$(cut -d. -f3 <<<"$jwt")" | base64 -d >"$BATS_TEST_TMPDIR/sig"
  printf '%s' "$(cut -d. -f1-2 <<<"$jwt")" >"$BATS_TEST_TMPDIR/signed"
  run openssl dgst -sha256 -verify "$BATS_TEST_TMPDIR/app.pub" -signature "$BATS_TEST_TMPDIR/sig" "$BATS_TEST_TMPDIR/signed"
  [ "$status" -eq 0 ]
}

@test "mint: a literal backslash-n key from BWS still signs" {
  ARGUS_CONFIG_GH_APP_PRIVATE_KEY="$(awk 'BEGIN{ORS="\\n"} {print}' "$KEY")"
  run bash "$MINT" deanjstone
  [ "$status" -eq 0 ]
  [ "$output" = ghs_inst222_1 ]
}

@test "cache: a fresh token is served with no call to GitHub" {
  bash "$MINT" acme-org >/dev/null
  : >"$STUB/curl.log"
  run bash "$MINT" acme-org
  [ "$output" = ghs_inst111_1 ]
  [ ! -s "$STUB/curl.log" ]
}

@test "cache: the file is mode 600, holds the expiry first, and the key never reaches it" {
  bash "$MINT" acme-org >/dev/null
  f="$HOME/.argus/private/gh-app-token-acme-org"
  [ "$(stat -c %a "$f")" = 600 ]
  [ "$(stat -c %a "$HOME/.argus/private")" = 700 ]
  [[ "$(head -n 1 "$f")" =~ ^[0-9]+$ ]]
  [ "$(sed -n 2p "$f")" = ghs_inst111_1 ]
  ! grep -rq "BEGIN" "$HOME/.argus/private"
}

@test "refresh: a token with under 10 minutes left is minted again" {
  STUB_TTL=300 bash "$MINT" acme-org >/dev/null
  run bash "$MINT" acme-org
  [ "$output" = ghs_inst111_2 ]
  [ "$(mints)" -eq 2 ]
}

@test "refresh: a token with more than 10 minutes left is kept" {
  STUB_TTL=900 bash "$MINT" acme-org >/dev/null
  run bash "$MINT" acme-org
  [ "$output" = ghs_inst111_1 ]
  [ "$(mints)" -eq 1 ]
}

@test "refresh: an expired cache is replaced" {
  mkdir -p "$HOME/.argus/private"
  printf '%s\nstale-token\n' "$(( $(date +%s) - 5 ))" >"$HOME/.argus/private/gh-app-token-acme-org"
  run bash "$MINT" acme-org
  [ "$output" = ghs_inst111_1 ]
}

@test "installation: the id is looked up once and cached, one owner's call does not mint for the other" {
  bash "$MINT" acme-org >/dev/null
  STUB_TTL=300 bash "$MINT" acme-org >/dev/null
  [ "$(grep -c '^GET ' "$STUB/curl.log")" -eq 1 ]
  [ ! -e "$HOME/.argus/private/gh-app-token-deanjstone" ]
}

@test "not installed on the owner: exit 3 and a message naming the owner" {
  run --separate-stderr bash "$MINT" someone-else
  [ "$status" -eq 3 ]
  [ -z "$output" ]
  [[ "$stderr" == *"not installed on someone-else"* ]]
}

@test "not configured: exit 1 and no call to GitHub" {
  unset ARGUS_CONFIG_GH_APP_ID
  run bash "$MINT" acme-org
  [ "$status" -eq 1 ]
  [ ! -e "$STUB/curl.log" ]
}

@test "GitHub refuses: exit 1, the reason is on stderr, no token and no key in the output, and a retry within a minute makes no call" {
  run --separate-stderr env STUB_FAIL=1 bash "$MINT" acme-org
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ "$stderr" == *"Bad credentials"* ]]
  ! grep -q "BEGIN" <<<"$stderr"
  : >"$STUB/curl.log"
  run bash "$MINT" acme-org
  [ "$status" -eq 1 ]
  [ ! -s "$STUB/curl.log" ]
}

@test "an owner that is not a plain account name is refused" {
  run bash "$MINT" '../etc'
  [ "$status" -eq 2 ]
}

# ── the gh wrapper: one token per owner, picked by the repo the call names ──────────────────────────────

gh_stub() {
  cat >"$STUB/gh" <<'SH'
#!/usr/bin/env bash
printf '%s|%s\n' "${GH_TOKEN-unset}" "$*" >>"$STUB_DIR/gh.log"
SH
  chmod +x "$STUB/gh"
  export GH_LOOP_REAL_BIN="$STUB/gh"
}

token_for() {
  : >"$STUB/gh.log"
  bash "$WRAP" "$@"
  cut -d'|' -f1 "$STUB/gh.log"
}

@test "wrapper: -R and --repo pick the installation of the repo's owner" {
  gh_stub
  [ "$(token_for issue view 1 -R deanjstone/context)" = ghs_inst222_1 ]
  [ "$(token_for run list --repo acme-org/example_conf)" = ghs_inst111_1 ]
  [ "$(token_for pr view 3 --repo=deanjstone/budget)" = ghs_inst222_1 ]
}

@test "wrapper: an api path and a github.com URL name the owner too" {
  gh_stub
  [ "$(token_for api repos/deanjstone/context/commits/abc)" = ghs_inst222_1 ]
  [ "$(token_for api /repos/acme-org/argus/compare/a...b)" = ghs_inst111_1 ]
  [ "$(token_for pr checks https://github.com/deanjstone/context/pull/7 --json name)" = ghs_inst222_1 ]
}

@test "wrapper: no repo in the call uses GH_LOOP_DEFAULT_OWNER, acme-org unless set" {
  gh_stub
  [ "$(token_for api rate_limit)" = ghs_inst111_1 ]
  [ "$(GH_LOOP_DEFAULT_OWNER=deanjstone token_for api rate_limit)" = ghs_inst222_1 ]
}

@test "wrapper: a user-scoped api call keeps the host's login, which an App cannot answer" {
  gh_stub
  GH_TOKEN=login-token run token_for api 'user/starred?per_page=30'
  [ "$output" = login-token ]
}

@test "wrapper: every argument reaches gh unchanged" {
  gh_stub
  bash "$WRAP" issue comment 5 -R deanjstone/context --body-file "$BATS_TEST_TMPDIR/b file.md"
  [ "$(cut -d'|' -f2 "$STUB/gh.log")" = "issue comment 5 -R deanjstone/context --body-file $BATS_TEST_TMPDIR/b file.md" ]
}

@test "wrapper: no App configured keeps whatever GH_TOKEN the caller had" {
  gh_stub
  unset ARGUS_CONFIG_GH_APP_ID
  GH_TOKEN=pat-token run token_for issue view 1 -R deanjstone/context
  [ "$output" = pat-token ]
  [ ! -e "$STUB/curl.log" ]
}

@test "wrapper: a failed mint falls back to the caller's token" {
  gh_stub
  GH_TOKEN=pat-token STUB_FAIL=1 run token_for issue view 1 -R deanjstone/context
  [ "$output" = pat-token ]
}

@test "wrapper: an owner the App is not installed on falls back too" {
  gh_stub
  GH_TOKEN=pat-token run token_for issue view 1 -R stranger/repo
  [ "$output" = pat-token ]
}

@test "wrapper: gh's exit status is the wrapper's" {
  cat >"$STUB/gh" <<'SH'
#!/usr/bin/env bash
exit 7
SH
  chmod +x "$STUB/gh"
  GH_LOOP_REAL_BIN="$STUB/gh" run bash "$WRAP" issue view 1
  [ "$status" -eq 7 ]
}

# ── gh-loop-env.sh: the App takes over GH_BIN, the static token and the login stay the fallbacks ───────

env_state() {
  bash -c 'source "$1"; printf "%s|%s|%s" "${GH_BIN-unset}" "${GH_LOOP_AUTH-unset}" "${GH_TOKEN-unset}"' _ "$ROOT/hooks/gh-loop-env.sh"
}

@test "env: with the App configured GH_BIN is the wrapper and the auth is app" {
  run env_state
  [ "$output" = "$ROOT/hooks/gh-loop.sh|app|unset" ]
}

@test "env: an existing GH_BIN (a test stub, a custom gh) is left alone" {
  GH_BIN=/opt/gh run env_state
  [ "$output" = "/opt/gh|app|unset" ]
}

@test "env: the static loop token still becomes GH_TOKEN, as the fallback behind the App" {
  ARGUS_CONFIG_GH_LOOP_TOKEN=pat-token run env_state
  [ "$output" = "$ROOT/hooks/gh-loop.sh|app|pat-token" ]
}

@test "env: no App and a static token reports loop-token, and GH_BIN stays unset" {
  unset ARGUS_CONFIG_GH_APP_ID
  ARGUS_CONFIG_GH_LOOP_TOKEN=pat-token run env_state
  [ "$output" = "unset|loop-token|pat-token" ]
}

@test "env: neither means the host's own login, nothing changes" {
  unset ARGUS_CONFIG_GH_APP_ID
  run env_state
  [ "$output" = "unset|login|unset" ]
}

@test "env: sourcing prints nothing and makes no call to GitHub" {
  run bash -c 'source "$1"' _ "$ROOT/hooks/gh-loop-env.sh"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -e "$STUB/curl.log" ]
}

@test "env: a script that runs gh through GH_BIN reaches the wrapper and so the owner's token" {
  gh_stub
  export STUB_OUT="$BATS_TEST_TMPDIR/seen"
  run bash "$ROOT/scripts/launch-slot.sh" deanjstone/context#1 --orchestrator t1 --brief-only
  [ "$(cut -d'|' -f1 "$STUB/gh.log" | head -n 1)" = ghs_inst222_1 ]
}

# ── one App id and key per owner (example_conf#1806): org-loop for acme-org, pers-loop for deanjstone ──

# jwt_issuer N: the App id the Nth curl call of the stub log was signed as.
jwt_issuer() {
  local jwt payload s
  jwt="$(sed -n "${1}p" "$STUB/curl.log" | awk '{print $5}')"
  s="$(cut -d. -f2 <<<"$jwt" | tr '_-' '/+')"
  while [ $(( ${#s} % 4 )) -ne 0 ]; do s="$s="; done
  payload="$(printf '%s' "$s" | base64 -d)"
  jq -r .iss <<<"$payload"
}

set_pairs() {
  local org_key="$BATS_TEST_TMPDIR/org.pem" pers_key="$BATS_TEST_TMPDIR/pers.pem"
  openssl genrsa -out "$org_key" 2048 2>/dev/null
  openssl genrsa -out "$pers_key" 2048 2>/dev/null
  export ARGUS_CONFIG_GH_APP_ORG_LOOP_ID=777 ARGUS_CONFIG_GH_APP_PERS_LOOP_ID=888
  export ARGUS_CONFIG_GH_APP_ORG_LOOP_PRIVATE_KEY ARGUS_CONFIG_GH_APP_PERS_LOOP_PRIVATE_KEY
  ARGUS_CONFIG_GH_APP_ORG_LOOP_PRIVATE_KEY="$(cat "$org_key")"
  ARGUS_CONFIG_GH_APP_PERS_LOOP_PRIVATE_KEY="$(cat "$pers_key")"
}

@test "pairs: each owner is signed with its own App id" {
  set_pairs
  run bash "$MINT" acme-org
  [ "$output" = ghs_inst111_1 ]
  run bash "$MINT" deanjstone
  [ "$output" = ghs_inst222_1 ]
  [ "$(jwt_issuer 1)" = 777 ]
  [ "$(jwt_issuer 3)" = 888 ]
}

@test "pairs: the owner match ignores case" {
  set_pairs
  bash "$MINT" Acme-Org >/dev/null
  [ "$(jwt_issuer 1)" = 777 ]
}

@test "pairs: the key of the owner's own pair signs the JWT" {
  set_pairs
  openssl rsa -in "$BATS_TEST_TMPDIR/org.pem" -pubout -out "$BATS_TEST_TMPDIR/org.pub" 2>/dev/null
  bash "$MINT" acme-org >/dev/null
  jwt="$(head -n 1 "$STUB/curl.log" | awk '{print $5}')"
  s="$(cut -d. -f3 <<<"$jwt" | tr '_-' '/+')"
  while [ $(( ${#s} % 4 )) -ne 0 ]; do s="$s="; done
  printf '%s' "$s" | base64 -d >"$BATS_TEST_TMPDIR/sig"
  printf '%s' "$(cut -d. -f1-2 <<<"$jwt")" >"$BATS_TEST_TMPDIR/signed"
  run openssl dgst -sha256 -verify "$BATS_TEST_TMPDIR/org.pub" -signature "$BATS_TEST_TMPDIR/sig" "$BATS_TEST_TMPDIR/signed"
  [ "$status" -eq 0 ]
}

@test "pairs: an owner with no pair of its own uses the old single pair" {
  set_pairs
  bash "$MINT" acme-org >/dev/null
  unset ARGUS_CONFIG_GH_APP_PERS_LOOP_ID
  : >"$STUB/curl.log"
  bash "$MINT" deanjstone >/dev/null
  [ "$(jwt_issuer 1)" = 12345 ]
}

@test "pairs: only the old single pair set serves both owners, as before" {
  bash "$MINT" acme-org >/dev/null
  bash "$MINT" deanjstone >/dev/null
  [ "$(jwt_issuer 1)" = 12345 ]
  [ "$(jwt_issuer 3)" = 12345 ]
}

@test "pairs: a half-set pair (id without key) falls back to the old pair" {
  set_pairs
  unset ARGUS_CONFIG_GH_APP_ORG_LOOP_PRIVATE_KEY
  bash "$MINT" acme-org >/dev/null
  [ "$(jwt_issuer 1)" = 12345 ]
}

@test "pairs: another owner never uses a pair that belongs to a different owner" {
  set_pairs
  unset ARGUS_CONFIG_GH_APP_ID ARGUS_CONFIG_GH_APP_PRIVATE_KEY
  run --separate-stderr bash "$MINT" someone-else
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"no GitHub App configured for someone-else"* ]]
  [ ! -e "$STUB/curl.log" ]
}

@test "pairs: an owner with no pair and no old pair exits 1 with no call to GitHub" {
  set_pairs
  unset ARGUS_CONFIG_GH_APP_ID ARGUS_CONFIG_GH_APP_PRIVATE_KEY ARGUS_CONFIG_GH_APP_PERS_LOOP_ID
  run bash "$MINT" deanjstone
  [ "$status" -eq 1 ]
  [ ! -e "$STUB/curl.log" ]
}

@test "pairs: the values are read from ~/.argus/private when the env vars are absent" {
  set_pairs
  mkdir -p "$HOME/.argus/private"
  printf '%s\n' 888 >"$HOME/.argus/private/ARGUS_CONFIG_GH_APP_PERS_LOOP_ID"
  printf '%s\n' "$ARGUS_CONFIG_GH_APP_PERS_LOOP_PRIVATE_KEY" >"$HOME/.argus/private/ARGUS_CONFIG_GH_APP_PERS_LOOP_PRIVATE_KEY"
  unset ARGUS_CONFIG_GH_APP_PERS_LOOP_ID ARGUS_CONFIG_GH_APP_PERS_LOOP_PRIVATE_KEY
  bash "$MINT" deanjstone >/dev/null
  [ "$(jwt_issuer 1)" = 888 ]
}

@test "pairs: a literal backslash-n key of a per-owner pair still signs" {
  set_pairs
  ARGUS_CONFIG_GH_APP_PERS_LOOP_PRIVATE_KEY="$(awk 'BEGIN{ORS="\\n"} {print}' "$BATS_TEST_TMPDIR/pers.pem")"
  run bash "$MINT" deanjstone
  [ "$status" -eq 0 ]
  [ "$output" = ghs_inst222_1 ]
}

@test "configured owner: true for an owner whose own pair or the old pair is set" {
  run bash "$MINT" --configured deanjstone
  [ "$status" -eq 0 ]
  unset ARGUS_CONFIG_GH_APP_ID
  run bash "$MINT" --configured deanjstone
  [ "$status" -ne 0 ]
  set_pairs
  run bash "$MINT" --configured deanjstone
  [ "$status" -eq 0 ]
}

@test "configured owner: one owner's pair does not configure the other owner" {
  set_pairs
  unset ARGUS_CONFIG_GH_APP_ID ARGUS_CONFIG_GH_APP_PRIVATE_KEY ARGUS_CONFIG_GH_APP_PERS_LOOP_ID
  run bash "$MINT" --configured acme-org
  [ "$status" -eq 0 ]
  run bash "$MINT" --configured deanjstone
  [ "$status" -ne 0 ]
  run bash "$MINT" --configured someone-else
  [ "$status" -ne 0 ]
}

@test "configured: with no owner it is true when any pair is set, and prints nothing" {
  unset ARGUS_CONFIG_GH_APP_ID ARGUS_CONFIG_GH_APP_PRIVATE_KEY
  run bash "$MINT" --configured
  [ "$status" -ne 0 ]
  set_pairs
  unset ARGUS_CONFIG_GH_APP_ORG_LOOP_ID ARGUS_CONFIG_GH_APP_ORG_LOOP_PRIVATE_KEY
  run bash "$MINT" --configured
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "report: one line per owner naming the pair it uses, never a value" {
  set_pairs
  run bash "$MINT" --report
  [ "$status" -eq 0 ]
  [[ "$output" == *"acme-org: org-loop"* ]]
  [[ "$output" == *"deanjstone: pers-loop"* ]]
  ! grep -q 'BEGIN\|777\|888\|12345' <<<"$output"
}

@test "report: the old pair is named as the fallback and a missing pair as none" {
  run bash "$MINT" --report
  [[ "$output" == *"acme-org: legacy"* ]]
  [[ "$output" == *"deanjstone: legacy"* ]]
  unset ARGUS_CONFIG_GH_APP_ID ARGUS_CONFIG_GH_APP_PRIVATE_KEY
  run bash "$MINT" --report
  [ "$status" -ne 0 ]
  [[ "$output" == *"acme-org: none"* ]]
  [[ "$output" == *"deanjstone: none"* ]]
}

@test "wrapper: each owner's call is signed with that owner's pair" {
  set_pairs
  gh_stub
  [ "$(token_for issue view 1 -R deanjstone/context)" = ghs_inst222_1 ]
  [ "$(token_for issue view 1 -R acme-org/example_conf)" = ghs_inst111_1 ]
  [ "$(jwt_issuer 1)" = 888 ]
  [ "$(jwt_issuer 3)" = 777 ]
}

@test "env: only a per-owner pair configured still makes GH_BIN the wrapper" {
  set_pairs
  unset ARGUS_CONFIG_GH_APP_ID ARGUS_CONFIG_GH_APP_PRIVATE_KEY
  run env_state
  [ "$output" = "$ROOT/hooks/gh-loop.sh|app|unset" ]
}


# --- --jwt: the App's own JWT, for GET /app (example_conf#1805) -------------------------------------------

jwt_part() { local s="$(cut -d. -f"$2" <<<"$1" | tr '_-' '/+')"; while [ $(( ${#s} % 4 )) -ne 0 ]; do s="$s="; done; base64 -d <<<"$s"; }

@test "jwt: prints an RS256 JWT for the configured App, verifiable against its public key, and calls nothing" {
  run bash "$MINT" --jwt
  [ "$status" -eq 0 ]
  [ "$(awk -F. '{print NF}' <<<"$output")" -eq 3 ]
  [ "$(jwt_part "$output" 1 | jq -r .alg)" = RS256 ]
  [ "$(jwt_part "$output" 2 | jq -r .iss)" = 12345 ]
  now="$(date +%s)"
  [ "$(jwt_part "$output" 2 | jq -r .exp)" -le $((now + 600)) ]
  jwt="$output"
  jwt_part "$jwt" 3 >"$BATS_TEST_TMPDIR/sig"
  printf '%s' "$(cut -d. -f1-2 <<<"$jwt")" >"$BATS_TEST_TMPDIR/signed"
  run openssl dgst -sha256 -verify "$BATS_TEST_TMPDIR/app.pub" -signature "$BATS_TEST_TMPDIR/sig" "$BATS_TEST_TMPDIR/signed"
  [ "$status" -eq 0 ]
  [ ! -e "$STUB/curl.log" ]
}

@test "jwt: signs with the id and key variables it is given, from the environment or ~/.argus/private" {
  openssl genrsa -out "$BATS_TEST_TMPDIR/other.pem" 2048 2>/dev/null
  openssl rsa -in "$BATS_TEST_TMPDIR/other.pem" -pubout -out "$BATS_TEST_TMPDIR/other.pub" 2>/dev/null
  mkdir -p "$HOME/.argus/private"
  printf '%s\n' 777 >"$HOME/.argus/private/ARGUS_CONFIG_GH_APP_ORG_LOOP_ID"
  cp "$BATS_TEST_TMPDIR/other.pem" "$HOME/.argus/private/ARGUS_CONFIG_GH_APP_ORG_LOOP_PRIVATE_KEY"
  run bash "$MINT" --jwt ARGUS_CONFIG_GH_APP_ORG_LOOP_ID ARGUS_CONFIG_GH_APP_ORG_LOOP_PRIVATE_KEY
  [ "$status" -eq 0 ]
  [ "$(jwt_part "$output" 2 | jq -r .iss)" = 777 ]
  jwt="$output"
  jwt_part "$jwt" 3 >"$BATS_TEST_TMPDIR/sig"
  printf '%s' "$(cut -d. -f1-2 <<<"$jwt")" >"$BATS_TEST_TMPDIR/signed"
  run openssl dgst -sha256 -verify "$BATS_TEST_TMPDIR/other.pub" -signature "$BATS_TEST_TMPDIR/sig" "$BATS_TEST_TMPDIR/signed"
  [ "$status" -eq 0 ]
}

@test "jwt: nothing configured under the named variables exits 1 with an empty stdout" {
  run --separate-stderr bash "$MINT" --jwt NOPE_ID NOPE_KEY
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ "$stderr" == *"NOPE_ID"* ]]
}

@test "jwt: a variable name that is not an upper-case identifier exits 2" {
  run bash "$MINT" --jwt 'a b' NOPE_KEY
  [ "$status" -eq 2 ]
  run bash "$MINT" --jwt ONLY_ONE_NAME
  [ "$status" -eq 2 ]
}

@test "jwt: writes no cache file and prints no key" {
  run --separate-stderr bash "$MINT" --jwt
  [ "$status" -eq 0 ]
  [[ "$output$stderr" != *"PRIVATE KEY"* ]]
  [ -z "$(ls -A "$HOME/.argus/private" 2>/dev/null)" ]
}

@test "settings: missing AGENT_LOOP_GH_ORG fails naming the key and settings file" {
  rm -f "$AGENT_LOOP_SETTINGS"
  run --separate-stderr bash "$MINT" --report
  [ "$status" -ne 0 ]
  [[ "$stderr" == *"AGENT_LOOP_GH_ORG"* ]]
  [[ "$stderr" == *"$AGENT_LOOP_SETTINGS"* ]]
}
