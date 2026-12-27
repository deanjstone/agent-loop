#!/usr/bin/env bash
# The one place that knows what this repo's deploy copy is called (example_conf#1403, step 2 of the
# rename map in docs/migrations/rename-to-config.md; the old name is removed by config#1406).
# Source it; it runs nothing.
#
#   config_deploy_copy          the deploy copy's absolute path
#   config_dirname              its directory name under ~/repos
#   config_remote_path REL      "~/repos/<name>/REL", for a command run over ssh on a host
#   is_config_repo OWNER/REPO   true for this repo under its one name and owner
#
# A script that runs from its own checkout takes the root from its own path, never from here:
#   REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
# This helper is for the deploy copy: the checkout that rests at origin/deploy and that systemd,
# the loop and the other hosts read, which is not always the checkout the script runs from.
#
# Overrides, in order: EXAMPLE_REPO_PRIMARY (a full path), EXAMPLE_REPO_DIRNAME (a name under
# ~/repos, or under REPOS_ROOT when that is set). Otherwise `config`.

# config_dirname: the name under ~/repos.
config_dirname() {
  if [[ -n "${EXAMPLE_REPO_PRIMARY:-}" ]]; then
    basename "${EXAMPLE_REPO_PRIMARY%/}"
    return 0
  fi
  if [[ -n "${EXAMPLE_REPO_DIRNAME:-}" ]]; then
    printf '%s\n' "$EXAMPLE_REPO_DIRNAME"
    return 0
  fi
  printf '%s\n' "config"
}

config_deploy_copy() {
  if [[ -n "${EXAMPLE_REPO_PRIMARY:-}" ]]; then
    printf '%s\n' "${EXAMPLE_REPO_PRIMARY%/}"
    return 0
  fi
  printf '%s/%s\n' "${REPOS_ROOT:-$HOME/repos}" "$(config_dirname)"
}

# config_remote_path REL: the path as the remote shell expands it (a literal ~, not this host's).
config_remote_path() {
  # shellcheck disable=SC2088 # the ~ is for the remote shell to expand
  printf '~/repos/%s/%s\n' "$(config_dirname)" "${1:-}"
}

# is_config_repo SLUG: an exact-name check for this repo's owner/name.
is_config_repo() {
  [[ "${1:-}" == "acme-org/config" ]]
}
