#!/usr/bin/env bash
# Update the deploy copy the way the model says (example_conf#1133, map #1048):
#
#   flock -w 120 /tmp/example_conf-deploy.lock bash scripts/sync-deploy-copy.sh
#
# 1. The copy rests detached at origin/deploy (main is fetched too, for `git log origin/main`
#    readers). It never follows main: config goes live
#    on promotion, and the installers refuse any other commit.
# 2. It touches nothing else. The AFK directives are loop-state's record, read from there
#    (example_conf#1154); no file under ~/.argus carries them any more.
#
# The caller holds the flock (tick gate and loop-wake share /tmp/example_conf-deploy.lock):
# two concurrent fetches into one repo fail (docs/runbooks/gate-deploy-copy-update.md).
# Any failure exits non-zero with a message; the caller stops the tick.
set -euo pipefail

# shellcheck source=scripts/config-root.sh
source "$(dirname "${BASH_SOURCE[0]}")/config-root.sh"
PRIMARY="$(config_deploy_copy)"

fail() { echo "sync-deploy-copy: $*" >&2; exit 1; }

[[ -z "$(git -C "$PRIMARY" status --porcelain --untracked-files=no)" ]] \
  || fail "${PRIMARY} has uncommitted changes to tracked files: it is a deploy copy, move them to a worktree"

git -C "$PRIMARY" fetch -q origin main deploy \
  || fail "git fetch origin main deploy failed in ${PRIMARY} (origin/deploy missing or origin unreachable)"
git -C "$PRIMARY" rev-parse --verify -q refs/remotes/origin/deploy > /dev/null \
  || fail "origin/deploy does not exist: the owner promotes the first SHA on the ops hub"

git -C "$PRIMARY" switch -q --detach origin/deploy \
  || fail "could not switch ${PRIMARY} to origin/deploy"
