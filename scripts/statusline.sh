#!/bin/bash
# Ultra Claude statusline — displays prompt info + persists usage data per account for the dashboard.
# Installed by /uc:setup. Configured via settings.json: statusLine.command

# Source shared library
source "$HOME/.claude/ultra/lib.sh"

# PERFORMANCE: this runs on every refresh tick in every open session, so the tick path
# must stay at two external processes (cat and the jq below). Use bash builtins for everything else.

# Read JSON input from stdin
# cat, not $(</dev/stdin): Claude Code passes a socket, which cannot be reopened via /dev/stdin.
input=$(cat)

# One value per line, "" when missing. Each field is guarded so one malformed field cannot blank the rest.
fields=()
mapfile -t fields < <(jq -r '
  def g(f): (try f catch null) // "";
  g(.session_id), g(.cost.total_cost_usd), g(.model.display_name),
  g(.context_window.used_percentage), g(.context_window.context_window_size),
  g(.rate_limits.five_hour.used_percentage), g(.rate_limits.seven_day.used_percentage),
  ((try .workspace.current_dir catch null) // g(.cwd))
' 2>/dev/null <<< "$input")
session_id="${fields[0]}"
cost_usd="${fields[1]}"
model_raw="${fields[2]}"
used="${fields[3]}"
max_ctx="${fields[4]}"
rl_5h="${fields[5]}"
rl_7d="${fields[6]}"
cwd="${fields[7]}"

# --- Location ---
[ -z "$cwd" ] && cwd=$PWD
project="${cwd%/}"
project="${project##*/}"
[ -z "$project" ] && project="/"

# --- Resolve identity from session file ---
# These files are written by our own hooks; account_id is a slug and email needs no JSON unescaping.
email=""
account_id=""
account_json="{}"

if [ -n "$session_id" ]; then
  session_file="${cwd}/.claude/ultra/sessions/${session_id}.json"
  if [ -f "$session_file" ]; then
    [[ "$(<"$session_file")" =~ \"account_id\"[[:space:]]*:[[:space:]]*\"([^\"]*)\" ]] && account_id="${BASH_REMATCH[1]}"
    account_file="${ACCOUNTS_DIR}/${account_id}.json"
    if [ -n "$account_id" ] && [ -f "$account_file" ]; then
      account_json=$(<"$account_file")
      [[ "$account_json" =~ \"email\"[[:space:]]*:[[:space:]]*\"([^\"]*)\" ]] && email="${BASH_REMATCH[1]}"
    fi
  fi
fi

# --- Detect new response vs stale refresh tick ---
# cost changes = new API response with fresh rate limit data. No cost change = refresh tick with stale data.
# State file format: see "Cache state tracking" below.
is_new_response=false
state_file=""
has_state=false
if [ -n "$session_id" ]; then
  state_file="/tmp/uc-sl-${session_id}"
  if [ -f "$state_file" ]; then
    has_state=true
    IFS='|' read -r prev_response_ts prev_cost prev_used prev_model prev_model_raw prev_5h prev_7d prev_email < "$state_file"
  fi
  if [ -n "$cost_usd" ]; then
    if [ "$has_state" = false ] || [ "$cost_usd" != "$prev_cost" ]; then
      is_new_response=true
    fi
  fi
fi

# --- Persist usage data keyed by account_id ---
# Only write on new API responses — stale refresh ticks would overwrite fresh data from other sessions.
usage_file="$HOME/.claude/ultra/usage-status.json"
usage_log="$HOME/.claude/ultra/usage-status.log"
TZ=UTC printf -v log_ts '%(%Y-%m-%dT%H:%M:%SZ)T' -1
if [ -n "$session_id" ] && [ -n "$account_id" ] && [ "$is_new_response" = true ]; then
  snippet=$(echo "$input" | jq -c \
    --arg account_id "$account_id" \
    --arg email "$email" \
    --argjson account "$account_json" \
    '
    # Normalize resets_at: ensure it is always an epoch integer (not ISO string)
    def epoch_int: if type == "string" then (. | strptime("%Y-%m-%dT%H:%M:%SZ") | mktime) elif type == "number" then (. | floor) else . end;
    {
      account_id: $account_id,
      email: $email,
      orgName: (if $account.orgName == "" then null else $account.orgName end),
      subscriptionType: (if $account.subscriptionType == "" then null else $account.subscriptionType end),
      source_session_id: .session_id,
      model: .model.display_name,
      context_used: .context_window.used_percentage,
      cost_usd: .cost.total_cost_usd,
      rate_limits: (.rate_limits | {
        five_hour: { used_percentage: .five_hour.used_percentage, resets_at: (.five_hour.resets_at | epoch_int) },
        seven_day: { used_percentage: .seven_day.used_percentage, resets_at: (.seven_day.resets_at | epoch_int) }
      }),
      updated_at: (now | todate)
    }' 2>/dev/null)
  if [ -n "$snippet" ] && [ "$snippet" != "null" ]; then
    printf '[%s] WRITE session=%s account=%s 5h=%s 7d=%s\n' \
      "$log_ts" \
      "$session_id" \
      "$account_id" \
      "${rl_5h:-null}" \
      "${rl_7d:-null}" \
      >> "$usage_log" 2>/dev/null
    (
      flock -w 2 9 || exit 0
      if [ -f "$usage_file" ]; then
        jq -c --arg key "$account_id" \
          --argjson new "$snippet" \
          '
          .accounts //= {} |
          .accounts[$key] = $new |
          .updated_at = (now | todate)
          ' \
          "$usage_file" \
          > "${usage_file}.tmp" 2>/dev/null && mv "${usage_file}.tmp" "$usage_file"
      else
        echo "$snippet" | jq -c --arg key "$account_id" \
          '{accounts: {($key): .}, updated_at: (now | todate)}' \
          > "$usage_file" 2>/dev/null
      fi
    ) 9>"${usage_file}.lock"
  fi
elif [ -n "$session_id" ] && [ -n "$account_id" ] && [ "$is_new_response" = false ]; then
  printf '[%s] SKIP  session=%s account=%s 5h=%s 7d=%s\n' \
    "$log_ts" \
    "$session_id" \
    "$account_id" \
    "${rl_5h:-null}" \
    "${rl_7d:-null}" \
    >> "$usage_log" 2>/dev/null
fi

# --- Self-rotate the debug log: cap at ~1MB, keep the recent tail ---
# Checked on ~1 in 50 runs: the size check costs a process.
if [ $((RANDOM % 50)) -eq 0 ] && [ -f "$usage_log" ] && [ "$(stat -c %s "$usage_log" 2>/dev/null || echo 0)" -gt 1048576 ]; then
  (
    flock -n 9 || exit 0
    tail -n 2000 "$usage_log" > "${usage_log}.tmp" 2>/dev/null && mv "${usage_log}.tmp" "$usage_log"
  ) 9>"${usage_log}.lock"
fi

# --- Model family ---
model=""
case "${model_raw,,}" in
  *opus*)   model="opus" ;;
  *sonnet*) model="sonnet" ;;
  *haiku*)  model="haiku" ;;
  *fable*)  model="fable" ;;
  *)        model="$model_raw" ;;
esac

# --- Cache state tracking ---
# State file: pipe-delimited to handle spaces in model_raw.
# Format: response_ts|cost_usd|used|model|model_raw|rl_5h|rl_7d|email
# response_ts only updates when cost changes (= new response), NOT on refresh ticks.
cache_warm=false
gap=0

if [ -n "$session_id" ]; then
  printf -v now '%(%s)T' -1

  if [ "$has_state" = true ]; then
    if [ -n "$cost_usd" ] && [ "$cost_usd" != "$prev_cost" ]; then
      printf '%s' "${now}|${cost_usd}|${used}|${model}|${model_raw}|${rl_5h}|${rl_7d}|${email}" > "$state_file"
      gap=0
    else
      gap=$((now - prev_response_ts))
      [ -z "$used" ] && used="$prev_used"
      [ -z "$model" ] && model="$prev_model"
      [ -z "$model_raw" ] && model_raw="$prev_model_raw"
      [ -z "$rl_5h" ] && rl_5h="$prev_5h"
      [ -z "$rl_7d" ] && rl_7d="$prev_7d"
      [ -z "$email" ] && email="$prev_email"
    fi
  else
    printf '%s' "${now}|${cost_usd}|${used}|${model}|${model_raw}|${rl_5h}|${rl_7d}|${email}" > "$state_file"
    gap=0
  fi

  [ "$gap" -lt 300 ] && cache_warm=true
fi

# --- Model display (after state restore so model_raw is populated on stale ticks) ---
model_version=""
[[ "$model_raw" =~ [0-9]+(\.[0-9]+)? ]] && model_version="${BASH_REMATCH[0]}"
model_display="$model"
[ -n "$model_version" ] && model_display="${model} ${model_version}"

# --- Weight bar ---
weight_bar=""
w_int=0
if [ -n "$used" ] && [ -n "$model" ]; then
  # Authoritative window size from Claude Code (200000, or 1000000 with extended context).
  # Never infer it from display_name alone: Sonnet 5 runs 1M natively and carries no
  # "(1M context)" marker, so the name heuristic under-reports it 5x. Heuristic is fallback only.
  case "$max_ctx" in
    ''|*[!0-9]*)
      max_ctx=200000
      case "${model_raw}" in *1[Mm]*|*1,000*|*[Ff]able*|*[Ss]onnet\ 5*) max_ctx=1000000 ;; esac
      ;;
  esac

  # Model price factor, in hundredths
  case "$model" in
    opus)   mf=500 ;;
    sonnet) mf=100 ;;
    haiku)  mf=27 ;;
    fable)  mf=1000 ;;
    *)      mf=100 ;;
  esac

  cf=10; [ "$cache_warm" = true ] && cf=1

  # w_int = 100 * (used/100) * (max_ctx/1M) * mf * cf, rounded; used and mf are scaled by 100 here.
  printf -v used_x100 '%.2f' "$used" 2>/dev/null
  used_x100="${used_x100/./}"
  w_int=$(( (10#$used_x100 * max_ctx * mf * cf + 5000000000) / 10000000000 ))
  if   [ "$w_int" -ge 500 ]; then weight_bar="▇"
  elif [ "$w_int" -ge 200 ]; then weight_bar="▅"
  elif [ "$w_int" -ge 50  ]; then weight_bar="▃"
  elif [ "$w_int" -ge 10  ]; then weight_bar="▂"
  else                             weight_bar="▁"
  fi
fi

# --- Colors ---
reset="\033[0m"
bold="\033[1m"
cyan="\033[36m"
green="\033[32m"
yellow="\033[33m"
red="\033[31m"
dim="\033[2m"

# Sets pct (rounded value) and c (its color) without a subshell.
pct_color() {
  printf -v pct '%.0f' "$1" 2>/dev/null
  if [ "$pct" -ge 90 ] 2>/dev/null; then c="$red"
  elif [ "$pct" -ge 70 ] 2>/dev/null; then c="$yellow"
  else c="$green"; fi
}

# --- Left side: email project ---
left=""
[ -n "$email" ] && left="${dim}${email}${reset}  "
left="${left}${cyan}${project}${reset}"

# --- Right side: model + context + cache + weight + rate limits ---
right=""
if [ -n "$model" ]; then
  right="${dim}[${model_display}]${reset}"
fi
if [ -n "$used" ]; then
  pct_color "$used"
  right="${right}  ${dim}ctx:${reset}${c}${pct}%${reset}"
fi

# Cache indicator — pie chart depletes over 5 min: ● → ◕ → ◑ → ◔ → ○
if [ -n "$state_file" ]; then
  if [ "$cache_warm" = true ]; then
    if   [ "$gap" -lt 75  ]; then pie="●"
    elif [ "$gap" -lt 150 ]; then pie="◕"
    elif [ "$gap" -lt 225 ]; then pie="◑"
    else                          pie="◔"
    fi
    pie_color="$green"
    [ "$gap" -ge 180 ] && pie_color="$yellow"
    right="${right}  ${pie_color}${pie}${reset}"
  else
    right="${right}  ${red}○${reset}"
  fi
fi

# Weight bar
if [ -n "$weight_bar" ]; then
  if   [ "$w_int" -ge 500 ]; then wc="$red"
  elif [ "$w_int" -ge 50  ]; then wc="$yellow"
  else                             wc="$green"
  fi
  right="${right} ${wc}\$${weight_bar}${reset}"
fi

if [ -n "$rl_5h" ]; then
  pct_color "$rl_5h"
  right="${right}  ${dim}5h:${reset}${c}${pct}%${reset}"
fi
if [ -n "$rl_7d" ]; then
  pct_color "$rl_7d"
  right="${right}  ${dim}7d:${reset}${c}${pct}%${reset}"
fi

# --- Output ---
printf "%b  %b" "$left" "$right"
