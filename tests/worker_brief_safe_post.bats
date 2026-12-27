#!/usr/bin/env bats
# Pin the worker brief rule requiring non-Claude providers (Codex, Antigravity) to post
# every issue, PR and comment through scripts/gh-safe-post.sh (config#2090, private/4).

load test_helper.bash
load worker_brief_helper.bash

@test "worker brief requires non-Claude providers (Codex, Antigravity) to post via scripts/gh-safe-post.sh" {
  brief="$(worker_brief)"
  for anchor in \
    'scripts/gh-safe-post.sh' \
    'Codex' \
    'Antigravity' \
    '--body-file' \
    'issue' \
    'PR' \
    'comment'; do
    grep -qF -- "$anchor" <<<"$brief" || { echo "missing anchor: $anchor"; return 1; }
  done
}
