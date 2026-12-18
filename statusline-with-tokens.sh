#!/bin/bash
#
# Claude Code status line - context usage measured against the auto-compact window.
#
# Since Claude Code 2.1.336 used_percentage is already relative to the auto-compact
# window, whose size varies per model (about 400k on current 1M models) and is not in
# the payload. That percentage is shown as is. Everything below about the buffer
# applies only to older versions.
#
# Claude Code reserves a fixed slice of every context window for the auto-compact
# summary. Auto-compact fires when usage reaches (context_window_size - buffer),
# so that difference - not the raw window - is the budget worth displaying.
#
# Measured on Claude Code 2.1.278: `/context` reports "Autocompact buffer | 33k"
# for a 200k window and for a 1M window alike (fixed, not proportional), and its
# headline "Tokens: X / window" excludes the buffer from X.
#
# The status line JSON reports usage against the *full* window, so the buffer has
# to be subtracted from the denominator here.
#
# Buffer resolution order:
#   1. AUTOCOMPACT_BUFFER_MANUAL (set below)
#   2. CLAUDE_CODE_AUTO_COMPACT_WINDOW env var  - an explicit effective window
#   3. autoCompactWindow in ~/.claude/settings.json (same meaning, accepts 500k/1m)
#   4. autoCompactEnabled:false in ~/.claude/settings.json - no buffer at all
#   5. AUTOCOMPACT_BUFFER below
#
# AUTOCOMPACT_BUFFER_MANUAL=

AUTOCOMPACT_BUFFER=33000

# Mark an account rate limit with ⚠ once its window crosses this percentage.
RATE_LIMIT_WARN_PCT=80

# Pace = used % minus elapsed % of the limit window: green ↓ at or below an even pace,
# yellow ↑ above it, red from PACE_RED_PCT points. Hidden early in the window, where a
# few percent of usage would look like a large lead.
PACE_RED_PCT=10
PACE_MIN_ELAPSED_PCT=5
SESSION_SECONDS=$(( 5 * 3600 ))
WEEK_SECONDS=$(( 7 * 86400 ))

# Model-specific weekly limits (e.g. Fable) are missing from the status line payload.
# `claude -p /usage` reports them without spending tokens but takes seconds, so it
# runs in the background and the status line only ever reads the cached result.
USAGE_CACHE="$HOME/.claude/.statusline-model-limits"
USAGE_REFRESH_MIN=10
USAGE_MAX_AGE_MIN=60

input=$(cat)

# One jq pass over the payload. context_window is present since Claude Code 2.1.6;
# total_input_tokens is exact, used_percentage is rounded to whole percent and is
# only a fallback.
# rate_limits only exists for Pro/Max subscriptions and only after the first API
# response; percentages are rounded here because bash arithmetic is integer-only.
# Control characters are stripped from strings: a directory name containing \u001f
# would shift the fields, and bash arithmetic executes $(...) found in its operands.
IFS=$'\037' read -r cwd model window exact_tokens usage_tokens used_pct five_h five_h_reset seven_d seven_d_reset version effort <<<"$(
    jq -r 'def clean: gsub("[\u0000-\u001f\u007f]"; "");
    [
        (.workspace.current_dir // .cwd // "" | clean),
        (.model.display_name // "?" | clean),
        (.context_window.context_window_size // 0),
        (.context_window.total_input_tokens // 0),
        (.context_window.current_usage // {} |
            ((.input_tokens // 0)
             + (.cache_creation_input_tokens // 0)
             + (.cache_read_input_tokens // 0))),
        (.context_window.used_percentage // -1),
        (.rate_limits.five_hour.used_percentage // -1 | round),
        (.rate_limits.five_hour.resets_at // 0 | floor),
        (.rate_limits.seven_day.used_percentage // -1 | round),
        (.rate_limits.seven_day.resets_at // 0 | floor),
        (.version // "0" | clean),
        (.effort.level // "" | clean)
    ] | join("\u001f")' <<<"$input" 2>/dev/null
)"

# jq failed outright (no stdin, malformed JSON) - fall back to something printable.
model=${model:-?}
# Absent for models without a configurable effort level.
[[ -n "$effort" ]] && model+=" · $effort"
five_h=${five_h:--1}
five_h_reset=${five_h_reset:-0}
seven_d=${seven_d:--1}
seven_d_reset=${seven_d_reset:-0}

display_dir="${cwd/#$HOME/~}"

git_branch=""
if [[ -d "$cwd" ]] && branch=$(git -C "$cwd" branch --show-current 2>/dev/null) && [[ -n "$branch" ]]; then
    git_branch=" ($branch)"
fi

# Accept 500000, 500k or 1m for the configured auto-compact window.
# Lowercased with tr because macOS ships bash 3.2, which has no ${var,,}.
parse_window() {
    local raw
    raw=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
    case "$raw" in
        *k) awk "BEGIN{printf \"%.0f\", ${raw%k} * 1000}" ;;
        *m) awk "BEGIN{printf \"%.0f\", ${raw%m} * 1000000}" ;;
        *[!0-9]*|"") echo "" ;;
        *) echo "$raw" ;;
    esac
}

resolve_buffer() {
    local full=$1

    if [[ -n "$AUTOCOMPACT_BUFFER_MANUAL" ]]; then
        echo "$AUTOCOMPACT_BUFFER_MANUAL"
        return
    fi

    local configured
    configured=$(parse_window "$CLAUDE_CODE_AUTO_COMPACT_WINDOW")

    local settings="$HOME/.claude/settings.json"
    if [[ -z "$configured" && -f "$settings" ]]; then
        local enabled raw
        IFS=$'\037' read -r enabled raw <<<"$(
            jq -r '[(if .autoCompactEnabled == null then true else .autoCompactEnabled end),
                    (.autoCompactWindow // "")] | join("\u001f")' \
                "$settings" 2>/dev/null
        )"
        if [[ "$enabled" == "false" ]]; then
            echo 0
            return
        fi
        configured=$(parse_window "$raw")
    fi

    if [[ -n "$configured" ]] && (( configured > 0 && configured < full )); then
        echo $(( full - configured ))
        return
    fi

    echo "$AUTOCOMPACT_BUFFER"
}

# True when used_percentage is relative to the auto-compact window (2.1.336+).
pct_is_effective() {
    local major minor patch
    IFS=. read -r major minor patch <<<"${version%%[!0-9.]*}"
    (( ${major:-0} * 1000000 + ${minor:-0} * 1000 + ${patch:-0} >= 2001336 ))
}

# Prefer exact token counts; fall back to the rounded percentage.
tokens=0
if (( exact_tokens > 0 )); then
    tokens=$exact_tokens
elif (( usage_tokens > 0 )); then
    tokens=$usage_tokens
elif [[ "$used_pct" != "-1" ]] && (( window > 0 )); then
    tokens=$(awk "BEGIN{printf \"%.0f\", ($used_pct / 100) * $window}")
fi

# No context_window in the payload (Claude Code older than 2.1.6) - say nothing
# rather than display a guess.
tokens_display=""
if (( window > 0 && tokens > 0 )); then
    tokens_label="$(( tokens / 1000 ))k"
    if [[ "$used_pct" != "-1" ]] && pct_is_effective; then
        percentage=$(printf '%.0f' "$used_pct")
    else
        buffer=$(resolve_buffer "$window")
        effective=$(( window - buffer ))
        (( effective < 1 )) && effective=$window
        percentage=$(awk "BEGIN{p = ($tokens / $effective) * 100; if (p > 100) p = 100; printf \"%.0f\", p}")
        tokens_label+="/$(( effective / 1000 ))k"
    fi

    if (( percentage < 75 )); then
        status="✓"
    elif (( percentage < 90 )); then
        status="⚠"
    else
        status="⚠⚠"
    fi

    tokens_display=" ${status} ${tokens_label} (${percentage}%)"
fi

limit_pct() {
    local pct=$1
    if (( pct >= RATE_LIMIT_WARN_PCT )); then
        echo "⚠${pct}%"
    else
        echo "${pct}%"
    fi
}

# Time left until a limit resets, e.g. "1d07h", "2h05m" or "42m".
# Empty once resets_at is in the past - the payload is stale until the next turn.
reset_in() {
    local left=$(( $1 - now ))
    (( left <= 0 )) && return
    local mins=$(( (left + 59) / 60 ))
    if (( mins >= 1440 )); then
        printf '%dd%02dh' $(( mins / 1440 )) $(( mins % 1440 / 60 ))
    elif (( mins >= 60 )); then
        printf '%dh%02dm' $(( mins / 60 )) $(( mins % 60 ))
    else
        printf '%dm' "$mins"
    fi
}

# limit_segment NAME USED_PCT RESETS_AT WINDOW_SECONDS [always]
# The reset countdown is shown when usage is ahead of pace, or always if requested.
limit_segment() {
    local name=$1 pct=$2 resets_at=$3 length=$4 show_reset=$5
    local left=$(( resets_at - now )) pace=""

    if (( left > 0 && left <= length )); then
        local elapsed=$(( ((length - left) * 100 + length / 2) / length ))
        local diff=$(( pct - elapsed ))
        if (( elapsed >= PACE_MIN_ELAPSED_PCT )); then
            if (( diff <= 0 )); then
                pace=$' \033[32m'"↓$(( -diff ))"$'\033[0m'
            else
                local color=33
                (( diff >= PACE_RED_PCT )) && color=31
                pace=$' \033['"${color}m↑${diff}"$'\033[0m'
                show_reset=always
            fi
        fi
    fi

    local countdown=""
    [[ -n "$show_reset" ]] && countdown=$(reset_in "$resets_at")
    printf ' · %s %s%s%s' "$name" "$(limit_pct "$pct")" "$pace" "${countdown:+ (reset $countdown)}"
}

fresh() {
    [[ -n "$(find "$1" -mmin "-$2" 2>/dev/null)" ]]
}

# The .attempt stamp is touched before the call, so a failing or slow refresh is not
# retried on every render. Settings sources are skipped to keep hooks, plugins and
# this status line out of the helper process.
refresh_model_limits() {
    fresh "$USAGE_CACHE.attempt" "$USAGE_REFRESH_MIN" && return
    touch "$USAGE_CACHE.attempt" 2>/dev/null || return
    (
        cd "$HOME" || exit
        usage=$(claude -p "/usage" --no-session-persistence --strict-mcp-config --setting-sources "") || exit
        [[ "$usage" == *"Current week"* ]] || exit
        sed -n 's/^Current week (\(.*\)): \([0-9][0-9]*\)% used.*/\2 \1/p' <<<"$usage" |
            grep -v ' all models$' >"$USAGE_CACHE.$$"
        mv "$USAGE_CACHE.$$" "$USAGE_CACHE"
    ) </dev/null >/dev/null 2>&1 &
}

now=$(date +%s)
limits_display=""
if (( five_h >= 0 )); then
    limits_display=$(limit_segment Session "$five_h" "$five_h_reset" "$SESSION_SECONDS" always)
fi
if (( seven_d >= 0 )); then
    limits_display+=$(limit_segment Week "$seven_d" "$seven_d_reset" "$WEEK_SECONDS")
fi
if (( five_h >= 0 || seven_d >= 0 )); then
    refresh_model_limits
    if fresh "$USAGE_CACHE" "$USAGE_MAX_AGE_MIN"; then
        # Model limits reset together with the weekly limit.
        while read -r pct name; do
            limits_display+=$(limit_segment "$name" "$pct" "$seven_d_reset" "$WEEK_SECONDS")
        done <"$USAGE_CACHE"
    fi
fi

printf "%s%s [%s]%s%s" "$display_dir" "$git_branch" "$model" "$tokens_display" "$limits_display"
