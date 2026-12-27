#!/usr/bin/env bash
# Prints the absolute path of one file in the pinned agent-guardrails tree (config#2509).
# Usage: guardrails-path.sh <path in agent-guardrails>, e.g. hooks/verify-claim.sh
set -euo pipefail

if [[ $# -ne 1 ]]; then
  echo "usage: guardrails-path.sh <path in agent-guardrails>" >&2
  exit 2
fi

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tree="$(bash "$script_dir/guardrails-fetch.sh")"
if [[ ! -e "$tree/$1" ]]; then
  echo "guardrails-path: $1 is not in the pinned tree ($tree)" >&2
  exit 1
fi
printf '%s\n' "$tree/$1"
