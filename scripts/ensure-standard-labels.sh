#!/usr/bin/env bash
# Give one repo the declared standard labels (wave, mode, type, needs, steer) from labels/labels.json.
# Creates a missing label and renames a default one to its declared name (e.g. bug -> type:bug).
# Never changes a label the repo already has, and never touches any other family.
# A dry run unless --confirm. Safe to run twice: a repo that has the set gets no writes.
#
#   bash scripts/ensure-standard-labels.sh <owner/repo> [--confirm]
set -euo pipefail

usage() {
  echo "usage: ensure-standard-labels.sh <owner/repo> [--confirm]" >&2
  exit 2
}

[ "$#" -ge 1 ] || usage
repo="$1"
shift
case "$repo" in
  */*) ;;
  *) usage ;;
esac
for arg in "$@"; do
  case "$arg" in
    --confirm | --dry-run) ;;
    *) usage ;;
  esac
done

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec python3 "$script_dir/../hooks/backlog-labels.py" sync --repo "$repo" \
  --only create,rename --family wave,mode,type,needs,steer "$@"
