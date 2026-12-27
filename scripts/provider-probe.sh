#!/usr/bin/env bash
# Probe every model of every worker provider with one cheap call, and record one result per model
# (config#2313). provider-probe.timer runs it every PROVIDER_PROBE_INTERVAL_SECONDS
# (scripts/provider-probe.conf, 10 min; config#2615), whatever the free slot count and whatever the
# budget rung: a provider whose first model is capped can still have a model that answers, and only a
# per-model record shows which one. The tick never runs it; tick-read.sh reads the result.
#
#   bash scripts/provider-probe.sh [--models <file>] [--out <json>] [--timeout <seconds>] [--ttl <seconds>]
#
# The models file has one `<provider> <model>` pair per line (`#` starts a comment). Default:
# scripts/provider-probe-models.txt. Each call is `"reply ok"` from a scratch directory outside the
# checkout, so a probe never loads repo instructions. Per provider:
#   opencode     opencode run -m opencode/<model> "reply ok"  (a bare name gets the prefix, config#2405)
#   codex        codex exec --skip-git-repo-check -C <scratch> -m <model> "reply ok"
#   antigravity  agy -p='reply ok' --model <model>   (Gemini and Claude models keep separate quotas)
#   kiro         kiro-cli chat --no-interactive --model <model> "reply ok"
#   claude-api   opencode-claude-api run --standalone -m <anthropic/model> "reply ok"  (BWS-backed OpenCode wrapper, config#2426)
#   vercel       opencode-token-pass run -m vercel/<model> "reply ok"  (the Token Pass gateway, Refs #2568;
#                a bare name gets the vercel/ prefix; the wrapper reads the key from BWS and isolates
#                the DB, so the probe never touches the global OpenCode config)
#
# Each model gets `ok`, `capped` (a usage or quota limit; the reason is kept) or `unavailable`.
# An opencode model whose real worker turn failed on the free limit inside the hold window is
# `capped` without a call, with `retry_at` set (scripts/opencode-worker-limits.sh, config#2564),
# and so is a vercel model whose gateway turn failed on a 429 or an exhausted allowance (Refs #2568).
# The JSON file is {checked_at, results:[{provider, model, result, reason, checked_at}]}, written
# atomically. The tick reads it and clears `out_until` for each provider with an ok model
# (`status_tick provider_readings {"<provider>": {"out_until": null}}`, argus#237).
#
# Cache (Refs #2586): a model whose cached reading is younger than the TTL (default 20 min) is not
# probed again; its old row is carried into the new file with its original checked_at, so the file
# format and per-model freshness stay intact. A provider marked `out_until` in loop-state's
# provider readings is always re-probed, however fresh its cache is, so recovery is still detected
# (config#2313). If the marks cannot be read, the cache is skipped and every model is probed. Model
# calls are probed in parallel (PROVIDER_PROBE_JOBS, default 6) with a 20 s per-model timeout, so a
# cold run finishes in well under a minute and a timeout is recorded as `unavailable`/`timeout`.
#
# Prints `<provider> ok <n>/<total>` per provider (or `<provider> unavailable 0/<total>`), then
# exits 0 when any model answered, 1 when none did, 2 on a usage error (missing or malformed models
# file). A capped or failing model's error text is classified, redacted and truncated before it is
# written: no key or token reaches the file or the terminal.
#
# Env: PROVIDER_PROBE_TIMEOUT (20 s per call), PROVIDER_PROBE_TTL (1200 s, 0 disables the cache),
#      PROVIDER_PROBE_JOBS (6 parallel calls), PROVIDER_PROBE_STATUS_FILE (a status_read JSON for
#      tests; default reads loop-state through hooks/directives_effective.py --status),
#      OPENCODE_BIN (opencode), PROVIDER_PROBE_CODEX_BIN (codex), PROVIDER_PROBE_AGY_BIN (agy),
#      PROVIDER_PROBE_KIRO_BIN (kiro-cli), PROVIDER_PROBE_CLAUDE_API_BIN (opencode-claude-api),
#      PROVIDER_PROBE_VERCEL_BIN (opencode-token-pass),
#      PROVIDER_PROBE_OUT (default ~/.argus/loop-wake/provider-probe.json).
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
models_file="$script_dir/provider-probe-models.txt"
out_file="${PROVIDER_PROBE_OUT:-${HOME:-/nonexistent}/.argus/loop-wake/provider-probe.json}"
timeout_s="${PROVIDER_PROBE_TIMEOUT:-20}"
ttl_s="${PROVIDER_PROBE_TTL:-1200}"
jobs_limit="${PROVIDER_PROBE_JOBS:-6}"

print_usage() {
  cat <<'EOF'
usage: provider-probe.sh [--models <file>] [--out <json>] [--timeout <seconds>] [--ttl <seconds>]

Probe each `<provider> <model>` line of the models file with one cheap call and record the
result per model. Exit 0 when some model answered, 1 when none did, 2 on a usage error.
EOF
}

usage_error() {
  print_usage >&2
  exit 2
}

while (( $# > 0 )); do
  case "$1" in
    -h | --help) print_usage; exit 0 ;;
    --models)
      (( $# >= 2 )) || usage_error
      models_file="$2"; shift 2 ;;
    --out)
      (( $# >= 2 )) || usage_error
      out_file="$2"; shift 2 ;;
    --timeout)
      (( $# >= 2 )) || usage_error
      timeout_s="$2"; shift 2 ;;
    --ttl)
      (( $# >= 2 )) || usage_error
      ttl_s="$2"; shift 2 ;;
    *) usage_error ;;
  esac
done

if [[ ! "$timeout_s" =~ ^[0-9]+$ ]] || (( timeout_s <= 0 )); then usage_error; fi
if [[ ! "$ttl_s" =~ ^[0-9]+$ ]]; then usage_error; fi
if [[ ! "$jobs_limit" =~ ^[0-9]+$ ]] || (( jobs_limit <= 0 )); then usage_error; fi
if [[ ! -r "$models_file" ]]; then
  echo "provider-probe: cannot read models file $models_file" >&2
  exit 2
fi

# Strip anything shaped like a credential before a line is written or printed.
redact() {
  sed -E \
    -e 's/(api[_-]?key|access[_-]?token|refresh[_-]?token|authorization|bearer|token|secret|password)([[:space:]]*[:=][[:space:]]*)[^[:space:]]+/\1\2[redacted]/Ig' \
    -e 's/(Bearer)[[:space:]]+[^[:space:]]+/\1 [redacted]/Ig' \
    -e 's/sk-[A-Za-z0-9_-]{8,}/[redacted]/g' \
    -e 's/aest_[A-Za-z0-9_-]+/[redacted]/g'
}

# Flatten one captured line: drop ANSI escapes, collapse whitespace, redact, truncate.
clean_line() {
  local line="$1"
  line="$(printf '%s' "$line" | sed -E $'s/\033\\[[0-9;]*m//g; s/[[:space:]]+/ /g; s/^ //; s/ $//' | redact)"
  printf '%s' "${line:0:200}"
}

capped_re='usage limit|limit reached|quota|rate.?limit|too many requests|\b429\b|resets in|try again at|credit balance|monthly credit cap'

scratch="$(mktemp -d "${TMPDIR:-/tmp}/provider-probe.XXXXXX")"
rows="$(mktemp "${TMPDIR:-/tmp}/provider-probe-rows.XXXXXX")"
trap 'rm -rf "$scratch" "$rows"' EXIT
results_dir="$scratch/results"
mkdir -p "$results_dir"
cache_plan="$scratch/cache-plan"

have_timeout=0
command -v timeout >/dev/null 2>&1 && have_timeout=1

# Run one probe call for <provider> <model>; the captured output lands in $call_file.
run_probe() {
  local provider="$1" model="$2" call_dir="$3" call_file="$4" bin rc=0
  mkdir -p "$call_dir"
  case "$provider" in
    opencode)
      bin="${OPENCODE_BIN:-opencode}"
      local probe_model="$model"
      case "$probe_model" in
        */*) ;;
        *) probe_model="opencode/$probe_model" ;;
      esac
      set -- run -m "$probe_model" "reply ok" ;;
    codex)
      bin="${PROVIDER_PROBE_CODEX_BIN:-codex}"
      set -- exec --skip-git-repo-check -C "$call_dir" -m "$model" "reply ok" ;;
    antigravity)
      bin="${PROVIDER_PROBE_AGY_BIN:-agy}"
      set -- -p='reply ok' --model "$model" ;;
    kiro)
      bin="${PROVIDER_PROBE_KIRO_BIN:-kiro-cli}"
      set -- chat --no-interactive --model "$model" "reply ok" ;;
    claude-api)
      bin="${PROVIDER_PROBE_CLAUDE_API_BIN:-opencode-claude-api}"
      local probe_model="$model"
      case "$probe_model" in
        */*) ;;
        *) probe_model="anthropic/$probe_model" ;;
      esac
      set -- run --standalone -m "$probe_model" "reply ok" ;;
    vercel)
      bin="${PROVIDER_PROBE_VERCEL_BIN:-opencode-token-pass}"
      local probe_model="$model"
      case "$probe_model" in
        vercel/*) ;;
        *) probe_model="vercel/$probe_model" ;;
      esac
      set -- run -m "$probe_model" "reply ok" ;;
  esac
  : >"$call_file"
  if (( have_timeout )); then
    (builtin cd "$call_dir" && timeout --kill-after=5 "$timeout_s" "$bin" "$@" </dev/null) >"$call_file" 2>&1 || rc=$?
  else
    (builtin cd "$call_dir" && "$bin" "$@" </dev/null) >"$call_file" 2>&1 || rc=$?
  fi
  printf '%s' "$rc"
}

# Classify one call: prints `<result>\t<reason>`. A limit message wins over the exit code, because
# some CLIs print a usage limit and still exit 0.
classify() {
  local rc="$1" call_file="$2" reason=""
  if (( rc == 124 || rc == 137 )); then
    printf 'unavailable\ttimeout\n'
    return
  fi
  if grep -qiE -- "$capped_re" "$call_file"; then
    reason="$(clean_line "$(grep -iE -m 1 -- "$capped_re" "$call_file" || true)")"
    printf 'capped\t%s\n' "$reason"
    return
  fi
  if (( rc == 0 )); then
    printf 'ok\t\n'
    return
  fi
  reason="$(clean_line "$(head -n 1 "$call_file")")"
  printf 'unavailable\t%s\n' "$reason"
}

# Read the cached readings that are still fresh and whose provider is not out_until-marked.
# Writes unit-separator lines to $cache_plan: provider, model, result, reason, retry_at, checked_at.
python3 -I - "$out_file" "$ttl_s" "$script_dir" "$cache_plan" <<'PY'
import json
import os
import subprocess
import sys
import time
from datetime import datetime

out_file, ttl_raw, script_dir, plan_path = sys.argv[1:5]
ttl = int(ttl_raw)


def parse_ts(value):
    if not isinstance(value, str) or not value:
        return None
    text = value[:-1] + "+00:00" if value.endswith("Z") else value
    try:
        return datetime.fromisoformat(text).timestamp()
    except ValueError:
        return None


try:
    with open(out_file, encoding="utf-8") as handle:
        cached = json.load(handle)
    cached_rows = cached.get("results", []) if isinstance(cached, dict) else []
    if not isinstance(cached_rows, list):
        cached_rows = []
except (OSError, ValueError):
    cached_rows = []

now = time.time()
fresh = []
for row in cached_rows:
    if not isinstance(row, dict):
        continue
    provider, model = row.get("provider"), row.get("model")
    stamp = parse_ts(row.get("checked_at"))
    if not isinstance(provider, str) or not isinstance(model, str) or stamp is None:
        continue
    if ttl > 0 and now - stamp < ttl:
        fresh.append(row)

if not fresh:
    open(plan_path, "w", encoding="utf-8").close()
    sys.exit(0)

error = None
status = None
status_file = os.environ.get("PROVIDER_PROBE_STATUS_FILE")
try:
    if status_file:
        with open(status_file, encoding="utf-8") as handle:
            status = json.load(handle)
    else:
        hook = os.path.join(script_dir, "..", "hooks", "directives_effective.py")
        proc = subprocess.run(
            ["python3", hook, "--status"], capture_output=True, text=True, timeout=15, check=False
        )
        if proc.returncode != 0:
            raise RuntimeError(proc.stderr.strip() or f"exit {proc.returncode}")
        status = json.loads(proc.stdout)
except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as exc:
    error = str(exc) or type(exc).__name__

providers = None
if error is None and isinstance(status, dict):
    pressure = status.get("pressure")
    if isinstance(pressure, dict) and isinstance(pressure.get("providers"), dict):
        providers = pressure["providers"]
    elif isinstance(status.get("providers"), dict):
        providers = status["providers"]
    else:
        error = "status has no providers"
elif error is None:
    error = "status is not an object"

if error is not None:
    sys.stderr.write(f"provider-probe: cache skipped: could not read out_until marks ({error})\n")
    open(plan_path, "w", encoding="utf-8").close()
    sys.exit(0)

marked_out = set()
for name, entry in providers.items():
    if not isinstance(entry, dict):
        continue
    until = parse_ts(entry.get("out_until"))
    if until is not None and until > now:
        marked_out.add(name)

with open(plan_path, "w", encoding="utf-8") as handle:
    for row in fresh:
        if row["provider"] in marked_out:
            continue
        fields = [
            row.get("provider", ""),
            row.get("model", ""),
            row.get("result", ""),
            row.get("reason") or "",
            row.get("retry_at") or "",
            row.get("checked_at", ""),
        ]
        handle.write("\x1f".join(str(field).replace("\x1f", " ") for field in fields) + "\n")
PY

declare -A cached_row=()
while IFS=$'\x1f' read -r cached_provider cached_model cached_result cached_reason cached_retry cached_stamp; do
  [[ -n "$cached_provider" ]] || continue
  printf -v cached_line '%s\t%s\t%s\t%s\t%s\t%s' \
    "$cached_provider" "$cached_model" "$cached_result" "$cached_reason" "$cached_retry" "$cached_stamp"
  cached_row["$cached_provider|$cached_model"]="$cached_line"
done <"$cache_plan"

declare -A worker_holds=()
if ! worker_limits="$(bash "$script_dir/opencode-worker-limits.sh")"; then
  echo "provider-probe: could not read recent opencode worker-turn limits; opencode results may be stale" >&2
  worker_limits=""
fi
while IFS=$'\t' read -r held_model held_last held_retry; do
  [[ -n "$held_model" ]] || continue
  worker_holds["$held_model"]="$held_last"$'\t'"$held_retry"
done <<<"$worker_limits"

model_providers=()
model_names=()
checked_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
line_no=0
while IFS= read -r line || [[ -n "$line" ]]; do
  line_no=$(( line_no + 1 ))
  line="${line%%#*}"
  read -r provider model extra <<<"$line" || true
  [[ -n "${provider:-}" ]] || continue
  if [[ -z "${model:-}" || -n "${extra:-}" ]]; then
    echo "provider-probe: $models_file:$line_no needs exactly '<provider> <model>'" >&2
    exit 2
  fi
  case "$provider" in
    opencode | codex | antigravity | kiro | claude-api | vercel) ;;
    *)
      echo "provider-probe: $models_file:$line_no unknown provider '$provider'" >&2
      exit 2 ;;
  esac
  model_providers+=("$provider")
  model_names+=("$model")
done <"$models_file"

active=0
for ((idx = 0; idx < ${#model_providers[@]}; idx++)); do
  provider="${model_providers[$idx]}"
  model="${model_names[$idx]}"
  cache_key="$provider|$model"
  if [[ -n "${cached_row[$cache_key]+x}" ]]; then
    printf '%s\n' "${cached_row[$cache_key]}" >"$results_dir/$idx"
    continue
  fi
  # The hold list is keyed by the full model id: <provider>/<model> for opencode and vercel
  # (scripts/opencode-worker-limits.sh prints both shapes), the raw id for the rest.
  hold_key="$model"
  case "$provider:$model" in
    opencode:opencode/* | vercel:vercel/*) ;;
    opencode:*) hold_key="opencode/$model" ;;
    vercel:*) hold_key="vercel/$model" ;;
  esac
  retry_at=""
  if [[ -n "${worker_holds[$hold_key]:-}" ]]; then
    IFS=$'\t' read -r held_last retry_at <<<"${worker_holds[$hold_key]}"
    held_kind="the free usage limit"
    if [[ "$provider" == vercel ]]; then
      held_kind="the gateway allowance (a 429 or an exhausted allowance)"
    fi
    result_line="$(printf 'capped\tworker turn failed on %s at %s; not routable until %s' "$held_kind" "$held_last" "$retry_at")"
    printf '%s\t%s\t%s\t%s\t%s\n' "$provider" "$model" "$result_line" "$retry_at" "$checked_at" >"$results_dir/$idx"
    continue
  fi
  (
    rc="$(run_probe "$provider" "$model" "$scratch/run-$idx" "$scratch/call-$idx.out")"
    result_line="$(classify "$rc" "$scratch/call-$idx.out")"
    printf '%s\t%s\t%s\t%s\t%s\n' "$provider" "$model" "$result_line" "$retry_at" "$checked_at" >"$results_dir/$idx"
  ) &
  active=$(( active + 1 ))
  if (( active >= jobs_limit )); then
    wait -n 2>/dev/null || true
    active=$(( active - 1 ))
  fi
done
wait

: >"$rows"
for ((idx = 0; idx < ${#model_providers[@]}; idx++)); do
  if [[ -f "$results_dir/$idx" ]]; then
    cat "$results_dir/$idx" >>"$rows"
  else
    echo "provider-probe: no result recorded for model index $idx" >&2
    exit 1
  fi
done

mkdir -p "$(dirname "$out_file")"
tmp_out="$out_file.tmp.$$"
python3 -I - "$rows" "$checked_at" "$tmp_out" <<'PY'
import json
import sys

rows_path, checked_at, tmp_out = sys.argv[1], sys.argv[2], sys.argv[3]
results = []
with open(rows_path, encoding="utf-8") as handle:
    for raw in handle:
        provider, model, result, reason, retry_at, stamp = raw.rstrip("\n").split("\t")
        results.append({"provider": provider, "model": model, "result": result,
                        "reason": reason, "retry_at": retry_at or None, "checked_at": stamp})
with open(tmp_out, "w", encoding="utf-8") as handle:
    json.dump({"checked_at": checked_at, "results": results}, handle, indent=2)
    handle.write("\n")
PY
mv "$tmp_out" "$out_file"

python3 -I - "$out_file" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    data = json.load(handle)
order = []
counts = {}
for row in data["results"]:
    provider = row["provider"]
    if provider not in counts:
        order.append(provider)
        counts[provider] = [0, 0]
    counts[provider][1] += 1
    if row["result"] == "ok":
        counts[provider][0] += 1
for provider in order:
    ok, total = counts[provider]
    status = "ok" if ok else "unavailable"
    print(f"{provider} {status} {ok}/{total}")
sys.exit(0 if any(row["result"] == "ok" for row in data["results"]) else 1)
PY
