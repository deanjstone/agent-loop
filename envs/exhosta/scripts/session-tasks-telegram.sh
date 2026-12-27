#!/bin/bash
# Sourced, not run. The one Telegram send for session-tasks: the end-of-run
# heartbeat in session-tasks-daily.sh, the whole-unit failure report in
# session-tasks-failure-notify.sh, and inbox-ingest-run.sh's own heartbeat.
# Creds come from this file only, never echoed.

# sendMessage caps text at 4,096 characters, counted in UTF-16 units after
# parsing. ${#s} counts code points (or bytes under a C locale), so leave a
# margin for the odd astral emoji rather than cut it to the wire (example_conf#647).
TELEGRAM_MAX_CHARS="${TELEGRAM_MAX_CHARS:-4000}"

# _telegram_parts MESSAGE
# Prints MESSAGE as NUL-terminated parts that each fit TELEGRAM_MAX_CHARS. A
# message that already fits is printed unchanged. Otherwise the body is split on
# line boundaries, never mid-line, so no line is dropped, and every part opens
# with the header line plus "(i/n)". Only a single line too long for a part on
# its own is cut, and it says so with "… N more characters, see the run log".
_telegram_parts() {
  local msg="$1" limit="$TELEGRAM_MAX_CHARS" header body line part="" room cut i
  local parts=()
  if [ "${#msg}" -le "$limit" ]; then
    printf '%s\0' "$msg"
    return 0
  fi
  header="${msg%%$'\n'*}"
  body=""
  [[ "$msg" == *$'\n'* ]] && body="${msg#*$'\n'}"
  # Room left once the header and its " (nn/nn)" suffix are in.
  room=$((limit - ${#header} - 12))
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    if [ "$((${#line} + 1))" -gt "$room" ]; then
      cut=$((room - 64))
      line="${line:0:cut}… $((${#line} - cut)) more characters, see the run log"
    fi
    if [ -n "$part" ] && [ "$((${#part} + ${#line} + 1))" -gt "$room" ]; then
      parts+=("$part")
      part=""
    fi
    part+="${line}"$'\n'
  done <<<"$body"
  [ -n "$part" ] && parts+=("$part")
  if [ "${#parts[@]}" -le 1 ]; then
    printf '%s\n%s\0' "$header" "${parts[0]:-}"
    return 0
  fi
  for i in "${!parts[@]}"; do
    printf '%s (%d/%d)\n%s\0' "$header" "$((i + 1))" "${#parts[@]}" "${parts[$i]}"
  done
}

# send_session_tasks_heartbeat MESSAGE RUN_LOG [LOG_PREFIX]
# Never fails: a missing secrets file or an undelivered part is noted in RUN_LOG
# as "<prefix>: heartbeat delivery failed: <why>". curl -s exits 0 on a 400, so
# delivery is judged by the response's "ok":true, not by curl's exit status.
send_session_tasks_heartbeat() {
  local msg="$1" run_log="$2" prefix="${3:-session-tasks}"
  local env_file="$HOME/.argus/session-tasks-daily.env" token chat part resp rc why
  if [ ! -f "$env_file" ]; then
    echo "${prefix}: ${env_file} not found, no heartbeat sent" >>"$run_log"
    return 0
  fi
  token=$(grep -E '^TELEGRAM_BOT_TOKEN=' "$env_file" | head -1 | cut -d= -f2-)
  chat=$(grep -E '^TELEGRAM_CHAT_ID=' "$env_file" | head -1 | cut -d= -f2- | cut -d, -f1)
  if [ -z "$token" ] || [ -z "$chat" ]; then
    echo "${prefix}: missing TELEGRAM_BOT_TOKEN/CHAT_ID in ${env_file}, no heartbeat sent" >>"$run_log"
    return 0
  fi
  while IFS= read -r -d '' part; do
    rc=0
    resp=$(curl -s -X POST "https://api.telegram.org/bot${token}/sendMessage" \
      -d chat_id="${chat}" \
      --data-urlencode text="${part}" 2>&1) || rc=$?
    [ -n "$resp" ] && printf '%s\n' "$resp" >>"$run_log"
    if [ "$rc" -ne 0 ]; then
      echo "${prefix}: heartbeat delivery failed: curl exited ${rc}" >>"$run_log"
    elif [[ "$resp" != *'"ok":true'* ]]; then
      why=$(sed -n 's/.*"description":"\([^"]*\)".*/\1/p' <<<"$resp")
      echo "${prefix}: heartbeat delivery failed: ${why:-unexpected response}" >>"$run_log"
    fi
  done < <(_telegram_parts "$msg")
  return 0
}
