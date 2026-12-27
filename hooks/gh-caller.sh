#!/usr/bin/env bash
# `gh` for every shell on a host: names the caller of each call, logs it, and runs a slot worker's and the tick
# thread's reads with the loop's token (example_conf#1700).
#
#   ~/.local/bin/gh -> hooks/gh-caller.sh      (the installers link it; the real gh stays where it is)
#
# Why: hooks/gh-loop-env.sh (example_conf#1698, #1704) moves the loop's own scripts onto the App's quota, but a
# worker's or the tick thread's own `gh` calls (issue and PR reads, `gh run list`, `gh pr checks`) kept the owner's
# login and spent the owner's 5,000/h with the owner chat: on 29 Nov 2026 about 4,300 of 4,900 calls in 36 minutes
# had no caller recorded. No shell in a T3 thread carries a role variable, so the role comes from two places:
#
#   1. a role file ~/.argus/loop-wake/roles/<CLAUDE_CODE_SESSION_ID>, written by hooks/gh-role-mark.py when the
#      session's first prompt is the slot worker brief (`# Brief: specialist-slot-worker`): the caller is `worker`;
#   2. the tick thread: the T3 thread that holds the `direction` lease (~/.argus/loop-wake/direction.thread, written
#      by the tick charter) is `tick`, wherever it runs (the Ops Manager thread in ~/aquila since example_conf/1814).
#      The working directory under ~/aquila/opsmgr is `tick` too, for a session that predates the lease file
#      (example_conf/1858; the same rule as hooks/tick-report-guard.py, example_conf/1812).
#
# Else the caller is `owner` (the owner chat, a walkthrough, anything by hand). A loop script that already sourced
# hooks/gh-loop-env.sh has GH_LOOP_AUTH set and is `script`: its token is left alone. GH_CALLER (worker, tick, owner
# or script) overrides all of it, for a test or a one-off.
#
# Routing: a `worker` or `tick` call that only READS runs with the loop's token (hooks/gh-loop-env.sh: the App's
# installation token through hooks/gh-loop.sh, else the second token, else the login unchanged). A write (merge,
# comment, edit, create, close, `api -X POST`, a graphql mutation, any command not listed as a read) keeps the login:
# a comment or merge by the App would change its author and needs the App's write permission (docs/runbooks/
# github-app.md). GH_CALLER_ROUTE_WRITES=1 routes writes too. The owner chat is never routed.
#
# Log: one JSON line a call in ~/.argus/loop-wake/gh-calls.log (GH_CALLS_LOG; mode 600; trimmed to the last
# GH_CALLS_LOG_LINES, default 5000, once it holds twice that): {at, caller, auth, cmd, session}. `cmd` is the
# command words only, never an argument, a repo or a token; `auth` is app, loop-token or login (what the call ran
# with). It counts invocations, not HTTP requests: `--paginate` and `gh run watch` send several each.
# scripts/gh-quota-report.py prints the totals by caller. `gh auth`, `config`, `version`, `help` and the like are
# neither logged nor routed.
#
# Fail open: a log that cannot be written, a role file that cannot be read or a missing helper never stops the call;
# it runs the real gh with the arguments as given, and gh's exit status is this script's.
# Env: GH_LOOP_REAL_BIN (the real gh; default the first gh on PATH that is not this script), GH_CALLS_LOG,
# GH_CALLS_LOG_LINES, GH_CALLER, GH_CALLER_ROUTE_WRITES, GH_CALLER_ROLE_DIR.
set -u

self="$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]}")"
here="${self%/*}"

real="${GH_LOOP_REAL_BIN:-}"
if [ -z "$real" ]; then
  IFS=: read -r -a path_dirs <<<"${PATH:-}"
  for dir in "${path_dirs[@]}"; do
    candidate="${dir:-.}/gh"
    resolved="$(readlink -f "$candidate" 2>/dev/null || printf '%s' "$candidate")"
    if [ -x "$candidate" ] && [ ! -d "$candidate" ] && [ "$resolved" != "$self" ] && [ "$candidate" != "${BASH_SOURCE[0]}" ]; then
      real="$candidate"
      break
    fi
  done
fi
if [ -z "$real" ]; then
  echo "gh-caller: no real gh on PATH" >&2
  exit 127
fi

first="${1:-}"
case "$first" in
  "" | auth | config | alias | completion | extension | version | help | browse | ssh-key | gpg-key | --version | --help | -h | -v)
    exec "$real" "$@"
    ;;
esac

# word N: the Nth non-flag argument, cleaned to a short safe word.
word() {
  local n="$1" arg count=0
  shift
  for arg in "$@"; do
    case "$arg" in -*) continue ;; esac
    count=$((count + 1))
    if [ "$count" -eq "$n" ]; then
      arg="${arg//[^A-Za-z0-9._-]/}"
      printf '%s' "${arg:0:24}"
      return 0
    fi
  done
}

# is_read ARGS...: true for a call that only reads.
is_read() {
  local top="$1" sub arg prev=""
  case "$top" in
    search | status) return 0 ;;
    api)
      local graphql=0 write=0
      for arg in "$@"; do
        case "$arg" in
          graphql) graphql=1 ;;
          -f | -F | --field | --raw-field | --input | --field=* | --raw-field=* | --input=*) write=1 ;;
          -X | --method) ;;
          --method=*) [ "${arg#--method=}" = GET ] || return 1 ;;
          -X?*) [ "${arg#-X}" = GET ] || return 1 ;;
          *mutation*) return 1 ;;
        esac
        case "$prev" in -X | --method) [ "$arg" = GET ] || return 1 ;; esac
        prev="$arg"
      done
      [ "$graphql" -eq 1 ] && return 0
      [ "$write" -eq 0 ]
      return
      ;;
    issue | pr | run | release | repo | label | gist | project | workflow | cache | ruleset | variable | secret)
      sub="$(word 2 "$@")"
      case "$sub" in view | list | status | checks | diff | watch) return 0 ;; esac
      return 1
      ;;
  esac
  return 1
}

# The caller.
role=""
case "${GH_CALLER:-}" in worker | tick | owner | script) role="$GH_CALLER" ;; esac
if [ -z "$role" ] && [ -n "${GH_LOOP_AUTH:-}" ]; then
  role=script
fi
session="${CLAUDE_CODE_SESSION_ID:-}"
session="${session//[^A-Za-z0-9_-]/}"
if [ -z "$role" ] && [ -n "$session" ]; then
  role_file="${GH_CALLER_ROLE_DIR:-$HOME/.argus/loop-wake/roles}/$session"
  if [ -r "$role_file" ]; then
    IFS= read -r marked <"$role_file" || true
    case "$marked" in worker | tick) role="$marked" ;; esac
  fi
fi
if [ -z "$role" ]; then
  thread="${T3CODE_THREAD_ID:-}"
  thread="${thread//[^A-Za-z0-9:%._-]/}"
  holder=""
  if [ -n "$thread" ] && [ -r "$HOME/.argus/loop-wake/direction.thread" ]; then
    IFS= read -r holder <"$HOME/.argus/loop-wake/direction.thread" || true
    holder="${holder//[^A-Za-z0-9:%._-]/}"
  fi
  case "${PWD:-}/" in
    "$HOME/aquila/opsmgr/"*) role=tick ;;
    *) role=owner ;;
  esac
  if [ -n "$holder" ] && [ "$thread" = "$holder" ]; then role=tick; fi
fi

# Route.
auth="${GH_LOOP_AUTH:-login}"
route=0
case "$role" in
  worker | tick)
    if [ "${GH_CALLER_ROUTE_WRITES:-0}" = 1 ] || is_read "$@"; then route=1; fi
    ;;
esac
use_app=0
if [ "$route" -eq 1 ]; then
  export GH_LOOP_REAL_BIN="$real"
  if [ -r "$here/gh-loop-env.sh" ]; then
    # shellcheck source=/dev/null
    source "$here/gh-loop-env.sh" >/dev/null 2>&1 || true
    auth="${GH_LOOP_AUTH:-login}"
    [ "$auth" = app ] && [ -r "$here/gh-loop.sh" ] && use_app=1
  fi
fi

# Log, failing open.
{
  umask 077
  log="${GH_CALLS_LOG:-$HOME/.argus/loop-wake/gh-calls.log}"
  cap="${GH_CALLS_LOG_LINES:-5000}"
  case "$cap" in '' | *[!0-9]*) cap=5000 ;; esac
  if [ "$first" = api ]; then
    cmd=api
  else
    cmd="$first"
    second="$(word 2 "$@")"
    [ -z "$second" ] || cmd="$cmd $second"
    cmd="${cmd//[^A-Za-z0-9._ -]/}"
  fi
  mkdir -p "$(dirname "$log")" &&
    printf '{"at":"%(%Y-%m-%dT%H:%M:%SZ)T","caller":"%s","auth":"%s","cmd":"%s","session":"%s"}\n' \
      -1 "$role" "$auth" "$cmd" "${session:0:8}" >>"$log" &&
    if [ -f "$log" ] && [ "$(wc -l <"$log")" -gt $((cap * 2)) ]; then
      tail -n "$cap" "$log" >"$log.$$" && mv "$log.$$" "$log"
    fi
} 2>/dev/null || true

if [ "$use_app" -eq 1 ]; then
  exec bash "$here/gh-loop.sh" "$@"
fi
exec "$real" "$@"
