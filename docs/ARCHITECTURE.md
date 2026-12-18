# Architecture Documentation

Technical implementation details for Claude Code Status Line with Token Counter.

## Table of Contents

- [Overview](#overview)
- [Data Flow](#data-flow)
- [Token Extraction Strategy](#token-extraction-strategy)
- [Auto-compact Buffer Resolution](#auto-compact-buffer-resolution)
- [Model Limits](#model-limits)
- [Display Formatting](#display-formatting)
- [Error Handling](#error-handling)
- [Dependencies](#dependencies)
- [Performance](#performance)
- [Debugging](#debugging)

## Overview

The status line is a single bash script. Claude Code runs it on every status line
refresh, hands it a JSON payload on stdin and prints whatever it writes to stdout.

```
Claude Code ──JSON on stdin──▶ statusline-with-tokens.sh ──string on stdout──▶ status line
```

Almost everything the script needs is in that payload. The exception is model-specific
weekly limits (e.g. Fable), which it reads from a small cache, see
[Model Limits](#model-limits).

## Data Flow

### Input JSON Structure

The fields this script reads, as emitted by Claude Code 2.1.352:

```json
{
  "workspace": { "current_dir": "/Users/username/project" },
  "cwd": "/Users/username/project",
  "version": "2.1.352",
  "model": { "display_name": "Opus 5.5" },
  "effort": { "level": "medium" },
  "context_window": {
    "context_window_size": 1000000,
    "total_input_tokens": 138419,
    "used_percentage": 35,
    "current_usage": {
      "input_tokens": 2,
      "output_tokens": 248,
      "cache_creation_input_tokens": 4343,
      "cache_read_input_tokens": 59035
    }
  },
  "rate_limits": {
    "five_hour": { "used_percentage": 11, "resets_at": 1789988400 },
    "seven_day": { "used_percentage": 8, "resets_at": 1790384400 }
  }
}
```

The payload carries considerably more (`session_id`, `transcript_path`, `cost`,
`prompt_cache`, `thinking`, `vim`, `worktree`, `pr`, …); the script
ignores everything it does not display.

`context_window` arrives from Claude Code 2.1.6 onwards. `rate_limits` from 2.1.251, only for
Pro/Max subscriptions and only after the first API response; `resets_at` is a Unix timestamp
in seconds. Rate-limit percentages are rounded in `jq` because bash arithmetic is integer-only.

### Output Format

```
~/project (main) [Opus 5.5 · medium] ✓ 138k (35%) · Session 11% ↓47 (reset 2h05m) · Week 63% ↓18 · Fable ⚠82% ↑1 (reset 1d07h)
```

Components:

1. **Directory**: `~/project` (with `~` expansion)
2. **Git Branch**: `(main)` — omitted outside a git repository
3. **Model and effort**: `[Opus 5.5 · medium]` — effort omitted when the payload has none
4. **Token Info**: `✓ 138k (35%)` — indicator, used, percentage of the auto-compact window.
   Before Claude Code 2.1.336 also the effective window: `✓ 138k/967k (14%)`
5. **Rate limits**: Session, Week and model limits — omitted when the payload has no
   `rate_limits`. Values at or above `RATE_LIMIT_WARN_PCT` get a `⚠` prefix.
   - **Pace** (`↓47`, `↑1`) is used % minus elapsed % of the window: green at or below zero,
     yellow above, red from `PACE_RED_PCT`. Hidden until `PACE_MIN_ELAPSED_PCT` of the window
     has passed.
   - **Countdown** is `resets_at − now`, rounded up to the minute (`XdHHh` from one day,
     `XhMMm` from one hour, `Mm` below). Session always shows it, the others only with `↑`.
     Both are hidden once `resets_at` is in the past.

## Token Extraction Strategy

One `jq` pass pulls every field at once, joined by `\u001f` (unit separator) rather
than tabs — tab is IFS whitespace, so bash collapses runs of it and an empty field
would shift every value after it. Control characters are stripped from string fields,
so a directory name containing `\u001f` cannot shift the fields either.

```bash
IFS=$'\037' read -r cwd model window exact_tokens usage_tokens used_pct ... version effort <<<"$(
    jq -r '[ ... ] | join("\u001f")' <<<"$input" 2>/dev/null
)"
```

Three token sources, in descending order of precision:

| Source | Precision | When used |
|--------|-----------|-----------|
| `context_window.total_input_tokens` | exact | normal operation |
| sum of `context_window.current_usage` | exact | older payloads without `total_input_tokens` |
| `used_percentage × context_window_size` | ±1% of the window (10k on a 1M window) | last resort |

If none of them yield a positive value, the token segment is omitted entirely. The
script never substitutes an estimate — a missing number is more honest than a
fabricated one.

## Auto-compact Buffer Resolution

Since Claude Code 2.1.336 `used_percentage` is already relative to the auto-compact
window (about 400k on current 1M models), so it is displayed as is. The payload does not
contain the window size, hence no denominator. The rest of this section applies only to
older versions.

Claude Code reserves a fixed slice of the context window for the auto-compact
summary and reports it as a separate `/context` row:

```
| Free space         | 148.2k | 74.1% |
| Autocompact buffer | 33k    | 16.5% |
```

Measured on 2.1.278, that buffer is **33,000 tokens on both a 200k and a 1M
window** — fixed, not proportional. Usage counts against
`context_window_size - buffer`, because that is where compaction fires.

In those versions `used_percentage` is measured against the *full* window and
excludes the buffer, so the subtraction happens here.

`resolve_buffer()` walks these in order and returns on the first match:

| Source | Meaning |
|--------|---------|
| `AUTOCOMPACT_BUFFER_MANUAL` | buffer in tokens, set in the script |
| `CLAUDE_CODE_AUTO_COMPACT_WINDOW` | effective window; buffer is `full - value` |
| `autoCompactWindow` (settings.json) | same; accepts `500000`, `500k`, `1m` |
| `autoCompactEnabled: false` | buffer `0` |
| `AUTOCOMPACT_BUFFER` | default `33000` |

Note that `jq`'s `//` operator treats `false` as absent, so the enabled check uses
an explicit null test:

```bash
jq -r '[(if .autoCompactEnabled == null then true else .autoCompactEnabled end), ...]'
```

## Model Limits

The payload has no model-specific weekly limits, but `claude -p /usage` prints them without
spending tokens. It takes several seconds, so `refresh_model_limits()` runs it in the
background and the status line reads the last result:

| File in `~/.claude` | Purpose |
|---------------------|---------|
| `.statusline-model-limits` | one `PCT NAME` line per limit; ignored after `USAGE_MAX_AGE_MIN` (60) |
| `.statusline-model-limits.attempt` | stamp of the last attempt; next one after `USAGE_REFRESH_MIN` (10) |

These limits use the weekly reset time. The values are parsed from the text output, so a
change of its format makes the segment disappear.

## Display Formatting

### Percentage Calculation

Before Claude Code 2.1.336 only:

```bash
effective=$(( window - buffer ))
percentage=$(awk "BEGIN{p = ($tokens / $effective) * 100; if (p > 100) p = 100; printf \"%.0f\", p}")

# Example: 750000 / 967000 = 0.7756 → 78%
```

The cap matters: usage can exceed the effective window in the moment before
auto-compact runs, and `103%` reads as a bug rather than as a warning.

### Visual Indicators

```bash
if (( percentage < 75 )); then
    status="✓"
elif (( percentage < 90 )); then
    status="⚠"
else
    status="⚠⚠"
fi
```

| Indicator | Range | Meaning |
|-----------|-------|---------|
| ✓ | <75% | Safe (plenty of context) |
| ⚠ | 75-89% | Warning (approaching auto-compact) |
| ⚠⚠ | ≥90% | Critical (auto-compact imminent) |

### Final Output

```bash
printf "%s%s [%s]%s%s" \
    "$display_dir" "$git_branch" "$model" "$tokens_display" "$limits_display"
```

## Error Handling

| Failure | Behaviour |
|---------|-----------|
| No stdin / malformed JSON | prints ` [?]`, no token segment |
| No `context_window` in payload | directory, branch and model only |
| `cwd` missing or not a directory | branch omitted, `git` never invoked |
| Unreadable `settings.json` | falls through to the default buffer |
| Usage above the effective window (before 2.1.336) | percentage capped at 100% |
| `claude -p /usage` fails | model limits hidden once the cache expires |

All `jq` invocations are `2>/dev/null` and every numeric comparison runs in an
arithmetic context, where an empty variable evaluates to `0`.

## Dependencies

### Required

- **bash**: 3.2+ — macOS still ships 3.2, so no `${var,,}`, no associative arrays,
  no `mapfile`
- **jq**: JSON processor

### Standard Utilities

- `cat` — read stdin
- `git` — branch detection (optional; skipped when `cwd` is not a directory)
- `awk` — percentage arithmetic
- `find`, `sed`, `grep` — model limits cache
- `claude` — model limits (optional; needs to be on `PATH`)
- `tr` — lowercasing for `parse_window` (bash 3.2 has no case conversion)
- `printf` — format output

## Performance

Two `jq` invocations at most: one over the payload, one over `settings.json` (only
when no environment override is set). Typical execution is well under 50ms,
dominated by `git branch --show-current`.

Claude Code debounces status line refreshes at 300ms, so the script is not invoked
more than a few times per second even during heavy output.

## Debugging

### Test Manually

```bash
echo '{"workspace":{"current_dir":"'"$PWD"'"},"version":"2.1.352",
       "model":{"display_name":"Opus 5.5"},"effort":{"level":"medium"},
       "context_window":{"context_window_size":1000000,"total_input_tokens":330000,"used_percentage":83}}' \
  | ~/.claude/statusline-with-tokens.sh
# ~/your/dir (main) [Opus 5.5 · medium] ⚠ 330k (83%)
```

### Capture a Real Payload

Point `statusLine.command` at a wrapper that tees stdin before calling the script:

```bash
#!/bin/bash
tee ~/.claude/statusline-payload.json | ~/.claude/statusline-with-tokens.sh
```

Note that Claude Code does not run the status line in headless (`claude -p`) mode,
so payloads can only be captured from an interactive session.

### Verify Against `/context`

Run `/context` in Claude Code. Its headline `Tokens: X / window` should match this
script's token count. Before 2.1.336 the "Autocompact buffer" row should also match
`AUTOCOMPACT_BUFFER`.

## References

- [Claude Code status line documentation](https://code.claude.com/docs/en/statusline)
- [jq Manual](https://stedolan.github.io/jq/manual/)
- [Bash Reference Manual](https://www.gnu.org/software/bash/manual/)
