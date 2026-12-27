#!/usr/bin/env bash
# The hook and script tests, as CI runs them:
#
#   bash scripts/check.sh                 # every Bats file, then the agent profile checks
#   bash scripts/check.sh tests/a.bats    # only those files
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
builtin cd "$root"

ARGUS_GUARDRAILS_TREE="${ARGUS_GUARDRAILS_TREE:-$(bash scripts/guardrails-fetch.sh)}"
export ARGUS_GUARDRAILS_TREE

if [ "$#" -gt 0 ]; then
  exec bats "$@"
fi
bats tests/*.bats
bash agents/scripts/check.sh
