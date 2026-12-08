#!/usr/bin/env bash
# Fetch one live ChatGPT rate-limit snapshot from the local Codex app-server.
# Prints the account/rateLimits/read JSON-RPC response and nothing else.
set -u

codex_cmd="${CODEX_CMD:-codex}"
timeout_seconds="${CODEX_TIMEOUT:-12}"

command -v "$codex_cmd" >/dev/null 2>&1 || exit 1
case "$timeout_seconds" in
  ''|*[!0-9]*) exit 1 ;;
esac
[ "$timeout_seconds" -gt 0 ] || exit 1

trap '' PIPE

coproc CODEX_RPC { "$codex_cmd" app-server 2>/dev/null; }
rpc_pid=$CODEX_RPC_PID
rpc_out=${CODEX_RPC[0]}
rpc_in=${CODEX_RPC[1]}

cleanup() {
  exec {rpc_in}>&- 2>/dev/null || true
  exec {rpc_out}<&- 2>/dev/null || true
  if kill -0 "$rpc_pid" 2>/dev/null; then
    kill "$rpc_pid" 2>/dev/null || true
    local i=0
    while (( i < 10 )) && kill -0 "$rpc_pid" 2>/dev/null; do
      sleep 0.05
      ((i++))
    done
    kill -9 "$rpc_pid" 2>/dev/null || true
  fi
  wait "$rpc_pid" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

printf '%s\n' \
  '{"method":"initialize","id":0,"params":{"clientInfo":{"name":"dms_ai_usage","title":"DMS AI Usage","version":"0.6.0"}}}' \
  '{"method":"initialized","params":{}}' \
  '{"method":"account/rateLimits/read","id":1}' \
  >&"$rpc_in" 2>/dev/null || exit 1

started_at=$SECONDS
while (( SECONDS - started_at < timeout_seconds )); do
  remaining=$((timeout_seconds - (SECONDS - started_at)))
  if ! IFS= read -r -t "$remaining" -u "$rpc_out" line; then
    exit 1
  fi

  # Ignore notifications, the initialize reply, and non-JSON chatter until the
  # reply to id 1 arrives. Once id 1 lands, either accept it or fail fast: an
  # error reply (e.g. signed-out or API-key auth) should not stall for the full
  # timeout.
  reply=$(printf '%s\n' "$line" \
    | jq -ce 'select(type == "object" and .id == 1)' 2>/dev/null) || continue

  # Either shape counts. fetch-usage.sh reads rateLimitsByLimitId in preference
  # to rateLimits, so gating on the latter alone would drop a response the
  # consumer can read perfectly well — which is what an app-server that stops
  # sending the flat field would send.
  response=$(printf '%s\n' "$reply" \
    | jq -ce 'select(.error == null
                     and (.result.rateLimits != null
                          or ((.result.rateLimitsByLimitId // {}) | length) > 0))' \
      2>/dev/null) || exit 1
  printf '%s\n' "$response"
  exit 0
done

exit 1
