# worker_brief helper for the Bats files that pin a worker rule. Load after test_helper.bash
# (repo_root comes from it). This file names scripts/launch-slot.sh, so only the files that load
# it are selected when that script changes, not every file that loads test_helper.bash
# (example_conf#1992).

# worker_brief [pr|trunk]: the brief scripts/launch-slot.sh renders (vendored profile plus
# addendum) for a fixture issue, on stdout. Tests that pin a worker rule read this, not the
# charter, which only points at the helper (example_conf#1559). Set BATS_TEST_TMPDIR (bats does).
worker_brief() {
  local flow="${1:-pr}" root gh_stub
  root="$(repo_root)"
  gh_stub="${BATS_TEST_TMPDIR:?}/worker-brief-gh"
  cat >"$gh_stub" <<'SH'
#!/usr/bin/env bash
printf '{"title":"Fixture issue","author":{"login":"acme-org"},"body":"Body.","labels":[],"url":"https://github.com/acme/widgets/issues/1"}'
SH
  chmod +x "$gh_stub"
  GH_BIN="$gh_stub" bash "$root/scripts/launch-slot.sh" acme/widgets#1 \
    --orchestrator orchestrator-thread-fixture --flow "$flow" --brief-only
}
