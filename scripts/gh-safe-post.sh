#!/usr/bin/env bash
# Entry point the worker scripts and the worker brief call (config#2509). The body-scan gate lives
# in agent-guardrails at the pinned commit; this runs it with the same arguments and nothing else.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
target="$(bash "$script_dir/guardrails-path.sh" scripts/gh-safe-post.sh)" || exit 1
exec bash "$target" "$@"
