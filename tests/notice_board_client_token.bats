# scripts/sample_board-client-token.sh writes each machine's sample_board device
# token from Bitwarden Secrets Manager to ~/.argus/sample_board/token, where the
# MCP headersHelper (and the SessionStart hook, argus#476) read it. Run on WSL2,
# it writes the Windows token into the Windows home too: Windows has no bws. On
# the homelab it writes only the homelab token.

load test_helper.bash

setup() {
  REPO_ROOT="$(repo_root)"
  setup_fake_home
  SCRIPT="$REPO_ROOT/scripts/sample_board-client-token.sh"
  STUB_BIN="$HOME/bin"
  mkdir -p "$STUB_BIN"
  export PATH="$STUB_BIN:$PATH"
  export BWS_TOKEN_FILE="$HOME/.bws_token"
  echo 'BWS_ACCESS_TOKEN=fake-access-token' > "$BWS_TOKEN_FILE"
  export NOTICE_BOARD_DEVICE=wsl2
  export NOTICE_BOARD_WINDOWS_HOME="$HOME/winhome"
  mkdir -p "$NOTICE_BOARD_WINDOWS_HOME"
  WSL_SECRET="fake-wsl-secret-fixture"
  WIN_SECRET="fake-win-secret-fixture"
}

teardown() {
  teardown_fake_home
}

stub_bws() {
  local json="$1"
  cat > "$STUB_BIN/bws" <<EOF
#!/usr/bin/env bash
[[ "\$*" != *"--access-token"* && "\${BWS_ACCESS_TOKEN:-}" == fake-access-token ]] || { echo "bad args: \$*" >&2; exit 2; }
echo '$json'
EOF
  chmod +x "$STUB_BIN/bws"
}

both_secrets() {
  stub_bws "[{\"key\":\"sample_board-token-wsl2\",\"value\":\"$WSL_SECRET\"},{\"key\":\"sample_board-token-windows\",\"value\":\"$WIN_SECRET\"},{\"key\":\"other\",\"value\":\"x\"}]"
}

@test "writes each device's token, owner-only, never prints a token, and replaces an existing token" {
  both_secrets

  run bash "$SCRIPT"

  echo "case: first write" >&2
  [ "$status" -eq 0 ]
  [ "$(cat "$HOME/.argus/sample_board/token")" = "$WSL_SECRET" ]
  [ "$(cat "$NOTICE_BOARD_WINDOWS_HOME/.argus/sample_board/token")" = "$WIN_SECRET" ]
  [ "$(stat -c %a "$HOME/.argus/sample_board/token")" = "600" ]
  [ "$(stat -c %a "$HOME/.argus/sample_board")" = "700" ]
  [[ "$output" != *"$WSL_SECRET"* ]]
  [[ "$output" != *"$WIN_SECRET"* ]]

  echo "case: replaces an existing token" >&2
  echo old > "$HOME/.argus/sample_board/token"

  run bash "$SCRIPT"

  [ "$status" -eq 0 ]
  [ "$(cat "$HOME/.argus/sample_board/token")" = "$WSL_SECRET" ]
}

@test "fails, naming the secret, when this machine's token is missing from BWS" {
  stub_bws '[{"key":"sample_board-token-windows","value":"x"}]'

  run bash "$SCRIPT"

  [ "$status" -eq 1 ]
  [[ "$output" == *"sample_board-token-wsl2"* ]]
  [ ! -e "$HOME/.argus/sample_board/token" ]
}

@test "skips Windows with a warning when there is no Windows home" {
  both_secrets
  export NOTICE_BOARD_WINDOWS_HOME="$HOME/does-not-exist"

  run bash "$SCRIPT"

  [ "$status" -eq 0 ]
  [ "$(cat "$HOME/.argus/sample_board/token")" = "$WSL_SECRET" ]
  [[ "$output" == *"Windows"* ]]
}

@test "fails when the BWS token file is missing" {
  both_secrets
  rm "$BWS_TOKEN_FILE"

  run bash "$SCRIPT"

  [ "$status" -eq 1 ]
  [[ "$output" == *"BWS"* ]]
}

@test "dry-run writes nothing" {
  both_secrets

  run bash "$SCRIPT" --dry-run

  [ "$status" -eq 0 ]
  [ ! -e "$HOME/.argus/sample_board/token" ]
  [ ! -e "$NOTICE_BOARD_WINDOWS_HOME/.argus/sample_board/token" ]
  [[ "$output" == *"dry-run"* ]]
}

@test "on the homelab, writes only the homelab token" {
  export NOTICE_BOARD_DEVICE=homelab
  HOMELAB_SECRET="homelab-secret-0123456789abcdef"
  stub_bws "[{\"key\":\"sample_board-token-homelab\",\"value\":\"$HOMELAB_SECRET\"},{\"key\":\"sample_board-token-windows\",\"value\":\"$WIN_SECRET\"}]"

  run bash "$SCRIPT"

  [ "$status" -eq 0 ]
  [ "$(cat "$HOME/.argus/sample_board/token")" = "$HOMELAB_SECRET" ]
  [ ! -e "$NOTICE_BOARD_WINDOWS_HOME/.argus/sample_board/token" ]
  [[ "$output" != *"$HOMELAB_SECRET"* ]]
}
