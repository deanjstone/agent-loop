#!/usr/bin/env bash
# Shared helpers for scripts/install-*.sh (bash variants only).
# Not meant to be executed directly — sourced by install-wsl2.sh / install-homelab.sh.

# shellcheck source=scripts/config-root.sh
source "$(dirname "${BASH_SOURCE[0]}")/config-root.sh"

step() { echo; echo "▶ $*"; }
ok()   { echo "  ✓ $*"; }
warn() { echo "  ⚠ $*"; }
fail() { echo; echo "✗ $*" >&2; exit 1; }

# private_value KEY — a private value (example_conf#1430) from scripts/private-value.sh: the
# environment, then ~/.argus/private/KEY, then Secrets Manager. Prints nothing and returns 1
# when none supplies it.
private_value() { bash "$(dirname "${BASH_SOURCE[0]}")/private-value.sh" "$1" 2> /dev/null; }
# links_sh ARGS… — the links registry's builders (scripts/links.sh, example_conf#1004).
links_sh() { bash "$(dirname "${BASH_SOURCE[0]}")/links.sh" "$@"; }
# tailnet_url ID HOST — https://HOST:<port of ID in links.json> (scripts/tailnet-url.sh, example_conf#1004).
tailnet_url() { bash "$(dirname "${BASH_SOURCE[0]}")/tailnet-url.sh" "$@"; }

# run CMD... — executes CMD, or prints it prefixed "[dry-run]" when DRY_RUN=1
run() {
  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    echo "  [dry-run] $*"
  else
    "$@"
  fi
}

# current_host_env — print the environment this machine is: homelab for the example user,
# else wsl2. SYNC_SETTINGS_HOST overrides it (tests, which run as the CI user).
# Windows is not a host: its files are reached from WSL2 over /mnt/c.
current_host_env() {
  if [[ -n "${SYNC_SETTINGS_HOST:-}" ]]; then
    echo "$SYNC_SETTINGS_HOST"
  elif [[ "${USER:-$(id -un)}" == "example" ]]; then
    echo "homelab"
  else
    echo "wsl2"
  fi
}

# require_deploy_primary REPO_ROOT
# Live config (the ~/.claude symlinks, settings.json) must come from the primary
# checkout, never a worktree: worktrees are deleted after their PR merges, and
# what they hold is unmerged. So refuse to run from anywhere but the primary, and
# from a primary that is not exactly origin/deploy (scripts/require-deploy-checkout.sh):
# config goes live on promotion, never on a main merge (example_conf#1133). It moves
# nothing; scripts/sync-deploy-copy.sh and the deploy workflows put the copy on deploy.
# A dry run from a worktree only warns. ARGUS_CONFIG_SKIP_PRIMARY_SYNC=1 skips the
# check (tests run from a CI checkout).
require_deploy_primary() {
  local repo_root="$1" primary
  primary="$(config_deploy_copy)"
  [[ "${ARGUS_CONFIG_SKIP_PRIMARY_SYNC:-0}" == "1" ]] && return 0
  if [[ "$(realpath -m "$repo_root")" != "$(realpath -m "$primary")" ]]; then
    if [[ "${DRY_RUN:-0}" == "1" ]]; then
      warn "running from ${repo_root}, not the primary ${primary} — a real run refuses this"
      return 0
    fi
    fail "run this from the primary checkout ${primary}, not ${repo_root}: live config must come from the deploy branch. Merge the PR, wait for the owner's promotion, then run it there."
  fi
  bash "${primary}/scripts/require-deploy-checkout.sh" \
    || fail "${primary} is not exactly origin/deploy — live config changes only on promotion"
  ok "${primary} is at origin/deploy"
}

# Every destination symlink_idempotent has been asked to manage, in call order.
# verify_managed_links reads this instead of a second hand-maintained list, so
# the set that gets verified cannot drift from the set that gets created.
MANAGED_LINKS=()

# symlink_idempotent SRC DST
# - DST absent            → create symlink, report "linked"
# - DST is correct symlink → no-op, report "already correct"
# - DST is wrong symlink   → relink (ln -sfn), report "relinked"
# - DST is a real file/dir → warn and SKIP (never clobber live state)
symlink_idempotent() {
  local src="$1" dst="$2"
  MANAGED_LINKS+=("$dst")
  if [[ -L "$dst" ]]; then
    if [[ "$(readlink -f "$dst")" == "$(readlink -f "$src")" ]]; then
      ok "$dst already → $src"
    else
      run ln -sfn "$src" "$dst"
      ok "$dst relinked → $src (was pointing elsewhere)"
    fi
  elif [[ -e "$dst" ]]; then
    warn "$dst exists and is a real file/dir — not touching it (remove manually if it should be a symlink)"
  else
    run ln -sfn "$src" "$dst"
    ok "$dst linked → $src"
  fi
}

# link_guardrails_hooks DEST REPO_HOOKS
# Builds the hooks directory DEST as real directory of per-file links: the guard hooks into the
# pinned agent-guardrails tree, the rest into REPO_HOOKS (config#2509). A pin that does not fetch
# stops the install here, and DEST is left as it was.
link_guardrails_hooks() {
  local dest="$1" repo_hooks="$2" scripts_dir
  scripts_dir="$(dirname "${BASH_SOURCE[0]}")"
  MANAGED_LINKS+=("$dest")
  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    echo "  [dry-run] guardrails-link.sh $dest $repo_hooks"
    bash "$scripts_dir/guardrails-fetch.sh" >/dev/null || fail "agent-guardrails pin does not fetch; the install stops here"
    return 0
  fi
  bash "$scripts_dir/guardrails-link.sh" "$dest" "$repo_hooks" || fail "agent-guardrails pin does not fetch; $dest left as it was"
}

# The CLIs a remote command needs. A non-interactive SSH command on homelab gets ~/.local/bin and
# the system dirs only, so a CLI that lives only in the fnm alias dir fails there with "No such
# file or directory", which reads as "not installed" (example_conf#1232). node is in the list
# because npm, npx, pnpm, pnpx, codex, wrangler and cf start with `#!/usr/bin/env node`.
FNM_CLIS=(claude codex node npm npx pnpm pnpx wrangler cf)

# link_fnm_clis
# Link each FNM_CLIS entry from the fnm alias dir (FNM_ALIAS_BIN, default
# ~/.local/share/fnm/aliases/default/bin) into ~/.local/bin. The link points at the alias path,
# not a resolved version dir, so it follows the active Node version with no maintenance.
# - a CLI absent from the alias dir is warned about and skipped
# - a real file is never touched (symlink_idempotent warns), a working link that points
#   elsewhere (a native install) is left alone, a dangling link is repaired
# Links join MANAGED_LINKS, so verify_managed_links checks them.
link_fnm_clis() {
  local alias_dir="${FNM_ALIAS_BIN:-${HOME}/.local/share/fnm/aliases/default/bin}"
  local bin_dir="${HOME}/.local/bin"
  local cli src dst
  if [[ ! -d "$alias_dir" ]]; then
    warn "no fnm alias dir at ${alias_dir} — ${#FNM_CLIS[@]} CLIs not linked into ${bin_dir}"
    return 0
  fi
  for cli in "${FNM_CLIS[@]}"; do
    src="${alias_dir}/${cli}"
    dst="${bin_dir}/${cli}"
    if [[ ! -e "$src" ]]; then
      warn "${cli} is not in ${alias_dir} — not linked"
      continue
    fi
    if [[ -L "$dst" && -e "$dst" && "$(readlink -f "$dst")" != "$(readlink -f "$src")" ]]; then
      warn "${dst} already points to $(readlink "$dst") — not touching it"
      continue
    fi
    symlink_idempotent "$src" "$dst"
  done
}

# deploy_charters MAP_FILE CHARTER_DIR [REPO_ROOT]
# Link each orchestrator thread's charter in as its dedicated workspace's
# CLAUDE.md and AGENTS.md (example_conf#2067, config#2373): CHARTER_DIR/<charter>.md →
# <workspace>/CLAUDE.md and <workspace>/AGENTS.md,
# for every `<role>:<workspace>[:<charter>]` line in MAP_FILE (<charter> defaults to
# <role>; the role is the loop-state role other readers of the map key on, so
# a renamed charter keeps its role: `direction:~/aquila:orchestrator`, #867;
# `~` means $HOME; blank and
# `#` lines are ignored). A charter whose file does not exist yet is skipped
# without creating its workspace, so the deploy path can land before the text
# (argus#706). Owner chat workspaces (`owner`) also get Antigravity
# `.agents/rules/charter-continued-*.md` (past Antigravity's 24 KB per-file limit)
# and `.agents/rules/memory-system.md`. Links join MANAGED_LINKS, so verify_managed_links checks them.
deploy_charters() {
  local map="$1" charter_dir="$2" repo_root="${3:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
  local line name workspace charter src splitter mem_rule dry_arg=""
  [[ -f "$map" ]] || { warn "no charter map at ${map} — no charters deployed"; return 0; }
  [[ "${DRY_RUN:-0}" == "1" ]] && dry_arg="--dry-run"
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -z "${line// }" || "$line" == \#* ]] && continue
    if [[ "$line" != *:* || -z "${line%%:*}" || -z "${line#*:}" ]]; then
      echo "  ✗ bad line in ${map}: ${line} (expected <name>:<workspace>)" >&2
      return 1
    fi
    name="${line%%:*}"
    workspace="${line#*:}"
    charter="$name"
    if [[ "$workspace" == *:* ]]; then
      charter="${workspace#*:}"
      workspace="${workspace%%:*}"
    fi
    workspace="${workspace/#\~/$HOME}"
    src="${charter_dir}/${charter}.md"
    if [[ ! -f "$src" ]]; then
      ok "${charter} charter not written yet (${src}) — ${workspace}/CLAUDE.md skipped"
      continue
    fi
    [[ -d "$workspace" ]] || run mkdir -p "$workspace"
    symlink_idempotent "$src" "${workspace}/CLAUDE.md"
    symlink_idempotent "$src" "${workspace}/AGENTS.md"
    if [[ "$name" == "owner" ]]; then
      splitter="${repo_root}/scripts/split_agy_rule.py"
      mem_rule="${repo_root}/envs/wsl2/overlay/memory-system.md"
      if [[ -f "$splitter" ]]; then
        python3 "$splitter" charter-tail --src "$src" --out-dir "${workspace}/.agents/rules" ${dry_arg:+"$dry_arg"} \
          || return 1
        if [[ -f "$mem_rule" ]]; then
          python3 "$splitter" aquila-memory-rule --src "$mem_rule" --out "${workspace}/.agents/rules/memory-system.md" ${dry_arg:+"$dry_arg"} \
            || return 1
        fi
      fi
    fi
  done < "$map"
}

# deploy_tick_claude_md_excludes TICK_WORKSPACE PARENT_CHARTER
# Keeps the owner charter out of tick sessions (config#2328). A session started in
# TICK_WORKSPACE loads every CLAUDE.md up its path, so the owner charter in the parent
# workspace (PARENT_CHARTER) reaches it. A claudeMdExcludes entry in the tick
# workspace's own project settings stops that. Owner sessions run in the parent and
# never read this file, so they keep the full owner charter.
#
# Writes <TICK_WORKSPACE>/.claude/settings.json as a real file, merging into any keys
# already there and never duplicating the entry. An unparseable file is refused and
# left as it is; a missing parent charter is skipped.
deploy_tick_claude_md_excludes() {
  local tick_workspace="$1" parent_charter="$2" settings_file current merged
  settings_file="${tick_workspace}/.claude/settings.json"
  if [[ ! -f "$parent_charter" ]]; then
    ok "owner charter not found (${parent_charter}) — tick exclusion skipped"
    return 0
  fi
  current='{}'
  if [[ -f "$settings_file" ]]; then
    if ! jq -e . "$settings_file" > /dev/null 2>&1; then
      warn "${settings_file} is not valid JSON — left untouched"
      return 1
    fi
    current="$(cat "$settings_file")"
    if jq -e --arg parent "$parent_charter" '(.claudeMdExcludes // []) | index($parent) != null' <<< "$current" > /dev/null; then
      ok "${settings_file} already excludes ${parent_charter}"
      return 0
    fi
  fi
  merged="$(jq --arg parent "$parent_charter" '.claudeMdExcludes = (((.claudeMdExcludes // []) + [$parent]) | unique)' <<< "$current")"
  if [[ "${DRY_RUN:-0}" == 1 ]]; then
    echo "  [dry-run] would write ${settings_file} with claudeMdExcludes ${parent_charter}"
    return 0
  fi
  mkdir -p "${tick_workspace}/.claude"
  printf '%s\n' "$merged" > "$settings_file"
  ok "wrote ${settings_file}: claudeMdExcludes ${parent_charter}"
}

# deploy_workspace_settings TEMPLATE WORKSPACE (config#2326, route A)
# Deep-merge the JSON in TEMPLATE into WORKSPACE/.claude/settings.json, a real file (Claude Code
# rewrites settings in place, which breaks a link). The tick workspace gets its env block this way
# and no other workspace does. It shares the file with deploy_tick_claude_md_excludes (config#2328):
# keys already there are kept, the template's keys win, and a second run changes nothing. An
# unparseable file is refused and left as it is.
deploy_workspace_settings() {
  local template="$1" workspace="$2" settings_dst current merged
  settings_dst="${workspace}/.claude/settings.json"
  if [[ ! -f "$template" ]]; then
    warn "settings template ${template} not found — ${settings_dst} not written"
    return 1
  fi
  current='{}'
  if [[ -f "$settings_dst" ]]; then
    if ! jq -e . "$settings_dst" > /dev/null 2>&1; then
      warn "${settings_dst} is not valid JSON — left untouched"
      return 1
    fi
    current="$(cat "$settings_dst")"
  fi
  merged="$(jq -S --slurpfile template "$template" '. * $template[0]' <<< "$current")"
  if [[ -f "$settings_dst" ]] && [[ "$(jq -S . <<< "$current")" == "$merged" ]]; then
    ok "${settings_dst} already matches ${template}"
    return 0
  fi
  if [[ "${DRY_RUN:-0}" == 1 ]]; then
    echo "  [dry-run] would merge ${template} into ${settings_dst}"
    return 0
  fi
  mkdir -p "${workspace}/.claude"
  printf '%s\n' "$merged" > "$settings_dst"
  ok "${settings_dst} merged from ${template}"
}

# Tools that can emit their own zsh completion, as "name:command".
# Probed on WSL2 2026-09-02; docker, zoxide and claude were tried and produce
# nothing usable, so they are deliberately absent rather than silently failing
# here every run. Override in a test by reassigning before the call.
ZSH_COMPLETION_SPECS=(
  "gh:gh completion -s zsh"
  "bat:bat --completion zsh"
  "fd:fd --gen-completions zsh"
  "pnpm:pnpm completion zsh"
  "starship:starship completions zsh"
  "uv:uv generate-shell-completion zsh"
)

# generate_zsh_completions DEST
# Regenerate zsh completions for installed tools that can emit their own.
#
# Tools installed under ~/.local ship completions that sat inert until #251 put
# that directory on fpath. Generating them by hand afterwards would move the gap
# rather than close it: a step nobody records and no installer repeats, so the
# files go stale the moment a tool is upgraded. Doing it here means completions
# are refreshed by the same idempotent pass that repairs everything else.
#
# Output is validated before it is written. A tool whose subcommand does not
# exist usually prints usage text to stdout and exits 0, and writing that as
# _tool would shadow a working completion with junk. An existing file is left
# untouched when regeneration fails, so a half-upgraded tool cannot destroy a
# good completion.
#
# Sets ZSH_COMPLETIONS_WRITTEN / ZSH_COMPLETIONS_UNCHANGED / ZSH_COMPLETIONS_SKIPPED.
generate_zsh_completions() {
  local dest="$1"
  ZSH_COMPLETIONS_WRITTEN=0
  ZSH_COMPLETIONS_UNCHANGED=0
  ZSH_COMPLETIONS_SKIPPED=0

  local spec name cmd out target
  for spec in "${ZSH_COMPLETION_SPECS[@]}"; do
    name="${spec%%:*}"
    cmd="${spec#*:}"

    if ! command -v "${cmd%% *}" >/dev/null 2>&1; then
      ZSH_COMPLETIONS_SKIPPED=$((ZSH_COMPLETIONS_SKIPPED+1))
      continue
    fi

    # COREPACK_ENABLE_NETWORK=0: a corepack shim (pnpm) would otherwise download itself
    # into a HOME that has never run it, to print a completion (example_conf#1471).
    if ! out="$(COREPACK_ENABLE_NETWORK=0 eval "$cmd" 2>/dev/null)" || [[ -z "$out" ]]; then
      warn "${name}: produced no completion output — leaving any existing file alone"
      ZSH_COMPLETIONS_SKIPPED=$((ZSH_COMPLETIONS_SKIPPED+1))
      continue
    fi

    # A real zsh completion declares itself in its opening lines.
    #
    # Deliberately two here-strings rather than `printf ... | head -5 | grep`.
    # In that pipeline head exits after five lines, the producer takes SIGPIPE,
    # and under the installer's `set -o pipefail` the whole pipeline returns 141
    # — indistinguishable from "not a completion". It only bites past the 64KB
    # pipe buffer, so small tools passed and uv (552KB, `#compdef uv` on line 1)
    # was silently skipped every run.
    local first_lines
    first_lines="$(head -5 <<< "$out")"
    if ! grep -q '#compdef\|compdef ' <<< "$first_lines"; then
      warn "${name}: output is not a zsh completion (likely usage text) — not written"
      ZSH_COMPLETIONS_SKIPPED=$((ZSH_COMPLETIONS_SKIPPED+1))
      continue
    fi

    target="${dest}/_${name}"
    if [[ -f "$target" ]] && printf '%s\n' "$out" | cmp -s - "$target"; then
      ZSH_COMPLETIONS_UNCHANGED=$((ZSH_COMPLETIONS_UNCHANGED+1))
      continue
    fi

    if [[ "${DRY_RUN:-0}" == "1" ]]; then
      echo "  [dry-run] would write ${target}"
    else
      mkdir -p "$dest"
      printf '%s\n' "$out" > "$target"
    fi
    ZSH_COMPLETIONS_WRITTEN=$((ZSH_COMPLETIONS_WRITTEN+1))
  done

  ok "zsh completions: ${ZSH_COMPLETIONS_WRITTEN} written, ${ZSH_COMPLETIONS_UNCHANGED} unchanged, ${ZSH_COMPLETIONS_SKIPPED} skipped"
}

# verify_managed_links
# Every symlink this run managed must BE a symlink and RESOLVE to something
# that exists.
#
# The second half is the whole point. `[[ -L $p ]]` — all the per-installer
# verification loops used to test — is true for a dangling symlink, so a link
# whose target had moved passed verification and the installer printed "all
# core symlinks verified" while the config it named was entirely inert.
#
# That is how ~/.gitconfig kept pointing at the pre-restructure wsl2/ path for
# weeks after the envs restructure moved it to envs/wsl2/: git had no identity at all on WSL2,
# every commit failed with "Author identity unknown", and `--dry-run` still
# reported a clean bill of health (example_conf#245). ~/.tmux.conf was broken
# by the same move and found only when this check was written.
#
# Sets MANAGED_LINKS_MISSING to the number of problems.
verify_managed_links() {
  MANAGED_LINKS_MISSING=0

  # Under --dry-run nothing was actually linked, so a state check would report
  # every pending link as broken. symlink_idempotent has already printed the
  # drift it would repair.
  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    ok "${#MANAGED_LINKS[@]} managed symlink(s) — state check skipped under dry-run"
    return 0
  fi

  local p
  for p in "${MANAGED_LINKS[@]}"; do
    if [[ -L "$p" ]]; then
      [[ -e "$p" ]] && continue
      warn "DANGLING: $p -> $(readlink "$p")"
      warn "  target does not exist — whatever this file configures is not in effect"
    elif [[ -e "$p" ]]; then
      warn "$p is a real file/dir, not a symlink — it does not track this repo"
    else
      warn "$p is absent — expected a symlink into this repo"
    fi
    MANAGED_LINKS_MISSING=$((MANAGED_LINKS_MISSING+1))
  done

  if [[ $MANAGED_LINKS_MISSING -eq 0 ]]; then
    ok "all ${#MANAGED_LINKS[@]} managed symlinks resolve"
  else
    warn "${MANAGED_LINKS_MISSING} of ${#MANAGED_LINKS[@]} managed symlink(s) broken — the config they name is not in effect"
  fi
}

# verify_git_hooks_path
# The global core.hooksPath must resolve to the managed pre-commit and pre-push guard, reached as
# ~/.argus/hooks/git (config#2024). Without it, a provider with no Claude hooks commits in a primary
# checkout or pushes main, and nothing says so. --type=path expands the ~ the way git does.
# Sets GIT_HOOKS_PATH_MISSING to 1 when it does not resolve.
verify_git_hooks_path() {
  local expected="${HOME}/.argus/hooks/git"
  local actual
  GIT_HOOKS_PATH_MISSING=0
  actual="$(git config --global --type=path --get core.hooksPath 2> /dev/null || true)"
  if [[ "$actual" == "$expected" ]]; then
    ok "git core.hooksPath is the managed guard: $expected"
  else
    warn "git core.hooksPath is '${actual:-unset}', expected $expected — the pre-commit and pre-push guard is off"
    # shellcheck disable=SC2034
    GIT_HOOKS_PATH_MISSING=1
  fi
}

# verify_hook_paths SETTINGS_FILE
# Every hook command and MCP launcher arg in SETTINGS_FILE that names an
# absolute .sh/.js/.mjs path must resolve to a file that exists.
#
# This is the registered-but-not-deployed failure (example_conf#200): a hook
# stays configured, Claude Code runs it, bash cannot find the file, the session
# starts normally and nothing is ever emitted. Silent by construction — so the
# install script checks it explicitly rather than assuming a symlink took.
#
# Sets HOOK_PATHS_MISSING to the number of unresolved paths.
verify_hook_paths() {
  local settings="$1"
  HOOK_PATHS_MISSING=0

  if [[ ! -f "$settings" ]]; then
    warn "settings file not found, skipping hook-path verification: $settings"
    return 0
  fi

  local paths
  if ! paths="$(python3 - "$settings" <<'PYEOF'
import json, re, sys

with open(sys.argv[1]) as f:
    data = json.load(f)

found = []

def walk(node, path=""):
    if isinstance(node, dict):
        for k, v in node.items():
            walk(v, f"{path}.{k}")
    elif isinstance(node, list):
        for i, v in enumerate(node):
            walk(v, f"{path}[{i}]")
    elif isinstance(node, str) and path.endswith(".command"):
        found.extend(m.group(1) for m in re.finditer(r"(/[^\s'\"]+\.(?:sh|js|mjs))", node))

walk(data.get("hooks", {}), "hooks")

# statusLine is a command path like any hook, and was missed here until
# example_conf#245: envs/windows/settings.json pointed at the pre-#234
# example_conf/wsl2/ path and stayed broken with nothing reporting it.
walk({"statusLine": data.get("statusLine") or {}}, "")

print("\n".join(sorted(set(found))))
PYEOF
  )"; then
    warn "could not parse ${settings} for hook paths"
    return 0
  fi

  local p
  while IFS= read -r p; do
    [[ -z "$p" ]] && continue
    if [[ ! -e "$p" ]]; then
      warn "registered but MISSING: $p"
      HOOK_PATHS_MISSING=$((HOOK_PATHS_MISSING+1))
    fi
  done <<< "$paths"

  if [[ $HOOK_PATHS_MISSING -eq 0 ]]; then
    ok "all registered hook paths resolve"
  else
    warn "${HOOK_PATHS_MISSING} registered hook path(s) do not exist — those hooks fail silently every session"
  fi
}

# verify_shared_rules
# The three instruction files must agree on every rule that is not deliberately
# environment-specific. Drift here is silent by construction: each file reads
# fine on its own, and only a cross-file comparison shows a rule went to one
# environment and not the others (example_conf#199).
#
# This runs at install time because the repo's CI cannot be relied on to run it
# — see example_conf#231. A guard whose only enforcement point is a workflow
# that never executes is exactly the "registered but not deployed" failure.
#
# Sets SHARED_RULES_MISSING to 1 when the files disagree.
verify_shared_rules() {
  local repo_root="$1"
  local checker="${repo_root}/tests/check_shared_rules.py"
  SHARED_RULES_MISSING=0

  if [[ ! -f "$checker" ]]; then
    warn "shared-rule checker not found, skipping: $checker"
    return 0
  fi
  if ! command -v python3 >/dev/null 2>&1; then
    warn "python3 not installed — cannot verify instruction-file alignment"
    return 0
  fi

  local out
  if out="$(python3 "$checker" 2>&1)"; then
    ok "instruction files agree on all shared rules"
  else
    warn "instruction files have drifted:"
    printf '%s\n' "$out" | sed 's/^/    /'
    # shellcheck disable=SC2034
    SHARED_RULES_MISSING=1
  fi
}

# verify_structure
# Structural invariants that no rule-content check can catch: a repeated `##`
# heading makes heading-keyed tooling read the wrong section, and a dangling
# skill symlink means the skill silently never loads. Both were found only when
# a round-trip prototype failed, having survived unnoticed for weeks.
#
# Sets STRUCTURE_MISSING to 1 when an invariant is violated.
verify_structure() {
  local repo_root="$1"
  local checker="${repo_root}/tests/check_structure.py"
  STRUCTURE_MISSING=0

  if [[ ! -f "$checker" ]]; then
    warn "structure checker not found, skipping: $checker"
    return 0
  fi
  if ! command -v python3 >/dev/null 2>&1; then
    warn "python3 not installed — cannot verify structural invariants"
    return 0
  fi

  local out
  if out="$(python3 "$checker" 2>&1)"; then
    ok "structural invariants hold"
  else
    warn "structural problems found:"
    printf '%s\n' "$out" | sed 's/^/    /'
    # shellcheck disable=SC2034
    STRUCTURE_MISSING=1
  fi
}

# verify_composed
# envs/<env>/CLAUDE.md is generated from common/ + envs/<env>/overlay/ and
# committed. A hand-edit of the generated file survives until someone next runs
# compose.sh, which then silently reverts it — so the edit looks applied, works
# locally, and disappears later with no error. Check that the committed output
# still matches its sources.
#
# Sets COMPOSED_MISSING to 1 when a generated file has drifted from its parts.
verify_composed() {
  local repo_root="$1"
  local composer="${repo_root}/scripts/compose.sh"
  COMPOSED_MISSING=0

  if [[ ! -f "$composer" ]]; then
    warn "compose.sh not found, skipping: $composer"
    return 0
  fi

  local out
  if out="$(bash "$composer" --check 2>&1)"; then
    ok "generated instruction files match common/ + overlay"
  else
    warn "generated instruction files have drifted from their sources:"
    printf '%s\n' "$out" | sed 's/^/    /'
    # shellcheck disable=SC2034
    COMPOSED_MISSING=1
  fi
}

# agents_mirror_targets
# The global instruction path of each harness the composed AGENTS.md is mirrored
# to (example_conf#367, #369): Codex, Antigravity, opencode, Copilot. Written
# whether or not the harness is installed, so one installed later is covered.
# Honours CODEX_HOME, XDG_CONFIG_HOME and COPILOT_HOME when set.
agents_mirror_targets() {
  echo "${CODEX_HOME:-${HOME}/.codex}/AGENTS.md"
  echo "${HOME}/.gemini/AGENTS.md"
  echo "${XDG_CONFIG_HOME:-${HOME}/.config}/opencode/AGENTS.md"
  echo "${COPILOT_HOME:-${HOME}/.copilot}/copilot-instructions.md"
}

# mirror_agents_md SRC
# Copy the env's composed AGENTS.md to every harness path. A copy, not a
# symlink: no harness documents following one. A symlink already at a target is
# replaced (its target is left alone); a file that is not a previous mirror —
# its first line isn't the generated "# Global Agent Instructions" title — is
# backed up to <target>.bak first.
mirror_agents_md() {
  local src="$1" dst var
  for var in CODEX_HOME XDG_CONFIG_HOME COPILOT_HOME; do
    [[ -n "${!var:-}" ]] && warn "${var} is set (${!var}) — mirroring under it instead of the default path"
  done
  while IFS= read -r dst; do
    if [[ -f "$dst" && ! -L "$dst" ]] && cmp -s "$src" "$dst"; then
      ok "${dst} unchanged"
      continue
    fi
    run mkdir -p "$(dirname "$dst")"
    if [[ -L "$dst" ]]; then
      run rm "$dst"
      warn "${dst} was a symlink — replaced with a copy"
    elif [[ -f "$dst" ]] && ! head -n1 "$dst" | grep -q '^# Global Agent Instructions'; then
      run cp "$dst" "${dst}.bak"
      warn "${dst} was not a generated mirror — backed up to ${dst}.bak"
    fi
    run cp "$src" "$dst"
    ok "${dst} wrote"
  done < <(agents_mirror_targets)
}

# verify_agents_mirrored SRC
# Every harness copy exists and matches the composed file. A stale copy is the
# failure this exists for: the composed file changes, the installer isn't
# re-run, and the other harnesses keep loading the old rules with no error.
#
# Sets AGENTS_MIRROR_MISSING to the number of missing or stale copies.
verify_agents_mirrored() {
  local src="$1" dst
  AGENTS_MIRROR_MISSING=0
  while IFS= read -r dst; do
    if [[ ! -f "$dst" ]]; then
      warn "${dst} missing — run the installer to mirror AGENTS.md"
      AGENTS_MIRROR_MISSING=$((AGENTS_MIRROR_MISSING + 1))
    elif ! cmp -s "$src" "$dst"; then
      warn "${dst} differs from ${src} — run the installer to refresh it"
      AGENTS_MIRROR_MISSING=$((AGENTS_MIRROR_MISSING + 1))
    fi
  done < <(agents_mirror_targets)
  [[ $AGENTS_MIRROR_MISSING -eq 0 ]] && ok "AGENTS.md mirrored to every harness path"
  return 0
}

# deploy_antigravity_gemini_md ENV_DIR REPO_ROOT
# Build ~/.gemini/GEMINI.md from AGENTS.md sections past Antigravity's 24 KB per-file cap,
# overlay/session-start-signals.md, and env rules/*.md (config#2373).
deploy_antigravity_gemini_md() {
  local env_dir="$1" repo_root="$2"
  local splitter="${repo_root}/scripts/split_agy_rule.py"
  local agents_file="${env_dir}/AGENTS.md"
  local rules_dir="${env_dir}/rules"
  local signals_file="${env_dir}/overlay/session-start-signals.md"
  local out="${HOME}/.gemini/GEMINI.md"
  if [[ ! -f "$splitter" ]]; then
    warn "${splitter} not found — ${out} skipped"
    return 0
  fi
  local -a args=(gemini-md --agents "$agents_file" --rules-dir "$rules_dir" --out "$out")
  [[ -f "$signals_file" ]] && args+=(--signals "$signals_file")
  [[ "${DRY_RUN:-0}" == "1" ]] && args+=(--dry-run)
  local output
  if output="$(python3 "$splitter" "${args[@]}" 2>&1)"; then
    ok "$output"
  else
    warn "could not generate ${out}: ${output}"
    return 1
  fi
}

# neutral_skills_targets
# The user-level skills root of each non-Claude harness the allowlisted skills
# are linked into (example_conf#364). One root per harness, never two: a harness
# that reads both would load every skill twice.
# - ~/.agents/skills: Codex, Gemini CLI, opencode, Copilot CLI and Cursor all
#   scan it. Codex marks $CODEX_HOME/skills deprecated, so it is not used.
# - ~/.gemini/config/skills: Antigravity's global root (agy reads it).
# Citations: docs/reference/neutral-skills.md.
neutral_skills_targets() {
  echo "${HOME}/.agents/skills"
  echo "${HOME}/.gemini/config/skills"
}

# mirror_neutral_skills SKILLS_DIR...
# Link every skill (a directory holding SKILL.md) found directly under each
# SKILLS_DIR into every neutral_skills_targets root, per skill (example_conf#2069:
# the 33-name allowlist is retired). The first SKILLS_DIR wins a name clash, so
# envs/wsl2/skills comes first. A missing SKILLS_DIR is warned about and skipped.
#
# A link is MANAGED when its target is <anything>/envs/wsl2/skills/<name> or
# <anything>/example_ops/skills/<name>, so a link left by another checkout is
# recognised too. Only managed links are ever relinked or pruned; a real dir or
# a foreign link is warned about and left alone — these roots are shared with
# `npx skills`, Codex's own installs and hand-installed skills. Pruning removes a
# managed link whose skill no longer exists in any source.
#
# security-audit (a real dir under ~/.agents/skills, from cloudflare/security-audit-skill)
# is also linked into every root that lacks it, so Antigravity sees it too.
mirror_neutral_skills() {
  local -a sources=("$@")
  local -A source_of=()
  local -a wanted=()
  local source dir name

  for source in "${sources[@]}"; do
    if [[ ! -d "$source" ]]; then
      warn "${source} not found — its skills are not mirrored"
      continue
    fi
    for dir in "$source"/*/; do
      [[ -f "${dir}SKILL.md" ]] || continue
      name="$(basename "$dir")"
      if [[ -n "${source_of[$name]:-}" ]]; then
        warn "${name}: also in ${source} — keeping ${source_of[$name]}"
        continue
      fi
      source_of["$name"]="$source"
      wanted+=("$name")
    done
  done

  local root dst entry target expected linked=0 pruned=0
  while IFS= read -r root; do
    # Prune first: a managed link whose skill no longer exists in any source.
    if [[ -d "$root" ]]; then
      for entry in "$root"/* "$root"/.[!.]*; do
        [[ -L "$entry" ]] || continue
        target="$(readlink "$entry")"
        [[ "$target" == */envs/wsl2/skills/* || "$target" == */example_ops/skills/* ]] || continue
        name="$(basename "$entry")"
        if [[ " ${wanted[*]} " != *" ${name} "* ]]; then
          run rm "$entry"
          ok "${entry} pruned (skill no longer present)"
          pruned=$((pruned + 1))
        fi
      done
    fi

    for name in "${wanted[@]}"; do
      dst="${root}/${name}"
      expected="${source_of[$name]}/${name}"
      if [[ -L "$dst" ]]; then
        target="$(readlink "$dst")"
        if [[ "$target" == "$expected" ]]; then
          ok "${dst} already → ${target}"
          MANAGED_LINKS+=("$dst")
        elif [[ "$target" == */envs/wsl2/skills/* || "$target" == */example_ops/skills/* ]]; then
          run ln -sfn "$expected" "$dst"
          ok "${dst} relinked → ${expected} (was ${target})"
          MANAGED_LINKS+=("$dst")
          linked=$((linked + 1))
        else
          warn "${dst} is a symlink not managed by this repo (→ ${target}) — not touching it"
        fi
      elif [[ -e "$dst" ]]; then
        warn "${dst} exists and is a real file/dir — not touching it"
      else
        run mkdir -p "$root"
        run ln -sfn "$expected" "$dst"
        ok "${dst} linked → ${expected}"
        MANAGED_LINKS+=("$dst")
        linked=$((linked + 1))
      fi
    done

    # security-audit: shared real dir under ~/.agents/skills, mirrored where absent.
    local audit_src="${HOME}/.agents/skills/security-audit"
    dst="${root}/security-audit"
    if [[ -f "${audit_src}/SKILL.md" && ! -e "$dst" && ! -L "$dst" && -z "${source_of[security-audit]:-}" ]]; then
      run mkdir -p "$root"
      run ln -sfn "$audit_src" "$dst"
      ok "${dst} linked → ${audit_src}"
      linked=$((linked + 1))
    fi
  done < <(neutral_skills_targets)

  ok "${#wanted[@]} neutral skill(s) found: ${linked} linked, ${pruned} pruned"
}

# prune_dangling_skill_links ROOT...
# Remove every DANGLING symlink in each skills ROOT whose target points into
# envs/wsl2/skills or example_ops/skills (any checkout). The installers only ever
# created and verified skill links, so a skill deleted from the repo left its
# link behind: 30 after example_conf#1248 (example_conf#1253). Never touches a
# real file or directory, a live link, a dangling link to anywhere else, or a
# ROOT that is itself a symlink (homelab: ~/.claude/skills is the repo's own
# envs/homelab/skills, so pruning there would edit the repo). DRY_RUN=1 lists
# what would be removed.
prune_dangling_skill_links() {
  local root entry target pruned=0
  for root in "$@"; do
    [[ -d "$root" ]] || continue
    if [[ -L "$root" ]]; then
      warn "${root} is a symlink — not pruning inside it"
      continue
    fi
    for entry in "$root"/* "$root"/.[!.]*; do
      [[ -L "$entry" && ! -e "$entry" ]] || continue
      target="$(readlink "$entry")"
      [[ "$target" == */envs/wsl2/skills/* || "$target" == */example_ops/skills/* ]] || continue
      run rm "$entry"
      if [[ "${DRY_RUN:-0}" == "1" ]]; then
        ok "${entry} would be pruned (dangling → ${target})"
      else
        ok "${entry} pruned (dangling → ${target})"
      fi
      pruned=$((pruned + 1))
    done
  done
  ok "dangling skill links pruned: ${pruned}"
}

# verify_minis_deployed
# envs/minis/GLOBAL.md is composed in the repo but must be COPIED onto the
# device at /var/minis/memory/GLOBAL.md — there is no symlink and no installer
# for Minis, so nothing makes this happen automatically. An undeployed or stale
# copy is silent: sessions simply start without the instructions, exactly the
# "config artifacts fail silently when unregistered" failure the file itself
# warns about. It sat undeployed from the moment envs/minis/ was created until
# this check existed.
#
# No-ops when /var/minis/ is absent, i.e. everywhere except the device.
#
# Sets MINIS_DEPLOY_MISSING to 1 when the live copy is absent or stale.
verify_minis_deployed() {
  local repo_root="$1"
  local syncer="${repo_root}/scripts/sync-minis.sh"
  MINIS_DEPLOY_MISSING=0

  [[ -d "${MINIS_MEMORY_DIR:-/var/minis/memory}" ]] || return 0

  if [[ ! -f "$syncer" ]]; then
    warn "sync-minis.sh not found, skipping: $syncer"
    return 0
  fi

  local out
  if out="$(bash "$syncer" --check 2>&1)"; then
    ok "Minis instruction file deployed and current"
  else
    warn "Minis instruction file is not deployed or is stale:"
    printf '%s\n' "$out" | sed 's/^/    /'
    # shellcheck disable=SC2034
    MINIS_DEPLOY_MISSING=1
  fi
}

# gh_token_has_scope SCOPES SCOPE
# SCOPES is the text after "Token scopes:" in `gh auth status` ('a', 'b', ...).
# Matches a whole scope name, so "workflow_dispatch" does not satisfy "workflow".
gh_token_has_scope() {
  local scopes want="$2"
  scopes="$(tr -d "' " <<< "$1")"
  [[ ",${scopes}," == *",${want},"* ]]
}

# verify_gh_scopes
# The gh token on a host needs the workflow scope, and a missing one fails
# quietly: GitHub refuses a push that creates or updates .github/workflows/*
# from a token without it, which blocks any AFK worker whose fix touches CI
# (example_conf#831).
# Sets GH_WORKFLOW_SCOPE_MISSING to 0 or 1. Warns rather than aborting, with the
# fix command. Never runs the fix: gh auth refresh is the owner's step
# (example_conf#832).
verify_gh_scopes() {
  # Consumed by install-wsl2.sh / install-homelab.sh, not within this file.
  # shellcheck disable=SC2034
  GH_WORKFLOW_SCOPE_MISSING=0
  if ! command -v gh >/dev/null 2>&1; then
    warn "gh not installed — CI changes cannot be pushed"
    return 0
  fi
  local status_text scopes
  status_text="$(gh auth status 2>&1 || true)"
  scopes="$(grep -m1 "Token scopes:" <<< "$status_text" | sed 's/.*Token scopes:[[:space:]]*//' || true)"
  if gh_token_has_scope "$scopes" workflow; then
    ok "gh has the workflow scope — pushes that touch .github/workflows are allowed"
  else
    warn "gh token lacks workflow — GitHub refuses pushes that change .github/workflows/*"
    warn "  fix: gh auth refresh -h github.com -s workflow"
    # shellcheck disable=SC2034
    GH_WORKFLOW_SCOPE_MISSING=1
  fi
}

# ensure_gh_extension OWNER/REPO
# Installs a gh CLI extension if it is not already installed. The Git section's
# stacked-PR merge step calls `gh stack`; installed by hand on one machine it is
# missing on the others, and an agent there fails mid-merge. A failed install
# warns rather than aborting the run, matching verify_gh_scopes.
ensure_gh_extension() {
  local repo="$1"
  # Consumed by install-wsl2.sh / install-homelab.sh, not within this file.
  # shellcheck disable=SC2034
  GH_EXTENSION_MISSING=0
  if ! command -v gh >/dev/null 2>&1; then
    warn "gh not installed — cannot install the ${repo} extension"
    # shellcheck disable=SC2034
    GH_EXTENSION_MISSING=1
    return 0
  fi
  local installed
  installed="$(gh extension list 2>/dev/null)"
  if grep -qF "$repo" <<< "$installed"; then
    ok "gh extension ${repo} already installed"
    return 0
  fi
  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    echo "  [dry-run] gh extension install ${repo}"
    return 0
  fi
  if gh extension install "$repo" >/dev/null 2>&1; then
    ok "gh extension ${repo} installed"
  else
    warn "gh extension install ${repo} failed — run it by hand"
    # shellcheck disable=SC2034
    GH_EXTENSION_MISSING=1
  fi
}

# owner_enables_timer UNIT
# True when the timer carries `# argus-install: owner-enables`. Such a timer acts
# on a live system by itself (t3-auto-update restarts the T3 server), so the
# installer links it but never enables it, and verify_systemd_timers accepts it
# disabled. The owner runs `systemctl --user enable --now` by hand.
owner_enables_timer() {
  grep -q '^# argus-install: owner-enables' "$1"
}

# link_systemd_file SRC DST LABEL
# Link one unit or drop-in file. A hand-installed copy byte-identical to the repo
# holds nothing the repo does not, so convert it to a link instead of warning
# about it on every run forever. A copy that DIFFERS is left alone by
# symlink_idempotent and surfaces as drift, which is the case actually worth a
# human's attention.
link_systemd_file() {
  local src="$1" dst="$2" label="$3"
  if [[ -f "$dst" && ! -L "$dst" ]] && cmp -s "$dst" "$src"; then
    run rm -f "$dst"
    ok "${label}: hand-installed copy is identical to the repo — replacing with a link"
    # Under --dry-run the file is still there, and symlink_idempotent would
    # follow the line above with "not touching it" — two contradictory
    # statements about the same file. Record the link and move on.
    if [[ "${DRY_RUN:-0}" == "1" ]]; then
      MANAGED_LINKS+=("$dst")
      return 0
    fi
  fi
  symlink_idempotent "$src" "$dst"
}

# Units this repo no longer carries. install_systemd_user_units removes their
# stale links. Add a name when a unit is deleted from envs/*/systemd/user/.
RETIRED_SYSTEMD_UNITS=(
  t3-auto-update-orchestrator.service)

# Drop-ins the repo no longer carries, relative to the unit dir. Same rule as the units above: only
# a link into this repo's unit dir is removed. The WSL2 T3 token drop-in is retired by
# example_conf#2051 (WSL2 uses the stored /login; only homelab carries the long-lived token).
RETIRED_SYSTEMD_DROPINS=(t3code.service.d/claude-oauth-token.conf)

# install_systemd_user_units SRC_DIR [DST_DIR]
# Link every unit in SRC_DIR into the systemd --user unit directory, reload the
# manager, and enable the timers that declare an [Install] section.
#
# Nothing did this before argus#322. memory-reconcile.service and .timer were
# committed to envs/wsl2/systemd/user/ and the SessionStart hook that nudges the
# service was registered in settings.json, but the units were never installed.
# The hook degrades to silence when the unit is absent — by design, so a session
# can always start — so the reconciler never ran and nothing anywhere said so.
# Every user unit on this machine had been put there by hand, which is why they
# drift and why nothing notices.
#
# Units are LINKED, not copied, so the installed unit tracks the repo the way
# everything else here does. systemd reads a symlinked unit file normally.
#
# Sets SYSTEMD_UNITS_LINKED / SYSTEMD_UNITS_SKIPPED / SYSTEMD_TIMERS_ENABLED /
# SYSTEMD_DROPINS_LINKED.
install_systemd_user_units() {
  local src_dir="$1"
  local dst_dir="${2:-${HOME}/.config/systemd/user}"
  # Indirected so a test can point at a binary that does not exist. Probing
  # `command -v systemctl` directly is untestable: unsetting a PATH stub still
  # finds the real /usr/bin/systemctl underneath it.
  local systemctl_bin="${SYSTEMCTL_BIN:-systemctl}"
  SYSTEMD_UNITS_LINKED=0
  SYSTEMD_UNITS_SKIPPED=0
  SYSTEMD_TIMERS_ENABLED=0
  SYSTEMD_UNITS_DANGLING=0
  SYSTEMD_DROPINS_LINKED=0

  if [[ ! -d "$src_dir" ]]; then
    warn "no systemd unit directory at ${src_dir} — nothing to install"
    return 0
  fi

  run mkdir -p "$dst_dir"

  local unit name dst
  for unit in "${src_dir}"/*.service "${src_dir}"/*.timer; do
    [[ -e "$unit" ]] || continue
    name="$(basename "$unit")"

    # A unit with an install-<stem>.sh beside it is generated by that script
    # rather than copied verbatim. None do today (agent-engine and agent-listen
    # moved to argus apps/*/systemd/), but the guard stays for the next one.
    # Linking the repo template over a generated unit would silently revert it.
    if [[ -f "${src_dir}/install-${name%.*}.sh" ]]; then
      ok "${name} has its own installer — leaving it to install-${name%.*}.sh"
      SYSTEMD_UNITS_SKIPPED=$((SYSTEMD_UNITS_SKIPPED + 1))
      continue
    fi

    dst="${dst_dir}/${name}"

    link_systemd_file "$unit" "$dst" "$name"
    SYSTEMD_UNITS_LINKED=$((SYSTEMD_UNITS_LINKED + 1))
  done

  # Drop-ins: <src>/<unit>.{service,slice,scope}.d/*.conf, linked file by file into a
  # real <dst>/<unit>.<type>.d/ directory. The directory is never linked whole: a
  # host keeps its own drop-ins there (homelab's override.conf), and a directory
  # link would hide or replace them. example_conf#885. Slice and scope drop-ins
  # carry the T3 agent memory caps (example_conf#1112); a name ending in "-" is a
  # prefix drop-in that matches every unit with that prefix.
  local dropin_dir dropin dropin_dst
  for dropin_dir in "${src_dir}"/*.service.d "${src_dir}"/*.slice.d "${src_dir}"/*.scope.d; do
    [[ -d "$dropin_dir" ]] || continue
    for dropin in "${dropin_dir}"/*.conf; do
      [[ -e "$dropin" ]] || continue
      dropin_dst="${dst_dir}/$(basename "$dropin_dir")"
      run mkdir -p "$dropin_dst"
      link_systemd_file "$dropin" "${dropin_dst}/$(basename "$dropin")" "$(basename "$dropin_dir")/$(basename "$dropin")"
      SYSTEMD_DROPINS_LINKED=$((SYSTEMD_DROPINS_LINKED + 1))
    done
  done

  # A unit the repo retired leaves its link behind, pointing at a file that no
  # longer exists. Remove it, but only a link into this repo's unit dir: a real
  # file or a link elsewhere is the owner's. The daemon-reload below forgets it.
  # t3-auto-update-orchestrator.service is the daytime T3 update trigger, withdrawn
  # by the owner in example_conf#1286.
  local retired retired_dst
  for retired in "${RETIRED_SYSTEMD_UNITS[@]}"; do
    retired_dst="${dst_dir}/${retired}"
    [[ -L "$retired_dst" && ! -e "${src_dir}/${retired}" ]] || continue
    [[ "$(readlink "$retired_dst")" == "${src_dir}/"* ]] || continue
    # Stop and disable first: a removed link alone leaves an enabled timer loaded, and it
    # would run beside its replacement until the next reboot (config#2672).
    if command -v "$systemctl_bin" >/dev/null 2>&1; then
      run "$systemctl_bin" --user disable --now "$retired" ||
        warn "could not disable ${retired}: check systemctl --user list-timers"
    fi
    run rm -f "$retired_dst"
    ok "${retired}: retired unit, stale link removed"
  done

  local retired_dropin retired_dropin_dst
  for retired_dropin in "${RETIRED_SYSTEMD_DROPINS[@]}"; do
    retired_dropin_dst="${dst_dir}/${retired_dropin}"
    [[ -L "$retired_dropin_dst" && ! -e "${src_dir}/${retired_dropin}" ]] || continue
    [[ "$(readlink "$retired_dropin_dst")" == "${src_dir}/"* ]] || continue
    run rm -f "$retired_dropin_dst"
    ok "${retired_dropin}: retired drop-in, stale link removed"
  done

  # A unit that moved to its owning repo leaves its old link here pointing at a
  # file that no longer exists. The daemon keeps running, then is gone after the
  # next reboot or daemon-reload, and nothing else reports it. Warn only: the
  # owner's installer replaces the link, and this one must not fail on the way.
  local dangling
  for dangling in "${dst_dir}"/*.service "${dst_dir}"/*.timer; do
    [[ -L "$dangling" && ! -e "$dangling" ]] || continue
    [[ "$(readlink "$dangling")" == "${src_dir}/"* ]] || continue
    warn "$(basename "$dangling") is a dangling link into ${src_dir} — the unit moved to another repo; run that repo's installer to replace it with a real file"
    SYSTEMD_UNITS_DANGLING=$((SYSTEMD_UNITS_DANGLING + 1))
  done

  if ! command -v "$systemctl_bin" >/dev/null 2>&1; then
    warn "systemctl not available — ${SYSTEMD_UNITS_LINKED} unit(s) linked but not loaded"
    return 0
  fi

  if ! run "$systemctl_bin" --user daemon-reload; then
    warn "systemctl --user daemon-reload failed — units linked but not loaded"
    return 0
  fi

  # A timer with no [Install] is pulled in by something else and enabling it
  # fails; only the ones that declare where they belong are ours to enable.
  for unit in "${src_dir}"/*.timer; do
    [[ -e "$unit" ]] || continue
    name="$(basename "$unit")"
    grep -q '^\[Install\]' "$unit" || continue
    [[ -e "${dst_dir}/${name}" || "${DRY_RUN:-0}" == "1" ]] || continue
    if owner_enables_timer "$unit"; then
      ok "${name} is linked but left disabled — the owner enables it (see the unit's header)"
      continue
    fi
    if run "$systemctl_bin" --user enable --now "$name"; then
      SYSTEMD_TIMERS_ENABLED=$((SYSTEMD_TIMERS_ENABLED + 1))
    else
      warn "could not enable ${name} — it will not fire"
    fi
  done

  ok "systemd --user: ${SYSTEMD_UNITS_LINKED} unit(s) and ${SYSTEMD_DROPINS_LINKED} drop-in(s) linked, ${SYSTEMD_UNITS_SKIPPED} left to their own installer, ${SYSTEMD_TIMERS_ENABLED} timer(s) enabled"
}

# verify_systemd_timers SRC_DIR
# Every timer in SRC_DIR that declares [Install] must actually be enabled.
#
# This is the same registered-but-not-deployed failure verify_hook_paths covers
# for hooks (example_conf#200), one layer down: a unit file present on disk and
# a timer that fires are different things, and an installed-but-disabled timer
# is indistinguishable from a working one unless something asks.
#
# Sets SYSTEMD_TIMERS_MISSING to the number of timers that are not enabled.
verify_systemd_timers() {
  local src_dir="$1"
  local systemctl_bin="${SYSTEMCTL_BIN:-systemctl}"
  SYSTEMD_TIMERS_MISSING=0

  [[ -d "$src_dir" ]] || return 0

  if ! command -v "$systemctl_bin" >/dev/null 2>&1; then
    warn "systemctl not available — cannot verify timers"
    return 0
  fi

  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    ok "timer state check skipped under dry-run"
    return 0
  fi

  local unit name checked=0
  for unit in "${src_dir}"/*.timer; do
    [[ -e "$unit" ]] || continue
    name="$(basename "$unit")"
    grep -q '^\[Install\]' "$unit" || continue
    checked=$((checked + 1))
    if owner_enables_timer "$unit"; then
      "$systemctl_bin" --user is-enabled "$name" >/dev/null 2>&1 \
        || ok "${name} is disabled until the owner enables it — not drift"
      continue
    fi
    if ! "$systemctl_bin" --user is-enabled "$name" >/dev/null 2>&1; then
      warn "${name} is not enabled — it will never fire, and whatever it drives is inert"
      SYSTEMD_TIMERS_MISSING=$((SYSTEMD_TIMERS_MISSING + 1))
    fi
  done

  if [[ $SYSTEMD_TIMERS_MISSING -eq 0 ]]; then
    ok "all ${checked} installable timer(s) enabled"
  fi
}

# register_mcp_server NAME JSON
# Adds mcpServers.NAME to ~/.claude.json (CLAUDE_JSON overrides) only when it is
# absent. Claude Code never reads mcpServers from settings.json
# (example_conf#333), so user-scope registration has to live in this file.
# It never overwrites an existing entry: a hand-tuned registration wins, and
# because running Claude sessions also write ~/.claude.json, the file is only
# rewritten when there is something to add.
register_mcp_server() {
  local name="$1" entry="$2"
  local claude_json="${CLAUDE_JSON:-$HOME/.claude.json}"

  if [[ -f "$claude_json" ]]; then
    if ! jq -e . "$claude_json" >/dev/null 2>&1; then
      warn "$claude_json is not valid JSON — not touching it"
      return 1
    fi
    if jq -e --arg name "$name" '.mcpServers[$name]' "$claude_json" >/dev/null 2>&1; then
      ok "$name already registered in $claude_json"
      return 0
    fi
  fi

  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    echo "  [dry-run] register $name in $claude_json"
    return 0
  fi

  local tmp
  tmp="$(mktemp "${claude_json}.XXXXXX")"
  if [[ -f "$claude_json" ]]; then
    jq --arg name "$name" --argjson entry "$entry" \
      '.mcpServers = ((.mcpServers // {}) + {($name): $entry})' "$claude_json" > "$tmp"
  else
    jq -n --arg name "$name" --argjson entry "$entry" '{mcpServers: {($name): $entry}}' > "$tmp"
  fi
  mv "$tmp" "$claude_json"
  ok "$name registered in $claude_json"
}

# register_mcp_servers — the MCP servers and plugin every machine needs.
# Moved here from homelab's phase8-claude.sh / phase9-codex.sh
# (example_conf#338, homelab#102 decision 6). Those scripts still install the
# binaries (codex, uv); only the Claude wiring lives here.
register_mcp_servers() {
  local memory_entry intern_entry
  memory_entry="$(jq -n --arg launcher "$HOME/.argus/hooks/mcp-memory-launch.sh" \
    '{type: "stdio", command: "bash", args: [$launcher], env: {}}')"
  # Absolute paths: headless runs (systemd, claude -p) don't source the shell
  # profile that puts ~/.local/bin on PATH, so a bare name fails with ENOENT.
  local intern_bin="${HOME}/.local/bin/agent-intern"
  install_agent_intern
  if [[ -x "$intern_bin" ]]; then
    intern_entry="$(jq -n --arg bin "$intern_bin" '{type: "stdio", command: $bin, args: []}')"
    replace_uvx_agent_intern "$intern_entry" || return 1
  else
    # No uv to install with: fall back to resolving it at each start.
    local uvx_bin="${HOME}/.local/bin/uvx"
    [[ -x "$uvx_bin" ]] || uvx_bin="uvx"
    intern_entry="$(jq -n --arg uvx "$uvx_bin" '{type: "stdio", command: $uvx, args: ["agent-intern"]}')"
  fi

  register_mcp_server "claude-memory" "$memory_entry" || return 1
  register_mcp_server "agent-intern" "$intern_entry" || return 1

  if ! command -v claude >/dev/null 2>&1; then
    warn "claude CLI not on PATH — skipping codex-plugin-cc (re-run once Claude Code is installed)"
    return 0
  fi
  if claude plugin list 2>/dev/null | grep -q "codex@openai-codex"; then
    ok "codex-plugin-cc already installed"
    return 0
  fi
  run claude plugin marketplace add openai/codex-plugin-cc
  run claude plugin install codex@openai-codex
  ok "codex-plugin-cc installed"
}

# The agent-intern release the installer pins. `uvx agent-intern` resolved the package
# at every start, up to ~20 s cold, while T3 waits 90 s for MCP registration
# (example_conf#656). Bump this to upgrade, then re-run the installer.
AGENT_INTERN_VERSION="0.41.0"

# install_agent_intern — installs the pinned agent-intern as a uv tool, which puts its
# entry point at ~/.local/bin/agent-intern. A no-op when that version is already there.
install_agent_intern() {
  local uv_bin="${HOME}/.local/bin/uv"
  if [[ ! -x "$uv_bin" ]]; then
    warn "no uv at ${uv_bin} — agent-intern stays on uvx (install uv, then re-run)"
    return 0
  fi
  if [[ -x "${HOME}/.local/bin/agent-intern" ]] \
    && "$uv_bin" tool list 2>/dev/null | grep -qx "agent-intern v${AGENT_INTERN_VERSION}"; then
    ok "agent-intern ${AGENT_INTERN_VERSION} already installed"
    return 0
  fi
  run "$uv_bin" tool install "agent-intern==${AGENT_INTERN_VERSION}" \
    || { warn "uv tool install agent-intern==${AGENT_INTERN_VERSION} failed"; return 0; }
  [[ "${DRY_RUN:-0}" == "1" ]] || ok "agent-intern ${AGENT_INTERN_VERSION} installed"
}

# replace_uvx_agent_intern ENTRY — swaps an agent-intern registration this installer
# wrote in its old `uvx agent-intern` form for ENTRY. register_mcp_server never
# overwrites, so without this an existing machine would keep the slow form forever.
# Any other agent-intern entry is hand-tuned and left alone.
replace_uvx_agent_intern() {
  local entry="$1" claude_json="${CLAUDE_JSON:-$HOME/.claude.json}"
  [[ -f "$claude_json" ]] || return 0
  jq -e . "$claude_json" >/dev/null 2>&1 || return 0
  jq -e '.mcpServers."agent-intern" | (.command // "" | test("(^|/)uvx$")) and .args == ["agent-intern"]' \
    "$claude_json" >/dev/null 2>&1 || return 0
  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    echo "  [dry-run] move agent-intern off uvx in $claude_json"
    return 0
  fi
  local tmp
  tmp="$(mktemp "${claude_json}.XXXXXX")"
  jq --argjson entry "$entry" '.mcpServers."agent-intern" = $entry' "$claude_json" > "$tmp"
  mv "$tmp" "$claude_json"
  ok "agent-intern moved off uvx in $claude_json"
}

# register_notice_board_mcp — the notice board's agent tools (argus#477), an
# HTTP MCP server on the homelab's tailnet URL. Not in register_mcp_servers:
# only machines holding a device token (WSL2, Windows, homelab) can use it. The
# headersHelper runs in each session's cwd and sends the token and the repo;
# it runs outside an interactive shell, so it gets the stable fnm node.
#
# `register_notice_board_mcp windows` writes the Windows ~/.claude.json over
# /mnt/c from WSL2, as sync-settings.sh does; Windows reaches the helper through
# its ~/.claude/hooks link into this repo.
register_notice_board_mcp() {
  local target="${1:-wsl2}" home helper host
  host="$(private_value ARGUS_CONFIG_TAILNET_HOST_HOMELAB)" || {
    warn "ARGUS_CONFIG_TAILNET_HOST_HOMELAB is not set (Secrets Manager, or ~/.argus/private) — notice board not registered"
    return 0
  }
  if [[ "$target" == "windows" ]]; then
    local windows_user="${WINDOWS_USER:-example}"
    home="${NOTICE_BOARD_WINDOWS_HOME:-/mnt/c/Users/${windows_user}}"
    if [[ ! -d "$home" ]]; then
      warn "no Windows home at ${home} — notice board not registered for Windows"
      return 0
    fi
    helper="node \"C:/Users/${windows_user}/.claude/hooks/sample_board-mcp-headers.mjs\""
  else
    home="$HOME"
    local node_bin="${HOME}/.local/share/fnm/aliases/default/bin/node"
    [[ -x "$node_bin" ]] || node_bin="node"
    helper="${node_bin} ${HOME}/.argus/hooks/sample_board-mcp-headers.mjs"
  fi

  local entry
  entry="$(jq -n --arg helper "$helper" --arg host "$host" \
    '{type: "http", url: ("https://" + $host + "/mcp"), headersHelper: $helper}')"
  CLAUDE_JSON="${home}/.claude.json" register_mcp_server "sample_board" "$entry" || return 1
  if [[ ! -s "${home}/.argus/sample_board/token" ]]; then
    warn "no sample_board device token in ${home} yet — run: bash scripts/sample_board-client-token.sh"
  fi
}

# set_agent_history_retention — keeps the history of the agents that delete it on a timer
# (config#2738): Gemini CLI, 30 days by default, and Kiro CLI, whose default is undocumented.
# Claude Code's cleanupPeriodDays is in envs/*/settings.json; every agent is listed in
# docs/reference/agent-history-retention.md. Gemini's maxCount is removed: it drops chats of any age.
# Only an existing settings file is changed, and no other key in it.
#
# `set_agent_history_retention windows` writes the Windows files over /mnt/c from WSL2.
set_agent_history_retention() {
  local home="$HOME" failed=0
  [[ "${1:-}" == "windows" ]] && home="${AGENT_HISTORY_WINDOWS_HOME:-/mnt/c/Users/${WINDOWS_USER:-example}}"
  _set_history_retention "Gemini CLI" "${home}/.gemini/settings.json" \
    '.general.sessionRetention |= ((. // {}) + {enabled: true, maxAge: "36500d"} | del(.maxCount))' || failed=1
  _set_history_retention "Kiro CLI" "${home}/.kiro/settings/cli.json" \
    '."cleanup.periodDays" = 36500' || failed=1
  return "$failed"
}

# _set_history_retention LABEL FILE FILTER — applies the jq FILTER to FILE, if the file exists.
_set_history_retention() {
  local label="$1" config="$2" filter="$3"
  if [[ ! -f "$config" ]]; then
    ok "${label}: no ${config}, no history retention to set"
    return 0
  fi

  local current updated
  if ! current="$(jq . "$config")" || ! updated="$(jq "$filter" "$config")" || [[ -z "$updated" ]]; then
    warn "cannot read ${config} as JSON — ${label} history retention not set"
    return 1
  fi
  if [[ "$current" == "$updated" ]]; then
    ok "${label} history retention already set in ${config}"
    return 0
  fi
  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    echo "  [dry-run] set ${label} history retention to 36500 days in ${config}"
    return 0
  fi

  local tmp
  tmp="$(mktemp "${config}.XXXXXX")" || return 1
  if ! { printf '%s\n' "$updated" > "$tmp" && chmod --reference="$config" "$tmp" && mv "$tmp" "$config"; }; then
    rm -f "$tmp"
    warn "could not write ${config} — ${label} history retention not set"
    return 1
  fi
  ok "${label} history retention set to 36500 days in ${config}"
}

# register_taskview_mcp — TaskView's MCP server (homelab#85), a stdio server run by
# hooks/taskview-mcp-launch.sh, which reads its API token from Bitwarden Secrets Manager at
# start. Not in register_mcp_servers: only machines with ~/.bws_token can use it, and it
# needs Node 24 under the fnm alias `taskview`.
#
# `register_taskview_mcp windows` writes the Windows ~/.claude.json over /mnt/c from WSL2.
# Windows runs the same launcher inside WSL2 through wsl.exe, so it needs nothing installed.
register_taskview_mcp() {
  local target="${1:-wsl2}" home entry
  local launcher="${HOME}/.argus/hooks/taskview-mcp-launch.sh"
  if [[ "$target" == "windows" ]]; then
    local windows_user="${WINDOWS_USER:-example}"
    home="${TASKVIEW_WINDOWS_HOME:-/mnt/c/Users/${windows_user}}"
    if [[ ! -d "$home" ]]; then
      warn "no Windows home at ${home} — taskview not registered for Windows"
      return 0
    fi
    entry="$(jq -n --arg l "$launcher" '{type: "stdio", command: "wsl.exe", args: ["bash", $l]}')"
  else
    home="$HOME"
    entry="$(jq -n --arg l "$launcher" '{type: "stdio", command: "bash", args: [$l]}')"
  fi

  CLAUDE_JSON="${home}/.claude.json" register_mcp_server "taskview" "$entry" || return 1
  # Windows runs the WSL2 launcher, so it needs no install of its own.
  [[ "$target" == "windows" ]] || install_taskview_mcp
  if [[ ! -x "${HOME}/.local/share/fnm/aliases/taskview/bin/node" ]]; then
    warn "no Node 24 under the fnm alias 'taskview' — run: fnm install 24 && fnm alias 24 taskview"
  fi
  if [[ ! -f "${HOME}/.bws_token" ]]; then
    warn "no ~/.bws_token — the taskview launcher cannot read its token from Bitwarden"
  fi
}

# taskview_mcp_version — the taskview-mcp version the launcher runs. The launcher holds
# the pin, so the installer reads it from there rather than keeping a second copy.
taskview_mcp_version() {
  local launcher
  launcher="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/hooks/taskview-mcp-launch.sh"
  sed -n 's/^PACKAGE_VERSION="\(.*\)"$/\1/p' "$launcher"
}

# install_taskview_mcp — puts the pinned taskview-mcp in ~/.local/share/taskview-mcp/<version>
# with Node 24's npm, so the launcher starts it directly. It used to run `npx -y` at every
# start, which resolved the package each time and held MCP registration up (example_conf#656).
install_taskview_mcp() {
  local version node_dir dir
  version="$(taskview_mcp_version)"
  node_dir="${HOME}/.local/share/fnm/aliases/taskview/bin"
  dir="${HOME}/.local/share/taskview-mcp/${version}"
  if [[ -z "$version" ]]; then
    warn "no PACKAGE_VERSION in hooks/taskview-mcp-launch.sh — taskview-mcp not installed"
    return 1
  fi
  if [[ -e "${dir}/node_modules/.bin/taskview-mcp" ]]; then
    ok "taskview-mcp ${version} already installed in ${dir}"
    return 0
  fi
  if [[ ! -x "${node_dir}/npm" ]]; then
    warn "no Node 24 npm at ${node_dir} — taskview-mcp not installed (run: fnm install 24 && fnm alias 24 taskview)"
    return 0
  fi
  run env PATH="${node_dir}:/usr/local/bin:/usr/bin:/bin" "${node_dir}/npm" install --prefix "$dir" \
    --no-audit --no-fund --loglevel=error "taskview-mcp@${version}" || return 1
  [[ "${DRY_RUN:-0}" == "1" ]] || ok "taskview-mcp ${version} installed in ${dir}"
}

# register_loop_state_mcp — the loop-state MCP (argus apps/loop-state-mcp, example_conf#669),
# an HTTP server on the homelab's tailnet that takes the caller's role from its bearer
# token. One user-scope entry serves every session: its headersHelper sends the token of
# the orchestrator workspace the session runs in (envs/wsl2/charters.txt) and
# the `worker` token anywhere else. A local-scope entry per workspace is not used because
# Claude Code skips a local-scope headersHelper until that workspace's trust dialog has
# been accepted. The helper reads the tokens from ~/.argus/loop-state; none is written here.
#
# A second entry, loop-state-afk (example_conf#797), runs the same helper with --as-afk: the
# server takes the role from the token alone, and the merged orchestrator thread in Aquila's
# workspace needs the direction token (loop-state) and the afk token (loop-state-afk) at once.
# Outside an orchestrator workspace both entries send the worker token.
# The direction entry carries alwaysLoad: true, so its tools are in the prompt from the first
# turn with no ToolSearch step (config#2490). loop-state-afk keeps the deferred default.
#
# Nothing is registered until scripts/loop-state-client-token.sh has written the tokens,
# which happens after the server is deployed (example_conf#670): until then every session
# would only fail to connect.
register_loop_state_mcp() {
  local node_bin="${HOME}/.local/share/fnm/aliases/default/bin/node"
  [[ -x "$node_bin" ]] || node_bin="node"

  local host
  host="$(private_value ARGUS_CONFIG_TAILNET_HOST_HOMELAB)" || {
    warn "ARGUS_CONFIG_TAILNET_HOST_HOMELAB is not set (Secrets Manager, or ~/.argus/private) — loop-state MCP not registered"
    return 0
  }

  local role missing=()
  for role in afk direction worker; do
    [[ -s "${HOME}/.argus/loop-state/${role}.token" ]] || missing+=("$role")
  done
  if (( ${#missing[@]} > 0 )); then
    warn "loop-state MCP not registered: no ${missing[*]} token in ~/.argus/loop-state yet — after the deploy, run: bash scripts/loop-state-client-token.sh"
    return 0
  fi

  local url
  url="$(tailnet_url loop-state "$host")/mcp" || {
    warn "loop-state is not a tailnet service of links.json — loop-state MCP not registered"
    return 0
  }

  local helper="${node_bin} ${HOME}/.argus/hooks/loop-state-mcp-headers.mjs" suffix name entry
  for suffix in "" " --as-afk"; do
    name="loop-state${suffix:+-afk}"
    entry="$(jq -n --arg helper "${helper}${suffix}" --arg url "$url" \
      '{type: "http", url: $url, headersHelper: $helper}')"
    if [[ -z "$suffix" ]]; then
      entry="$(jq '. + {alwaysLoad: true}' <<< "$entry")"
    fi
    register_mcp_server "$name" "$entry" || return 1
  done
}

# register_codex_loop_state_mcp — the same two loop-state entries for Codex (example_conf#2079).
# Codex reads MCP servers from ${CODEX_HOME}/config.toml, not ~/.claude.json, so a Codex slot
# worker had no slot_await_ci or slot_report. Codex's http_headers_helper runs the same helper;
# with no CLAUDE_PID the helper falls back to the session's own cwd, which is the workspace.
# Appended once as a marked block: an existing [mcp_servers.loop-state] table is left alone.
# Nothing is written until the tokens exist, as for the Claude entries.
register_codex_loop_state_mcp() {
  local config="${CODEX_CONFIG:-${CODEX_HOME:-$HOME/.codex}/config.toml}"
  local node_bin="${HOME}/.local/share/fnm/aliases/default/bin/node"
  [[ -x "$node_bin" ]] || node_bin="node"

  local host
  host="$(private_value ARGUS_CONFIG_TAILNET_HOST_HOMELAB)" || {
    warn "ARGUS_CONFIG_TAILNET_HOST_HOMELAB is not set — loop-state MCP not registered for Codex"
    return 0
  }

  local role missing=()
  for role in afk direction worker; do
    [[ -s "${HOME}/.argus/loop-state/${role}.token" ]] || missing+=("$role")
  done
  if (( ${#missing[@]} > 0 )); then
    warn "loop-state MCP not registered for Codex: no ${missing[*]} token in ~/.argus/loop-state yet — run: bash scripts/loop-state-client-token.sh"
    return 0
  fi

  local url
  url="$(tailnet_url loop-state "$host")/mcp" || {
    warn "loop-state is not a tailnet service of links.json — loop-state MCP not registered for Codex"
    return 0
  }

  if [[ -f "$config" ]] && grep -qxF '[mcp_servers.loop-state]' "$config"; then
    ok "loop-state already registered in $config"
    return 0
  fi

  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    echo "  [dry-run] register loop-state and loop-state-afk in $config"
    return 0
  fi

  local helper helper_toml afk_helper_toml
  helper="${node_bin} ${HOME}/.argus/hooks/loop-state-mcp-headers.mjs"
  helper_toml="$(jq -nR --arg value "$helper" '$value')"
  afk_helper_toml="$(jq -nR --arg value "${helper} --as-afk" '$value')"

  mkdir -p "$(dirname "$config")"
  {
    printf '\n# BEGIN loop-state (example_conf#2079)\n'
    printf '[mcp_servers.loop-state]\nurl = "%s"\nhttp_headers_helper = %s\n\n' "$url" "$helper_toml"
    printf '[mcp_servers.loop-state-afk]\nurl = "%s"\nhttp_headers_helper = %s\n' "$url" "$afk_helper_toml"
    printf '# END loop-state\n'
  } >> "$config"
  ok "loop-state and loop-state-afk registered in $config"
}

# _loop_state_bridge_prereqs LABEL — resolves LOOP_STATE_NODE_BIN and LOOP_STATE_URL after
# checking that ARGUS_CONFIG_TAILNET_HOST_HOMELAB and all three role tokens exist (config#2139).
# Returns 1 (with a warning) when prerequisites are not yet on this host.
_loop_state_bridge_prereqs() {
  local label="$1"
  LOOP_STATE_NODE_BIN="${HOME}/.local/share/fnm/aliases/default/bin/node"
  [[ -x "$LOOP_STATE_NODE_BIN" ]] || LOOP_STATE_NODE_BIN="node"

  local host
  host="$(private_value ARGUS_CONFIG_TAILNET_HOST_HOMELAB)" || {
    warn "ARGUS_CONFIG_TAILNET_HOST_HOMELAB is not set — loop-state-afk MCP not registered for ${label}"
    return 1
  }

  local role missing=()
  for role in afk direction worker; do
    [[ -s "${HOME}/.argus/loop-state/${role}.token" ]] || missing+=("$role")
  done
  if (( ${#missing[@]} > 0 )); then
    warn "loop-state-afk MCP not registered for ${label}: no ${missing[*]} token in ~/.argus/loop-state yet — run: bash scripts/loop-state-client-token.sh"
    return 1
  fi

  LOOP_STATE_URL="$(tailnet_url loop-state "$host")/mcp" || {
    warn "loop-state is not a tailnet service of links.json — loop-state-afk MCP not registered for ${label}"
    return 1
  }
  return 0
}

# register_antigravity_loop_state_mcp — worker-role loop-state-afk globally for Antigravity
# slot workers (~/.gemini/config/mcp_config.json and T3 Antigravity profiles, config#2139).
# Registers ONLY loop-state-afk (--as-afk, worker token outside opsmgr, never direction token)
# and links each T3 Antigravity profile's mcp_config.json to the global file when absent or empty.
register_antigravity_loop_state_mcp() {
  _loop_state_bridge_prereqs "Antigravity" || return 0
  local global_cfg="${ANTIGRAVITY_MCP_CONFIG:-${HOME}/.gemini/config/mcp_config.json}"
  local bridge="${HOME}/.argus/hooks/mcp-http-stdio-bridge.mjs"
  local helper="${HOME}/.argus/hooks/loop-state-mcp-headers.mjs"
  local entry
  entry="$(jq -n --arg node "$LOOP_STATE_NODE_BIN" --arg bridge "$bridge" \
    --arg url "$LOOP_STATE_URL" --arg helper "$helper" \
    '{command: $node, args: [$bridge, "--url", $url, "--", $node, $helper, "--as-afk"]}')"
  register_antigravity_mcp_server "loop-state-afk" "$entry" "$global_cfg" || return 1

  local profiles_root="${T3_ANTIGRAVITY_PROFILES_DIR:-${HOME}/.t3/userdata/providers/antigravity}"
  if [[ -d "$profiles_root" ]]; then
    local profile_cfg target
    for profile_cfg in "${profiles_root}"/*/config; do
      [[ -d "$profile_cfg" ]] || continue
      target="${profile_cfg}/mcp_config.json"
      if [[ -f "$target" && ! -L "$target" && ! -s "$target" ]]; then
        run rm -f "$target"
      fi
      symlink_idempotent "$global_cfg" "$target"
    done
  fi
}

# link_opencode_env_dump_guard <repo_root> — global OpenCode loads every directory under its
# config dir's plugins/ (config#2695). The claude-api and token-pass wrappers isolate that config dir,
# so they name the same plugin in OPENCODE_CONFIG_CONTENT instead.
link_opencode_env_dump_guard() {
  local plugins="${XDG_CONFIG_HOME:-${HOME}/.config}/opencode/plugins"
  run mkdir -p "$plugins"
  symlink_idempotent "$1/envs/wsl2/opencode-plugins/env-dump-guard" "${plugins}/env-dump-guard"
}

# register_opencode_loop_state_mcp — worker-role loop-state-afk for global OpenCode
# (~/.config/opencode/opencode.jsonc or opencode.json, preserving comments and policies, config#2139).
register_opencode_loop_state_mcp() {
  _loop_state_bridge_prereqs "OpenCode" || return 0
  local cfg="${OPENCODE_CONFIG_FILE:-}"
  if [[ -z "$cfg" ]]; then
    local xdg_cfg="${XDG_CONFIG_HOME:-${HOME}/.config}/opencode"
    if [[ -f "${xdg_cfg}/opencode.json" ]]; then
      cfg="${xdg_cfg}/opencode.json"
    else
      cfg="${xdg_cfg}/opencode.jsonc"
    fi
  fi
  local helper_py
  helper_py="$(dirname "${BASH_SOURCE[0]}")/opencode-mcp-register.py"
  local bridge="${HOME}/.argus/hooks/mcp-http-stdio-bridge.mjs"
  local helper="${HOME}/.argus/hooks/loop-state-mcp-headers.mjs"
  local args=(--no-codemode)
  [[ "${DRY_RUN:-0}" == "1" ]] && args+=(--dry-run)
  local msg
  if ! msg="$(python3 -I "$helper_py" "${args[@]}" "$cfg" loop-state-afk \
    --command "$LOOP_STATE_NODE_BIN" "$bridge" --url "$LOOP_STATE_URL" -- "$LOOP_STATE_NODE_BIN" "$helper" --as-afk)"; then
    warn "failed to register loop-state-afk in $cfg"
    return 1
  fi
  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    printf '%s\n' "$msg"
  else
    ok "$msg"
  fi
}

# register_opencode_claude_api_loop_state_mcp — worker-role loop-state-afk fragment for the
# isolated opencode-claude-api provider instance (~/.config/opencode-claude-api/opencode/loop-state-mcp.json,
# merged into OPENCODE_CONFIG_CONTENT by envs/wsl2/bin/opencode-claude-api, config#2139).
# Keeps envs/wsl2/opencode-claude-api/opencode.jsonc free of private tailnet hostnames.
register_opencode_claude_api_loop_state_mcp() {
  _loop_state_bridge_prereqs "OpenCode (claude-api)" || return 0
  local cfg_home="${OPENCODE_CLAUDE_API_CONFIG_HOME:-${HOME}/.config/opencode-claude-api}"
  local mcp_file="${OPENCODE_CLAUDE_API_MCP_FILE:-${cfg_home}/opencode/loop-state-mcp.json}"
  local t3_settings="${HOME}/.t3/userdata/settings.json"
  local claude_api_enabled=0
  if [[ -f "$t3_settings" ]] && jq -e '.providerInstances["claude-api"].enabled == true' "$t3_settings" >/dev/null 2>&1; then
    claude_api_enabled=1
  fi
  if [[ -z "${OPENCODE_CLAUDE_API_MCP_FILE:-}" && ! -d "${cfg_home}/opencode" && "$claude_api_enabled" -eq 0 ]]; then
    ok "no opencode-claude-api config directory — isolated OpenCode loop-state-afk skipped"
    return 0
  fi

  local bridge="${HOME}/.argus/hooks/mcp-http-stdio-bridge.mjs"
  local helper="${HOME}/.argus/hooks/loop-state-mcp-headers.mjs"
  local desired
  desired="$(jq -n --arg node "$LOOP_STATE_NODE_BIN" --arg bridge "$bridge" \
    --arg url "$LOOP_STATE_URL" --arg helper "$helper" \
    '{mcp: {servers: {"loop-state-afk": {type: "local", codemode: false, command: [$node, $bridge, "--url", $url, "--", $node, $helper, "--as-afk"]}}}}')"

  if [[ -f "$mcp_file" ]] && jq -e --argjson want "$desired" '. == $want' "$mcp_file" >/dev/null 2>&1; then
    ok "loop-state-afk already registered in $mcp_file"
    return 0
  fi

  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    echo "  [dry-run] register loop-state-afk in $mcp_file"
    return 0
  fi

  ( umask 077; mkdir -p "$(dirname "$mcp_file")" )
  local tmp
  tmp="$(mktemp "${mcp_file}.XXXXXX")"
  printf '%s\n' "$desired" > "$tmp"
  chmod 600 "$tmp"
  mv "$tmp" "$mcp_file"
  ok "loop-state-afk registered in $mcp_file"
}

# register_kiro_loop_state_mcp — worker-role loop-state-afk for Kiro (~/.kiro/settings/mcp.json, config#2139).
register_kiro_loop_state_mcp() {
  _loop_state_bridge_prereqs "Kiro" || return 0
  local cfg="${KIRO_MCP_CONFIG:-${HOME}/.kiro/settings/mcp.json}"
  local bridge="${HOME}/.argus/hooks/mcp-http-stdio-bridge.mjs"
  local helper="${HOME}/.argus/hooks/loop-state-mcp-headers.mjs"
  local entry
  entry="$(jq -n --arg node "$LOOP_STATE_NODE_BIN" --arg bridge "$bridge" \
    --arg url "$LOOP_STATE_URL" --arg helper "$helper" \
    '{command: $node, args: [$bridge, "--url", $url, "--", $node, $helper, "--as-afk"], env: {}}')"
  register_antigravity_mcp_server "loop-state-afk" "$entry" "$cfg"
}

# register_cursor_loop_state_mcp — worker-role loop-state-afk for Cursor (~/.cursor/mcp.json, config#2139).
register_cursor_loop_state_mcp() {
  _loop_state_bridge_prereqs "Cursor" || return 0
  local cfg="${CURSOR_MCP_CONFIG:-${HOME}/.cursor/mcp.json}"
  local bridge="${HOME}/.argus/hooks/mcp-http-stdio-bridge.mjs"
  local helper="${HOME}/.argus/hooks/loop-state-mcp-headers.mjs"
  local entry
  entry="$(jq -n --arg node "$LOOP_STATE_NODE_BIN" --arg bridge "$bridge" \
    --arg url "$LOOP_STATE_URL" --arg helper "$helper" \
    '{command: $node, args: [$bridge, "--url", $url, "--", $node, $helper, "--as-afk"]}')"
  register_antigravity_mcp_server "loop-state-afk" "$entry" "$cfg"
}

# verify_provider_loop_state_mcp REPO_ROOT — verifies every enabled T3 provider instance on
# this host has loop-state-afk registered with no token on disk (config#2139).
# Sets PROVIDER_MCP_MISSING to 0 (clean) or 1 (problem).
verify_provider_loop_state_mcp() {
  local repo_root="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
  # Consumed by install-wsl2.sh / install-homelab.sh, not within this file.
  # shellcheck disable=SC2034
  PROVIDER_MCP_MISSING=0
  local checker="${repo_root}/scripts/check-provider-mcp.py"
  if [[ ! -f "$checker" ]]; then
    warn "check-provider-mcp.py not found at ${checker}"
    # shellcheck disable=SC2034
    PROVIDER_MCP_MISSING=1
    return 0
  fi
  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    ok "provider loop-state-afk MCP check skipped in dry-run"
    return 0
  fi
  local out
  if out="$(python3 -I "$checker" --live 2>&1)"; then
    ok "$out"
  else
    warn "enabled T3 provider(s) missing loop-state-afk MCP registration:"
    while IFS= read -r line; do
      [[ -n "$line" ]] && warn "  $line"
    done <<< "$out"
    # shellcheck disable=SC2034
    PROVIDER_MCP_MISSING=1
  fi
}

# retire_stdio_email_mcp CLAUDE_JSON — drops the old stdio `email` registration, the one
# that ran hooks/email-mcp-launch.sh. register_mcp_server never overwrites, so without this
# an existing machine would keep the stdio server under the name the remote one now takes.
# Any other `email` entry is hand-tuned and left alone.
retire_stdio_email_mcp() {
  local claude_json="$1"
  [[ -f "$claude_json" ]] || return 0
  jq -e . "$claude_json" >/dev/null 2>&1 || return 0
  jq -e '.mcpServers.email | (.args // []) | any(test("email-mcp-launch\\.sh"))' \
    "$claude_json" >/dev/null 2>&1 || return 0
  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    echo "  [dry-run] remove the stdio email registration from $claude_json"
    return 0
  fi
  local tmp
  tmp="$(mktemp "${claude_json}.XXXXXX")"
  jq 'del(.mcpServers.email)' "$claude_json" > "$tmp"
  mv "$tmp" "$claude_json"
  ok "stdio email registration removed from $claude_json"
}

# register_email_mcp — the remote Argus Email MCP server, the /mcp route of the mail app
# (deanjstone/email), in place of the retired stdio email-mcp (argus#711, map argus#518).
# Two entries on the one URL, told apart by how they authenticate:
#   email          no headers: Claude Code runs the OAuth flow (/mcp -> authenticate), for
#                  interactive sessions. argus#526 is the owner's sign-in, once per env.
#   email-service  headersHelper hooks/email-mcp-headers.sh sends an aest_ service token
#                  read from Bitwarden Secrets Manager at launch, for headless sessions
#                  (T3 workers, claude -p). No secret is written to ~/.claude.json.
# The names are what argus#548's permission rules match: mcp__email__* and
# mcp__email-service__*.
#
# `register_email_mcp windows` writes the Windows ~/.claude.json over /mnt/c from WSL2.
# Windows runs the helper inside WSL2 through wsl.exe, so it needs nothing installed.
register_email_mcp() {
  local target="${1:-wsl2}" home helper_command
  local helper="${HOME}/.argus/hooks/email-mcp-headers.sh"
  if [[ "$target" == "windows" ]]; then
    local windows_user="${WINDOWS_USER:-example}"
    home="${EMAIL_MCP_WINDOWS_HOME:-/mnt/c/Users/${windows_user}}"
    if [[ ! -d "$home" ]]; then
      warn "no Windows home at ${home} — email MCP not registered for Windows"
      return 0
    fi
    helper_command="wsl.exe bash ${helper}"
  else
    home="$HOME"
    helper_command="bash ${helper}"
  fi

  # The mail app serves its MCP endpoint at /mcp on its own host. links.json lists the email-mcp
  # entry under another host that does not answer yet, so the URL is the mail app root plus /mcp.
  local url claude_json="${home}/.claude.json" entry
  url="$(links_sh url mail)mcp" || return 1
  # A dry run keeps the stdio entry, so register_mcp_server would call `email` already
  # registered; say what a real run does instead.
  local stdio_present=0
  if [[ -f "$claude_json" ]] && jq -e '.mcpServers.email | (.args // []) | any(test("email-mcp-launch\\.sh"))' \
    "$claude_json" >/dev/null 2>&1; then
    stdio_present=1
  fi
  retire_stdio_email_mcp "$claude_json"
  entry="$(jq -n --arg url "$url" '{type: "http", url: $url}')"
  if [[ "${DRY_RUN:-0}" == "1" && "$stdio_present" == "1" ]]; then
    echo "  [dry-run] register email in $claude_json"
  else
    CLAUDE_JSON="$claude_json" register_mcp_server "email" "$entry" || return 1
  fi
  entry="$(jq -n --arg url "$url" --arg helper "$helper_command" \
    '{type: "http", url: $url, headersHelper: $helper}')"
  CLAUDE_JSON="$claude_json" register_mcp_server "email-service" "$entry" || return 1
  if [[ "$target" != "windows" && ! -f "${HOME}/.bws_token" ]]; then
    warn "no ~/.bws_token — the email-service helper cannot read its token from Bitwarden"
  fi
}

# register_x_mcp — the read-only X MCP server on WSL2 (example_conf#1845). It runs the
# launcher on homelab over ssh, and ssh carries no environment, so the earlier gate
# (ARGUS_X_MCP=1, the host flag file) never opened for a WSL2 session and the overnight
# review lost its X bookmarks. The command forwards ARGUS_X_MCP and the session's directory
# (Claude Code expands ${VAR:-} in MCP args before it spawns ssh); the launcher opts the
# orchestrator workspace in by that directory. Only an entry that is the plain ssh form
# of this launcher is rewritten, which leaves a hand-tuned `x` alone; run twice it is a
# no-op. No homelab-side registration is needed: there the launcher runs in the session's
# own directory.
X_MCP_FORWARD_COMMAND='ARGUS_X_MCP=${ARGUS_X_MCP:-} ARGUS_X_SESSION_DIR=${PWD:-} bash ~/.argus/hooks/example_app_8-launch.sh'
register_x_mcp() {
  local claude_json="${CLAUDE_JSON:-$HOME/.claude.json}" entry
  entry="$(jq -n --arg cmd "$X_MCP_FORWARD_COMMAND" \
    '{type: "stdio", command: "ssh", args: ["-T", "-o", "BatchMode=yes", "-o", "ServerAliveInterval=30", "homelab", $cmd], env: {}}')"

  if [[ -f "$claude_json" ]]; then
    if ! jq -e . "$claude_json" >/dev/null 2>&1; then
      warn "$claude_json is not valid JSON — not touching it"
      return 1
    fi
    if jq -e --argjson entry "$entry" '.mcpServers.x == $entry' "$claude_json" >/dev/null 2>&1; then
      ok "x already forwards its opt-in in $claude_json"
      return 0
    fi
    if jq -e '.mcpServers.x' "$claude_json" >/dev/null 2>&1; then
      if ! jq -e '.mcpServers.x | .command == "ssh" and ((.args // []) | any(test("example_app_8-launch\\.sh")))' \
        "$claude_json" >/dev/null 2>&1; then
        ok "x is hand-tuned in $claude_json — left alone"
        return 0
      fi
      if [[ "${DRY_RUN:-0}" == "1" ]]; then
        echo "  [dry-run] update x in $claude_json to forward ARGUS_X_MCP and the session directory"
        return 0
      fi
      local tmp
      tmp="$(mktemp "${claude_json}.XXXXXX")"
      jq --argjson entry "$entry" '.mcpServers.x = $entry' "$claude_json" > "$tmp"
      mv "$tmp" "$claude_json"
      ok "x updated in $claude_json to forward ARGUS_X_MCP and the session directory"
      return 0
    fi
  fi
  register_mcp_server "x" "$entry"
}

# register_antigravity_mcp_server NAME ENTRY [CONFIG_PATH]
# Adds mcpServers.NAME to Antigravity's mcp_config.json only when absent (config#2373).
# Treats a missing or whitespace-only file (such as a 0-byte initial mcp_config.json) as {}.
register_antigravity_mcp_server() {
  local name="$1" entry="$2"
  local cfg="${3:-${ANTIGRAVITY_MCP_CONFIG:-$HOME/.gemini/config/mcp_config.json}}"
  local has_content=0

  if [[ -f "$cfg" ]] && grep -q '[^[:space:]]' "$cfg"; then
    has_content=1
    if ! jq -e . "$cfg" >/dev/null 2>&1; then
      warn "$cfg is not valid JSON — not touching it"
      return 1
    fi
    if jq -e --arg name "$name" '(.mcpServers // {}) | has($name)' "$cfg" >/dev/null 2>&1; then
      ok "$name already registered in $cfg"
      return 0
    fi
  fi

  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    echo "  [dry-run] register $name in $cfg"
    return 0
  fi

  mkdir -p "$(dirname "$cfg")"
  local tmp
  tmp="$(mktemp "${cfg}.XXXXXX")"
  if [[ "$has_content" -eq 1 ]]; then
    if ! jq --arg name "$name" --argjson entry "$entry" \
      '.mcpServers = ((.mcpServers // {}) + {($name): $entry})' "$cfg" > "$tmp" 2>/dev/null || [[ ! -s "$tmp" ]]; then
      rm -f "$tmp"
      warn "failed to update $cfg for $name — left untouched"
      return 1
    fi
  else
    if ! jq -n --arg name "$name" --argjson entry "$entry" '{mcpServers: {($name): $entry}}' > "$tmp" 2>/dev/null || [[ ! -s "$tmp" ]]; then
      rm -f "$tmp"
      warn "failed to write $cfg for $name — left untouched"
      return 1
    fi
  fi
  mv "$tmp" "$cfg"
  ok "$name registered in $cfg"
}

# register_antigravity_mcp_servers ENV_NAME
# Register equivalent MCP servers for Antigravity Aquila owner chat threads ONLY (config#2373):
# Writes exclusively to ~/aquila/.agents/mcp_config.json
# so non-Aquila Gemini sessions do not gain new MCP servers or powers.
# Registers: agent-intern, x (wsl2), sample_board, loop-state, loop-state-afk,
# claude-memory, email (OAuth HTTP), email-service (bridge), bitwarden, and headroom.
register_antigravity_mcp_servers() {
  local env_name="${1:?register_antigravity_mcp_servers needs an env name}"
  local node_bin="${HOME}/.local/share/fnm/aliases/default/bin/node"
  [[ -x "$node_bin" ]] || node_bin="node"
  local bridge="${HOME}/.argus/hooks/mcp-http-stdio-bridge.mjs"

  local workspaces=()
  [[ -d "${HOME}/aquila" ]] && workspaces+=("${HOME}/aquila")
  if (( ${#workspaces[@]} == 0 )); then
    ok "no Aquila workspace present — Antigravity Aquila MCP registration skipped"
    return 0
  fi

  install_agent_intern
  local intern_bin="${HOME}/.local/bin/agent-intern" intern_entry
  if [[ -x "$intern_bin" ]]; then
    intern_entry="$(jq -n --arg bin "$intern_bin" '{command: $bin, args: []}')"
  else
    local uvx_bin="${HOME}/.local/bin/uvx"
    [[ -x "$uvx_bin" ]] || uvx_bin="uvx"
    intern_entry="$(jq -n --arg uvx "$uvx_bin" '{command: $uvx, args: ["agent-intern"]}')"
  fi

  local x_entry=""
  if [[ "$env_name" == "wsl2" ]]; then
    x_entry="$(jq -n --arg l "${HOME}/.argus/hooks/example_app_8-ssh-launch.sh" '{command: "bash", args: [$l]}')"
  fi

  local host nb_entry="" ls_entry="" ls_afk_entry=""
  host="$(private_value ARGUS_CONFIG_TAILNET_HOST_HOMELAB)" || host=""
  if [[ -n "$host" ]]; then
    nb_entry="$(jq -n --arg node "$node_bin" --arg bridge "$bridge" \
      --arg url "https://${host}/mcp" --arg helper "${HOME}/.argus/hooks/sample_board-mcp-headers.mjs" \
      '{command: $node, args: [$bridge, "--url", $url, "--", $node, $helper]}')"

    local role missing=()
    for role in afk direction worker; do
      [[ -s "${HOME}/.argus/loop-state/${role}.token" ]] || missing+=("$role")
    done
    if (( ${#missing[@]} > 0 )); then
      warn "Antigravity loop-state MCP not registered: missing ${missing[*]} token in ~/.argus/loop-state"
    else
      local loop_url
      if loop_url="$(tailnet_url loop-state "$host")/mcp"; then
        local loop_helper="${HOME}/.argus/hooks/loop-state-mcp-headers.mjs"
        ls_entry="$(jq -n --arg node "$node_bin" --arg bridge "$bridge" \
          --arg url "$loop_url" --arg helper "$loop_helper" \
          '{command: $node, args: [$bridge, "--url", $url, "--", $node, $helper]}')"
        ls_afk_entry="$(jq -n --arg node "$node_bin" --arg bridge "$bridge" \
          --arg url "$loop_url" --arg helper "$loop_helper" \
          '{command: $node, args: [$bridge, "--url", $url, "--", $node, $helper, "--as-afk"]}')"
      else
        warn "loop-state is not a tailnet service of links.json — Antigravity loop-state MCP not registered"
      fi
    fi
  else
    warn "ARGUS_CONFIG_TAILNET_HOST_HOMELAB is not set — Antigravity sample_board and loop-state MCP not registered"
  fi

  local mail_url=""
  if mail_url="$(links_sh url mail 2>/dev/null)"; then
    mail_url="${mail_url}mcp"
  fi

  local headroom_bin="${HOME}/.local/bin/headroom"
  [[ -x "$headroom_bin" ]] || headroom_bin="headroom"
  local bw_bin=""
  if [[ -x "${HOME}/.local/share/pnpm/bin/mcp-server-bitwarden" ]]; then
    bw_bin="${HOME}/.local/share/pnpm/bin/mcp-server-bitwarden"
  elif [[ -x "${HOME}/.local/bin/mcp-server-bitwarden" ]]; then
    bw_bin="${HOME}/.local/bin/mcp-server-bitwarden"
  elif command -v mcp-server-bitwarden >/dev/null 2>&1; then
    bw_bin="$(command -v mcp-server-bitwarden)"
  fi
  local mem_entry bw_entry="" headroom_entry email_entry="" email_svc_entry=""
  mem_entry="$(jq -n --arg l "${HOME}/.argus/hooks/mcp-memory-launch.sh" '{command: "bash", args: [$l]}')"
  if [[ -n "$bw_bin" ]]; then
    bw_entry="$(jq -n --arg l "${HOME}/.argus/hooks/bitwarden-mcp-launch.sh" '{command: "bash", args: [$l]}')"
  else
    warn "mcp-server-bitwarden not found — Antigravity bitwarden MCP skipped"
  fi
  headroom_entry="$(jq -n --arg bin "$headroom_bin" '{command: $bin, args: ["mcp", "serve"]}')"
  if [[ -n "$mail_url" ]]; then
    email_entry="$(jq -n --arg url "$mail_url" '{serverUrl: $url}')"
    email_svc_entry="$(jq -n --arg node "$node_bin" --arg bridge "$bridge" \
      --arg url "$mail_url" --arg helper "${HOME}/.argus/hooks/email-mcp-headers.sh" \
      '{command: $node, args: [$bridge, "--helper-timeout", "20", "--url", $url, "--", "bash", $helper]}')"
  fi

  local ws_cfg
  for ws in "${workspaces[@]}"; do
    ws_cfg="${ws}/.agents/mcp_config.json"
    register_antigravity_mcp_server "agent-intern" "$intern_entry" "$ws_cfg" || return 1
    if [[ -n "$x_entry" ]]; then
      register_antigravity_mcp_server "x" "$x_entry" "$ws_cfg" || return 1
    fi
    if [[ -n "$nb_entry" ]]; then
      register_antigravity_mcp_server "sample_board" "$nb_entry" "$ws_cfg" || return 1
    fi
    if [[ -n "$ls_entry" ]]; then
      register_antigravity_mcp_server "loop-state" "$ls_entry" "$ws_cfg" || return 1
      register_antigravity_mcp_server "loop-state-afk" "$ls_afk_entry" "$ws_cfg" || return 1
    fi
    register_antigravity_mcp_server "claude-memory" "$mem_entry" "$ws_cfg" || return 1
    if [[ -n "$bw_entry" ]]; then
      register_antigravity_mcp_server "bitwarden" "$bw_entry" "$ws_cfg" || return 1
    fi
    register_antigravity_mcp_server "headroom" "$headroom_entry" "$ws_cfg" || return 1
    if [[ -n "$email_entry" ]]; then
      register_antigravity_mcp_server "email" "$email_entry" "$ws_cfg" || return 1
      register_antigravity_mcp_server "email-service" "$email_svc_entry" "$ws_cfg" || return 1
    else
      warn "could not resolve mail URL from links.json — Antigravity email MCP not registered in ${ws_cfg}"
    fi
  done
}

# deploy_antigravity_hooks GLOBAL_SRC AQUILA_SRC
# Link Antigravity hooks.json globally (~/.gemini/config/hooks.json and each T3 Antigravity
# profile's config/hooks.json) and per-workspace for the Aquila owner chat workspace
# (~/aquila/.agents/hooks.json).
deploy_antigravity_hooks() {
  local global_src="$1" aquila_src="$2"
  local global_dst="${HOME}/.gemini/config/hooks.json"

  if [[ -f "$global_src" ]]; then
    run mkdir -p "$(dirname "$global_dst")"
    if [[ -f "$global_dst" && ! -L "$global_dst" ]]; then
      local trimmed
      trimmed="$(tr -d '[:space:]' < "$global_dst")"
      if [[ -z "$trimmed" || "$trimmed" == "[]" || "$trimmed" == "{}" ]]; then
        run rm -f "$global_dst"
        ok "removed empty placeholder ${global_dst} before linking"
      fi
    fi
    symlink_idempotent "$global_src" "$global_dst"

    local profiles_root="${T3_ANTIGRAVITY_PROFILES_DIR:-${HOME}/.t3/userdata/providers/antigravity}"
    if [[ -d "$profiles_root" ]]; then
      local profile_cfg
      for profile_cfg in "${profiles_root}"/*/config; do
        [[ -d "$profile_cfg" ]] || continue
        symlink_idempotent "$global_dst" "${profile_cfg}/hooks.json"
      done
    fi
  else
    warn "${global_src} not found — Antigravity global hooks skipped"
  fi

  if [[ -f "$aquila_src" ]]; then
    local ws="${HOME}/aquila"
    if [[ -d "$ws" ]]; then
      run mkdir -p "${ws}/.agents"
      symlink_idempotent "$aquila_src" "${ws}/.agents/hooks.json"
    fi
  else
    warn "${aquila_src} not found — Antigravity Aquila workspace hooks skipped"
  fi
}

# ensure_bashrc_loader — make ~/.bashrc source every ~/.bashrc.d/*.sh.
# The loader line is the only thing this repo writes into ~/.bashrc; the
# content lives in envs/<env>/bashrc.d/, linked to ~/.bashrc.d. Any existing
# line that already loops over ~/.bashrc.d/*.sh counts (WSL2's predates this
# helper), so it is added at most once. homelab#102 decision 7a.
ensure_bashrc_loader() {
  local bashrc="${HOME}/.bashrc"
  local loader='for f in ~/.bashrc.d/*.sh; do [ -f "$f" ] && source "$f"; done'

  # The ~ here is a literal to match in ~/.bashrc, not a path to expand.
  # shellcheck disable=SC2088
  if [[ -f "$bashrc" ]] && grep -qE '~/\.bashrc\.d/\*\.sh|\$HOME/\.bashrc\.d/\*\.sh' "$bashrc"; then
    ok "${bashrc} already sources ~/.bashrc.d"
    return 0
  fi
  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    echo "  [dry-run] append ~/.bashrc.d loader to ${bashrc}"
    return 0
  fi
  printf '\n# example_conf: source bashrc.d\n%s\n' "$loader" >> "$bashrc"
  ok "${bashrc} now sources ~/.bashrc.d"
}

# require_one_node_version REPO_ROOT — refuse when the host has more than one node install
# (scripts/check-one-node.sh, example_conf#1164). Read-only, so a dry run runs it too: a
# deploy that would fail should say so in the preview. A node upgrade is a replace step
# (docs/reference/one-node-version.md), never an add.
require_one_node_version() {
  local repo_root="$1" result
  step "One node per host"
  if result="$(bash "${repo_root}/scripts/check-one-node.sh" 2>&1)"; then
    ok "$result"
  else
    fail "$result"
  fi
}
