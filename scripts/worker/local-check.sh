#!/usr/bin/env bash
# Worker local-check wrapper (config#1880, config#1821 step 2).
#
#   bash ~/repos/agent-loop/scripts/worker/local-check.sh [options] [files...]
#   bash ~/repos/agent-loop/scripts/worker/local-check.sh [options] -- <command> [args...]
#
# Runs the repo's local check (or an explicit command after --) through the host-local
# scripts/heavy-lock.sh with NODE_OPTIONS=--max-old-space-size=1536. On homelab, it also:
#   - applies scripts/ci-bats-scope.sh when no files are passed (and refuses `all` or too many
#     files so a worker never runs the whole suite);
#   - refuses whole-suite runs when a repo has no ci-bats-scope.sh;
#   - refuses bare installs (and missing node_modules in a lockfile Node repo) so installs
#     always run explicitly under heavy-lock.sh;
#   - refuses HEAVY_LOCK_MEMORY_MAX=0 or off.
#
# On pass, prints one `Verified:` line carrying the repo name, HEAD SHA, host and scope.
# Appends a JSON receipt line to $(git rev-parse --git-path t3-worker)/steps.jsonl.
#
# Exit status:
#   0   check passed
#   1   check failed or refused by a homelab guard
#   2   usage error
#   75  heavy-lock.sh timed out waiting for the host lock or pressure (EX_TEMPFAIL)
#   137 killed by memory cap (from heavy-lock.sh)
#
# Env:
#   LOCAL_CHECK_HOST               wsl2 or homelab (default: homelab if hostname/user says so, else wsl2)
#   LOCAL_CHECK_HEAVY_LOCK         path to heavy-lock.sh (default: <this checkout>/scripts/heavy-lock.sh)
#   LOCAL_CHECK_HOMELAB_MAX_FILES  max scoped files on homelab before refusing (default: 15)
#   LOCAL_CHECK_SKIP_INSTALL_CHECK set to 1 to skip the missing-node_modules check on homelab
set -euo pipefail

usage() {
  cat <<'EOF'
usage: local-check.sh [--repo <path>] [--base <ref>] [--host wsl2|homelab] [files...]
       local-check.sh [--repo <path>] [--host wsl2|homelab] -- <command> [args...]
EOF
}

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
config_root="$(cd "$script_dir/../.." && pwd)"
heavy_lock="${LOCAL_CHECK_HEAVY_LOCK:-$config_root/scripts/heavy-lock.sh}"

repo_arg=""
base_ref="origin/main"
host_arg="${LOCAL_CHECK_HOST:-}"
custom_mode=0
files=()
custom_cmd=()

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h | --help)
      usage
      exit 0
      ;;
    --repo)
      [ "$#" -ge 2 ] || { usage >&2; exit 2; }
      repo_arg="$2"
      shift 2
      ;;
    --base)
      [ "$#" -ge 2 ] || { usage >&2; exit 2; }
      base_ref="$2"
      shift 2
      ;;
    --host)
      [ "$#" -ge 2 ] || { usage >&2; exit 2; }
      host_arg="$2"
      shift 2
      ;;
    --)
      custom_mode=1
      shift
      custom_cmd=("$@")
      break
      ;;
    -*)
      echo "local-check: unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
    *)
      files+=("$1")
      shift
      ;;
  esac
done

if [ "$custom_mode" -eq 1 ] && [ "${#custom_cmd[@]}" -eq 0 ]; then
  echo "local-check: -- requires a command" >&2
  usage >&2
  exit 2
fi

detect_host() {
  if [ -n "$host_arg" ]; then
    case "$host_arg" in
      wsl2 | homelab)
        printf '%s\n' "$host_arg"
        return 0
        ;;
      *)
        echo "local-check: --host must be wsl2 or homelab (got: $host_arg)" >&2
        return 2
        ;;
    esac
  fi
  local host_lc
  host_lc="$(hostname 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)"
  case "$host_lc" in
    *homelab*)
      echo "homelab"
      return 0
      ;;
  esac
  if [ "${USER:-$(id -un 2>/dev/null || true)}" = "example" ]; then
    echo "homelab"
  else
    echo "wsl2"
  fi
}

host="$(detect_host)" || exit $?

if [ ! -f "$heavy_lock" ]; then
  echo "local-check: heavy-lock.sh not found at $heavy_lock" >&2
  exit 1
fi

if [ -n "$repo_arg" ]; then
  [ -d "$repo_arg" ] || { echo "local-check: repo path not found: $repo_arg" >&2; exit 2; }
  repo_root="$(cd "$repo_arg" && pwd)"
else
  if repo_root="$(git rev-parse --show-toplevel 2>/dev/null)"; then
    :
  else
    repo_root="$PWD"
  fi
fi

repo_name="$(basename "$repo_root")"
head_sha="$(git -C "$repo_root" rev-parse HEAD 2>/dev/null || echo "unknown")"
short_sha="${head_sha:0:7}"

# Ensure Node heap cap is set without duplicating an existing --max-old-space-size flag.
case " ${NODE_OPTIONS:-} " in
  *"--max-old-space-size"*) ;;
  *) export NODE_OPTIONS="${NODE_OPTIONS:+$NODE_OPTIONS }--max-old-space-size=1536" ;;
esac

is_install_invocation() {
  local first="${1:-}" second="${2:-}"
  case "$first" in
    pnpm | npm | yarn | bun)
      case "$second" in
        i | install | ci | add) return 0 ;;
      esac
      ;;
  esac
  return 1
}

# homelab-only safety guards.
if [ "$host" = "homelab" ]; then
  case "${HEAVY_LOCK_MEMORY_MAX:-}" in
    0 | off)
      echo "local-check: HEAVY_LOCK_MEMORY_MAX=$HEAVY_LOCK_MEMORY_MAX is refused on homelab; never disable the memory cap there." >&2
      exit 1
      ;;
  esac

  if [ "$custom_mode" -eq 1 ] && is_install_invocation "${custom_cmd[0]:-}" "${custom_cmd[1]:-}"; then
    echo "local-check: refusing install command on homelab inside local-check.sh; run installs explicitly under the host-local lock: bash ~/repos/agent-loop/scripts/heavy-lock.sh pnpm install --frozen-lockfile --prefer-offline" >&2
    exit 1
  fi

  if [ "$custom_mode" -eq 0 ] && [ "${#files[@]}" -ge 2 ] && is_install_invocation "${files[0]:-}" "${files[1]:-}"; then
    echo "local-check: refusing bare install command on homelab; run installs explicitly under the host-local lock: bash ~/repos/agent-loop/scripts/heavy-lock.sh pnpm install --frozen-lockfile --prefer-offline" >&2
    exit 1
  fi

  if [ "${LOCAL_CHECK_SKIP_INSTALL_CHECK:-0}" != "1" ] \
    && [ -f "$repo_root/package.json" ] \
    && { [ -f "$repo_root/pnpm-lock.yaml" ] || [ -f "$repo_root/package-lock.json" ]; } \
    && [ ! -d "$repo_root/node_modules" ]; then
    echo "local-check: node_modules is missing on homelab in $repo_name; never run a bare install — run: bash ~/repos/agent-loop/scripts/heavy-lock.sh pnpm install --frozen-lockfile --prefer-offline" >&2
    exit 1
  fi
fi

# Collect changed files relative to $base_ref plus working tree changes.
changed_files() {
  {
    if git -C "$repo_root" rev-parse --verify -q "$base_ref" >/dev/null 2>&1; then
      git -C "$repo_root" diff --name-only "$base_ref...HEAD" 2>/dev/null || true
    fi
    git -C "$repo_root" diff --cached --name-only 2>/dev/null || true
    git -C "$repo_root" diff --name-only 2>/dev/null || true
    git -C "$repo_root" ls-files --others --exclude-standard 2>/dev/null || true
  } | sed '/^$/d' | sort -u
}

write_receipt() {
  local exit_code="$1" scope_label="$2" cmd_text="$3"
  local git_worker_dir receipt_file
  git_worker_dir="$(git -C "$repo_root" rev-parse --git-path t3-worker 2>/dev/null || true)"
  [ -n "$git_worker_dir" ] || return 0
  case "$git_worker_dir" in
    /*) ;;
    *) git_worker_dir="$repo_root/$git_worker_dir" ;;
  esac
  mkdir -p "$git_worker_dir" 2>/dev/null || return 0
  receipt_file="$git_worker_dir/steps.jsonl"
  python3 -I - "$receipt_file" "$head_sha" "$exit_code" "$host" "$scope_label" "$cmd_text" <<'PY' 2>/dev/null || true
import datetime, json, sys
path, sha, rc, host, scope, cmd = sys.argv[1:7]
entry = {
    "step": "local-check",
    "sha": sha,
    "exit": int(rc),
    "at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "host": host,
    "scope": scope,
    "cmd": cmd,
}
with open(path, "a", encoding="utf-8") as f:
    f.write(json.dumps(entry, separators=(",", ":")) + "\n")
PY
}

package_script_cmd() {
  local pkg="$repo_root/package.json" runner="npm"
  [ -f "$repo_root/pnpm-lock.yaml" ] && runner="pnpm"
  local target
  target="$(python3 -I - "$pkg" <<'PY' 2>/dev/null || true
import json, sys
with open(sys.argv[1], encoding="utf-8") as f:
    scripts = json.load(f).get("scripts") or {}
for name in ("check", "test"):
    if name in scripts:
        print(name)
        break
PY
)"
  [ -n "$target" ] || return 1
  printf '%s\n%s\n' "$runner" "$target"
}

cmd=()
scope=""
noop_pass=0

if [ "$custom_mode" -eq 1 ]; then
  cmd=("${custom_cmd[@]}")
  scope="custom"
elif [ -f "$repo_root/scripts/check.sh" ]; then
  if [ "${#files[@]}" -gt 0 ]; then
    cmd=(bash "$repo_root/scripts/check.sh" "${files[@]}")
    scope="scoped(${#files[@]})"
  elif [ "$host" = "homelab" ]; then
    if [ -f "$repo_root/scripts/ci-bats-scope.sh" ]; then
      changed="$(changed_files)"
      picked="$(bash "$repo_root/scripts/ci-bats-scope.sh" <<<"$changed")"
      if [ "$picked" = "all" ]; then
        echo "local-check: on homelab, ci-bats-scope.sh returned 'all' — never run the whole suite on homelab. Pass the specific test files you touched: bash ~/repos/agent-loop/scripts/worker/local-check.sh tests/<file>.bats ..." >&2
        exit 1
      elif [ -z "$picked" ]; then
        if [ -f "$repo_root/scripts/ci/light-checks-local.sh" ]; then
          cmd=(bash "$repo_root/scripts/ci/light-checks-local.sh")
          scope="none(light-checks)"
        else
          noop_pass=1
          scope="none"
        fi
      else
        mapfile -t scoped_files <<<"$picked"
        max_files="${LOCAL_CHECK_HOMELAB_MAX_FILES:-15}"
        if [ "${#scoped_files[@]}" -gt "$max_files" ]; then
          echo "local-check: on homelab, ci-bats-scope.sh selected ${#scoped_files[@]} files, which exceeds LOCAL_CHECK_HOMELAB_MAX_FILES ($max_files). Pass the specific test files you touched and let CI run the rest." >&2
          exit 1
        fi
        cmd=(bash "$repo_root/scripts/check.sh" "${scoped_files[@]}")
        scope="scoped(${#scoped_files[@]})"
      fi
    else
      echo "local-check: on homelab, never run the whole suite (scripts/check.sh with no files). Pass the specific test files you touched, or use -- <command>." >&2
      exit 1
    fi
  else
    cmd=(bash "$repo_root/scripts/check.sh")
    scope="full"
  fi
elif [ -f "$repo_root/scripts/ci.sh" ]; then
  if [ "$host" = "homelab" ] && [ "${#files[@]}" -eq 0 ]; then
    echo "local-check: on homelab, never run the whole suite (scripts/ci.sh with no files). Pass specific test files or use -- <command>." >&2
    exit 1
  fi
  cmd=(bash "$repo_root/scripts/ci.sh" "${files[@]}")
  scope="$( [ "${#files[@]}" -gt 0 ] && echo "scoped(${#files[@]})" || echo "full" )"
elif [ -f "$repo_root/package.json" ]; then
  if [ "$host" = "homelab" ] && [ "${#files[@]}" -eq 0 ]; then
    echo "local-check: on homelab, never run the whole suite in a Node repo. Pass specific test files or use -- <command>." >&2
    exit 1
  fi
  if mapfile -t pkg_info < <(package_script_cmd) && [ "${#pkg_info[@]}" -eq 2 ]; then
    cmd=("${pkg_info[0]}" run "${pkg_info[1]}" "${files[@]}")
    scope="$( [ "${#files[@]}" -gt 0 ] && echo "scoped(${#files[@]})" || echo "full" )"
  else
    echo "local-check: no gate script found in $repo_name (package.json has no check/test script); pass -- <command> [args...]" >&2
    exit 1
  fi
else
  echo "local-check: no gate script found in $repo_name; pass -- <command> [args...]" >&2
  exit 1
fi

rc=0
if [ "$noop_pass" -eq 1 ]; then
  cmd_display="(no Bats files matched)"
else
  cmd_display="${cmd[*]}"
  (
    builtin cd "$repo_root"
    bash "$heavy_lock" "${cmd[@]}"
  ) || rc=$?
fi

write_receipt "$rc" "$scope" "$cmd_display"

if [ "$rc" -eq 0 ]; then
  echo "Verified: local-check passed on ${repo_name}@${short_sha} (${head_sha}, host=${host}, scope=${scope})"
  exit 0
fi

echo "local-check: failed (exit ${rc}) on ${repo_name}@${short_sha} (host=${host}, scope=${scope})" >&2
exit "$rc"
