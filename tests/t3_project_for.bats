#!/usr/bin/env bats
#
# scripts/t3-project-for.sh (example_conf#1675): picks a repo's T3 project from
# t3_project_list output by repositoryIdentity.canonicalKey, never by title, and
# skips archived or deleted projects. A miss names the key it searched for.

bats_require_minimum_version 1.5.0
load test_helper.bash

setup() {
  ROOT="$(repo_root)"
  SCRIPT="$ROOT/scripts/t3-project-for.sh"
  LIST="$BATS_TEST_TMPDIR/list.json"
  cat >"$LIST" <<'JSON'
{"projects":[
 {"id":"mcp:old","title":"bapp_7","repositoryIdentity":{"canonicalKey":"github.com/deanjstone/bapp_7"},"archivedAt":"2026-11-21T10:00:00Z","deletedAt":null},
 {"id":"mcp:atto","title":"atto","repositoryIdentity":{"canonicalKey":"github.com/acme-org/atto"},"archivedAt":null,"deletedAt":null},
 {"id":"mcp:budget","title":"budget","repositoryIdentity":{"canonicalKey":"github.com/acme-org/budget"},"archivedAt":null,"deletedAt":null},
 {"id":"mcp:scratch","title":"atto-notes","repositoryIdentity":null,"archivedAt":null,"deletedAt":null},
 {"id":"mcp:gone","title":"widgets","repositoryIdentity":{"canonicalKey":"github.com/acme/widgets"},"archivedAt":null,"deletedAt":"2026-11-01T00:00:00Z"},
 {"id":"mcp:wold","title":"widgets-old","repositoryIdentity":{"canonicalKey":"github.com/acme/widgets"},"archivedAt":"2026-10-01T00:00:00Z","deletedAt":null}
],"nextCursor":null}
JSON
}

@test "matches canonicalKey exactly, not the archived bapp_7 by name prefix" {
  run --separate-stderr bash "$SCRIPT" acme-org/atto "$LIST"
  [ "$status" -eq 0 ]
  [ "$output" = "mcp:atto" ]
}

@test "reads the list from stdin when no file is given" {
  run --separate-stderr bash -c 'bash "$1" acme-org/budget <"$2"' _ "$SCRIPT" "$LIST"
  [ "$status" -eq 0 ]
  [ "$output" = "mcp:budget" ]
}

@test "matches case-insensitively, as GitHub names do" {
  run --separate-stderr bash "$SCRIPT" Acme-Org/Atto "$LIST"
  [ "$status" -eq 0 ]
  [ "$output" = "mcp:atto" ]
}

@test "skips archived projects: a repo with only an archived project is a miss" {
  run --separate-stderr bash "$SCRIPT" deanjstone/bapp_7 "$LIST"
  [ "$status" -eq 3 ]
  [ -z "$output" ]
  [[ "$stderr" == *"github.com/deanjstone/bapp_7"* ]]
  [[ "$stderr" == *"mcp:old"* ]]
}

@test "skips deleted projects" {
  run --separate-stderr bash "$SCRIPT" acme/widgets "$LIST"
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"github.com/acme/widgets"* ]]
}

@test "a miss names the key it searched for and prints nothing on stdout" {
  run --separate-stderr bash "$SCRIPT" acme/nothing "$LIST"
  [ "$status" -eq 3 ]
  [ -z "$output" ]
  [[ "$stderr" == *"github.com/acme/nothing"* ]]
}

@test "a title that matches the repo name is not enough" {
  run --separate-stderr bash "$SCRIPT" deanjstone/atto "$LIST"
  [ "$status" -eq 3 ]
  [ -z "$output" ]
}

@test "two live projects for one key: refuses, names both ids" {
  jq '.projects += [{"id":"mcp:atto2","title":"atto copy","repositoryIdentity":{"canonicalKey":"github.com/acme-org/atto"},"archivedAt":null,"deletedAt":null}]' "$LIST" >"$LIST.2"
  run --separate-stderr bash "$SCRIPT" acme-org/atto "$LIST.2"
  [ "$status" -eq 4 ]
  [ -z "$output" ]
  [[ "$stderr" == *"mcp:atto"* && "$stderr" == *"mcp:atto2"* ]]
}

@test "several pages: files are merged" {
  printf '{"projects":[{"id":"mcp:p2","title":"x","repositoryIdentity":{"canonicalKey":"github.com/acme/two"},"archivedAt":null,"deletedAt":null}],"nextCursor":null}' >"$BATS_TEST_TMPDIR/p2.json"
  run --separate-stderr bash "$SCRIPT" acme/two "$LIST" "$BATS_TEST_TMPDIR/p2.json"
  [ "$status" -eq 0 ]
  [ "$output" = "mcp:p2" ]
}

@test "bad repo argument or unreadable input is a usage error" {
  run --separate-stderr bash "$SCRIPT" "not a repo" "$LIST"
  [ "$status" -eq 2 ]
  run --separate-stderr bash "$SCRIPT" acme/widgets "$BATS_TEST_TMPDIR/missing.json"
  [ "$status" -eq 2 ]
  printf 'not json' >"$BATS_TEST_TMPDIR/bad.json"
  run --separate-stderr bash "$SCRIPT" acme/widgets "$BATS_TEST_TMPDIR/bad.json"
  [ "$status" -eq 2 ]
}

@test "empty input is an input error (exit 2), never a missing project" {
  : >"$BATS_TEST_TMPDIR/empty.json"
  run --separate-stderr bash "$SCRIPT" acme/widgets "$BATS_TEST_TMPDIR/empty.json"
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  [[ "$stderr" == *"no project list"* ]]
  run --separate-stderr bash -c 'bash "$1" acme/widgets </dev/null' _ "$SCRIPT"
  [ "$status" -eq 2 ]
}

@test "JSON without a projects array is an input error (exit 2)" {
  printf '{"error":"timeout"}' >"$BATS_TEST_TMPDIR/noproj.json"
  run --separate-stderr bash "$SCRIPT" acme/widgets "$BATS_TEST_TMPDIR/noproj.json"
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"no projects array"* ]]
  printf '[]' >"$BATS_TEST_TMPDIR/arr.json"
  run --separate-stderr bash "$SCRIPT" acme/widgets "$BATS_TEST_TMPDIR/arr.json"
  [ "$status" -eq 2 ]
}

@test "a page with projects: [] is a real empty list, so a miss is exit 3" {
  printf '{"projects":[],"nextCursor":null}' >"$BATS_TEST_TMPDIR/none.json"
  run --separate-stderr bash "$SCRIPT" acme/widgets "$BATS_TEST_TMPDIR/none.json"
  [ "$status" -eq 3 ]
}

@test "a miss on a truncated list (nextCursor set on the last page) is exit 2" {
  jq '.nextCursor = "abc"' "$LIST" >"$BATS_TEST_TMPDIR/cut.json"
  run --separate-stderr bash "$SCRIPT" acme/nothing "$BATS_TEST_TMPDIR/cut.json"
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"nextCursor"* ]]
}

@test "a hit on a truncated list still prints the id" {
  jq '.nextCursor = "abc"' "$LIST" >"$BATS_TEST_TMPDIR/cut.json"
  run --separate-stderr bash "$SCRIPT" acme-org/atto "$BATS_TEST_TMPDIR/cut.json"
  [ "$status" -eq 0 ]
  [ "$output" = "mcp:atto" ]
}

@test "pages in order: an earlier page's cursor does not make the merged list truncated" {
  jq '.nextCursor = "p2"' "$LIST" >"$BATS_TEST_TMPDIR/p1.json"
  printf '{"projects":[],"nextCursor":null}' >"$BATS_TEST_TMPDIR/p2.json"
  run --separate-stderr bash "$SCRIPT" acme/nothing "$BATS_TEST_TMPDIR/p1.json" "$BATS_TEST_TMPDIR/p2.json"
  [ "$status" -eq 3 ]
}
