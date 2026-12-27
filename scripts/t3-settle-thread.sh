#!/usr/bin/env bash
# Stop and settle one T3 Code thread on this host's T3 server (example_conf#1687), so a
# worker thread whose issue the tick closed is never left in the owner's thread list.
#
#   t3-settle-thread.sh <thread-id> [--label <session-label>]
#
# It does what the charter's "Verifying a close" step 5 asks of the orchestrator: a
# `thread.stop` (ends a running turn, holds queued messages, ends PR watches, stops delegated
# tasks) and then `thread.settle`, over the same orchestration RPC socket as
# envs/exhosta/scripts/t3-open-thread.sh (a short-lived admin session, the shell snapshot over
# HTTP, one request per /ws connection). The stop is best effort: an idle thread may refuse it,
# which is a warning on stderr and not a failure. A thread that is already settled, archived or
# deleted is left alone.
#
# The bearer token lives only in a mode-600 temp file, passed to curl with `-H @file`, so it
# never appears on a command line, in a URL or in output. The session is revoked on exit.
#
# Output and exit status:
#   0   stdout "settled<TAB><id>", or "already<TAB><id>" (settled, archived or deleted before)
#   3   stderr "thread <id> is not on this T3 server"; nothing changed. A exhosta thread read
#       from HSTB is not on this server: settle it with `t3_thread_organize settle` and its
#       environmentId
#   1   stderr reason; nothing was changed
#   2   stderr "T3 rejected the settle (<reason>)"; the thread may have been stopped
#   64  stderr usage
#
# Env: T3CODE_HOME (~/.t3), T3_BIN (the active t3 binary, else read from T3's own state files),
#      T3_PROC_ROOT (/proc, for tests).
set -uo pipefail

THREAD_ID="" LABEL="t3-settle-thread"
T3_HOME="${T3CODE_HOME:-$HOME/.t3}"

usage() {
  echo "usage: t3-settle-thread.sh <thread-id> [--label <session-label>]" >&2
  exit 64
}
fail() { echo "$*" >&2; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --label) [ $# -ge 2 ] || usage; LABEL="$2"; shift ;;
    -*) usage ;;
    *) [ -z "$THREAD_ID" ] || usage; THREAD_ID="$1" ;;
  esac
  shift
done
[ -n "$THREAD_ID" ] || usage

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

"$T3_BIN" auth session issue --ttl 5m --label "$LABEL" --json >"$WORK/issued.json" 2>/dev/null \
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

PLAN=$(python3 - "$WORK" "$THREAD_ID" <<'PY'
import json, os, sys, uuid
work, thread_id = sys.argv[1:3]
try:
    snap = json.load(open(os.path.join(work, "snapshot.json")))
except ValueError:
    print("NOTJSON"); sys.exit(0)
thread = next((t for t in snap.get("threads", []) if t.get("id") == thread_id), None)
if thread is None:
    print("ABSENT"); sys.exit(0)
settled = thread.get("settledOverride") == "settled" or (
    thread.get("settledOverride") != "active" and bool(thread.get("settledAt")))
if thread.get("deletedAt") or thread.get("archivedAt") or settled:
    print("ALREADY"); sys.exit(0)
groups_path = os.environ.get("SLOT_WORKER_GROUPS_FILE") or os.path.expanduser("~/.argus/slot-worker-groups.json")
try:
    slot_groups = json.load(open(groups_path))
except (OSError, ValueError):
    slot_groups = {}
waiting_group_ids = {slot_groups.get("waiting"), slot_groups.get("needs_you")} - {None}
current_group = thread.get("group")
steps = []
if current_group and current_group.get("id") in waiting_group_ids:
    # Waiting and Needs you are the tick's groups (config#2911): leave them before the settle.
    steps.append({"type": "thread.group.set", "group": None, "expectedGroup": current_group, "optional": True})
steps += [{"type": "thread.stop", "reason": "settled after its issue closed", "stopDelegatedTasks": True, "optional": True},
          {"type": "thread.settle"}]
requests = [{"id": str(i + 1), "tag": "orchestration.dispatchCommand", "optional": step.pop("optional", False),
             "payload": dict(step, commandId=str(uuid.uuid4()), threadId=thread_id)}
            for i, step in enumerate(steps)]
with open(os.path.join(work, "requests.json"), "w") as f:
    json.dump(requests, f)
print("SETTLE")
PY
) || fail "could not read the T3 snapshot"

case "$PLAN" in
  NOTJSON) fail "T3 snapshot is not JSON (has the server API changed?)" ;;
  ABSENT)  echo "thread ${THREAD_ID} is not on this T3 server" >&2; exit 3 ;;
  ALREADY) printf 'already\t%s\n' "$THREAD_ID"; exit 0 ;;
esac

# A minimal RFC 6455 client, as in envs/exhosta/scripts/t3-open-thread.sh (stdlib only): one
# Effect RPC Request per connection, frames read until the Exit for that request. A request
# marked optional that fails is a warning; any other failure ends the run (exit 1 when nothing
# was sent yet, 2 once a request may have landed).
python3 - "$WORK" "$ORIGIN" <<'PY'
import base64, json, os, socket, ssl, struct, sys, urllib.parse
work, origin = sys.argv[1:3]

def die(code, reason):
    print(reason, file=sys.stderr); sys.exit(code)

def read_exact(sock, n):
    buf = b""
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise ConnectionError("socket closed")
        buf += chunk
    return buf

def send_frame(sock, opcode, data):
    n = len(data)
    head = bytes([0x80 | opcode])
    head += bytes([0x80 | n]) if n < 126 else bytes([0xFE]) + struct.pack(">H", n) if n < 65536 \
        else bytes([0xFF]) + struct.pack(">Q", n)
    mask = os.urandom(4)
    sock.sendall(head + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(data)))

def read_message(sock):
    data = b""
    while True:
        b0, b1 = read_exact(sock, 2)
        n = b1 & 0x7F
        if n == 126:
            n = struct.unpack(">H", read_exact(sock, 2))[0]
        elif n == 127:
            n = struct.unpack(">Q", read_exact(sock, 8))[0]
        payload = read_exact(sock, n)
        opcode = b0 & 0x0F
        if opcode == 0x8:
            raise ConnectionError("server closed the socket")
        if opcode == 0x9:
            send_frame(sock, 0xA, payload)
            continue
        if opcode in (0x0, 0x1, 0x2):
            data += payload
            if b0 & 0x80:
                return data

url = urllib.parse.urlsplit(origin)
port = url.port or (443 if url.scheme == "https" else 80)
auth = open(os.path.join(work, "auth.hdr")).read().strip()

def connect():
    try:
        sock = socket.create_connection((url.hostname, port), timeout=30)
        if url.scheme == "https":
            sock = ssl.create_default_context().wrap_socket(sock, server_hostname=url.hostname)
        key = base64.b64encode(os.urandom(16)).decode()
        sock.sendall((f"GET /ws?orchestrationProtocol=2 HTTP/1.1\r\nHost: {url.netloc}\r\n"
                      "Upgrade: websocket\r\nConnection: Upgrade\r\n"
                      f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n{auth}\r\n\r\n").encode())
        response = b""
        while b"\r\n\r\n" not in response:
            chunk = sock.recv(4096)
            if not chunk:
                raise ConnectionError("no upgrade response")
            response += chunk
    except (OSError, ConnectionError) as e:
        die(1, f"could not reach the T3 socket ({e})")
    status = response.split(b"\r\n", 1)[0].decode(errors="replace")
    if " 101 " not in status + " ":
        die(1, f"T3 refused the socket upgrade ({status})")
    return sock

def failure_reason(exit_):
    cause = (exit_.get("cause") or [{}])[0]
    error = cause.get("error") or cause.get("defect") or {}
    reason = error.get("message") or error.get("_tag") if isinstance(error, dict) else str(error)
    return reason or "unknown error"

sent = False
for item in json.load(open(os.path.join(work, "requests.json"))):
    optional = item.pop("optional", False)
    try:
        sock = connect()
    except SystemExit as stop:
        if optional:
            print(f"warning: could not send {item['payload']['type']}", file=sys.stderr)
            continue
        sys.exit(stop.code if not sent else 2)
    request = {"_tag": "Request", "id": item["id"], "tag": item["tag"], "payload": item["payload"], "headers": []}
    exit_ = None
    try:
        send_frame(sock, 0x1, json.dumps(request).encode())
        sent = True
        while True:
            decoded = json.loads(read_message(sock))
            exit_ = next((m["exit"] for m in (decoded if isinstance(decoded, list) else [decoded])
                          if m.get("_tag") == "Exit" and m.get("requestId") == item["id"]), None)
            if exit_ is not None:
                break
    except (OSError, ConnectionError, ValueError) as e:
        if optional:
            print(f"warning: {item['payload']['type']} got no reply ({e})", file=sys.stderr)
            continue
        die(2, f"T3 rejected the settle (no reply: {e})")
    finally:
        sock.close()
    if exit_.get("_tag") != "Success":
        if optional:
            print(f"warning: {item['payload']['type']} refused ({failure_reason(exit_)})", file=sys.stderr)
            continue
        die(2, f"T3 rejected the settle ({failure_reason(exit_)})")
PY
rc=$?
[ "$rc" -eq 0 ] || exit "$rc"

printf 'settled\t%s\n' "$THREAD_ID"
exit 0
