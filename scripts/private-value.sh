#!/usr/bin/env bash
# The one place a private value (the homelab's tailnet name, the owner's tailnet addresses)
# comes from. The public tree holds none (example_conf#1430): every script and doc names the
# key, and the value lives in Bitwarden Secrets Manager (BWS) under the same key name.
#
#   bash scripts/private-value.sh <KEY>      print one value
#   bash scripts/private-value.sh --sync     write every key named in .env.example to the
#                                            host's files (and the Windows home's, from WSL2)
#   bash scripts/private-value.sh --check [--host homelab|wsl2]
#                                            the deploy preflight (example_conf#1493): report, for
#                                            each key in .env.example, whether this host resolves it
#
# Order for <KEY>: the environment variable <KEY>, else the line <KEY>=<value> in the one settings
# file (AGENT_LOOP_SETTINGS, default ~/.config/agent-loop/settings.env, outside the repo; the
# placeholder is settings.example.env), else the file ~/.argus/private/<KEY> (what --sync writes,
# and what the hooks read: no hook calls BWS), else the BWS secret named <KEY> (needs
# BWS_ACCESS_TOKEN, or the token file ~/.bws_token). Prints the value and a newline, nothing else.
# Exits 1 and names the key and the settings file, never a value, when nothing supplies it.
# --sync prints only key names and counts; a key BWS lacks is a warning and exit 1, after the
# rest were written. --dry-run with --sync writes nothing.
#
# --check is read-only: it reads only the environment and ~/.argus/private/ (what the hooks read, so
# it never calls BWS) and prints key names and set / not set, never a value. The rules sit in
# .env.example, under each "# BWS secret <KEY>:" line: "# Needed on: homelab wsl2" (or "none"; no
# line means every host) and "# Fallback on <host>: <what the host does instead>". A needed key with
# no value and no fallback on this host fails (exit 1); one with a fallback warns (exit 0); a key
# this host does not need is listed and never fails. The host is --host, else PRIVATE_VALUE_HOST,
# else homelab when `hostname` is homelab, else wsl2.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
dir_name=".argus/private"
export PATH="${PATH}:${HOME:-/nonexistent}/.local/bin"

usage() { echo "usage: $0 <KEY> | --sync [--dry-run] | --check [--host homelab|wsl2]   (KEY is an upper-case variable name)" >&2; exit 2; }

load_bws() {
  command -v bws > /dev/null && command -v jq > /dev/null || return 1
  local token_file="${BWS_TOKEN_FILE:-${HOME:-/nonexistent}/.bws_token}"
  if [ -z "${BWS_ACCESS_TOKEN:-}" ] && [ -r "$token_file" ]; then
    set -a
    # shellcheck source=/dev/null
    . "$token_file"
    set +a
  fi
  [ -n "${BWS_ACCESS_TOKEN:-}" ] || return 1
  listing=$(bws secret list -o json 2> /dev/null) || return 1
  jq -e 'type == "array"' <<< "$listing" > /dev/null
}

bws_value() { jq -r --arg k "$1" '[.[] | select(.key == $k)][0].value // empty' <<< "$listing"; }

# The keys .env.example names ("# BWS secret <KEY>: ...").
known_keys() { sed -nE 's/^# BWS secret ([A-Z][A-Z0-9_]*):.*/\1/p' "$root/.env.example"; }

# require_declared_keys: an empty key list is a failure, never a silent success with 0 keys.
require_declared_keys() {
  if [ -z "$(known_keys)" ]; then
    echo "private-value: $root/.env.example declares no '# BWS secret <KEY>:' lines, so there are no keys to sync or check" >&2
    exit 1
  fi
}

# key_rules <host>: one line per key in .env.example, "KEY<TAB>hosts that need it<TAB>fallback on
# <host>" ("all" when the key has no Needed on line; the fallback empty when there is none).
key_rules() {
  awk -v host="$1" '
    function flush() { if (key != "") print key "\t" (needed == "" ? "all" : needed) "\t" fallback }
    /^# BWS secret [A-Z][A-Z0-9_]*:/ { flush(); key = $4; sub(/:$/, "", key); needed = ""; fallback = ""; next }
    key != "" && /^# Needed on:/ { sub(/^# Needed on:[ \t]*/, ""); needed = $0; next }
    key != "" && index($0, "# Fallback on " host ":") == 1 { sub(/^# Fallback on [^:]*:[ \t]*/, ""); fallback = $0; next }
    END { flush() }
  ' "$root/.env.example"
}

# resolves <KEY>: true when the environment or ~/.argus/private/<KEY> supplies a value. No BWS.
resolves() {
  local key="$1"
  [ -n "${!key:-}" ] || [ -s "${HOME:-/nonexistent}/$dir_name/$key" ]
}

check_private_values() {
  local host="${PRIVATE_VALUE_HOST:-}" key needed fallback word applies set_n=0 warn_n=0 fail_n=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --host) [ "$#" -ge 2 ] || usage; host="$2"; shift 2 ;;
      *) usage ;;
    esac
  done
  require_declared_keys
  if [ -z "$host" ]; then
    if [ "$(hostname 2> /dev/null || true)" = "homelab" ]; then host=homelab; else host=wsl2; fi
  fi
  case "$host" in homelab | wsl2) ;; *) usage ;; esac
  echo "private-value --check: host $host"
  while IFS=$'\t' read -r key needed fallback; do
    applies=0
    for word in $needed; do
      if [ "$word" = all ] || [ "$word" = "$host" ]; then applies=1; fi
    done
    if resolves "$key"; then
      echo "  $key: set"
      set_n=$((set_n + 1))
    elif [ "$applies" -eq 0 ]; then
      echo "  $key: not set (not needed on $host)"
    elif [ -n "$fallback" ]; then
      echo "  $key: not set (warn: $host falls back to: $fallback)"
      warn_n=$((warn_n + 1))
    else
      echo "  $key: not set (FAIL: $host needs it and has no fallback)"
      fail_n=$((fail_n + 1))
    fi
  done < <(key_rules "$host")
  echo "private-value: $set_n set, $warn_n warn, $fail_n fail on $host"
  if [ "$fail_n" -gt 0 ]; then
    echo "private-value: fix with: bash scripts/private-value.sh --sync (needs the BWS secret), or copy ~/$dir_name/<KEY> from a host that has it (directory mode 700, file mode 600)" >&2
    return 1
  fi
}

write_value() {
  local home="$1" key="$2" value="$3" dir tmp
  dir="$home/$dir_name"
  mkdir -p "$dir"
  chmod 700 "$dir"
  tmp="$(mktemp "$dir/$key.XXXXXX")"
  chmod 600 "$tmp"
  printf '%s\n' "$value" > "$tmp"
  mv "$tmp" "$dir/$key"
}

listing=""
case "${1:-}" in
  "") usage ;;
  --sync)
    dry=0
    case "${2:-}" in "") ;; --dry-run) dry=1 ;; *) usage ;; esac
    [ "$#" -le 2 ] || usage
    require_declared_keys
    load_bws || { echo "private-value: Secrets Manager is not reachable (bws, jq and a token are needed)" >&2; exit 1; }
    homes=("${HOME}")
    windows_home="${NOTICE_BOARD_WINDOWS_HOME:-/mnt/c/Users/${WINDOWS_USER:-example}}"
    [ -d /mnt/c ] && [ -d "$windows_home" ] && homes+=("$windows_home")
    missing=0 written=0
    while read -r key; do
      [ -n "$key" ] || continue
      value=$(bws_value "$key")
      if [ -z "$value" ]; then
        echo "private-value: Secrets Manager has no secret named $key" >&2
        missing=$((missing + 1))
        continue
      fi
      for home in "${homes[@]}"; do
        if [ "$dry" -eq 1 ]; then echo "[dry-run] write $key to $home/$dir_name/$key"; else write_value "$home" "$key" "$value"; fi
      done
      written=$((written + 1))
    done < <(known_keys)
    echo "private-value: $written key(s) written to ${#homes[@]} home(s), $missing missing"
    [ "$missing" -eq 0 ]
    exit
    ;;
  --check)
    shift
    check_private_values "$@"
    exit
    ;;
  -*) usage ;;
esac

[ "$#" -eq 1 ] || usage
key="$1"
[[ "$key" =~ ^[A-Z][A-Z0-9_]*$ ]] || usage

if [ -n "${!key:-}" ]; then
  printf '%s\n' "${!key}"
  exit 0
fi
settings_file="${AGENT_LOOP_SETTINGS:-${HOME:-/nonexistent}/.config/agent-loop/settings.env}"
if [ -r "$settings_file" ]; then
  settings_value=$(sed -nE "s/^${key}=[\"']?([^\"']*)[\"']?[[:space:]]*$/\1/p;T;q" "$settings_file")
  if [ -n "$settings_value" ]; then
    printf '%s\n' "$settings_value"
    exit 0
  fi
fi
file="${HOME:-/nonexistent}/$dir_name/$key"
if [ -s "$file" ]; then
  head -n1 "$file"
  exit 0
fi
if load_bws; then
  value=$(bws_value "$key")
  if [ -n "$value" ]; then
    printf '%s\n' "$value"
    exit 0
  fi
fi
echo "private-value: $key is not set: add it as $key=<value> to $settings_file (copy settings.example.env), or set it in the environment, ~/$dir_name/$key, or Secrets Manager as a secret named $key" >&2
exit 1
