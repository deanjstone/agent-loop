# Stubs for scripts that drive a running T3 Code server (t3-open-thread.sh and its
# callers): a fake versioned t3 binary that issues/revokes/lists sessions, a fake curl
# that serves $STUB_BIN/snapshot.json as the orchestration shell snapshot, and a real
# local WebSocket server that answers orchestration.launchThread and records each request
# to launched.jsonl.
#
# Failure toggles for the T3 API canary (hooks/t3-api-canary.sh), each a flag file in
# $STUB_BIN: html_snapshot (shell route answers the web app's HTML), ws_refuses (the
# /ws upgrade is answered with HTML, not 101), unknown_launch (launchThread is not a
# known RPC), probe_accepts (an invalid launchThread payload is accepted), probe_writes
# (an invalid launchThread payload creates a thread), mint_fails (no session can be
# issued), no_revoke (a revoked session stays in the session list), curl_times_out
# (the shell route outlasts --max-time: curl exits 28), curl_refuses (nothing listens:
# curl exits 7). The fake curl logs each --max-time value to max_time.log.
# Loop-state (hooks/t3-auto-update.sh asks it over POST <url>/mcp): the fake curl serves
# $STUB_BIN/mcp_reply.json for any */mcp URL and logs each request body to loop_state.log;
# loop_state_refuses (curl exits 7) and loop_state_401 (HTTP 401) are failure toggles.
# fail_ungroup makes a thread.group.set command fail (t3-settle-thread.sh).
# fail_stop / fail_settle make a thread.stop / thread.settle command fail (t3-settle-thread.sh).
# An invalid launchThread payload (one with no commandId) is the canary's probe: it is
# recorded to probes.jsonl, not launched.jsonl.

setup_t3_stubs() {
  STUB_BIN="$(mktemp -d)"
  export PATH="$STUB_BIN:$PATH"
  T3CODE_HOME="$(mktemp -d)"
  export T3CODE_HOME
  mkdir -p "$T3CODE_HOME/userdata" "$T3CODE_HOME/runtime/versions/9.9.9"
  echo '{"activeVersion": "9.9.9", "protocol": 2}' > "$T3CODE_HOME/runtime/service-state.json"

  # fake t3: issues, lists and revokes sessions, logging each call
  cat > "$T3CODE_HOME/runtime/versions/9.9.9/t3" <<T3
#!/usr/bin/env bash
echo "\$*" >> "$STUB_BIN/t3.log"
case "\$1 \$2 \$3" in
  "auth session issue")
    [ -f "$STUB_BIN/mint_fails" ] && { echo "cannot reach server" >&2; exit 1; }
    prev=""; label=""
    for a in "\$@"; do [ "\$prev" = "--label" ] && label="\$a"; prev="\$a"; done
    echo "\$label" >> "$STUB_BIN/sessions"
    echo '{"token": "tok-SECRET", "sessionId": "sess-1", "scopes": [], "expiresAt": "x"}' ;;
  "auth session revoke")
    [ -f "$STUB_BIN/no_revoke" ] || rm -f "$STUB_BIN/sessions"
    echo "Revoked session \$4." ;;
  "auth session list")
    while IFS= read -r label; do printf 'sess-1\n  client: %s | bot\n' "\$label"; done < "$STUB_BIN/sessions" 2>/dev/null
    exit 0 ;;
esac
T3
  chmod +x "$T3CODE_HOME/runtime/versions/9.9.9/t3"

  # fake curl: GET the shell snapshot returns the fixture (or an HTML page when
  # $STUB_BIN/html_snapshot exists, as T3's SPA fallback does for an unknown route)
  cat > "$STUB_BIN/curl" <<CURL
#!/usr/bin/env bash
out=""; url=""
while [ \$# -gt 0 ]; do
  case "\$1" in
    -o) out="\$2"; shift ;;
    -H) [ "\${2#@}" != "\$2" ] && cat "\${2#@}" >> "$STUB_BIN/headers.log"; echo "\$2" | grep -q "^Authorization" && echo "INLINE-AUTH" >> "$STUB_BIN/headers.log"
        [ "\${2#@}" = "\$2" ] && echo "\$2" >> "$STUB_BIN/headers.log"; shift ;;
    --max-time) echo "\$2" >> "$STUB_BIN/max_time.log"; shift ;;
    --data-binary) echo "\$2" >> "$STUB_BIN/loop_state.log"; shift ;;
    -w) shift ;;
    http*) url="\$1" ;;
  esac
  shift
done
body=""; code=200
case "\$url" in
  */mcp)
    echo "\$url" >> "$STUB_BIN/loop_state.urls"
    [ -f "$STUB_BIN/loop_state_refuses" ] && exit 7
    [ -f "$STUB_BIN/loop_state_401" ] && { code=401; body='{"error":"unauthorized"}'; } || body=\$(cat "$STUB_BIN/mcp_reply.json" 2>/dev/null) ;;
  */api/orchestration/shell)
    [ -f "$STUB_BIN/curl_times_out" ] && exit 28
    [ -f "$STUB_BIN/curl_refuses" ] && exit 7
    if [ -f "$STUB_BIN/html_snapshot" ]; then body='<!doctype html><html></html>'; else body=\$(cat "$STUB_BIN/snapshot.json"); fi ;;
esac
if [ -n "\$out" ]; then printf '%s' "\$body" > "\$out"; else printf '%s' "\$body"; fi
printf '%s' "\$code"
CURL
  chmod +x "$STUB_BIN/curl"

  # WebSocket stub: one RPC request per connection, answered with an Effect RPC Exit.
  # $STUB_BIN/fail_launch makes the launch fail; the success reply carries a large
  # projection so the client has to read a 64-bit frame length.
  cat > "$STUB_BIN/ws_stub.py" <<'PY'
import base64, hashlib, json, os, socket, struct, sys
stub = sys.argv[1]
srv = socket.socket()
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", 0))
srv.listen(4)
with open(os.path.join(stub, "ws_port.tmp"), "w") as f:
    f.write(str(srv.getsockname()[1]))
os.rename(os.path.join(stub, "ws_port.tmp"), os.path.join(stub, "ws_port"))

def read_exact(conn, n):
    buf = b""
    while len(buf) < n:
        chunk = conn.recv(n - len(buf))
        if not chunk:
            raise EOFError
        buf += chunk
    return buf

def send_text(conn, text):
    data = text.encode()
    n = len(data)
    head = b"\x81" + (bytes([n]) if n < 126 else b"\x7e" + struct.pack(">H", n) if n < 65536 else b"\x7f" + struct.pack(">Q", n))
    conn.sendall(head + data)

while True:
    conn, _ = srv.accept()
    try:
        req = b""
        while b"\r\n\r\n" not in req:
            req += conn.recv(4096)
        head = req.split(b"\r\n\r\n")[0].decode()
        with open(os.path.join(stub, "ws_headers.log"), "a") as f:
            f.write(head + "\n\n")
        if os.path.exists(os.path.join(stub, "ws_refuses")):
            conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: 15\r\n\r\n<!doctype html>")
            continue
        key = next(l.split(":", 1)[1].strip() for l in head.split("\r\n") if l.lower().startswith("sec-websocket-key:"))
        accept = base64.b64encode(hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()).decode()
        conn.sendall(("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                      f"Sec-WebSocket-Accept: {accept}\r\n\r\n").encode())
        b0, b1 = read_exact(conn, 2)
        n = b1 & 0x7F
        n = struct.unpack(">H", read_exact(conn, 2))[0] if n == 126 else struct.unpack(">Q", read_exact(conn, 8))[0] if n == 127 else n
        mask = read_exact(conn, 4)
        payload = bytes(c ^ mask[i % 4] for i, c in enumerate(read_exact(conn, n)))
        msg = json.loads(payload)
        probe = msg.get("tag") == "orchestration.launchThread" and "commandId" not in msg.get("payload", {})
        with open(os.path.join(stub, "probes.jsonl" if probe else "launched.jsonl"), "a") as f:
            f.write(json.dumps(msg) + "\n")
        send_text(conn, json.dumps({"_tag": "Pong"}))
        if probe:
            if os.path.exists(os.path.join(stub, "unknown_launch")):
                exit_ = {"_tag": "Failure", "cause": [{"_tag": "Die", "defect": "Unknown request tag: orchestration.launchThread"}]}
            elif os.path.exists(os.path.join(stub, "probe_accepts")):
                exit_ = {"_tag": "Success", "value": {}}
            else:
                exit_ = {"_tag": "Failure", "cause": [{"_tag": "Die", "defect": "Missing key\n  at [\"commandId\"]"}]}
            if os.path.exists(os.path.join(stub, "probe_writes")):
                snap_path = os.path.join(stub, "snapshot.json")
                snap = json.load(open(snap_path))
                snap["threads"].append({"id": "t-probe", "projectId": "p", "title": "x"})
                json.dump(snap, open(snap_path, "w"))
        elif msg["payload"].get("type") == "thread.stop" and os.path.exists(os.path.join(stub, "fail_stop")):
            exit_ = {"_tag": "Failure", "cause": [{"_tag": "Fail", "error": {
                "_tag": "OrchestrationV2ThreadStopError", "message": "thread is idle"}}]}
        elif msg["payload"].get("type") == "thread.group.set" and os.path.exists(os.path.join(stub, "fail_ungroup")):
            exit_ = {"_tag": "Failure", "cause": [{"_tag": "Fail", "error": {
                "_tag": "OrchestrationV2ThreadGroupError", "message": "thread is idle"}}]}
        elif msg["payload"].get("type") == "thread.settle" and os.path.exists(os.path.join(stub, "fail_settle")):
            exit_ = {"_tag": "Failure", "cause": [{"_tag": "Fail", "error": {
                "_tag": "OrchestrationV2ThreadSettleError", "message": "thread has a running turn"}}]}
        elif os.path.exists(os.path.join(stub, "fail_launch")):
            exit_ = {"_tag": "Failure", "cause": [{"_tag": "Fail", "error": {
                "_tag": "OrchestrationV2ThreadLaunchError", "message": "project is archived"}}]}
        else:
            exit_ = {"_tag": "Success", "value": {"threadId": msg["payload"].get("threadId", "t-new"),
                                                  "projection": {"pad": "x" * 70000}, "resumed": False}}
        send_text(conn, json.dumps({"_tag": "Exit", "requestId": msg["id"], "exit": exit_}))
    except Exception as e:
        with open(os.path.join(stub, "ws_errors.log"), "a") as f:
            f.write(repr(e) + "\n")
    finally:
        conn.close()
PY
  python3 "$STUB_BIN/ws_stub.py" "$STUB_BIN" >/dev/null 2>"$STUB_BIN/ws_stub_stderr" 3>&- &
  WS_STUB_PID=$!
  wait_for_server_port "$STUB_BIN/ws_port" "$WS_STUB_PID" "$STUB_BIN/ws_stub_stderr" "T3 websocket stub" || return 1
  echo "{\"origin\": \"http://127.0.0.1:$(cat "$STUB_BIN/ws_port")\", \"pid\": 1}" > "$T3CODE_HOME/userdata/server-runtime.json"
}

# Assertions over the recorded launchThread requests: $1 is Python run with `msgs` (every
# RPC message) and `launch` (the first one's payload) in scope.
launched() {
  python3 - "$STUB_BIN/launched.jsonl" "$1" <<'PY'
import json, sys
msgs = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
launch = msgs[0]["payload"]
exec(sys.argv[2])
PY
}

teardown_t3_stubs() {
  kill "$WS_STUB_PID" 2>/dev/null
  rm -rf "$STUB_BIN" "$T3CODE_HOME"
}
