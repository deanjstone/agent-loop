#!/usr/bin/env bash
# Renders a slot worker's brief and prints the exact inputs of the three launch calls
# (example_conf#1559), so a launch is not a hand-written 2.8 KB prompt plus three
# hand-built payloads.
#
#   launch-slot.sh <owner/repo#N | ticket:<id>> --orchestrator <thread id> [--model sonnet|haiku|opus|antigravity[:<model id>]|opencode[:<model id>]|claude-api[:haiku|sonnet|opus]|vercel[:<model id>]]
#                  [--flow pr|trunk] [--host wsl2|homelab] [--environment-id <id>] [--scratch]
#                  [--project-id <id>] [--project-dir <path>] [--directives-file <path>] [--slots-file <path>]
#                  [--providers-file <path>] [--probe-file <path>] [--brief-only] [--route file|inline]
#
# --route   file (default for single-repo launches on WSL2 and homelab, config#2238, config#2787):
#           the brief is saved to ~/.argus/loop-wake/briefs/<repo>-<N>.md on the target host
#           (LAUNCH_SLOT_BRIEF_DIR moves the local dir; for a remote homelab launch from WSL2, the script
#           streams the brief over LAUNCH_SLOT_SSH [default ssh] to LAUNCH_SLOT_HOMELAB_SSH [default homelab]
#           in LAUNCH_SLOT_REMOTE_BRIEF_DIR [default ~/.argus/loop-wake/briefs]), and step 1 runs
#           `envs/homelab/scripts/t3-open-thread.sh --prompt-file <that file>` (locally or over `ssh homelab`;
#           LAUNCH_SLOT_REMOTE_OPENER moves the remote path), so the model never copies the brief. Refused
#           with --scratch. inline (--scratch default, or explicit --route inline): the t3_thread_launch JSON
#           carries the brief as `message`. LAUNCH_SLOT_ROUTE sets the default; LAUNCH_SLOT_LOCAL_HOST overrides
#           local host detection for tests.
#
# The brief is `scripts/render-brief.sh specialist-slot-worker` (the vendored agents output),
# a blank line, a "This slot's issue" section naming the exact `owner/repo#N` and its URL
# (the brief itself never says which issue the worker is on, example_conf#1599), a blank
# line, then scripts/launch-slot-addendum.md: the worker rules of this repo's charter
# that the generated brief lacks. There is no second template. The issue text is
# `# <title>`, a blank line and the body, fetched with `gh issue view`.
#
# Default output, on stdout: a line saying the issue is assigned, (1) the t3_thread_launch
# arguments as JSON (modelSelection {instanceId, model, options}, workspaceStrategy or scratch,
# clientRequestId, the brief as message), (2) the slot_start arguments. The one write is the
# assignment of deanjstone to the issue, made here with `gh api -X POST .../assignees` once
# every check has passed (example_conf#1747): the tick used to type that call itself, and a
# model-typed call raised an approval prompt that held the tick for 2.5 hours. It exits 1,
# printing nothing, when the assign fails. It writes no file and calls no T3 or loop-state
# tool. --brief-only prints just the brief, for a worker or a test, and assigns nothing.
#
#   --flow    pr (default, every repo: branch + PR with a rebase merge, example_conf#1763) or trunk, kept
#             only so an old caller still works: the addendum overrides the brief's trunk steps.
#   --model   sonnet, haiku, opus, antigravity[:<model id>] or opencode[:<model id>]: the charter's model rubric.
#             A non-Claude provider (antigravity, opencode, vercel) is refused, nothing assigned, for a repo listed
#             in scripts/non-claude-excluded-repos.txt and for a ticket target (decision 10, config#2118).
#             antigravity runs on the antigravity provider instance with Gemini-pool models only (default the first
#             ok Gemini model from the probe in the owner order neon, hydrogen, carbon, else gemini-4-neon, at effort low; Claude/GPT models and folders at
#             or below ~/aquila are refused; config#2784). With a live directive naming antigravity
#             (`worker_model_default`, `standing_orders` or `ordering`) and Antigravity available, a launch with
#             no --model picks it and explicit --model opencode, haiku or claude-api is refused unless Antigravity
#             is out, over its headroom line, probe-down, or barred for that launch/issue (when refused, the note
#             says why and the normal order applies). opencode runs on the opencode provider instance (config#2285).
#             Without an id, scripts/opencode-preflight.sh runs over the free models in
#             scripts/opencode-free-models.txt (LAUNCH_SLOT_OPENCODE_MODELS overrides the file) and the first that
#             answers is taken; when none does, the slot launches on antigravity when a live directive orders
#             antigravity fallback and it is available, else haiku, and the note says so. An OpenCode config
#             without loop-state-afk (config#2218) follows the same fallback. Default: the live
#             `worker_model_default` directive (example_conf#1835; `opencode`, `claude-api` and `antigravity` are
#             valid values), else antigravity while a live standing order or ordering entry orders it, else opencode
#             while a live "Slots prefer opencode" ordering entry stands (config#2285), else haiku (directives v134,
#             no end date; example_conf#1854).
#             sonnet is refused (exit 2, nothing assigned) unless the live directive names sonnet (example_conf#1873).
#             An owner-ordered exception passes --model explicitly.
#   --probe-file  a saved provider-probe.json (or tick-read provider_probe summary); LAUNCH_SLOT_PROBE_FILE is the
#             same. Defaults to ~/.argus/loop-wake/provider-probe.json when present.
#   --project-dir  the project workspace directory (LAUNCH_SLOT_PROJECT_DIR); enforces the owner-chat folder bar
#             (no Gemini worker at or below ~/aquila).
#   --model vercel[:<model id>]  the Vercel AI Gateway (Token Pass) on the opencode-token-pass instance (Refs #2563).
#             Never a default and never a fallback: only by name. The id is a Token Pass model (default
#             vercel/deepseek/deepseek-v4.1-flash, run at variant low; a bare id gets the vercel/ prefix). Refused, nothing assigned, unless
#             loop-state-afk is in ~/.config/opencode-token-pass/opencode/loop-state-mcp.json
#             (OPENCODE_TOKEN_PASS_MCP_FILE moves it).
#   --host    where the slot runs (default: homelab when this host's name says so, else wsl2).
#   --environment-id  the linked T3 environment the worker launches in (homelab's id from
#             t3_environment_links): the WSL2 holder fills a free homelab slot with it
#             (example_conf#1568). Needs --host homelab; the launch JSON then carries environmentId.
#   --directives-file  a saved `directives_read` result (or its entry) to read the `ordering` entries from,
#             instead of loop-state; the env value LAUNCH_SLOT_DIRECTIVES_FILE is the same. A launch reads
#             the live directives with `hooks/directives_effective.py` when neither is given, and exits 1
#             printing nothing when they cannot be read: a worker launched blind parks on a gate the owner
#             has lifted (example_hub/59 sat parked 2 days, example_conf#1791). --brief-only reads no directives
#             unless one of the two is given.
#   --scratch multi-repo work only: scratch: true in place of the worktree strategy, and no projectId.
#   --project-id  the T3 project of the repo on the target host (t3_project_list). Required unless
#             --scratch or --brief-only: a repo slot with none exits 2 and prints nothing, and is never
#             launched into scratch or the caller's project (example_conf#1583).
#
# Exit 2 is a usage error, 1 a failed fetch or render (nothing is printed on stdout).
# Env: GH_BIN (default gh).
set -euo pipefail
# The loop's own gh calls use its second token when there is one (example_conf#1698).
# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/../hooks/gh-loop-env.sh"

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=/dev/null
source "$root/scripts/config-root.sh"
GH_BIN="${GH_BIN:-gh}"

usage() {
  sed -n 's/^#   launch-slot.sh/usage: launch-slot.sh/p; s/^#                  \[/                  [/p' "${BASH_SOURCE[0]}" >&2
  exit 2
}

bad_usage() {
  echo "launch-slot: $*" >&2
  usage
}

[ $# -ge 1 ] || usage
target="$1"
shift
ticket_target=0
repo=""
number=""
if [[ "$target" =~ ^ticket:[a-z0-9][a-z0-9-]*$ ]]; then
  ticket_target=1
elif [[ "$target" =~ ^([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)#([0-9]+)$ ]]; then
  repo="${BASH_REMATCH[1]}"
  number="${BASH_REMATCH[2]}"
else
  bad_usage "target must be owner/repo#N or ticket:<id>, got '${target}'"
fi

orchestrator="" model="" flow="pr" host="" scratch=0 project_id="" environment_id="" brief_only=0
project_dir="${LAUNCH_SLOT_PROJECT_DIR:-}"
route="${LAUNCH_SLOT_ROUTE:-}"
directives_file="${LAUNCH_SLOT_DIRECTIVES_FILE:-}"
slots_file="${LAUNCH_SLOT_SLOTS_FILE:-}"
providers_file="${LAUNCH_SLOT_PROVIDERS_FILE:-}"
probe_file="${LAUNCH_SLOT_PROBE_FILE:-}"
while [ $# -gt 0 ]; do
  case "$1" in
    --scratch) scratch=1 ;;
    --brief-only) brief_only=1 ;;
    --orchestrator | --model | --flow | --host | --project-id | --project-dir | --environment-id | --directives-file | --slots-file | --providers-file | --probe-file | --route)
      [ $# -ge 2 ] || bad_usage "$1 needs a value"
      case "$1" in
        --orchestrator) orchestrator="$2" ;;
        --model) model="$2" ;;
        --flow) flow="$2" ;;
        --host) host="$2" ;;
        --project-id) project_id="$2" ;;
        --project-dir) project_dir="$2" ;;
        --environment-id) environment_id="$2" ;;
        --directives-file) directives_file="$2" ;;
        --slots-file) slots_file="$2" ;;
        --providers-file) providers_file="$2" ;;
        --probe-file) probe_file="$2" ;;
        --route) route="$2" ;;
      esac
      shift
      ;;
    *) bad_usage "unknown option '$1'" ;;
  esac
  shift
done

[ -n "$orchestrator" ] || bad_usage "--orchestrator <thread id> is required"
# config#2785: an edited running-slot list would let a tick bypass the bug limit. Only the test suite (bats) may supply one.
if [ -n "$slots_file" ] && [ -z "${BATS_VERSION:-}" ]; then
  echo "launch-slot: --slots-file and LAUNCH_SLOT_SLOTS_FILE are refused outside the test suite. To launch past the one-bug-slot rule, add the issue to an exemption in priority.issues in the directives. Nothing is launched or assigned." >&2
  exit 2
fi
antigravity_model=""
opencode_model=""
claude_api_tier=""
vercel_model=""
if [ -n "$model" ]; then
  case "$model" in
    sonnet | haiku | opus | antigravity | opencode) ;;
    antigravity:?*) antigravity_model="${model#antigravity:}"; model=antigravity ;;
    opencode:?*) opencode_model="${model#opencode:}"; model=opencode ;;
    claude-api) claude_api_tier=haiku ;;
    claude-api:haiku | claude-api:sonnet | claude-api:opus)
      claude_api_tier="${model#claude-api:}"; model=claude-api ;;
    vercel) ;;
    vercel:?*) vercel_model="${model#vercel:}"; model=vercel ;;
    *) bad_usage "--model must be sonnet, haiku, opus, antigravity[:<model id>], opencode[:<model id>], claude-api[:haiku|sonnet|opus] or vercel[:<model id>]" ;;
  esac
fi
if [ "$model" = antigravity ] && [ -n "$antigravity_model" ]; then
  if [[ ! "$antigravity_model" =~ ^[Gg][Ee][Mm][Ii][Nn][Ii]-[A-Za-z0-9._-]+$ ]]; then
    echo "launch-slot: --model antigravity:${antigravity_model} is not in the Gemini pool (Gemini pool only; do not use Antigravity Claude/GPT models). Nothing is launched or assigned." >&2
    exit 2
  fi
fi
if [ "$model" = vercel ]; then
  # Refs #2563: a Token Pass id is a Vercel AI Gateway model id, `vercel/<provider>/<model>`. Refuse a malformed one here.
  vercel_model="${vercel_model:-deepseek/deepseek-v4.1-flash}"
  if [[ ! "$vercel_model" =~ ^[A-Za-z0-9._/-]+$ ]]; then
    bad_usage "--model vercel: the model id '${vercel_model}' is not a gateway model id"
  fi
  vercel_model="${vercel_model#vercel/}"
fi
case "$flow" in pr | trunk) ;; *) bad_usage "--flow must be pr or trunk" ;; esac
local_host="${LAUNCH_SLOT_LOCAL_HOST:-}"
if [ -z "$local_host" ]; then
  case "$(hostname 2>/dev/null | tr '[:upper:]' '[:lower:]')" in *homelab*) local_host=homelab ;; *) local_host=wsl2 ;; esac
fi
case "$local_host" in wsl2 | homelab) ;; *) bad_usage "LAUNCH_SLOT_LOCAL_HOST must be wsl2 or homelab" ;; esac
if [ -z "$host" ]; then
  host="$local_host"
fi
case "$host" in wsl2 | homelab) ;; *) bad_usage "--host must be wsl2 or homelab" ;; esac
[ -z "$environment_id" ] || [ "$host" = homelab ] || bad_usage "--environment-id launches in the linked homelab environment, so it needs --host homelab"
if [ -z "$route" ]; then
  route=inline
  if [ "$scratch" -eq 0 ]; then route="file"; fi
fi
case "$route" in file | inline) ;; *) bad_usage "--route must be file or inline" ;; esac
if [ "$route" = file ] && [ "$scratch" -eq 1 ]; then
  bad_usage "--route file is for single-repo launches: it cannot be used with --scratch"
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

if [ "$ticket_target" -eq 1 ]; then
  python3 -I "$root/hooks/ticket_store.py" show "$target" >"$work/ticket.json" \
    || { echo "launch-slot: cannot read ${target} from the ticket store; nothing is launched" >&2; exit 1; }
  repo=$(python3 -I "$root/scripts/launch_slot.py" ticket-repo "$work/ticket.json") || exit 1
  budget_line=$(python3 -I "$root/scripts/launch_slot.py" ticket "$work/ticket.json" "$work/issue.txt" "$target") || exit 1
else
  "$GH_BIN" issue view "$number" -R "$repo" --json title,body,labels,url,author >"$work/issue.json" \
    || { echo "launch-slot: gh could not read ${repo}#${number}" >&2; exit 1; }
  budget_line=$(python3 -I "$root/scripts/launch_slot.py" issue "$work/issue.json" "$work/issue.txt" "$repo" "$number")
fi
budget_exempt="${budget_line#budget_exempt=}"

# The directives' `ordering` and live `standing_orders` entries that name this issue or one its text refers to (example_conf#1791, config#2524).
: >"$work/directives.md"
if [ -n "$directives_file" ] || [ "$brief_only" -eq 0 ]; then
  directives_args=()
  [ -z "$directives_file" ] || directives_args=(--file "$directives_file")
  python3 -I "$root/hooks/directives_effective.py" "${directives_args[@]}" >"$work/directives.json" \
    || { echo "launch-slot: could not read the directives, so the brief cannot name the owner's standing orders; nothing is launched" >&2; exit 1; }
  python3 -I "$root/scripts/launch_slot.py" directives "$work/directives.json" "$work/issue.txt" "$work/directives.md" "$repo" "${number:-$target}" \
    || { echo "launch-slot: could not match the directives to the issue; nothing is launched" >&2; exit 1; }
fi

printf '%s' "$flow" >"$work/flow.txt"
printf '%s' "$orchestrator" >"$work/orchestrator.txt"
bash "$root/scripts/render-brief.sh" specialist-slot-worker \
  --issue-file "$work/issue.txt" \
  --input repo_flow="$work/flow.txt" \
  --input orchestrator_thread_id="$work/orchestrator.txt" >"$work/render.md"
{
  cat "$work/render.md"
  printf '\n'
  cat "$work/issue.txt.slot"
  printf '\n'
  if [ -s "$work/directives.md" ]; then
    cat "$work/directives.md"
    printf '\n'
  fi
  cat "$root/scripts/launch-slot-addendum.md"
} >"$work/brief.md"

if [ "$brief_only" -eq 1 ]; then
  cat "$work/brief.md"
  exit 0
fi

# example_conf#1835, config#2784: without --model, a live owner directive naming antigravity
# (worker_model_default, standing_orders or ordering) decides the launch in code when Antigravity's
# Gemini pool is available (probe ok, not out, under headroom line, not barred), and refuses explicit
# --model opencode, haiku or claude-api while it stands. Otherwise the normal order applies
# (live worker_model_default, else opencode on "Slots prefer opencode", else haiku).
# Read before the assign below, so a malformed directive or refusal launches and assigns nothing.
probe_explicit=0
effective_probe_file="$probe_file"
if [ -n "$effective_probe_file" ]; then
  probe_explicit=1
elif [ -r "$HOME/.argus/loop-wake/provider-probe.json" ]; then
  effective_probe_file="$HOME/.argus/loop-wake/provider-probe.json"
fi
ag_providers_file="$providers_file"
ag_providers_is_blockers=0
if [ -z "$ag_providers_file" ] && [ -r "$HOME/.argus/loop-wake/launch-blockers.json" ]; then
  ag_providers_file="$HOME/.argus/loop-wake/launch-blockers.json"
  ag_providers_is_blockers=1
fi
resolve_json=$(python3 -I "$root/scripts/launch_slot.py" resolve-antigravity \
  "directives_file=$work/directives.json" \
  "requested_model=$model" \
  "antigravity_model=$antigravity_model" \
  "repo=$repo" \
  "number=${number:-$target}" \
  "host=$host" \
  "project_dir=$project_dir" \
  "providers_file=$ag_providers_file" \
  "providers_is_blockers=$ag_providers_is_blockers" \
  "probe_file=$effective_probe_file" \
  "probe_explicit=$probe_explicit") || exit 1
resolve_action=$(python3 -I -c 'import json,sys; print(json.load(sys.stdin)["action"])' <<<"$resolve_json")
resolve_reason=$(python3 -I -c 'import json,sys; print(json.load(sys.stdin)["reason"])' <<<"$resolve_json")
resolve_note=$(python3 -I -c 'import json,sys; print(json.load(sys.stdin)["note"])' <<<"$resolve_json")
live_model=$(python3 -I -c 'import json,sys; print(json.load(sys.stdin)["live_default"])' <<<"$resolve_json")
ag_fallback=$(python3 -I -c 'import json,sys; print("true" if json.load(sys.stdin)["antigravity_fallback"] else "false")' <<<"$resolve_json")
ag_available=$(python3 -I -c 'import json,sys; print("true" if json.load(sys.stdin)["antigravity_available"] else "false")' <<<"$resolve_json")
ag_picked_model=$(python3 -I -c 'import json,sys; print(json.load(sys.stdin)["picked_antigravity_model"])' <<<"$resolve_json")
if [ "$resolve_action" = refuse ]; then
  echo "launch-slot: ${resolve_reason}. Nothing is launched or assigned." >&2
  exit 2
fi
model=$(python3 -I -c 'import json,sys; print(json.load(sys.stdin)["model"])' <<<"$resolve_json")
antigravity_model=$(python3 -I -c 'import json,sys; print(json.load(sys.stdin)["antigravity_model"])' <<<"$resolve_json")
if [ "$model" = claude-api ] && [ -z "$claude_api_tier" ]; then claude_api_tier=haiku; fi
# example_conf#1873: a Sonnet slot needs the owner's live worker_model_default naming sonnet (owner decision, 30 Nov 2026:
# slots run Haiku only). A --model sonnet from the tick, with no such directive, is refused before the assign.
if [ "$model" = sonnet ] && [ "$live_model" != sonnet ]; then
  echo "launch-slot: --model sonnet needs a live worker_model_default of sonnet; the live default is ${live_model} (owner: slots are haiku only). Nothing is launched or assigned. Use --model haiku, or the owner sets the directive." >&2
  exit 2
fi

model_note=""
append_note() {
  local extra="$1"
  [ -n "$extra" ] || return 0
  if [ -n "$model_note" ]; then
    model_note="${model_note}"$'\n'"${extra}"
  else
    model_note="$extra"
  fi
}
append_note "$resolve_note"

# config#2421: when provider status is supplied, route Claude workers to claude-api if Claude Max
# is out or low_remaining, and stop new starts once claude-api reaches its monthly credit cap.
if [ -n "$providers_file" ]; then
  route_json=$(python3 -I "$root/scripts/launch_slot.py" route-claude "$providers_file" "$model") || exit 1
  route_action=$(python3 -I -c 'import json,sys; print(json.load(sys.stdin)["route"])' <<<"$route_json")
  route_reason=$(python3 -I -c 'import json,sys; print(json.load(sys.stdin)["reason"])' <<<"$route_json")
  route_note=$(python3 -I -c 'import json,sys; print(json.load(sys.stdin)["note"])' <<<"$route_json")
  if [ "$route_action" = stop ]; then
    echo "launch-slot: ${route_reason}; nothing is launched or assigned." >&2
    exit 2
  elif [ "$route_action" = claude-api ]; then
    claude_api_tier="$model"
    model=claude-api
  fi
  append_note "$route_note"
fi

# config#1947: at most one running bug slot (owner decision, 4 Dec 2026).
# Refuses launching a second bug while a bug slot is already running, before assigning anything.
# The priority class is read only when a bug slot is found running, and once (hooks/backlog-labels.py priority,
# config#2461; LAUNCH_SLOT_PRIORITY replaces the reader for tests). It fails closed: nothing is launched or assigned.
priority_known=""
read_priority_class() {
  local reader_cmd=() answer
  if [ -n "${LAUNCH_SLOT_PRIORITY:-}" ]; then
    read -r -a reader_cmd <<<"$LAUNCH_SLOT_PRIORITY"
  else
    reader_cmd=(python3 "$root/hooks/backlog-labels.py")
  fi
  local env_cmd=(env)
  if [ -n "$directives_file" ]; then env_cmd+=("BACKLOG_DIRECTIVES=$directives_file"); fi
  answer=$("${env_cmd[@]}" "${reader_cmd[@]}" priority "$target") \
    || { echo "launch-slot: could not read the priority class for ${target}; nothing is launched or assigned" >&2; return 1; }
  priority_known=$(python3 -I -c 'import json,sys; print("true" if json.load(sys.stdin)["priority"][sys.argv[1]] is True else "false")' "$target" <<<"$answer") \
    || { echo "launch-slot: the priority read for ${target} was not understood; nothing is launched or assigned" >&2; return 1; }
}
if [ "$(cat "$work/issue.txt.is_bug")" = 1 ]; then
  if [ -n "$slots_file" ]; then
    cp "$slots_file" "$work/slots.json" \
      || { echo "launch-slot: could not read running slots from ${slots_file}; nothing is launched or assigned" >&2; exit 1; }
  else
    python3 -I "$root/hooks/directives_effective.py" --slots running >"$work/slots.json" \
      || { echo "launch-slot: could not read running slots from loop-state; nothing is launched or assigned" >&2; exit 1; }
  fi
  if [ "$ticket_target" -eq 1 ]; then
    python3 -I "$root/scripts/launch_slot.py" running-slots "$work/slots.json" "$target" >"$work/running-slots.txt" \
      || exit 1
  else
    python3 -I "$root/scripts/launch_slot.py" running-slots "$work/slots.json" "$repo" "$number" >"$work/running-slots.txt" \
      || exit 1
  fi
  while read -r running_repo running_num; do
    [ -n "$running_repo" ] || continue
    if [ "$running_num" = ticket ]; then
      python3 -I "$root/hooks/ticket_store.py" show "$running_repo" >"$work/running-issue.json" \
        || { echo "launch-slot: cannot read running slot ${running_repo} from the ticket store; nothing is launched or assigned" >&2; exit 1; }
      running_key="$running_repo"
    else
      "$GH_BIN" issue view "$running_num" -R "$running_repo" --json title,labels >"$work/running-issue.json" \
        || { echo "launch-slot: gh could not read running slot ${running_repo}#${running_num}; nothing is launched or assigned" >&2; exit 1; }
      running_key="${running_repo}#${running_num}"
    fi
    is_bug_rc=0
    python3 -I "$root/scripts/launch_slot.py" is-bug "$work/running-issue.json" || is_bug_rc=$?
    if [ "$is_bug_rc" -eq 0 ]; then
      # config#2476: a priority bug (the directives `priority` class) launches beside a running bug slot.
      if [ -z "$priority_known" ]; then
        read_priority_class || exit 1
      fi
      if [ "$priority_known" = true ]; then
        break
      fi
      echo "launch-slot: ${target} is a bug, and a bug slot is already running (${running_key}). Only one bug slot may run at a time; pick a non-bug issue (type:security ahead of dev work, in a different repo). Nothing is launched or assigned." >&2
      exit 2
    elif [ "$is_bug_rc" -ne 1 ]; then
      exit 1
    fi
  done <"$work/running-slots.txt"
fi

# A single-repo slot needs its repo's T3 project: without projectId the launch inherits the
# caller's project or lands in scratch (example_conf#1583). Refuse instead, so the tick reports it.
if [ "$scratch" -eq 0 ] && [ -z "$project_id" ]; then
  echo "launch-slot: no --project-id for ${repo} on host ${host}. A repo slot has no scratch fallback: find its project with t3_project_list (environmentId for homelab) and pass --project-id; if none exists, launch nothing and report the missing project (owner creates it). --scratch is for multi-repo work only." >&2
  exit 2
fi

# config#2285: an opencode slot with no model id takes the first free model that passes preflight. None passing
# means haiku, said in the note; the model is recorded in slot_start either way. Runs after every refusal above,
# so a refused launch never spends an opencode call, and before the assign, so a failed preflight assigns nothing.
# config#2218: a worker on OpenCode reports and awaits CI only through the loop-state-afk MCP, which the global
# OpenCode config carries once lib.sh registers it. A host without that entry launches the slot on haiku instead,
# so no slot holds a place while it cannot report. Runs before the preflight, so a refused route spends no call.
if [ "$model" = opencode ]; then
  opencode_cfg="${OPENCODE_CONFIG_FILE:-}"
  if [ -z "$opencode_cfg" ]; then
    opencode_cfg="${XDG_CONFIG_HOME:-$HOME/.config}/opencode/opencode.jsonc"
    [ -f "${XDG_CONFIG_HOME:-$HOME/.config}/opencode/opencode.json" ] && opencode_cfg="${XDG_CONFIG_HOME:-$HOME/.config}/opencode/opencode.json"
  fi
  if ! python3 -I "$root/scripts/opencode-mcp-register.py" --check "$opencode_cfg" loop-state-afk >/dev/null 2>&1; then
    opencode_model=""
    if [ "$ag_fallback" = true ] && [ "$ag_available" = true ]; then
      model=antigravity
      antigravity_model="$ag_picked_model"
      append_note "opencode: loop-state-afk is not registered for OpenCode in ${opencode_cfg}, so this slot launches on antigravity (${antigravity_model})."
    else
      model=haiku
      append_note "opencode: loop-state-afk is not registered for OpenCode in ${opencode_cfg}, so this slot launches on haiku (config#2218)."
    fi
  fi
fi

# Refs #2563: the gateway route launches only where its own isolated config carries loop-state-afk, and never falls
# back to another model: a Token Pass slot that cannot report would hold a place. Refused before any call or assign.
# Refs #2568: the id must be a Token Pass subscription model (scripts/token-pass-models.txt, the list Vercel's docs
# give; LAUNCH_SLOT_TOKEN_PASS_MODELS overrides it for tests), and the launch is refused while the gateway's reading
# blocks it (--providers-file): an exhausted allowance (USD 20 list price per 5 hours), a 429 mark or a paid period
# that has ended. Nothing assigned either way, and no fallback model.
if [ "$model" = vercel ]; then
  token_pass_models="${LAUNCH_SLOT_TOKEN_PASS_MODELS:-$root/scripts/token-pass-models.txt}"
  if ! sed -e 's/#.*$//' "$token_pass_models" 2>/dev/null | grep -qxF "$vercel_model"; then
    echo "launch-slot: --model vercel: '${vercel_model}' is not a Token Pass subscription model (${token_pass_models}). Pick a model from that list, or update it from Vercel's Token Pass docs first; nothing is launched or assigned." >&2
    exit 2
  fi
  token_pass_mcp="${OPENCODE_TOKEN_PASS_MCP_FILE:-${OPENCODE_TOKEN_PASS_CONFIG_HOME:-$HOME/.config/opencode-token-pass}/opencode/loop-state-mcp.json}"
  if ! python3 -I "$root/scripts/opencode-mcp-register.py" --check "$token_pass_mcp" loop-state-afk >/dev/null 2>&1; then
    echo "launch-slot: loop-state-afk is not registered in ${token_pass_mcp} (the opencode-token-pass instance), so a Token Pass slot could not report or await CI. Nothing is launched or assigned. Run scripts/owner-steps/2563.sh (dry run first)." >&2
    exit 1
  fi
  opencode_model="vercel/${vercel_model}"
  # Refs #2568: the gateway's reading gates the route the same way provider status gates Claude
  # (config#2421): an exhausted allowance (USD 20 list price per 5 hours), a 429 mark or a paid
  # period that has ended refuses the launch, nothing assigned, and there is no fallback model.
  if [ -n "$providers_file" ]; then
    route_json=$(python3 -I "$root/scripts/launch_slot.py" route-vercel "$providers_file") || exit 1
    route_action=$(python3 -I -c 'import json,sys; print(json.load(sys.stdin)["route"])' <<<"$route_json")
    route_reason=$(python3 -I -c 'import json,sys; print(json.load(sys.stdin)["reason"])' <<<"$route_json")
    route_note=$(python3 -I -c 'import json,sys; print(json.load(sys.stdin)["note"])' <<<"$route_json")
    if [ "$route_action" = stop ]; then
      echo "launch-slot: the Token Pass gateway is not routable: ${route_reason}; nothing is launched or assigned. Wait for the reading to clear (the 5-hour window or the 429 hold), or the owner lifts it." >&2
      exit 2
    fi
    append_note "$route_note"
  fi
fi

# Issue 2334: a free opencode model that retains prompt data may take only a PUBLIC repo's work. Any other repo
# (private, internal, or visibility unreadable) takes zero-retention models only, listed in
# scripts/opencode-zero-retention-models.txt. A missing or empty list restricts to nothing: the slot falls to haiku.
zero_retention_file="${LAUNCH_SLOT_ZERO_RETENTION_MODELS:-$root/scripts/opencode-zero-retention-models.txt}"
zero_retention_models=()
restrict_free_models=0
if [ "$model" = opencode ]; then
  repo_visibility=$("$GH_BIN" repo view "$repo" --json visibility -q .visibility 2>/dev/null) || repo_visibility=""
  if [ "$repo_visibility" != PUBLIC ]; then
    restrict_free_models=1
    if [ -r "$zero_retention_file" ]; then
      while IFS= read -r zero_line; do
        zero_line="${zero_line%%#*}"
        zero_line="${zero_line//[[:space:]]/}"
        [ -n "$zero_line" ] && zero_retention_models+=("$zero_line")
      done <"$zero_retention_file"
    fi
  fi
fi
if [ "$restrict_free_models" -eq 1 ] && [ -n "$opencode_model" ]; then
  explicit_zero_ok=0
  for zero_model in ${zero_retention_models[@]+"${zero_retention_models[@]}"}; do
    [ "$zero_model" = "$opencode_model" ] && explicit_zero_ok=1
  done
  if [ "$explicit_zero_ok" -eq 0 ]; then
    echo "launch-slot: ${repo} is not public, and ${opencode_model} retains data, which is for public repos only (issue 2334). Nothing is launched or assigned. Pick a model in scripts/opencode-zero-retention-models.txt, or use --model haiku." >&2
    exit 2
  fi
fi

if [ "$model" = opencode ] && [ -z "$opencode_model" ]; then
  free_models_file="${LAUNCH_SLOT_OPENCODE_MODELS:-$root/scripts/opencode-free-models.txt}"
  free_models=()
  if [ -r "$free_models_file" ]; then
    while IFS= read -r free_line; do
      free_line="${free_line%%#*}"
      free_line="${free_line//[[:space:]]/}"
      [ -n "$free_line" ] && free_models+=("$free_line")
    done <"$free_models_file"
  fi
  if [ "$restrict_free_models" -eq 1 ]; then
    restricted_models=()
    for free_model in ${free_models[@]+"${free_models[@]}"}; do
      for zero_model in ${zero_retention_models[@]+"${zero_retention_models[@]}"}; do
        [ "$free_model" = "$zero_model" ] && restricted_models+=("$free_model")
      done
    done
    free_models=(${restricted_models[@]+"${restricted_models[@]}"})
  fi
  pick=""
  if [ "${#free_models[@]}" -gt 0 ]; then
    bash "$root/scripts/opencode-preflight.sh" "${free_models[@]}" >"$work/preflight.txt" 2>/dev/null || true
    pick=$(sed -n 's/^pick: //p' "$work/preflight.txt")
  fi
  if [ -n "$pick" ] && [ "$pick" != none ]; then
    opencode_model="$pick"
    append_note "opencode: preflight took ${opencode_model} from the free models."
  elif [ "$ag_fallback" = true ] && [ "$ag_available" = true ]; then
    model=antigravity
    antigravity_model="$ag_picked_model"
    append_note "opencode: no free opencode model passed preflight, so this slot launches on antigravity (${antigravity_model})."
  else
    model=haiku
    append_note "opencode: no free opencode model passed preflight, so this slot launches on haiku."
  fi
fi

# Decision 10 (config#2026, amended 21 Dec 2026): a non-Claude provider (antigravity, opencode, vercel) may not
# read an excluded source. Runs after every model fallback above, so the final model is the one checked. A ticket
# target has no repo and is refused too: ticket files live in acme-org/tracker. A missing list fails closed.
if [ "$model" = antigravity ] || [ "$model" = opencode ] || [ "$model" = vercel ]; then
  excluded_list="${LAUNCH_SLOT_EXCLUDED_REPOS:-$root/scripts/non-claude-excluded-repos.txt}"
  if [ "$ticket_target" -eq 1 ]; then
    excluded_reason="a ticket is stored in acme-org/tracker"
  elif [ ! -r "$excluded_list" ]; then
    excluded_reason="the excluded-source list ${excluded_list} cannot be read"
  else
    excluded_reason=""
    while IFS= read -r excluded_line; do
      excluded_line="${excluded_line%%#*}"
      excluded_line="${excluded_line//[[:space:]]/}"
      if [ -n "$excluded_line" ] && [ "${excluded_line,,}" = "${repo,,}" ]; then
        excluded_reason="${repo} is an excluded source"
        break
      fi
    done <"$excluded_list"
  fi
  if [ -n "$excluded_reason" ]; then
    echo "launch-slot: refused: ${excluded_reason}. The ${model} provider may not read excluded sources (secrets, memories, vaults, finance, household, student data, email; decision 10, config#2026). Use --model haiku or --model sonnet, or ask the owner. Nothing is launched or assigned." >&2
    exit 2
  fi
fi

# The assign is this script's own call, not a command the tick types (example_conf#1747): a model-typed
# `gh api -X POST .../assignees` raised an approval prompt that held the tick from 03:13 to 05:38 AEDT on 26 Nov
# 2026. It runs after every refusal above, so a launch that is refused assigns nothing, and before anything is
# printed, so a failed assign leaves the tick no inputs to run.
saved_brief=""
opener="$root/envs/homelab/scripts/t3-open-thread.sh"
remote_ssh=""
remote_ssh_bin=""
if [ "$route" = file ]; then
  if [ "$ticket_target" -eq 1 ]; then brief_name="ticket-${target#ticket:}"; else brief_name="${repo#*/}-${number}"; fi
  remote_file=0
  if [ "$host" = homelab ] && { [ -n "$environment_id" ] || [ "$local_host" != homelab ]; }; then
    remote_file=1
  fi
  if [ "$remote_file" -eq 1 ]; then
    remote_ssh_bin="${LAUNCH_SLOT_SSH:-ssh}"
    remote_ssh="${LAUNCH_SLOT_HOMELAB_SSH:-homelab}"
    opener="${LAUNCH_SLOT_REMOTE_OPENER:-$(config_remote_path envs/homelab/scripts/t3-open-thread.sh)}"
    remote_save_cmd=$(python3 -I "$root/scripts/launch_slot.py" remote-save-cmd "$brief_name" "${LAUNCH_SLOT_REMOTE_BRIEF_DIR:-}") || exit 1
    read -r -a ssh_cmd <<<"$remote_ssh_bin"
    saved_brief=$("${ssh_cmd[@]}" -o BatchMode=yes -o ConnectTimeout=10 "$remote_ssh" "$remote_save_cmd" <"$work/brief.md") \
      || { echo "launch-slot: could not save the brief on ${remote_ssh}; nothing is launched or assigned" >&2; exit 1; }
    saved_brief="${saved_brief%%$'\r'}"
    saved_brief="${saved_brief##*$'\n'}"
    if [ -z "$saved_brief" ]; then
      echo "launch-slot: ${remote_ssh} returned no brief path; nothing is launched or assigned" >&2
      exit 1
    fi
  else
    brief_dir="${LAUNCH_SLOT_BRIEF_DIR:-$HOME/.argus/loop-wake/briefs}"
    saved_brief="${brief_dir}/${brief_name}.md"
    if ! { mkdir -p "$brief_dir" && cp "$work/brief.md" "$saved_brief"; }; then
      echo "launch-slot: could not save the brief to ${saved_brief}; nothing is launched or assigned" >&2
      exit 1
    fi
  fi
fi

if [ "$ticket_target" -eq 0 ]; then
  "$GH_BIN" api -X POST "repos/${repo}/issues/${number}/assignees" -f 'assignees[]=deanjstone' >/dev/null \
    || { echo "launch-slot: gh could not assign deanjstone to ${repo}#${number}; nothing is launched" >&2; exit 1; }
fi

request_id=$(cat /proc/sys/kernel/random/uuid 2>/dev/null || python3 -I -c 'import uuid; print(uuid.uuid4())')
python3 -I "$root/scripts/launch_slot.py" emit \
  "slot_key=$target" "ticket=$ticket_target" "repo=$repo" "number=$number" "title=$(cat "$work/issue.txt.title")" "model=$model" "antigravity_model=$antigravity_model" "opencode_model=$opencode_model" \
  "claude_api_tier=$claude_api_tier" "model_note=$model_note" "flow=$flow" \
  "host=$host" "orchestrator=$orchestrator" "scratch=$scratch" "project_id=$project_id" "environment_id=$environment_id" \
  "brief_file=$work/brief.md" "request_id=$request_id" "budget_exempt=$budget_exempt" \
  "route=$route" "saved_brief=$saved_brief" "opener=$opener" \
  "remote_ssh=$remote_ssh" "remote_ssh_bin=$remote_ssh_bin"
