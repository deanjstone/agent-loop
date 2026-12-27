#!/usr/bin/env bash
# The T3 project id of one repo, read from this host's T3 server (config#2492), so the owner chat
# does not call `t3_project_list` (about 27k characters a call) to look up one project.
#
#   t3-project-lookup.sh <owner/repo>
#
# It mints a short-lived session, reads the orchestration shell snapshot over HTTP (the read
# t3-settle-thread.sh makes), and hands its `projects` to t3-project-for.sh, which matches
# `repositoryIdentity.canonicalKey` exactly and skips archived and deleted projects. The unfiltered
# `t3_project_list` call is still there for full detail, and for a project on the other host
# (this script reads only the server on this host: pass `environmentId` to `t3_project_list` for
# exhosta from HSTB).
#
# Output and exit status (t3-project-for.sh's, plus 1 and 64):
#   0   stdout the project id
#   3   no live project has the key (stderr names it and any archived project with it)
#   4   more than one live project has the key
#   1   stderr reason: the T3 server could not be reached or its snapshot read
#   64  usage
#
# The bearer token lives only in a mode-600 temp file, passed to curl with `-H @file`, so it never
# appears on a command line, in a URL or in output. The session is revoked on exit.
#
# Env: T3CODE_HOME (~/.t3), T3_BIN (the active t3 binary, else read from T3's own state files),
#      T3_PROC_ROOT (/proc, for tests).
set -uo pipefail

T3_HOME="${T3CODE_HOME:-$HOME/.t3}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  echo "usage: t3-project-lookup.sh <owner/repo>" >&2
  exit 64
}
fail() { echo "t3-project-lookup: $*" >&2; exit 1; }

[ $# -eq 1 ] || usage
REPO="$1"
[[ "$REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || usage

WORK=$(umask 077 && mktemp -d) || fail "could not create a temp dir"
SESSION_ID=""
cleanup() {
  [ -n "$SESSION_ID" ] && "$T3_BIN" auth session revoke "$SESSION_ID" >/dev/null 2>&1
  rm -rf "$WORK"
}
trap cleanup EXIT

read_json_field() {
  python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$1" "$2" 2>/dev/null
}
ORIGIN=$(read_json_field "$T3_HOME/userdata/server-runtime.json" origin)
if [ -z "${T3_BIN:-}" ]; then
  VERSION=$(read_json_field "$T3_HOME/runtime/service-state.json" activeVersion)
  if [ -n "$VERSION" ]; then
    T3_BIN="$T3_HOME/runtime/versions/$VERSION/t3"
  else
    SERVER_PID=$(read_json_field "$T3_HOME/userdata/server-runtime.json" pid)
    [ -n "$SERVER_PID" ] && T3_BIN=$(readlink "${T3_PROC_ROOT:-/proc}/$SERVER_PID/exe")
  fi
fi
if [ -z "$ORIGIN" ] || [ -z "${T3_BIN:-}" ] || [ ! -x "$T3_BIN" ]; then
  fail "T3 server not found"
fi

"$T3_BIN" auth session issue --ttl 5m --label "t3-project-lookup" --json >"$WORK/issued.json" 2>/dev/null \
  || fail "could not mint a T3 session"
SESSION_ID=$(python3 - "$WORK" <<'PY'
import json, os, sys
work = sys.argv[1]
issued = json.load(open(os.path.join(work, "issued.json")))
fd = os.open(os.path.join(work, "auth.hdr"), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
os.write(fd, f"Authorization: Bearer {issued['token']}\n".encode())
os.close(fd)
os.remove(os.path.join(work, "issued.json"))
print(issued["sessionId"])
PY
) || fail "unreadable T3 session"

code=$(curl -s --max-time 15 -H @"$WORK/auth.hdr" -H "x-t3-orchestration-protocol: 2" \
  "$ORIGIN/api/orchestration/shell" -o "$WORK/snapshot.json" -w '%{http_code}')
[ "$code" = "200" ] || fail "T3 snapshot failed (http $code)"
python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$WORK/snapshot.json" 2>/dev/null \
  || fail "T3 snapshot is not JSON (has the server API changed?)"

bash "$HERE/t3-project-for.sh" "$REPO" "$WORK/snapshot.json"
