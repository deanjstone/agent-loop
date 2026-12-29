#!/usr/bin/env bash
# Open a T3 Code thread in a project and start its first turn with a prompt, so the work
# is already running in T3 when the owner opens it.
#
#   t3-open-thread.sh (--project <workspace-root> | --project-id <id>) --title <title> --prompt-file <path|->
#                     [--dedup-prefix <prefix>] [--keep-thread <id>] [--reuse]
#                     [--model <json>] [--label <session-label>]
#                     [--base-ref <ref> [--worktree-branch <branch>] [--from-origin]]
#
# --project-id (config#2238) names the live T3 project by id instead of its workspace root; with both,
# the id wins. A worktree needs --base-ref; --worktree-branch is optional (T3 names the branch when omitted).
#
# The t3 CLI has no "start a thread" command, so this talks to the running server the way
# its web client does, on orchestration protocol 2: mint an admin session, read the shell
# snapshot from GET /api/orchestration/shell, then call the orchestration.launchThread RPC
# over the /ws WebSocket, which creates the thread and starts its first turn in one
# command. T3 0.0.46 removed the older HTTP snapshot and dispatch routes this used to POST
# to; an unknown /api route now returns the web app's HTML with a 200.
#
# --dedup-prefix: if an open thread in the project already has a title starting with this
# prefix, nothing is created. Archiving or settling that thread is how the owner says
# "done". Settled means settledOverride == "settled", the field T3's own clients file a
# thread under Settled by; the server also stamps it when it auto-settles an idle thread.
# --keep-thread <id>: if that thread exists and is live (not deleted, archived or settled),
# nothing is created or changed: stdout "live<TAB><title><TAB><id>". Settled is the same test
# as for --dedup-prefix, and a settledAt alone (no settledOverride) counts too.
# --reuse: when no thread is kept, look in the project for a thread whose title is exactly
# --title (a live one first, then the newest). A match is brought back instead of launching a
# new thread: thread.unarchive if archived, thread.unsettle if settled, thread.unsnooze if
# snoozed, each over the same RPC socket, in that order (T3 refuses a settle-state change on
# an archived thread). stdout "reused<TAB><title><TAB><id>". Only with no match is a thread
# launched; the prompt is delivered by that launch alone, so a caller that gets "reused" or
# "live" sends the prompt itself (example_conf#1556, hooks/loop-wake.sh).
# --model: modelSelection JSON; defaults to whatever model the most recent thread used.
# --worktree-branch/--base-ref: launch into a new worktree on <branch>, cut from <ref>,
# instead of the project's main checkout (workspaceStrategy "root", the default). Both or
# neither. --from-origin fetches and starts from origin/<ref> rather than the local ref.
#
# The bearer token lives only in a mode-600 temp file, passed to curl with `-H @file` and
# read from that file into the WebSocket upgrade headers, so it never appears on a command
# line (`ps`), in a URL or in output. It is short-lived and revoked
# on exit either way.
#
# Output and exit status:
#   0   stdout "created<TAB><title><TAB><thread-id>", or with --keep-thread / --reuse
#       "live<TAB>..." or "reused<TAB>..." (the title and id of the thread in hand)
#   10  stdout "open<TAB><existing title>"          (--dedup-prefix matched)
#   1   stderr reason; nothing was created
#   2   stderr "T3 rejected the thread (<reason>)"; the thread may have landed
#   64  stderr usage
set -uo pipefail

PROJECT_ROOT="" PROJECT_ID="" TITLE="" PROMPT_FILE="" DEDUP_PREFIX="" KEEP_THREAD="" REUSE=false MODEL_JSON="" LABEL="t3-open-thread"
WORKTREE_BRANCH="" HAS_BRANCH=false BASE_REF="" FROM_ORIGIN=false WORKTREE_FLAGS=false
T3_HOME="${T3CODE_HOME:-$HOME/.t3}"
DEFAULT_MODEL_JSON='{"instanceId": "claudeAgent", "model": "claude-opus-5-6"}'

usage() {
  echo "usage: t3-open-thread.sh (--project <workspace-root> | --project-id <id>) --title <title> --prompt-file <path|-> [--dedup-prefix <prefix>] [--keep-thread <id>] [--reuse] [--model <json>] [--label <label>] [--base-ref <ref> [--worktree-branch <branch>] [--from-origin]]" >&2
  exit 64
}
fail() { echo "$*" >&2; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --project)      PROJECT_ROOT="${2:-}"; shift ;;
    --project-id)   PROJECT_ID="${2:-}"; shift ;;
    --title)        TITLE="${2:-}"; shift ;;
    --prompt-file)  PROMPT_FILE="${2:-}"; shift ;;
    --dedup-prefix) DEDUP_PREFIX="${2:-}"; shift ;;
    --keep-thread)  KEEP_THREAD="${2:-}"; shift ;;
    --reuse)        REUSE=true ;;
    --model)        MODEL_JSON="${2:-}"; shift ;;
    --label)        LABEL="${2:-}"; shift ;;
    --worktree-branch) WORKTREE_BRANCH="${2:-}"; HAS_BRANCH=true; WORKTREE_FLAGS=true; shift ;;
    --base-ref)     BASE_REF="${2:-}"; WORKTREE_FLAGS=true; shift ;;
    --from-origin)  FROM_ORIGIN=true; WORKTREE_FLAGS=true ;;
    *) usage ;;
  esac
  shift
done
if { [ -z "$PROJECT_ROOT" ] && [ -z "$PROJECT_ID" ]; } || [ -z "$TITLE" ] || [ -z "$PROMPT_FILE" ]; then usage; fi

# workspaceStrategy for launchThread: the project's main checkout unless a worktree is asked for.
# A worktree launch needs baseRef; its branch is optional (T3 names one when it is left out), but an
# empty --worktree-branch is refused rather than sent (config#2238: the launch-slot file route has no branch).
WORKSPACE_STRATEGY='{"type": "root"}'
if [ "$WORKTREE_FLAGS" = true ]; then
  if [ -z "$BASE_REF" ]; then
    echo "--base-ref is required for a worktree launch (--worktree-branch and --from-origin need it)" >&2
    exit 64
  fi
  if [ "$HAS_BRANCH" = true ] && [ -z "$WORKTREE_BRANCH" ]; then
    echo "--worktree-branch must not be empty" >&2
    exit 64
  fi
  command -v jq >/dev/null || fail "jq is required for a worktree launch"
  WORKSPACE_STRATEGY=$(jq -cn --arg branch "$WORKTREE_BRANCH" --arg baseRef "$BASE_REF" \
    --argjson startFromOrigin "$FROM_ORIGIN" \
    '{type: "worktree", baseRef: $baseRef, startFromOrigin: $startFromOrigin} + (if $branch == "" then {} else {branch: $branch} end)') \
    || fail "could not build the worktree strategy"
fi

WORK=$(umask 077 && mktemp -d) || fail "could not create a temp dir"
SESSION_ID=""
cleanup() {
  [ -n "$SESSION_ID" ] && "$T3_BIN" auth session revoke "$SESSION_ID" >/dev/null 2>&1
  rm -rf "$WORK"
}
trap cleanup EXIT

# Read the prompt before touching the server, so a bad prompt never mints a session.
if [ "$PROMPT_FILE" = "-" ]; then
  cat > "$WORK/prompt.txt"
else
  cat -- "$PROMPT_FILE" > "$WORK/prompt.txt" 2>/dev/null || { echo "cannot read $PROMPT_FILE" >&2; exit 64; }
fi
[ -s "$WORK/prompt.txt" ] || { echo "prompt is empty" >&2; exit 64; }

# ── Locate the running server and the active binary ─────────────────────────
# Both are read from T3's own state files: the versioned binary path changes on every
# `t3 update`, and the origin is whatever host/port the service bound. A service install
# (exhosta) records its active version in runtime/service-state.json; the desktop app
# (HSTB) has no service state and runs a content-addressed binary, so fall back to the
# executable of the server process recorded in server-runtime.json.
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

# ── Snapshot → project, dedup, payloads ─────────────────────────────────────
code=$(curl -s --max-time 15 -H @"$WORK/auth.hdr" -H "x-t3-orchestration-protocol: 2" \
  "$ORIGIN/api/orchestration/shell" -o "$WORK/snapshot.json" -w '%{http_code}')
[ "$code" = "200" ] || fail "T3 snapshot failed (http $code)"

PLAN=$(python3 - "$WORK" "$PROJECT_ROOT" "$TITLE" "$DEDUP_PREFIX" "$MODEL_JSON" "$DEFAULT_MODEL_JSON" \
  "$WORKSPACE_STRATEGY" "$KEEP_THREAD" "$REUSE" "$PROJECT_ID" <<'PY'
import json, os, sys, uuid
work, root, title, prefix, model_json, default_model, strategy_json, keep_id, reuse, project_id = sys.argv[1:11]
try:
    snap = json.load(open(os.path.join(work, "snapshot.json")))
except ValueError:
    print("NOTJSON"); sys.exit(0)
live = lambda x: not x.get("deletedAt")

if project_id:
    project = next((p for p in snap.get("projects", []) if live(p) and p.get("id") == project_id), None)
else:
    project = next((p for p in snap.get("projects", [])
                    if live(p) and os.path.normpath(p.get("workspaceRoot", "")) == os.path.normpath(root)), None)
if project is None:
    print("NOPROJECT"); sys.exit(0)

threads = [t for t in snap.get("threads", []) if live(t)]
if prefix:
    for t in threads:
        if t.get("projectId") == project["id"] and not t.get("archivedAt") \
                and t.get("settledOverride") != "settled" \
                and t.get("title", "").startswith(prefix):
            print("OPEN\t" + t["title"]); sys.exit(0)

def settled(t):
    return t.get("settledOverride") == "settled" or (t.get("settledOverride") != "active" and bool(t.get("settledAt")))

def live_thread(t):
    return not t.get("archivedAt") and not settled(t)

# --keep-thread: the thread the caller already points at, left alone while it is live.
if keep_id:
    kept = next((t for t in threads if t.get("id") == keep_id), None)
    if kept is not None and live_thread(kept):
        print("LIVE\t" + kept.get("title", "") + "\t" + keep_id); sys.exit(0)

# --reuse: bring back the thread whose title is today's name rather than launch a second one.
if reuse == "true":
    matches = [t for t in threads if t.get("projectId") == project["id"] and t.get("title") == title]
    if matches:
        matches.sort(key=lambda t: t.get("createdAt", ""), reverse=True)
        matches.sort(key=lambda t: not live_thread(t))
        chosen = matches[0]
        steps = []
        if chosen.get("archivedAt"):
            steps.append({"type": "thread.unarchive"})
        if settled(chosen):
            steps.append({"type": "thread.unsettle", "reason": "user"})
        if chosen.get("snoozedUntil"):
            steps.append({"type": "thread.unsnooze", "reason": "user"})
        requests = [{"id": str(i + 1), "tag": "orchestration.dispatchCommand",
                     "payload": dict(step, commandId=str(uuid.uuid4()), threadId=chosen["id"])}
                    for i, step in enumerate(steps)]
        with open(os.path.join(work, "requests.json"), "w") as f:
            json.dump(requests, f)
        print("REUSE\t" + chosen["id"]); sys.exit(0)

if model_json:
    model = json.loads(model_json)
else:
    recent = sorted((t for t in threads if t.get("modelSelection")),
                    key=lambda t: t.get("createdAt", ""), reverse=True)
    model = recent[0]["modelSelection"] if recent else json.loads(default_model)

text = open(os.path.join(work, "prompt.txt")).read()
thread_id = str(uuid.uuid4())
launch = {"commandId": str(uuid.uuid4()), "threadId": thread_id, "projectId": project["id"],
          "title": title, "modelSelection": model, "runtimeMode": "full-access",
          "interactionMode": "default", "workspaceStrategy": json.loads(strategy_json),
          "initialMessage": {"messageId": str(uuid.uuid4()), "text": text, "attachments": []}}
with open(os.path.join(work, "requests.json"), "w") as f:
    json.dump([{"id": "1", "tag": "orchestration.launchThread", "payload": launch}], f)
print("CREATE\t" + thread_id)
PY
) || fail "could not read the T3 snapshot"

case "$PLAN" in
  NOTJSON)       fail "T3 snapshot is not JSON (has the server API changed?)" ;;
  NOPROJECT)     if [ -n "$PROJECT_ID" ]; then fail "no live T3 project with id $PROJECT_ID"; fi
                 fail "no live T3 project for $PROJECT_ROOT" ;;
  OPEN$'\t'*)    printf 'open\t%s\n' "${PLAN#OPEN$'\t'}"; exit 10 ;;
  LIVE$'\t'*)    printf 'live\t%s\n' "${PLAN#LIVE$'\t'}"; exit 0 ;;
esac
VERB=created
case "$PLAN" in
  REUSE$'\t'*)   VERB=reused; THREAD_ID="${PLAN#REUSE$'\t'}"
                 # The title of the thread in hand is the one asked for: --reuse matches it exactly.
                 ;;
  *)             THREAD_ID="${PLAN#CREATE$'\t'}" ;;
esac

# ── Launch over the RPC socket ──────────────────────────────────────────────
# A minimal RFC 6455 client (stdlib only; nothing to install on either machine): upgrade
# /ws with the bearer header, send one Effect RPC Request, read frames until the Exit
# for that request. Exits 1 if the request was never sent, 2 once it may have landed.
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

# One request per connection, in order: the first failure ends the run. Exit 1 only if the
# first request was never sent; once any request may have landed it is 2.
sent = False
for item in json.load(open(os.path.join(work, "requests.json"))):
    try:
        sock = connect()
    except SystemExit as stop:
        sys.exit(stop.code if not sent else 2)
    request = {"_tag": "Request", "id": item["id"], "tag": item["tag"], "payload": item["payload"], "headers": []}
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
        die(2, f"T3 rejected the thread (no reply: {e})")
    finally:
        sock.close()
    if exit_.get("_tag") != "Success":
        cause = (exit_.get("cause") or [{}])[0]
        error = cause.get("error") or cause.get("defect") or {}
        reason = error.get("message") or error.get("_tag") if isinstance(error, dict) else str(error)
        die(2, f"T3 rejected the thread ({reason or 'unknown error'})")
PY
rc=$?
[ "$rc" -eq 0 ] || exit "$rc"

printf '%s\t%s\t%s\n' "$VERB" "$TITLE" "$THREAD_ID"
exit 0
