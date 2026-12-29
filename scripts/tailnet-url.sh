#!/usr/bin/env bash
# The URL of a tailnet service: the private tailnet host with the port the links registry holds.
#
#   tailnet-url.sh <id> <host>     e.g. tailnet-url.sh loop-state "$host"  ->  https://<host>:3791
#
# <id> is a `tailnet` entry of links.json (scripts/links.sh builds it); <host> is the homelab's
# tailnet name, the private value ARGUS_CONFIG_TAILNET_HOST_HOMELAB (example_conf#1430, read by
# scripts/private-value.sh). The registry names a tailnet host of its own; it is never used here,
# so the name stays private whatever the registry publishes (frontend#242). Only the port comes
# from the registry. No trailing slash: callers add their path. Exit 1: unknown id or an entry
# that is not a tailnet service; 2: usage.
set -euo pipefail

[[ $# -eq 2 && -n $2 ]] || { echo "usage: tailnet-url.sh <id> <host>" >&2; exit 2; }
id="$1" host="$2"

here="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
registry_url="$("$here/links.sh" tailnet "$id")" || exit 1
registry_host="$(jq -r '.tailnetHost' "${LINKS_JSON:-$here/../links.json}")"
rest="${registry_url#https://"$registry_host":}"
port="${rest%/}"
[[ $port =~ ^[0-9]+$ ]] || { echo "tailnet-url.sh: no port in $id" >&2; exit 1; }
printf 'https://%s:%s\n' "$host" "$port"
