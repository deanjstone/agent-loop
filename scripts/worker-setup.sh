#!/usr/bin/env bash
# Worker worktree setup for T3 (config#1882, config#1821 step 4).
#
#   bash ~/repos/agent-loop/scripts/worker-setup.sh
#
# T3 runs this as the setup script of a new worktree (`async: false`, in the repo's committed
# t3.json). It is thin and fails open:
#   - pins the host's deploy-copy SHA (origin/deploy of ~/repos/agent-loop, read locally,
#     no fetch) to $(git rev-parse --git-path t3-worker)/pin, so every worker on the host reads
#     the same promoted procedures;
#   - runs the GitHub quota probe (scripts/gh-quota.sh: rate_limit, which costs no quota);
#   - folds in the repo's install (pnpm install --frozen-lockfile) through the host-local
#     heavy-lock.sh, when the worktree has a package.json and pnpm-lock.yaml;
#   - writes $(git rev-parse --git-path t3-worker)/status: `ok`, or `degraded: <reasons>`.
#
# Every failure is a `degraded` status, never a non-zero exit, so a launch is never blocked.
# It never fetches and never writes outside the worktree's git state directory.
#
# Env:
#   WORKER_SETUP_DEPLOY_COPY  deploy copy to read (default: $HOME/repos/agent-loop)
set -uo pipefail

deploy_copy="${WORKER_SETUP_DEPLOY_COPY:-$HOME/repos/agent-loop}"
reasons=()
pin_sha=""

degrade() {
  reasons+=("$1")
  echo "worker-setup: warning: $1" >&2
}

if ! state_rel="$(git rev-parse --git-path t3-worker 2>/dev/null)"; then
  echo "worker-setup: not a git checkout; nothing to set up" >&2
  exit 0
fi
mkdir -p "$state_rel"

if [ ! -d "$deploy_copy" ]; then
  degrade "no deploy copy at $deploy_copy"
elif ! pin_sha="$(git -C "$deploy_copy" rev-parse --verify --quiet 'refs/remotes/origin/deploy^{commit}')"; then
  degrade "no origin/deploy ref in $deploy_copy"
  pin_sha=""
fi

if [ -n "$pin_sha" ]; then
  printf '%s\n' "$pin_sha" >"$state_rel/pin"
else
  rm -f "$state_rel/pin"
fi

quota_script="$deploy_copy/scripts/gh-quota.sh"
if [ -f "$quota_script" ]; then
  bash "$quota_script" --quiet
  quota_rc=$?
  if [ "$quota_rc" -eq 75 ]; then
    degrade "GitHub quota below reserve"
  elif [ "$quota_rc" -ne 0 ]; then
    degrade "quota probe exited $quota_rc"
  fi
else
  degrade "quota probe missing at $quota_script"
fi

heavy_lock="$deploy_copy/scripts/heavy-lock.sh"
if [ -f package.json ] && [ -f pnpm-lock.yaml ]; then
  if [ ! -f "$heavy_lock" ]; then
    degrade "install skipped: no heavy-lock.sh at $heavy_lock"
  elif ! command -v pnpm >/dev/null 2>&1; then
    degrade "install skipped: pnpm not on PATH"
  elif ! NODE_OPTIONS=--max-old-space-size=1536 bash "$heavy_lock" pnpm install --frozen-lockfile --prefer-offline; then
    degrade "install failed"
  fi
fi

if [ "${#reasons[@]}" -eq 0 ]; then
  status_line="ok"
else
  joined="$(printf '%s; ' "${reasons[@]}")"
  status_line="degraded: ${joined%; }"
fi
printf '%s\n' "$status_line" >"$state_rel/status"

if [ -n "$pin_sha" ]; then
  echo "worker-setup: $status_line (pin ${pin_sha:0:12})"
else
  echo "worker-setup: $status_line (no pin)"
fi
exit 0
