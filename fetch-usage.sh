#!/bin/sh
# Collect Claude Code and Codex usage limits, normalize them into one JSON blob,
# write it to the cache, and print it.
#
# Claude: reads the OAuth access token Claude Code already keeps on disk and asks
# the same usage endpoint the client itself uses. That endpoint allows only about
# two requests per five minutes, and Claude Code itself spends from the same
# budget, so a poll landing on a 429 is routine rather than exceptional.
#
# Codex: asks the local Codex app-server for the account's current ChatGPT
# rate-limit buckets. This is live and does not inspect session rollout logs.
#
# Output:
#   {captured_at, claude: {captured_at, plan,
#                          limits:[{label,pct,resets_at,window_secs}],
#                          spend: {pct,used_minor,limit_minor,currency,exponent,
#                                  limit_reached}|null}|null,
#                 codex:  {captured_at, plan, limits:[...],
#                          resets: [{title,expires_at}]|null}|null,
#                 claude_auth: "ok"|"expired"|"signed_out"}
#
# Args:
#   --notify | --no-notify        desktop alerts on a threshold crossing (default on)
#   --warn N   --crit N           crossing thresholds (default 70 and 90)
#   --notify-providers LIST       comma-separated providers to alert on (default claude,codex)
#   --force                       bypass MIN_AGE and fetch fresh data
#
# Env:
#   CACHE_FILE      cache path (default $XDG_CACHE_HOME/dms-ai-usage.json)
#   CLAUDE_CREDS    Claude Code credentials (default ~/.claude/.credentials.json)
#   CODEX_CMD       Codex executable (default codex)
#   CODEX_TIMEOUT   app-server response timeout in seconds (default 12)
#   MIN_AGE         seconds before a cached result is refetched (default 150)
#   MAX_STALE       seconds a failed provider keeps its previous entry (default 3600)
#
# Test seams, so tests/run.sh can exercise this without a network, a Claude
# install, or a Codex sign-in. Unset in normal use:
#   CLAUDE_USAGE_BODY    file holding a recorded usage response, instead of curl
#   CLAUDE_USAGE_STATUS  the HTTP status to pair with it (default 200)
#   CODEX_LIMITS_FILE    file holding a recorded app-server response
#
# Exit: 0 if at least one provider reported, 1 if neither did. A run where
#       neither reported keeps any still-fresh cached entries (pruning entries
#       past MAX_STALE) and leaves captured_at unbumped so the next run retries
#       immediately. The same holds one provider at a time: a provider that
#       failed keeps its previous entry, stale captured_at and all, until
#       MAX_STALE expires.
set -u

cache="${CACHE_FILE:-${XDG_CACHE_HOME:-$HOME/.cache}/dms-ai-usage.json}"
claude_creds="${CLAUDE_CREDS:-$HOME/.claude/.credentials.json}"
min_age="${MIN_AGE:-150}"
max_stale="${MAX_STALE:-3600}"
script_dir=$(CDPATH= cd -P "$(dirname "$0")" 2>/dev/null && pwd)
tab=$(printf '\t')

# Thresholds come from the widget rather than being declared twice; these are
# the fallbacks for a hand-run.
notify=1
warn_pct=70
crit_pct=90
force=0
notify_providers="claude,codex"
while [ $# -gt 0 ]; do
  case "$1" in
    --notify) notify=1 ;;
    --no-notify) notify=0 ;;
    --force) force=1 ;;
    --warn)
      if [ $# -ge 2 ]; then shift; warn_pct="$1"; fi
      ;;
    --crit)
      if [ $# -ge 2 ]; then shift; crit_pct="$1"; fi
      ;;
    --notify-providers)
      if [ $# -ge 2 ]; then shift; notify_providers="$1"; fi
      ;;
  esac
  shift
done
case "$warn_pct" in ''|*[!0-9]*) warn_pct=70 ;; esac
case "$crit_pct" in ''|*[!0-9]*) crit_pct=90 ;; esac
case "$min_age" in ''|*[!0-9]*) min_age=150 ;; esac
case "$max_stale" in ''|*[!0-9]*) max_stale=3600 ;; esac
[ "$force" -eq 1 ] && min_age=0

cache_dir=$(dirname "$cache")
mkdir -p "$cache_dir" 2>/dev/null
version_cache="$cache_dir/dms-ai-usage-claude-version"

tmp=""
codex_tmp=""
lock_dir=""
cleanup() {
  [ -n "$tmp" ] && rm -f "$tmp" 2>/dev/null
  [ -n "$codex_tmp" ] && rm -f "$codex_tmp" 2>/dev/null
  [ -n "$lock_dir" ] && rmdir "$lock_dir" 2>/dev/null
}
trap cleanup EXIT INT TERM

# Serialize fetch, carry-forward, cache write, and crossing notifications under
# one lock. Several bars on several screens can wake up together: the first
# fetches and updates the cache; the rest acquire the lock right behind it, hit
# the MIN_AGE cache check below, and exit without burning Claude's tight rate
# limit or overwriting a fresh snapshot with a stale carry-forward.
lock_file="$cache.lock"
has_flock=0
if command -v flock >/dev/null 2>&1 && exec 9>"$lock_file" 2>/dev/null; then
  has_flock=1
  flock -w 25 9 2>/dev/null || true
else
  lock="$cache.notify.lock"
  waited=0
  while ! mkdir "$lock" 2>/dev/null; do
    # A run killed between mkdir and rmdir would otherwise wedge every later
    # fetch, so a lock nothing has touched for a minute counts as abandoned.
    if [ -d "$lock" ] && [ -z "$(find "$lock" -maxdepth 0 -mmin -1 2>/dev/null)" ]; then
      rmdir "$lock" 2>/dev/null
      continue
    fi
    waited=$((waited + 1))
    if [ "$waited" -gt 150 ]; then
      break
    fi
    sleep 0.1
  done
  [ "$waited" -le 150 ] && lock_dir="$lock"
fi

now=$(date +%s)

# Serve a recent cache instead of re-hitting the network. Checked under the
# lock so waiters pick up what the winner just wrote.
if [ "$min_age" -gt 0 ] && [ -s "$cache" ]; then
  prev=$(jq -r '.captured_at // 0' "$cache" 2>/dev/null)
  case "$prev" in ''|*[!0-9]*) prev=0 ;; esac
  if [ "$prev" -gt 0 ] && [ $((now - prev)) -lt "$min_age" ]; then
    cat "$cache"
    # A snapshot with no providers in it is a cached *failure*. Still serve it
    # rather than re-hitting the network, but report it as one: exiting 0 here
    # would tell the caller the fetch succeeded and simply found nothing.
    jq -e '.claude != null or .codex != null' "$cache" >/dev/null 2>&1 || exit 1
    exit 0
  fi
fi

# `claude --version` starts the whole CLI (~250 MB resident for a tenth of a
# second) and this script runs every six minutes, so the answer is cached and
# recomputed only when the binary itself changes. Size and mtime of the resolved
# executable are enough to catch an upgrade.
claude_version() {
  bin=$(command -v claude 2>/dev/null) || return
  [ -n "$bin" ] || return

  stamp=$(stat -Lc '%s-%Y' "$bin" 2>/dev/null)
  if [ -n "$stamp" ] && [ -s "$version_cache" ]; then
    IFS='|' read -r cached_stamp cached_ver < "$version_cache" 2>/dev/null
    if [ "$cached_stamp" = "$stamp" ] && [ -n "$cached_ver" ]; then
      printf '%s' "$cached_ver"
      return
    fi
  fi

  if [ "$has_flock" -eq 1 ]; then
    ver=$(claude --version 2>/dev/null 9>&- | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
  else
    ver=$(claude --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
  fi
  [ -n "$ver" ] || return
  if [ -n "$stamp" ]; then
    tmp_ver="$version_cache.tmp.$$"
    printf '%s|%s\n' "$stamp" "$ver" > "$tmp_ver" 2>/dev/null \
      && mv -f "$tmp_ver" "$version_cache" 2>/dev/null
  fi
  printf '%s' "$ver"
}

# Shared jq helpers: ISO-8601 (with optional fraction and UTC or numeric offset)
# -> UTC epoch seconds. Null and malformed strings pass through as null rather
# than aborting the conversion.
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
'

# Claude Code's access token sits on disk with an expiry (eight hours in
# practice) and only the CLI itself can renew it, from a refresh token this
# script deliberately leaves alone. Read token, plan, and expiry in one jq pass
# so they stay consistent if Claude Code refreshes the file concurrently.
claude_auth=signed_out
claude_token=""
claude_plan=""
claude_exp=0
if [ -r "$claude_creds" ]; then
  creds_tsv=$(jq -r '
    .claudeAiOauth as $o
    | ($o.accessToken // "") as $tok
    | (if ($o.expiresAt | type) == "number" then ($o.expiresAt / 1000 | floor) else 0 end) as $exp
    | ($o.subscriptionType // "" | tostring) as $t
    | (if $t == "" or $t == "null" then ""
       else ($t[:1] | ascii_upcase) + $t[1:]
            + (($o.rateLimitTier // "" | tostring
                | capture("_(?<n>[0-9]+)x$").n // null)
               | if . == null then "" else " " + . + "x" end)
       end) as $plan
    | [$tok, ($exp | tostring), $plan] | @tsv
  ' "$claude_creds" 2>/dev/null)
  if [ -n "$creds_tsv" ]; then
    claude_token=$(printf '%s' "$creds_tsv" | cut -f1)
    claude_exp=$(printf '%s' "$creds_tsv" | cut -f2)
    claude_plan=$(printf '%s' "$creds_tsv" | cut -f3)
  fi
fi
case "$claude_exp" in ''|*[!0-9]*) claude_exp=0 ;; esac
if [ -n "$claude_token" ]; then
  # A missing expiresAt reads as 0, which is not an expiry in 1970 but an
  # unknown one; let the request itself settle those.
  if [ "$claude_exp" -gt 0 ] && [ "$claude_exp" -le "$now" ]; then
    claude_auth=expired
  else
    claude_auth=ok
  fi
fi

# Answers into claude_result, and may downgrade claude_auth. Called plainly
# rather than through a command substitution, so that downgrade outlives it.
claude_result=null
claude_usage() {
  claude_result=null
  [ "$claude_auth" = ok ] || return

  if [ -n "${CLAUDE_USAGE_BODY:-}" ]; then
    body=$(cat "$CLAUDE_USAGE_BODY" 2>/dev/null)
    status="${CLAUDE_USAGE_STATUS:-200}"
  else
    ver=$(claude_version)
    nl='
'
    # Pass the bearer header via curl's stdin config (-K -) so the OAuth token
    # never appears in /proc/<pid>/cmdline.
    if [ "$has_flock" -eq 1 ]; then
      body=$(jq -rn --arg h "Authorization: Bearer $claude_token" '"header = " + ($h | @json)' \
        | curl -s -m 10 -w "$nl%{http_code}" -K - \
          -H "anthropic-beta: oauth-2025-04-20" \
          -H "User-Agent: claude-code/${ver:-2.1.0}" \
          https://api.anthropic.com/api/oauth/usage 2>/dev/null 9>&-)
    else
      body=$(jq -rn --arg h "Authorization: Bearer $claude_token" '"header = " + ($h | @json)' \
        | curl -s -m 10 -w "$nl%{http_code}" -K - \
          -H "anthropic-beta: oauth-2025-04-20" \
          -H "User-Agent: claude-code/${ver:-2.1.0}" \
          https://api.anthropic.com/api/oauth/usage 2>/dev/null)
    fi
    status=${body##*"$nl"}
    body=${body%"$nl"*}
  fi

  # A token the server turns down is expired in the only sense that matters
  # here, whether or not its recorded expiry has come round: a revoked or
  # rotated one lands identically, and the same new session fixes all three.
  case "$status" in
    401|403) claude_auth=expired; return ;;
  esac

  # A usage response is an object with a five_hour block; error bodies are not.
  printf '%s\n' "$body" | jq -e 'type == "object" and has("five_hour")' >/dev/null 2>&1 || return

  claude_result=$(printf '%s\n' "$body" | jq -c --argjson now "$now" --arg plan "$claude_plan" "$JQ_LIB"'
    # window_secs is what the widget projects pace against. This endpoint never
    # states it, but the name of each block is its length.
    def lim(b; n; w):
      if b == null or (b.utilization | type) != "number" then empty
      else {label: n, pct: (b.utilization | floor), resets_at: epoch(b.resets_at),
            window_secs: w} end;

    # Overage credits, for accounts that have them switched on. Money is not a
    # rate-limit window (it has a cap and no reset this response knows about),
    # so it rides beside limits rather than inside them, and stays null when the
    # account has no credits enabled.
    #
    # Amounts are minor units (858 = $8.58) with their own exponent, because
    # that is how both blocks state them and a currency with no decimal place
    # would not survive the round trip through a float.
    def pct_of(used; limit): if limit == null or limit <= 0 then 0
                             else used * 100 / limit end;
    def spend_block:
      (.spend // {}) as $s | (.extra_usage // {}) as $x
      | if $s.enabled == true and ($s.used.amount_minor | type) == "number" then
          {pct: (($s.percent // pct_of($s.used.amount_minor; $s.limit.amount_minor)) | floor),
           used_minor: $s.used.amount_minor,
           limit_minor: ($s.limit.amount_minor // 0),
           currency: ($s.used.currency // "USD"),
           exponent: ($s.used.exponent // 2),
           limit_reached: (($x.spend_limit_reached // false)
                           or ($s.severity == "limit_reached"))}
        # The older block, and still the only one to name the cap as monthly.
        elif $x.is_enabled == true and ($x.used_credits | type) == "number" then
          {pct: (($x.utilization // pct_of($x.used_credits; $x.monthly_limit)) | floor),
           used_minor: ($x.used_credits | floor),
           limit_minor: ($x.monthly_limit // 0),
           currency: ($x.currency // "USD"),
           exponent: ($x.decimal_places // 2),
           limit_reached: ($x.spend_limit_reached // false)}
        else null end;

    # Weekly limits held to one model (or surface) appear only in the limits
    # list, not as top-level blocks like five_hour and seven_day: the older
    # seven_day_opus/seven_day_sonnet blocks now come back null. Each is named
    # the way the Codex buckets are, "Weekly · <scope>".
    def scope_name(s):
      (s.model.display_name
       // (s.surface | if type == "object" then .display_name
                      elif type == "string" then . else null end)
       // "Scoped");
    def scoped_limits:
      [(.limits | if type == "array" then .[] else empty end)
       | select(.kind == "weekly_scoped" and (.percent | type) == "number")
       | {label: ("Weekly · " + scope_name(.scope // {})),
          pct: (.percent | floor), resets_at: epoch(.resets_at),
          window_secs: 604800}]
      | unique_by(.label);

    {captured_at: $now,
     limits: ([lim(.five_hour; "5-hour"; 18000), lim(.seven_day; "Weekly"; 604800)]
              + scoped_limits),
     plan: (if $plan == "" then null else $plan end),
     spend: spend_block}
    | select((.limits | length) > 0 or .spend != null)
  ' 2>/dev/null)
  [ -n "$claude_result" ] || claude_result=null
}

codex_usage() {
  if [ -n "${CODEX_LIMITS_FILE:-}" ]; then
    response=$(cat "$CODEX_LIMITS_FILE" 2>/dev/null) || { printf 'null\n'; return; }
  else
    command -v bash >/dev/null 2>&1 || { printf 'null\n'; return; }
    [ -n "$script_dir" ] || { printf 'null\n'; return; }
    response=$(bash "$script_dir/fetch-codex-limits.sh" 2>/dev/null) || { printf 'null\n'; return; }
  fi
  [ -n "$response" ] || { printf 'null\n'; return; }

  printf '%s\n' "$response" | jq -c --argjson now "$now" '
    def win(m): if m == null then "Limit"
                elif m == 10080 then "Weekly"
                elif m >= 1440 then ((m / 1440 | floor | tostring) + "-day")
                elif m >= 60 then ((m / 60 | floor | tostring) + "-hour")
                else ((m | tostring) + "-min") end;
    def limit_label(n; m): win(m) as $window
      | if n == null or n == "" or n == "codex" then $window
        else (n + " · " + $window) end;
    def lim(b; n):
      if b == null or (b.usedPercent | type) != "number" then empty
      else {label: limit_label(n; b.windowDurationMins),
            pct: (b.usedPercent | floor),
            resets_at: b.resetsAt,
            window_secs: (if (b.windowDurationMins | type) == "number"
                          then b.windowDurationMins * 60 else null end)} end;
    # planType is a raw id ("plus", "prolite"). The names for the ones that
    # do not title-case cleanly are the labels Codex itself shows (0.171.0):
    # the three Pro tiers go by price. Anything else is title-cased word by
    # word.
    def plan_name(p):
      if p == null or p == "" then null
      else ({pro: "Pro 200", prolite: "Pro 100", promax: "Pro 500",
             enterprise_cbp_automation: "Enterprise (Automation)",
             edu_pro: "Edu Pro", edu: "Education"}[p | ascii_downcase]
            // (p | tostring | split("_")
                | map(select(length > 0) | (.[:1] | ascii_upcase) + .[1:])
                | join(" ")))
      end;
    .result as $result
    | (if (($result.rateLimitsByLimitId // {}) | length) > 0
       then [$result.rateLimitsByLimitId[]]
       elif $result.rateLimits != null then [$result.rateLimits]
       else [] end) as $buckets
    # Free resets the account has been granted and not yet spent. Each one
    # wipes the limits on demand and lapses on its own date, so the expiry is
    # the part worth carrying; the soonest goes first because it is the one to
    # use first. Null rather than [] when the response has no such block, so
    # an app-server too old to say stays distinguishable from an account that
    # simply has none.
    | ($result.rateLimitResetCredits // null) as $reset_credits
    | {captured_at: $now,
       plan: plan_name($result.rateLimits.planType
                       // ($buckets | map(.planType) | map(select(. != null)) | first)
                       // null),
       limits: [$buckets[]
                | . as $bucket
                | ($bucket.limitName // $bucket.limitId) as $name
                | lim($bucket.primary; $name),
                  lim($bucket.secondary; $name)],
       resets: (if $reset_credits == null then null
                else [($reset_credits.credits // [])[]
                      | select((.status // "available") == "available"
                               and (.expiresAt == null or .expiresAt > $now))
                      | {title: (.title // "Reset"), expires_at: .expiresAt}]
                     | sort_by(.expires_at == null, .expires_at) end)}
    | select(.limits | length > 0)
  ' 2>/dev/null || printf 'null\n'
}

# Fetch both providers in parallel so worst-case wall time stays bounded by
# max(curl, codex) rather than their sum. Claude runs in the foreground so any
# 401/403 claude_auth downgrade stays in this shell.
codex_tmp="$cache.codex.$$"
if [ "$has_flock" -eq 1 ]; then
  ( exec 9>&-; codex_usage > "$codex_tmp" ) &
else
  ( codex_usage > "$codex_tmp" ) &
fi
codex_pid=$!

claude_usage
c=$claude_result

wait "$codex_pid" 2>/dev/null || true
x=$(cat "$codex_tmp" 2>/dev/null)
rm -f "$codex_tmp"
codex_tmp=""
[ -n "$x" ] || x=null

# Neither provider answered. Keep any previous entries still inside MAX_STALE,
# prune ones that have aged past it, and stamp the fresh claude_auth verdict.
# captured_at stays where it was (or drops to 0 if nothing remains), so the next
# run retries immediately instead of sitting out the min_age window.
if [ "$c" = null ] && [ "$x" = null ]; then
  if [ -s "$cache" ]; then
    stamped=$(jq -c --arg auth "$claude_auth" --argjson now "$now" --argjson max "$max_stale" '
      def keep(e): if e != null and ($now - (e.captured_at // 0)) <= $max then e else null end;
      .claude = keep(.claude)
      | .codex = keep(.codex)
      | .claude_auth = $auth
      | if .claude == null and .codex == null then .captured_at = 0 else . end
    ' "$cache" 2>/dev/null)
    if [ -n "$stamped" ]; then
      tmp="$cache.tmp.$$"
      printf '%s' "$stamped" > "$tmp" && mv -f "$tmp" "$cache"
      tmp=""
      printf '%s' "$stamped"
    else
      cat "$cache"
    fi
  else
    # Cold cache with no answering providers: write captured_at: 0 so retries
    # are not blocked by MIN_AGE, while still delivering claude_auth (such as
    # an expired token) to the widget.
    empty=$(jq -n --arg auth "$claude_auth" \
      '{captured_at: 0, claude: null, codex: null, claude_auth: $auth}')
    if [ -n "$empty" ]; then
      tmp="$cache.tmp.$$"
      printf '%s' "$empty" > "$tmp" && mv -f "$tmp" "$cache"
      tmp=""
      printf '%s' "$empty"
    fi
  fi
  exit 1
fi

# One provider answered and the other did not: carry the last good entry forward
# up to MAX_STALE, keeping its older captured_at so the UI labels its real age.
# Running this inside the lock guarantees a slower failing fetch cannot read an
# older cache snapshot and overwrite a winner's fresh numbers.
prev_entry() {
  [ -s "$cache" ] || { printf 'null\n'; return; }
  jq -c --arg key "$1" --argjson now "$now" --argjson max "$max_stale" \
    '.[$key] // null | select(. != null and $now - (.captured_at // 0) <= $max) // null' \
    "$cache" 2>/dev/null || printf 'null\n'
}

before=$(jq -c . "$cache" 2>/dev/null) || before=null
[ -n "$before" ] || before=null

if [ "$c" = null ]; then c=$(prev_entry claude); [ -n "$c" ] || c=null; fi
if [ "$x" = null ]; then x=$(prev_entry codex);  [ -n "$x" ] || x=null; fi

out=$(jq -n --argjson now "$now" --argjson claude "$c" --argjson codex "$x" \
  --arg auth "$claude_auth" \
  '{captured_at: $now, claude: $claude, codex: $codex, claude_auth: $auth}') || exit 1

countdown() {
  [ "${1:-0}" -gt 0 ] 2>/dev/null || return 0
  seconds=$(($1 - now))
  [ "$seconds" -gt 0 ] || { printf 'now'; return 0; }
  days=$((seconds / 86400))
  hours=$(((seconds % 86400) / 3600))
  minutes=$(((seconds % 3600) / 60))
  if [ "$days" -gt 0 ]; then printf '%dd %dh' "$days" "$hours"
  elif [ "$hours" -gt 0 ]; then printf '%dh %dm' "$hours" "$minutes"
  else
    [ "$minutes" -lt 1 ] && minutes=1
    printf '%dm' "$minutes"
  fi
}

# Announce a bucket that has just crossed a threshold on the way up, and nothing
# else. A bucket with no previous reading seeds silently; a window that rolls
# over drops to zero and re-arms the alert; jumping past both thresholds reports
# the higher one only.
notify_crossings() {
  [ "$notify" -eq 1 ] || return 0
  command -v notify-send >/dev/null 2>&1 || return 0

  jq -rn --argjson before "$1" --argjson after "$2" \
         --argjson warn "$warn_pct" --argjson crit "$crit_pct" \
         --arg providers "$notify_providers" '
    def provider_on($enabled; $p): ($enabled | index($p)) != null;
    def spend_pct(s): if s.limit_reached == true then 100 else (s.pct // 0) end;
    def buckets($snap):
      [($snap.claude.limits // [])[]
       | {key: ("claude|" + .label), provider: "claude",
          name: ("Claude " + .label), pct: .pct, resets_at: .resets_at}]
      + [($snap.codex.limits // [])[]
         | {key: ("codex|" + .label), provider: "codex",
            name: ("Codex " + .label), pct: .pct, resets_at: .resets_at}]
      # Credits have a cap and no reset, so they cross once and stay crossed
      # until the account tops up. A reached cap counts as 100 regardless of
      # the reported percentage, matching the bar pill.
      + (if $snap.claude.spend == null then []
         else [{key: "claude|credits", provider: "claude",
                name: "Claude credits", pct: spend_pct($snap.claude.spend),
                resets_at: null}] end);

    ($providers | split(",") | map(select(length > 0))) as $enabled
    | (buckets($before) | INDEX(.key)) as $was
    | buckets($after)[]
    | select(provider_on($enabled; .provider))
    | . as $now
    | ($was[$now.key] // null) as $then
    | select($then != null)
    | ([$crit, $warn] | map(select($then.pct < . and $now.pct >= .)) | first) as $level
    | select($level != null)
    | [$level, $now.provider, $now.name, $now.pct, ($now.resets_at // 0)] | @tsv
  ' 2>/dev/null | while IFS="$tab" read -r level provider name pct reset; do
    [ -n "$name" ] || continue
    urgency=normal
    [ "$level" = "$crit_pct" ] && urgency=critical
    summary="$name at ${pct}% used"
    when=$(countdown "$reset")
    if [ "$when" = "now" ]; then
      body="Resets now"
    elif [ -n "$when" ]; then
      body="Resets in $when"
    else
      body=""
    fi
    icon="$script_dir/assets/notify/$provider.svg"
    [ -f "$icon" ] || icon="$script_dir/assets/$provider.svg"
    if [ "$has_flock" -eq 1 ]; then
      if [ -f "$icon" ]; then
        notify-send -a "AI Usage" -u "$urgency" -i "$icon" -- "$summary" "$body" 2>/dev/null 9>&-
      else
        notify-send -a "AI Usage" -u "$urgency" -- "$summary" "$body" 2>/dev/null 9>&-
      fi
    else
      if [ -f "$icon" ]; then
        notify-send -a "AI Usage" -u "$urgency" -i "$icon" -- "$summary" "$body" 2>/dev/null
      else
        notify-send -a "AI Usage" -u "$urgency" -- "$summary" "$body" 2>/dev/null
      fi
    fi
  done
  return 0
}

tmp="$cache.tmp.$$"
printf '%s' "$out" > "$tmp" && mv -f "$tmp" "$cache"
tmp=""
notify_crossings "$before" "$out"

printf '%s' "$out"
exit 0
