#!/bin/sh
# Build one provider's local token analytics in a single pass over recent session
# logs. The provider is required: `fetch-history.sh [--force] codex|claude`.
#
# Output:
#   {captured_at, provider, token_basis,
#    hourly:[{start,tokens}], daily:[{start,tokens}],
#    models:[{model,tokens}]}
#
# Hourly contains the current local hour plus the previous 23. Daily contains
# seven local calendar days including today. Models cover the same seven-day
# calendar window. Token totals include cached input so every view uses the same
# familiar "tokens processed" measure shown by local usage tools.
#
# Env:
#   HISTORY_FILE  cache path (default $XDG_CACHE_HOME/dms-ai-usage-PROVIDER-history.json)
#   CLAUDE_LOGS   Claude project logs (default ~/.claude/projects)
#   CODEX_LOGS    Codex session logs (default ~/.codex/sessions)
#   MIN_AGE       seconds before a cached result is rebuilt (default 150)
set -u

provider=""
force=0
while [ $# -gt 0 ]; do
  case "$1" in
    --force) force=1 ;;
    claude|codex)
      [ -z "$provider" ] || exit 1
      provider="$1"
      ;;
    *) exit 1 ;;
  esac
  shift
done
[ -n "$provider" ] || exit 1

cache_dir="${XDG_CACHE_HOME:-$HOME/.cache}"
cache="${HISTORY_FILE:-$cache_dir/dms-ai-usage-$provider-history.json}"
claude_logs="${CLAUDE_LOGS:-$HOME/.claude/projects}"
codex_logs="${CODEX_LOGS:-$HOME/.codex/sessions}"
min_age="${MIN_AGE:-150}"

case "$min_age" in ''|*[!0-9]*) min_age=150 ;; esac
[ "$force" -eq 1 ] && min_age=0
command -v jq >/dev/null 2>&1 || exit 1

mkdir -p "$(dirname "$cache")" 2>/dev/null || exit 1

ref=""
tmp=""
cleanup() {
  [ -n "$ref" ] && rm -f "$ref" 2>/dev/null
  [ -n "$tmp" ] && rm -f "$tmp" 2>/dev/null
}
trap cleanup EXIT INT TERM

# Serialize concurrent scans for the same provider so two monitors opening the
# same tab do not walk the log tree twice.
lock_file="$cache.lock"
has_flock=0
if command -v flock >/dev/null 2>&1 && exec 9>"$lock_file" 2>/dev/null; then
  has_flock=1
  flock -w 25 9 2>/dev/null || true
fi

now=$(date +%s)

# Multiple widget instances share one provider cache.
if [ "$min_age" -gt 0 ] && [ -s "$cache" ]; then
  cache_meta=$(jq -r '[.provider // "", .captured_at // 0] | @tsv' "$cache" 2>/dev/null)
  cached_provider=$(printf '%s' "$cache_meta" | cut -f1)
  captured=$(printf '%s' "$cache_meta" | cut -f2)
  case "$captured" in ''|*[!0-9]*) captured=0 ;; esac
  if [ "$cached_provider" = "$provider" ] && [ "$captured" -gt 0 ] \
     && [ $((now - captured)) -lt "$min_age" ]; then
    cat "$cache"
    exit 0
  fi
fi

# GNU date anchored to @$now gives true local calendar boundaries across DST
# transitions without racing a midnight or hour rollover mid-loop. Including %z
# keeps ambiguous fall-back hours aligned to the active offset.
today=$(date -d "@$now" '+%Y-%m-%d' 2>/dev/null) || exit 1
hour_stamp=$(date -d "@$now" '+%Y-%m-%d %H:00:00 %z' 2>/dev/null) || exit 1
current_hour=$(date -d "$hour_stamp" +%s 2>/dev/null) || exit 1
oldest_hour=$((current_hour - 23 * 3600))
day_starts=$(
  i=6
  while [ "$i" -ge 0 ]; do
    date -d "$today -$i days 00:00:00" +%s || exit 1
    i=$((i - 1))
  done | jq -Rsc '[split("\n")[] | select(length > 0) | tonumber]'
) || exit 1
oldest_day=$(printf '%s' "$day_starts" | jq -r '.[0] // 0')
[ "$oldest_day" -gt 0 ] || exit 1
min_ts="$oldest_day"
[ "$oldest_hour" -lt "$min_ts" ] && min_ts="$oldest_hour"

# File mtime is only a prefilter; every event timestamp is checked below.
ref="$cache.ref.$$"
: > "$ref" 2>/dev/null || exit 1
touch -d "@$min_ts" "$ref" 2>/dev/null || exit 1

recent_logs() {
  [ -d "$1" ] || return 0
  find "$1" -name '*.jsonl' -newer "$ref" -print0 2>/dev/null
}

JQ_LIB='
def epoch(s):
  if (s | type) != "string" then null
  else
    (try (
      (s | capture("(?<sign>[+-])(?<h>[0-9]{2}):?(?<m>[0-9]{2})$")? // null) as $tz
      | ($tz | if . == null then 0
               else ((.h | tonumber) * 3600 + (.m | tonumber) * 60)
                    * (if .sign == "-" then -1 else 1 end) end) as $offset
      | (s | sub("\\.[0-9]+"; "") | sub("(Z|[+-][0-9]{2}:?[0-9]{2})$"; "")
           | strptime("%Y-%m-%dT%H:%M:%S") | mktime) - $offset
    ) catch null)
  end;
def token(n): if (n | type) == "number" and n > 0 then n else 0 end;
'

TAB=$(printf '\t')

claude_rows() {
  # Parse line-by-line with -R so one truncated line in an active session file
  # does not abort the rest of the batch. Keep the highest-token row per
  # (message.id, requestId) so multi-block streaming keeps the final count
  # while identical sidechain duplicates still collapse to one row.
  recent_logs "$claude_logs" | xargs -0 -r jq -Rrc --argjson minTs "$min_ts" "$JQ_LIB"'
    (try fromjson catch empty)
    | select(type == "object"
             and (.message | type) == "object"
             and (.message.usage | type) == "object"
             and .message.id != null
             and .timestamp != null)
    | epoch(.timestamp) as $ts
    | select($ts != null and $ts >= $minTs)
    | .message.usage as $u
    | [(.message.id + "|" + (.requestId // "")),
       $ts,
       (token($u.input_tokens) + token($u.output_tokens)
        + token($u.cache_creation_input_tokens) + token($u.cache_read_input_tokens)),
       (.message.model // "Unknown")]
    | @tsv
  ' 2>/dev/null \
  | awk -F"$TAB" '
      {
        k = $1; ts = $2 + 0; tok = $3 + 0
        if (!(k in best_tok) || tok > best_tok[k] || (tok == best_tok[k] && ts > best_ts[k])) {
          best_ts[k] = ts
          best_tok[k] = tok
          best_model[k] = $4
        }
      }
      END {
        for (k in best_tok)
          print best_ts[k] "\t" best_tok[k] "\t" best_model[k]
      }
    '
}

codex_rows() {
  # last_token_usage is the per-request delta. The most recent turn_context in
  # the same file is the recorded model for subsequent usage events; reset on
  # input_filename changes so one session never leaks its model into the next.
  recent_logs "$codex_logs" | xargs -0 -r jq -Rnrc --argjson minTs "$min_ts" "$JQ_LIB"'
    foreach inputs as $line (
      {file: null, model: "Unknown", row: null};
      (if input_filename != .file then {file: input_filename, model: "Unknown"} else . end)
      | ($line | try fromjson catch null) as $row
      | if ($row | type) == "object"
           and $row.type == "turn_context"
           and ($row.payload | type) == "object" then
          .model = ($row.payload.model // "Unknown")
        else . end
      | .row = $row;
      if (.row | type) == "object"
         and (.row.payload | type) == "object"
         and .row.payload.type == "token_count"
         and (.row.payload.info | type) == "object"
         and (.row.payload.info.last_token_usage | type) == "object"
         and .row.timestamp != null then
        epoch(.row.timestamp) as $ts
        | select($ts != null and $ts >= $minTs)
        | [$ts, token(.row.payload.info.last_token_usage.total_tokens), .model] | @tsv
      else empty end
    )
  ' 2>/dev/null
}

if [ "$has_flock" -eq 1 ]; then
  case "$provider" in
    claude) rows=$(claude_rows 9>&-) ;;
    codex) rows=$(codex_rows 9>&-) ;;
  esac
else
  case "$provider" in
    claude) rows=$(claude_rows) ;;
    codex) rows=$(codex_rows) ;;
  esac
fi
rm -f "$ref"
ref=""

out=$(printf '%s\n' "$rows" | jq -R -s \
  --arg provider "$provider" \
  --argjson now "$now" \
  --argjson oldestHour "$oldest_hour" \
  --argjson dayStarts "$day_starts" '
  reduce (split("\n")[] | select(length > 0) | split("\t")
          | {ts: (.[0] | tonumber), tokens: (.[1] | tonumber), model: (.[2] // "Unknown")}
          | select(.tokens > 0)) as $e (
    {
      hourly: [range(0; 24) | 0],
      daily: [range(0; ($dayStarts | length)) | 0],
      models: {}
    };
    (if $e.ts >= $oldestHour and $e.ts < ($oldestHour + 24 * 3600) then
       ((($e.ts - $oldestHour) / 3600) | floor) as $hi
       | .hourly[$hi] += $e.tokens
     else . end)
    | if $e.ts >= $dayStarts[0] and $e.ts <= $now then
        (reduce range(0; ($dayStarts | length)) as $i (
          0; if $e.ts >= $dayStarts[$i] then $i else . end
        )) as $di
        | .daily[$di] += $e.tokens
        | .models[$e.model] = ((.models[$e.model] // 0) + $e.tokens)
      else . end
  )
  | {
      captured_at: $now,
      provider: $provider,
      token_basis: "total",
      hourly: [range(0; 24) as $i
        | {start: ($oldestHour + $i * 3600), tokens: .hourly[$i]}],
      daily: [range(0; ($dayStarts | length)) as $i
        | {start: $dayStarts[$i], tokens: .daily[$i]}],
      models: (.models | to_entries
        | map({model: .key, tokens: .value})
        | sort_by(-.tokens, .model))
    }
') || exit 1
[ -n "$out" ] || exit 1

tmp="$cache.tmp.$$"
printf '%s' "$out" > "$tmp" && mv -f "$tmp" "$cache" || exit 1
tmp=""
printf '%s' "$out"
exit 0
