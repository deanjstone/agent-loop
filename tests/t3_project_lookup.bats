#!/usr/bin/env bats
#
# scripts/t3-project-lookup.sh (config#2492): the id of one repo's T3 project, read from the
# local T3 server's shell snapshot, so the owner chat need not call t3_project_list (27k characters
# a call). The match is t3-project-for.sh's. T3 is the stub of t3_stub_helper.bash.

bats_require_minimum_version 1.5.0

load test_helper.bash
load t3_stub_helper.bash

setup() {
  REPO_ROOT="$(repo_root)"
  SCRIPT="$REPO_ROOT/scripts/t3-project-lookup.sh"
  setup_t3_stubs
  cat > "$STUB_BIN/snapshot.json" <<'JSON'
{"projects": [
 {"id": "mcp:old", "title": "bapp_7", "repositoryIdentity": {"canonicalKey": "github.com/deanjstone/bapp_7"}, "archivedAt": "2026-11-21T10:00:00Z", "deletedAt": null},
 {"id": "mcp:atto", "title": "atto", "repositoryIdentity": {"canonicalKey": "github.com/acme-org/atto"}, "archivedAt": null, "deletedAt": null},
 {"id": "mcp:cfg-a", "title": "config", "repositoryIdentity": {"canonicalKey": "github.com/acme-org/config"}, "archivedAt": null, "deletedAt": null},
 {"id": "mcp:cfg-b", "title": "config copy", "repositoryIdentity": {"canonicalKey": "github.com/acme-org/config"}, "archivedAt": null, "deletedAt": null}
 ],
 "threads": []}
JSON
}

teardown() {
  teardown_t3_stubs
}

@test "prints the live project id for the repo and nothing else" {
  run --separate-stderr "$SCRIPT" acme-org/atto
  [ "$status" -eq 0 ]
  [ "$output" = "mcp:atto" ]
}

@test "a repo with only an archived project exits 3 and names the key" {
  run --separate-stderr "$SCRIPT" deanjstone/bapp_7
  [ "$status" -eq 3 ]
  [ -z "$output" ]
  [[ "$stderr" == *"github.com/deanjstone/bapp_7"* ]]
  [[ "$stderr" == *"mcp:old"* ]]
}

@test "two live projects for the repo exit 4" {
  run --separate-stderr "$SCRIPT" acme-org/config
  [ "$status" -eq 4 ]
  [[ "$stderr" == *"mcp:cfg-a"* ]]
}

@test "the session is revoked and the token never reaches a command line or the output" {
  run "$SCRIPT" acme-org/atto
  [[ "$output" != *tok-SECRET* ]]
  ! grep -q "tok-SECRET" "$STUB_BIN/t3.log"
  [ ! -e "$STUB_BIN/sessions" ]
}

@test "a snapshot that is not JSON exits 1" {
  touch "$STUB_BIN/html_snapshot"
  run --separate-stderr "$SCRIPT" acme-org/atto
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"not JSON"* ]]
}

@test "an unreachable server exits 1" {
  touch "$STUB_BIN/curl_refuses"
  run --separate-stderr "$SCRIPT" acme-org/atto
  [ "$status" -eq 1 ]
  [ -z "$output" ]
}

@test "a repo that is not owner/repo exits 64" {
  run --separate-stderr "$SCRIPT" atto
  [ "$status" -eq 64 ]
}
