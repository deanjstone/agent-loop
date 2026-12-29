# Charter helpers for the Bats files that read the tick charter. Load after test_helper.bash
# (repo_root comes from it). This file names the charter path and the tick-charter docs, so
# scripts/ci-bats-scope.sh selects only the files that load it, not every file that loads
# test_helper.bash (example_conf#1992).

# The tick charter's rarely-needed sections live in docs/reference/tick-charter/ (example_conf#1684).
# tick_docs_text prints them all, each "# Title" promoted to "## Title" so a section lookup finds it.
tick_docs_text() {
  local root f
  root="$(repo_root)"
  for f in "$root"/docs/reference/tick-charter/*.md; do
    sed -e 's/^# /## /' "$f"
    echo
  done
}

# charter_with_docs prints the path of a temp file holding the tick charter followed by every
# on-demand file, for a test that asserts a rule wherever it now lives.
charter_with_docs() {
  local root out
  root="$(repo_root)"
  out="${BATS_TEST_TMPDIR:-$(mktemp -d)}/orchestrator-with-docs.md"
  { cat "$root/envs/wsl2/charters/orchestrator.md"; echo; tick_docs_text; } > "$out"
  echo "$out"
}
