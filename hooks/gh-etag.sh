#!/usr/bin/env bash
# `gh`, with conditional requests for a plain `gh api` GET (example_conf#1726): see hooks/gh_etag.py.
#
#   GH_ETAG_REAL_BIN=gh hooks/gh-etag.sh api repos/<owner>/<repo>/branches/main
#
# A shell script that calls "$GH_BIN" points GH_BIN here (scripts/trunk-health.sh does) and puts the gh it would
# have run in GH_ETAG_REAL_BIN. Every other call, and every `gh api` call that is not a plain GET, reaches that gh
# unchanged. gh's exit status is this script's.
set -uo pipefail
exec python3 "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/gh_etag.py" "$@"
