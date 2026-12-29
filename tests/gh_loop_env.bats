#!/usr/bin/env bats
#
# hooks/gh-loop-env.sh (example_conf#1698): the tick's and the loop's own `gh` calls use a second token
# (ARGUS_CONFIG_GH_LOOP_TOKEN, a machine user's), so they spend their own 5,000/h REST core quota and
# the owner chat cannot starve them. With no loop token the environment is left exactly as it was.
# GitHub's primary limit is per user, so the second token only helps when it belongs to another user.
# Nothing here reaches GitHub: every token is a made-up string and gh is a stub.

bats_require_minimum_version 1.5.0
load test_helper.bash

setup() {
  setup_fake_home
  ROOT="$(repo_root)"
  LIB="$ROOT/hooks/gh-loop-env.sh"
  unset ARGUS_CONFIG_GH_LOOP_TOKEN GH_LOOP_TOKEN_FILE GH_TOKEN
}

teardown() {
  teardown_fake_home
}

# applied [VAR]: source the library in a clean shell and print GH_TOKEN, or "unset".
applied() {
  bash -c 'source "$1"; printf "%s" "${GH_TOKEN-unset}"' _ "$LIB"
}

@test "no loop token: GH_TOKEN stays unset" {
  [ "$(applied)" = unset ]
}

@test "no loop token: an existing GH_TOKEN is left as it is" {
  GH_TOKEN=owner-token run applied
  [ "$output" = owner-token ]
}

@test "the env var becomes GH_TOKEN and wins over a GH_TOKEN already set" {
  ARGUS_CONFIG_GH_LOOP_TOKEN=loop-from-env GH_TOKEN=owner-token run applied
  [ "$output" = loop-from-env ]
}

@test "the default token file is read when the env var is absent, trailing newline dropped" {
  mkdir -p "$HOME/.argus/private"
  printf 'loop-from-file\n' >"$HOME/.argus/private/ARGUS_CONFIG_GH_LOOP_TOKEN"
  run applied
  [ "$output" = loop-from-file ]
}

@test "GH_LOOP_TOKEN_FILE moves the file, and the env var still wins over it" {
  printf 'loop-from-other-file\n' >"$BATS_TEST_TMPDIR/other.token"
  GH_LOOP_TOKEN_FILE="$BATS_TEST_TMPDIR/other.token" run applied
  [ "$output" = loop-from-other-file ]
  GH_LOOP_TOKEN_FILE="$BATS_TEST_TMPDIR/other.token" ARGUS_CONFIG_GH_LOOP_TOKEN=loop-from-env run applied
  [ "$output" = loop-from-env ]
}

@test "an empty or blank token file and an empty env var change nothing" {
  mkdir -p "$HOME/.argus/private"
  printf '  \n' >"$HOME/.argus/private/ARGUS_CONFIG_GH_LOOP_TOKEN"
  GH_TOKEN=owner-token ARGUS_CONFIG_GH_LOOP_TOKEN="" run applied
  [ "$output" = owner-token ]
}

@test "the library prints nothing, so a token never reaches a transcript" {
  ARGUS_CONFIG_GH_LOOP_TOKEN=loop-secret run bash -c 'source "$1"' _ "$LIB"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "launch-slot.sh runs its gh read with the loop token" {
  cat >"$BATS_TEST_TMPDIR/gh" <<'SH'
#!/usr/bin/env bash
printf '%s' "${GH_TOKEN-unset}" >"$STUB_OUT"
printf '{"title":"Fixture issue","author":{"login":"acme-org"},"body":"Body.","labels":[],"url":"https://github.com/acme/widgets/issues/1"}'
SH
  chmod +x "$BATS_TEST_TMPDIR/gh"
  export STUB_OUT="$BATS_TEST_TMPDIR/seen"
  ARGUS_CONFIG_GH_LOOP_TOKEN=loop-from-env GH_BIN="$BATS_TEST_TMPDIR/gh" \
    run bash "$ROOT/scripts/launch-slot.sh" acme/widgets#1 --orchestrator t1 --brief-only
  [ "$status" -eq 0 ]
  [ "$(cat "$STUB_OUT")" = loop-from-env ]
}

@test "every script the tick runs for GitHub sources the library" {
  for f in scripts/close-verify.sh scripts/promo-flag-check.sh scripts/trunk-health.sh \
    scripts/launch-slot.sh ; do
    grep -q 'gh-loop-env.sh' "$ROOT/$f" || { echo "$f does not source gh-loop-env.sh"; return 1; }
  done
}
