#!/bin/bash
# Grok Build CLI status line. Receives session JSON on stdin, prints 2 status
# rows to stdout. Ported from ~/.cursor/statusline.sh and adapted to Grok's
# JSON contract (see ~/.grok/docs/user-guide/25-status-line.md):
#   - Line 1: [session_name] · model (+ effort) · cwd · jj change/bookmarks
#             (git branch fallback) · clickable open PR badge · running turn timer
#   - Line 2: smart-window bar (50% of model window, capped at 400k) · session cost
#
# Grok kills background jobs when the script exits, so PR lookups run
# synchronously with a short cache + `refresh_interval` trigger instead of `&`.
# `-e` is omitted so a hiccup never blanks the status line.
set -uo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:/home/linuxbrew/.linuxbrew/bin:/usr/bin:/bin:${PATH:-}"

payload=$(cat)
command -v jq >/dev/null 2>&1 || exit 0

MODEL="?" EFFORT="" CWD="" BRANCH="" WT="" TOKENS="0" WIN="0" USED_PCT="0"
SESSION="" COST_USD="" TURN_START="" TRIGGER="state"

sep=$'\037'
IFS="$sep" read -r MODEL EFFORT CWD BRANCH WT TOKENS WIN USED_PCT SESSION COST_USD TURN_START TRIGGER < <(
  printf '%s' "$payload" | jq -j --arg s "$sep" '
    [ (.model.display_name // "?")
    , (.effort.level // "")
    , (.workspace.current_dir // .cwd // "")
    , (.workspace.branch // "")
    , (.worktree.name // "")
    , (.context_window.context_tokens // 0 | floor | tostring)
    , (.context_window.context_window_size // 0 | floor | tostring)
    , (.context_window.used_percentage // 0 | floor | tostring)
    , (.session_name // "" | gsub("[[:cntrl:]]"; " "))
    , (if .cost.total_cost_usd != null then (.cost.total_cost_usd | tostring) else "" end)
    , (if .turn.started_at_ms != null then (.turn.started_at_ms | floor | tostring) else "" end)
    , (.trigger // "state")
    ] | join($s)' 2>/dev/null
) || true

MODEL=${MODEL:-?}
TOKENS=${TOKENS:-0}
WIN=${WIN:-0}
USED_PCT=${USED_PCT:-0}
TRIGGER=${TRIGGER:-state}

# Prefer live context_tokens; if missing, reverse from used_percentage * window.
if [ "${TOKENS:-0}" -eq 0 ] 2>/dev/null && [ "${USED_PCT:-0}" -gt 0 ] 2>/dev/null && [ "${WIN:-0}" -gt 0 ] 2>/dev/null; then
  TOKENS=$(( USED_PCT * WIN / 100 ))
fi

# Drop effort suffix if display_name already contains it (case-insensitive).
if [ -n "${EFFORT:-}" ]; then
  _model_lc=$(printf '%s' "$MODEL" | tr '[:upper:]' '[:lower:]')
  _effort_lc=$(printf '%s' "$EFFORT" | tr '[:upper:]' '[:lower:]')
  case "$_model_lc" in
    *"$_effort_lc"*) EFFORT="" ;;
  esac
  unset _model_lc _effort_lc
fi

# Colors
R=$'\033[0m'; DIM=$'\033[90m'; BOLD=$'\033[1m'
CYAN=$'\033[36m'; BLUE=$'\033[34m'; GREEN=$'\033[32m'
MAGENTA=$'\033[35m'; YELLOW=$'\033[33m'; RED=$'\033[31m'

# --- VCS: jj change + bookmarks, fall back to git branch ---
# --ignore-working-copy so the status line never triggers a working-copy snapshot.
VCS=""
pr_heads=""
add_pr_head() {
  _h=${1%\*}
  [ -n "$_h" ] || return 0
  case "$_h" in master|main|trunk) return 0 ;; esac
  case ",$pr_heads," in *",$_h,"*) return 0 ;; esac
  pr_heads="${pr_heads:+$pr_heads,}$_h"
}

if [ -n "$CWD" ]; then
  jj_raw=$(cd "$CWD" 2>/dev/null && command -v jj >/dev/null 2>&1 && jj log -r @ \
    --no-graph --ignore-working-copy \
    -T 'change_id.shortest(6) ++ "\n" ++ bookmarks.join(",") ++ "\n" ++ bookmarks.map(|b| b.name()).join(",")' \
    2>/dev/null) || true
  if [ -n "$jj_raw" ]; then
    jj_id=""; jj_bms_disp=""; jj_bms=""
    {
      IFS= read -r jj_id
      IFS= read -r jj_bms_disp
      IFS= read -r jj_bms
    } <<EOF
$jj_raw
EOF
    VCS=${jj_id:-}
    [ -n "${jj_bms_disp:-}" ] && VCS="${VCS} ${jj_bms_disp}"
    _rest=${jj_bms:-}
    while [ -n "${_rest:-}" ]; do
      _h=${_rest%%,*}
      if [ "$_rest" = "$_h" ]; then _rest=""; else _rest=${_rest#*,}; fi
      add_pr_head "$_h"
    done
  fi
  if [ -z "$VCS" ]; then
    _b=${BRANCH:-}
    [ -z "$_b" ] && _b=$(cd "$CWD" 2>/dev/null && git branch --show-current 2>/dev/null)
    [ -n "$_b" ] && VCS="git:$_b"
    add_pr_head "$_b"
  else
    add_pr_head "$BRANCH"
  fi
  # @ itself is often an empty `jj new` after the PR bookmark.
  _stack=$(cd "$CWD" 2>/dev/null && command -v jj >/dev/null 2>&1 && jj log \
    -r 'ancestors(@) ~ ancestors(trunk())' \
    --no-graph --ignore-working-copy \
    -T 'bookmarks.map(|b| b.name()) ++ "\n"' 2>/dev/null) || true
  while IFS= read -r _h; do
    add_pr_head "$_h"
  done <<EOF
${_stack:-}
EOF
fi
add_pr_head "${WT:-}"

# --- Open PR lookup (cached; refreshed on refresh_interval or cache miss) ---
# Grok kills background subshells on exit, so we read cache on `state` runs and
# refresh synchronously on `refresh_interval` (or first sight of a new branch).
PR=""
PR_URL=""
_pr_cache="/tmp/grok-sl-pr-$(id -u)"
_pr_key="${CWD}|${pr_heads}"
_now=$(date +%s)
_pr_hit=0
_pr_stale=1
if [ -f "$_pr_cache" ]; then
  IFS=$'\t' read -r _cts _ckey _cpr _curl < "$_pr_cache" || true
  if [ "${_ckey:-}" = "$_pr_key" ]; then
    _pr_hit=1
    PR=${_cpr:-}
    PR_URL=${_curl:-}
    if [ -n "${_cts:-}" ] && [ $((_now - _cts)) -lt 60 ]; then
      _pr_stale=0
    fi
  fi
fi

_should_fetch=0
if [ -n "$pr_heads" ] && command -v gh >/dev/null 2>&1; then
  if [ "$TRIGGER" = "refresh_interval" ] && [ "$_pr_stale" -eq 1 ]; then
    _should_fetch=1
  elif [ "$_pr_hit" -eq 0 ]; then
    _should_fetch=1
  fi
fi

if [ "$_should_fetch" -eq 1 ]; then
  _found=""
  _found_url=""
  _rest=$pr_heads
  while [ -n "${_rest:-}" ]; do
    _h=${_rest%%,*}
    if [ "$_rest" = "$_h" ]; then _rest=""; else _rest=${_rest#*,}; fi
    _gh_out=$(cd "$CWD" && gh pr list --head "$_h" --state open --limit 1 \
      --json number,url --jq '.[0] | if . then "\(.number)\t\(.url)" else empty end' \
      2>/dev/null) || true
    if [ -n "${_gh_out:-}" ]; then
      IFS=$'\t' read -r _num _url <<< "$_gh_out"
      if [ -n "${_num:-}" ]; then
        _found="#${_num}"
        _found_url="${_url:-}"
        break
      fi
    fi
  done
  PR="$_found"
  PR_URL="$_found_url"
  printf '%s\t%s\t%s\t%s\n' "$_now" "$_pr_key" "$PR" "$PR_URL" > "${_pr_cache}.$$" 2>/dev/null \
    && mv "${_pr_cache}.$$" "$_pr_cache" 2>/dev/null || true
fi

# --- Directory: cwd basename ---
LOC="${CWD##*/}"
[ -z "$LOC" ] && LOC="~"

# --- Turn elapsed timer (shown when a turn is in flight >= 1s) ---
TURN_STR=""
if [ -n "$TURN_START" ]; then
  case "$TURN_START" in
    *[!0-9]*) ;;
    *)
      _elapsed=$(( _now - (TURN_START / 1000) ))
      if [ "$_elapsed" -ge 60 ]; then
        TURN_STR=$(printf '%dm%02ds' $((_elapsed / 60)) $((_elapsed % 60)))
      elif [ "$_elapsed" -ge 1 ]; then
        TURN_STR="${_elapsed}s"
      fi
      ;;
  esac
fi

# --- Smart context window: 50% of the model's window, capped at 400k ---
SMART_CAP=400000
case "$WIN" in ''|*[!0-9]*) WIN=0 ;; esac
if [ "$WIN" -gt 0 ]; then
  SMART_MAX=$(( WIN / 2 ))
  [ "$SMART_MAX" -gt "$SMART_CAP" ] && SMART_MAX=$SMART_CAP
else
  SMART_MAX=120000
fi
case "$TOKENS" in ''|*[!0-9]*) TOKENS=0 ;; esac
PCT=$(( TOKENS * 100 / SMART_MAX ))
[ "$PCT" -gt 100 ] && PCT=100
[ "$PCT" -lt 0 ] && PCT=0

fmt_tok() {
  awk -v t="$1" 'BEGIN {
    if (t >= 1000) {
      k = t / 1000
      if (k == int(k)) printf "%dk", k
      else printf "%.1fk", k
    } else printf "%d", t
  }'
}
TOK_STR=$(fmt_tok "$TOKENS")
MAX_STR=$(fmt_tok "$SMART_MAX")

# --- Line 1: session name · model (+ effort) · directory · vcs · pr · turn timer ---
line1=""
[ -n "$SESSION" ] && line1="${BOLD}${MAGENTA}[${SESSION}]${R}  "
line1="${line1}${CYAN}${MODEL}${R}"
[ -n "$EFFORT" ] && line1="${line1} ${DIM}${EFFORT}${R}"
line1="${line1}  ${BLUE}${LOC}${R}"
[ -n "$VCS" ] && line1="${line1}  ${GREEN}${VCS}${R}"
if [ -n "$PR" ]; then
  if [ -n "$PR_URL" ]; then
    # OSC 8 clickable hyperlink (supported by Grok Build for https:// targets)
    line1="${line1}  ${CYAN}"$'\033]8;;'"${PR_URL}"$'\007'"${PR}"$'\033]8;;\007'"${R}"
  else
    line1="${line1}  ${CYAN}${PR}${R}"
  fi
fi
[ -n "$TURN_STR" ] && line1="${line1}  ${DIM}${TURN_STR}${R}"

# --- Line 2: smart-window usage bar (green -> yellow -> red by fill) + session cost ---
BAR_WIDTH=12
FILLED=$(( PCT * BAR_WIDTH / 100 ))
[ "$FILLED" -gt "$BAR_WIDTH" ] && FILLED=$BAR_WIDTH
[ "$FILLED" -lt 0 ] && FILLED=0

if [ "$PCT" -lt 50 ]; then BARC="$GREEN"
elif [ "$PCT" -lt 80 ]; then BARC="$YELLOW"
else BARC="$RED"; fi

bar=""
_i=0
while [ "$_i" -lt "$BAR_WIDTH" ]; do
  _i=$((_i + 1))
  _cell_pct=$(( _i * 100 / BAR_WIDTH ))
  if [ "$_i" -le "$FILLED" ]; then
    if [ "$_cell_pct" -lt 50 ]; then _c="$GREEN"
    elif [ "$_cell_pct" -lt 80 ]; then _c="$YELLOW"
    else _c="$RED"; fi
    bar="${bar}${_c}█"
  else
    bar="${bar}${DIM}░"
  fi
done
unset _i _cell_pct _c

line2="${DIM}smart${R} ${bar}${R} ${BARC}${TOK_STR}/${MAX_STR}${R} ${BARC}${PCT}%${R}"

# --- Session cost (hidden below $0.005 so it never shows a misleading $0.00) ---
COST=""
if [ -n "$COST_USD" ]; then
  COST=$(awk -v c="$COST_USD" 'BEGIN { if (c + 0 >= 0.005) printf "$%.2f", c }')
fi
[ -n "$COST" ] && line2="${line2}  ${DIM}│${R} ${YELLOW}${COST}${R}"

printf '%s\n%s\n' "$line1" "$line2"
