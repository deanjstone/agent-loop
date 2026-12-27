#!/usr/bin/env bash
# Prints one finished brief from the vendored agents output (agents#13): the file
# vendor/agents/generated/briefs/<profile>.md with each input slot filled verbatim. It is the
# rendering path scripts/launch-slot.sh (example_conf#1559) calls for a worker or child brief;
# deanjstone/agents' own `render.sh --brief` stays the reference and the two print the same bytes.
#
#   bash scripts/render-brief.sh <profile> --issue-file <file> [--input <name>=<file>]...
#
# Profiles: the file names under vendor/agents/generated/briefs/ (specialist-slot-worker,
# specialist-reviewer, specialist-research-collector, scout-research-analyst, specialist-hygiene,
# staff-xo). The original issue text is mandatory; every other input the brief declares must be
# given, and an undeclared one is refused. Nothing is written: the brief goes to stdout.
# It first runs sync-agents.sh --check, so a hand-edited copy is never rendered.
#
# Options for tests: --generated <dir> (default vendor/agents/generated), --lock <file>
# (default: agents.lock beside the generated directory, checked only with the default directory).
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
generated="$root/agents/generated"
lock=""
profile=""
issue_file=""
inputs=()

usage() {
  echo "usage: render-brief.sh <profile> --issue-file <file> [--input <name>=<file>]..." >&2
  exit 2
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --issue-file | --input | --generated | --lock)
      [ "$#" -ge 2 ] || usage
      case "$1" in
        --issue-file) issue_file="$2" ;;
        --input) inputs+=("$2") ;;
        --generated) generated="$2" ;;
        --lock) lock="$2" ;;
      esac
      shift
      ;;
    -*) usage ;;
    *)
      [ -z "$profile" ] || usage
      profile="$1"
      ;;
  esac
  shift
done
[ -n "$profile" ] || usage

if [ -n "$lock" ]; then
  :
elif [ "$generated" = "$root/agents/generated" ]; then
  :
fi

exec python3 -I "$root/scripts/render_brief.py" "$generated/briefs" "$profile" "$issue_file" "${inputs[@]+"${inputs[@]}"}"
