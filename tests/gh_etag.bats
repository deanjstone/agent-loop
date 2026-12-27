load test_helper.bash

# hooks/gh_etag.py is `gh api` GET with conditional requests (example_conf#1726): the last answer and its
# ETag are kept, the next call sends If-None-Match, a 304 is answered from the kept body. The real gh is a
# stub that behaves like `gh api -i`: it answers from fixtures in $STUB, honours If-None-Match, and writes
# one line per call to $STUB/calls.log. No test reaches GitHub.

setup() {
  REPO_ROOT="$(repo_root)"
  SCRIPT="$REPO_ROOT/hooks/gh_etag.py"
  SHIM="$REPO_ROOT/hooks/gh-etag.sh"
  setup_fake_home
  STUB="$HOME/stub"
  mkdir -p "$STUB"
  export GH_ETAG_DIR="$HOME/etag"
  export GH_ETAG_REAL_BIN="$STUB/gh"
  export GH_ETAG_CALLER=test
  unset GH_ETAG_DISABLE GH_TOKEN GITHUB_TOKEN
  cat >"$STUB/gh" <<'PY'
#!/usr/bin/env python3
import os, sys
stub = os.environ["STUB"]
args = sys.argv[1:]
open(os.path.join(stub, "calls.log"), "a").write(" ".join(args) + " | token=" + os.environ.get("GH_TOKEN", "") + "\n")
if args[:1] != ["api"] or "-i" not in args:
    # A call the cache does not handle (or a plain one): answer from the plain fixture.
    endpoint = ([a for a in args[1:] if not a.startswith("-") and "/" in a] or [""])[0]
    path = os.path.join(stub, "plain-" + endpoint.replace("/", "_").replace("?", "_").replace("=", "_"))
    if os.path.exists(path):
        sys.stdout.write(open(path).read())
        sys.exit(0)
    print("plain: " + " ".join(args))
    sys.exit(0)
url = args[-1]
slug = url.replace("https://api.github.com/", "").replace("/", "_").replace("?", "_").replace("=", "_").replace("&", "_")
base = os.path.join(stub, "ep-" + slug)
if os.path.exists(base + ".unparseable"):
    print("not an http response")
    sys.exit(0)
if os.path.exists(base + ".status"):
    status = open(base + ".status").read().strip()
    sys.stdout.write("HTTP/2.0 %s X\r\nContent-Type: application/json\r\n\r\n" % status)
    sys.stdout.write(open(base + ".body").read() if os.path.exists(base + ".body") else '{"message":"Not Found"}')
    sys.stderr.write("gh: Not Found (HTTP %s)\n" % status)
    sys.exit(1)
etag = open(base + ".etag").read().strip()
sent = None
for i, a in enumerate(args):
    if a == "-H" and args[i + 1].lower().startswith("if-none-match:"):
        sent = args[i + 1].split(":", 1)[1].strip()
if sent == etag:
    sys.stdout.write("HTTP/2.0 304 Not Modified\r\nEtag: %s\r\n" % etag + ("" if os.environ.get("STUB_NO_TERMINATOR") else "\r\n"))
    sys.stderr.write("gh: HTTP 304\n")
    sys.exit(1)
link = open(base + ".next").read().strip() if os.path.exists(base + ".next") else ""
sys.stdout.write("HTTP/2.0 200 OK\r\nContent-Type: application/json\r\nEtag: %s\r\n" % etag)
if link:
    sys.stdout.write('Link: <%s>; rel="next"\r\n' % link)
sys.stdout.write("\r\n" + open(base + ".body").read())
PY
  chmod +x "$STUB/gh"
  export STUB
}

teardown() {
  teardown_fake_home
}

# endpoint URL ETAG BODY [NEXT-URL]: a fixture answer.
endpoint() {
  local slug
  slug=$(printf '%s' "$1" | sed 's#https://api.github.com/##; s#[/?=&]#_#g')
  printf '%s' "$2" >"$STUB/ep-$slug.etag"
  printf '%s' "$3" >"$STUB/ep-$slug.body"
  if [ -n "${4:-}" ]; then printf '%s' "$4" >"$STUB/ep-$slug.next"; else rm -f "$STUB/ep-$slug.next"; fi
}

calls() { wc -l <"$STUB/calls.log" | tr -d ' '; }
statuses() { jq -r .status "$GH_ETAG_DIR/requests.log" | tr '\n' ' '; }

@test "a second identical GET sends If-None-Match and is answered from the kept body" {
  endpoint repos/a/b/branches/main 'W/"v1"' '{"commit":{"sha":"aaa"}}'
  run python3 "$SCRIPT" api repos/a/b/branches/main
  [ "$status" -eq 0 ]
  [ "$output" = '{"commit":{"sha":"aaa"}}' ]
  run python3 "$SCRIPT" api repos/a/b/branches/main
  [ "$status" -eq 0 ]
  [ "$output" = '{"commit":{"sha":"aaa"}}' ]
  [ "$(calls)" = 2 ]
  grep -q 'If-None-Match: W/"v1"' "$STUB/calls.log"
  [ "$(statuses)" = "200 304 " ]
}

@test "a changed answer replaces the kept body and its ETag" {
  endpoint repos/a/b/branches/main 'W/"v1"' '{"sha":"one"}'
  python3 "$SCRIPT" api repos/a/b/branches/main
  endpoint repos/a/b/branches/main 'W/"v2"' '{"sha":"two"}'
  run python3 "$SCRIPT" api repos/a/b/branches/main
  [ "$output" = '{"sha":"two"}' ]
  run python3 "$SCRIPT" api repos/a/b/branches/main
  [ "$output" = '{"sha":"two"}' ]
  [ "$(statuses)" = "200 200 304 " ]
}

@test "--paginate follows the Link header, merges list pages into one array and asks each page conditionally" {
  endpoint 'repos/a/b/items?per_page=2' 'W/"p1"' '[{"n":1},{"n":2}]' 'https://api.github.com/repositories/9/items?per_page=2&page=2'
  endpoint 'repositories/9/items?per_page=2&page=2' 'W/"p2"' '[{"n":3}]'
  run python3 "$SCRIPT" api --paginate 'repos/a/b/items?per_page=2'
  [ "$status" -eq 0 ]
  [ "$(jq -c . <<<"$output")" = '[{"n":1},{"n":2},{"n":3}]' ]
  run python3 "$SCRIPT" api --paginate 'repos/a/b/items?per_page=2'
  [ "$(jq -c . <<<"$output")" = '[{"n":1},{"n":2},{"n":3}]' ]
  [ "$(statuses)" = "200 200 304 304 " ]
}

@test "--paginate --slurp prints an array of the pages, as gh does" {
  endpoint 'repos/a/b/runs?per_page=1' 'W/"r1"' '{"workflow_runs":[1]}' 'https://api.github.com/repositories/9/runs?per_page=1&page=2'
  endpoint 'repositories/9/runs?per_page=1&page=2' 'W/"r2"' '{"workflow_runs":[2]}'
  run python3 "$SCRIPT" api --paginate --slurp 'repos/a/b/runs?per_page=1'
  [ "$(jq -c . <<<"$output")" = '[{"workflow_runs":[1]},{"workflow_runs":[2]}]' ]
}

@test "--paginate on object pages prints each page, so jq -s reads them all" {
  endpoint 'repos/a/b/runs?per_page=1' 'W/"r1"' '{"workflow_runs":[1]}' 'https://api.github.com/repositories/9/runs?per_page=1&page=2'
  endpoint 'repositories/9/runs?per_page=1&page=2' 'W/"r2"' '{"workflow_runs":[2]}'
  run python3 "$SCRIPT" api --paginate 'repos/a/b/runs?per_page=1'
  [ "$(jq -s -c '[.[].workflow_runs[]]' <<<"$output")" = '[1,2]' ]
}

@test "--jq is applied to the kept body too" {
  endpoint repos/a/b 'W/"x"' '{"archived":true,"name":"b"}'
  run python3 "$SCRIPT" api repos/a/b --jq .archived
  [ "$output" = true ]
  run python3 "$SCRIPT" api repos/a/b --jq .name
  [ "$output" = b ]
  [ "$(statuses)" = "200 304 " ]
}

@test "an error answer is passed through as gh gives it and nothing is kept" {
  printf 404 >"$STUB/ep-repos_a_b_branches_deploy.status"
  run python3 "$SCRIPT" api repos/a/b/branches/deploy
  [ "$status" -eq 1 ]
  [[ "$output" == *"HTTP 404"* ]]
  [ -z "$(ls "$GH_ETAG_DIR" | grep -v requests.log || true)" ]
}

@test "a call that is not a plain GET goes straight to gh, unchanged and uncounted" {
  run python3 "$SCRIPT" api -X POST repos/a/b/issues -f title=x
  [ "$status" -eq 0 ]
  [ "$output" = "plain: api -X POST repos/a/b/issues -f title=x" ]
  run python3 "$SCRIPT" api graphql -f query=q
  [ "$output" = "plain: api graphql -f query=q" ]
  run python3 "$SCRIPT" api rate_limit
  [ "$output" = "plain: api rate_limit" ]
  run python3 "$SCRIPT" issue list -R a/b
  [ "$output" = "plain: issue list -R a/b" ]
  [ ! -e "$GH_ETAG_DIR/requests.log" ]
}

@test "GH_ETAG_DISABLE sends every call straight to gh" {
  endpoint repos/a/b/branches/main 'W/"v1"' '{"sha":"x"}'
  GH_ETAG_DISABLE=1 run python3 "$SCRIPT" api repos/a/b/branches/main
  [ "$output" = "plain: api repos/a/b/branches/main" ]
  [ ! -e "$GH_ETAG_DIR" ]
}

@test "an answer gh_etag cannot parse falls back to one plain call" {
  : >"$STUB/ep-repos_a_b_x.unparseable"
  run python3 "$SCRIPT" api repos/a/b/x
  [ "$status" -eq 0 ]
  [ "$output" = "plain: api repos/a/b/x" ]
}

@test "a different token does not use another token's ETag" {
  endpoint repos/a/b/branches/main 'W/"v1"' '{"sha":"x"}'
  GH_TOKEN=one python3 "$SCRIPT" api repos/a/b/branches/main
  GH_TOKEN=two python3 "$SCRIPT" api repos/a/b/branches/main
  GH_TOKEN=two python3 "$SCRIPT" api repos/a/b/branches/main
  [ "$(statuses)" = "200 200 304 " ]
}

@test "extra headers are part of the key" {
  endpoint repos/a/b/branches/main 'W/"v1"' '{"sha":"x"}'
  python3 "$SCRIPT" api repos/a/b/branches/main -H 'Accept: application/vnd.x+json'
  python3 "$SCRIPT" api repos/a/b/branches/main
  [ "$(statuses)" = "200 200 " ]
}

@test "the cache directory is private and the kept files are mode 600" {
  endpoint repos/a/b/branches/main 'W/"v1"' '{"sha":"x"}'
  python3 "$SCRIPT" api repos/a/b/branches/main
  [ "$(stat -c %a "$GH_ETAG_DIR")" = 700 ]
  [ "$(stat -c %a "$GH_ETAG_DIR/requests.log")" = 600 ]
  for file in "$GH_ETAG_DIR"/*.json; do [ "$(stat -c %a "$file")" = 600 ]; done
}

@test "the request log names the caller and the status, never a path" {
  endpoint repos/a/private-repo/branches/main 'W/"v1"' '{"sha":"x"}'
  python3 "$SCRIPT" api repos/a/private-repo/branches/main
  [ "$(jq -r .caller "$GH_ETAG_DIR/requests.log")" = test ]
  ! grep -q private-repo "$GH_ETAG_DIR/requests.log"
}

@test "the shim runs the same thing" {
  endpoint repos/a/b/branches/main 'W/"v1"' '{"sha":"x"}'
  run bash "$SHIM" api repos/a/b/branches/main
  [ "$output" = '{"sha":"x"}' ]
  run bash "$SHIM" api repos/a/b/branches/main
  [ "$(statuses)" = "200 304 " ]
}

@test "the backlog reader's REST lists go through the cache when gh is the default, and not for a GH_BIN" {
  endpoint 'repos/a/b/labels?per_page=100' 'W/"l1"' '[{"name":"x"},{"name":"y"}]'
  list() {
    python3 - "$REPO_ROOT/hooks" <<'PY'
import importlib.util, json, sys
sys.path.insert(0, sys.argv[1])
spec = importlib.util.spec_from_file_location("backlog_labels", sys.argv[1] + "/backlog-labels.py")
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
print(json.dumps(module.rest_list("repos/a/b/labels?per_page=100")))
PY
  }
  run list
  [ "$output" = '[{"name": "x"}, {"name": "y"}]' ]
  run list
  [ "$output" = '[{"name": "x"}, {"name": "y"}]' ]
  [ "$(statuses)" = "200 304 " ]
  # a GH_BIN (a stub, the App's wrapper) is called as before: no -i, no cache
  printf '%s\n' '{"name": "z"}' > "$STUB/plain-repos_a_b_labels_per_page_100"
  GH_BIN="$STUB/gh" run list
  [ "$output" = '[{"name": "z"}]' ]
  [ "$(statuses)" = "200 304 " ]
}

@test "a 304 whose closing blank line was trimmed is still a 304, not a second plain call" {
  endpoint repos/a/b/branches/main 'W/"v1"' '{"sha":"x"}'
  python3 "$SCRIPT" api repos/a/b/branches/main
  STUB_NO_TERMINATOR=1 run python3 "$SCRIPT" api repos/a/b/branches/main
  [ "$output" = '{"sha":"x"}' ]
  [ "$(calls)" = 2 ]
  [ "$(statuses)" = "200 304 " ]
}
