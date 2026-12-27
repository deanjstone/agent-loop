load test_helper.bash

bats_require_minimum_version 1.5.0

# scripts/private-value.sh reads one settings file outside the repo (AGENT_LOOP_SETTINGS, default
# ~/.config/agent-loop/settings.env) between the environment and the per-key files. These run it with
# Secrets Manager unreachable, so only the environment, the settings file and the per-key files answer.

setup() {
  REPO_ROOT="$(repo_root)"
  setup_fake_home
  unset ACME_TEST_DOMAIN AGENT_LOOP_SETTINGS
  export BWS_TOKEN_FILE="$HOME/no-such-bws-token"
  unset BWS_ACCESS_TOKEN
  export AGENT_LOOP_SETTINGS="$HOME/settings.env"
  PRIVATE_VALUE="$REPO_ROOT/scripts/private-value.sh"
}

teardown() {
  teardown_fake_home
}

@test "a key in the settings file is printed, with its quotes and comments handled" {
  cat > "$AGENT_LOOP_SETTINGS" <<'EOF'
# A comment line, then one value per key.
ACME_TEST_DOMAIN="box.example.invalid"
EOF
  run bash "$PRIVATE_VALUE" ACME_TEST_DOMAIN
  [ "$status" -eq 0 ]
  [ "$output" = "box.example.invalid" ]
}

@test "the environment wins over the settings file" {
  printf 'ACME_TEST_DOMAIN=from-file.example.invalid\n' > "$AGENT_LOOP_SETTINGS"
  run env ACME_TEST_DOMAIN=from-env.example.invalid bash "$PRIVATE_VALUE" ACME_TEST_DOMAIN
  [ "$status" -eq 0 ]
  [ "$output" = "from-env.example.invalid" ]
}

@test "the settings file wins over the per-key file" {
  printf 'ACME_TEST_DOMAIN=from-file.example.invalid\n' > "$AGENT_LOOP_SETTINGS"
  mkdir -p "$HOME/.argus/private"
  printf 'from-key-file.example.invalid\n' > "$HOME/.argus/private/ACME_TEST_DOMAIN"
  run bash "$PRIVATE_VALUE" ACME_TEST_DOMAIN
  [ "$output" = "from-file.example.invalid" ]
}

@test "a missing value exits 1, names the key and the settings file, and prints no value" {
  run --separate-stderr bash "$PRIVATE_VALUE" ACME_TEST_DOMAIN
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ "$stderr" == *"ACME_TEST_DOMAIN"* ]]
  [[ "$stderr" == *"$AGENT_LOOP_SETTINGS"* ]]
}

@test "the placeholder example names every key and holds no real value" {
  example="$REPO_ROOT/settings.example.env"
  [ -f "$example" ]
  run grep -cE '^[A-Z][A-Z0-9_]*=' "$example"
  [ "$output" -ge 1 ]
  while IFS= read -r line; do
    [[ "$line" == *"<"*">"* ]]
  done < <(grep -E '^[A-Z][A-Z0-9_]*=' "$example")
}
