# Claude Code Status Line with Token Counter

Status line for Claude Code that shows how much context you have left **before auto-compact fires** — not before the raw window ends.

## Features

- ✅ **Auto-compact aware**: measures usage against `context_window_size - autocompact_buffer`, which is the limit that actually triggers compaction
- ✅ **Exact token counts**: reads `context_window.total_input_tokens` from the status line JSON, no transcript parsing or guesswork
- ✅ **Visual Indicators**:
  - ✓ Safe (0-74% usage)
  - ⚠ Warning (75-89% usage)
  - ⚠⚠ Critical (90-100% usage, auto-compact imminent)
- ✅ **Session & week limits**: 5-hour session usage with countdown to reset, and 7-day usage, in % (Pro/Max); ⚠ from 80%
- ✅ **Respects your auto-compact config**: honours `CLAUDE_CODE_AUTO_COMPACT_WINDOW`, `autoCompactWindow` and `autoCompactEnabled`
- ✅ **Git Integration**: shows current branch when in a git repository
- ✅ **Model Display**: shows which Claude model you're using

## Demo

```
Format: ~/directory (branch) [Model Name · effort] ✓ XXk (ZZ%) · Session S% ↓N (reset 1h23m) · Week W% ↓N

Examples:
~/Work/myproject (main) [Fable 5.2 · medium] ✓ 138k (35%) · Session 30% ↓42 (reset 1h23m) · Week 63% ↓18 · Fable ⚠82% ↑1 (reset 1d07h)
~/Documents (develop) [Sonnet 5.5 · medium] ⚠ 130k (78%) · Session ⚠86% ↑10 (reset 1h12m) · Week 50% ↓31
~/.claude [Haiku 4.5] ⚠⚠ 150k (90%)
```

**Claude Code 2.1.336+** shows `✓ 138k (35%)` without a denominator: the percentage comes directly from Claude Code, which measures it against the model's auto-compact window (about 400k on current 1M models). The denominator and the buffer logic below apply only to older versions, where the effective window is 967k on a 1M model and 167k on a 200k model.

Session and Week come from the account rate limits, which Claude Code only sends for Pro/Max subscriptions (last example is an API-key user).

## Quick Install

### Prerequisites

- [Claude Code](https://code.claude.com) 2.1.6 or newer (the `context_window` field in the status line JSON)
- `jq` installed:
  ```bash
  brew install jq  # macOS
  sudo apt install jq  # Linux
  ```

### Installation

1. **Download and install the script**:
   ```bash
   curl -o ~/.claude/statusline-with-tokens.sh \
     https://raw.githubusercontent.com/lukaskraic/claude-status-line/main/statusline-with-tokens.sh
   chmod +x ~/.claude/statusline-with-tokens.sh
   ```

2. **Update Claude Code settings** (`~/.claude/settings.json`):
   ```json
   {
     "statusLine": {
       "type": "command",
       "command": "~/.claude/statusline-with-tokens.sh"
     }
   }
   ```

3. **Restart Claude Code** or start a new conversation

## How It Works

Claude Code passes a JSON payload on stdin. The script:

1. **Reads the token count** from `context_window`, preferring the exact sources:
   `total_input_tokens` → sum of `current_usage` → `used_percentage × context_window_size`
2. **Subtracts the auto-compact buffer from the window** to get the effective budget
3. **Formats** directory, branch, model, usage, and session/week rate limits with the time left until the session resets

If the payload has no `context_window` object at all, the token segment is omitted rather than guessed.

### Why the denominator is not the full window

Claude Code reserves a fixed slice of every context window for the auto-compact summary. `/context` reports it as its own row:

```
| Free space        | 148.2k | 74.1% |
| Autocompact buffer| 33k    | 16.5% |
```

Measured on Claude Code 2.1.278, that buffer is **33,000 tokens, fixed** — the same value on a 200k window and on a 1M window, not a proportion. Auto-compact fires when usage reaches `window - 33k`, so that is the number worth counting against.

The `used_percentage` field in the status line JSON is computed against the **full** window and excludes the buffer, so the script does the subtraction itself.

### Visual Indicators

| Indicator | Usage of effective window | Meaning |
|-----------|---------------------------|---------|
| ✓ | 0-74% | Safe - plenty of context remaining |
| ⚠ | 75-89% | Warning - approaching auto-compact |
| ⚠⚠ | 90-100% | Critical - auto-compact imminent |

## Configuration

### Auto-compact window

The buffer is resolved in this order, first match wins:

| Source | Effect |
|--------|--------|
| `AUTOCOMPACT_BUFFER_MANUAL` in the script | exact buffer in tokens |
| `CLAUDE_CODE_AUTO_COMPACT_WINDOW` env var | an explicit effective window (`500000`, `500k`, `1m`) |
| `autoCompactWindow` in `~/.claude/settings.json` | same, also set by `/autocompact <size>` |
| `autoCompactEnabled: false` in `~/.claude/settings.json` | no buffer — full window is the budget |
| `AUTOCOMPACT_BUFFER` in the script | default `33000` |

If Anthropic changes the constant, edit `AUTOCOMPACT_BUFFER` at the top of the script. To check the current value, run `/context` and read the "Autocompact buffer" row.

### Session & week limits

` · Session S% (reset 2h05m) · Week W%` is always appended when the payload has `rate_limits`:

- **Session** — `rate_limits.five_hour.used_percentage`; `(reset …)` is the time left until `five_hour.resets_at`, hidden once that moment has passed and the payload is stale
- **Week** — `rate_limits.seven_day.used_percentage`
- **Fable** (or another model with its own weekly limit) — not in the payload; read from `claude -p /usage` in the background every 10 minutes and cached in `~/.claude/.statusline-model-limits`. Hidden when the cache is older than an hour
- **↓ / ↑** — used % minus elapsed % of the limit window. `↓42` (green) is 42 points in reserve; `↑1` (yellow, red from `PACE_RED_PCT`, default `10`) means the limit runs out before the reset at this pace, and the reset countdown is shown. Hidden during the first 5% of a window
- `RATE_LIMIT_WARN_PCT` (default `80`) prefixes a value with `⚠` once it reaches the threshold

The countdown is recomputed whenever Claude Code redraws the status line. To hide the segment, drop `"$limits_display"` from the final `printf`.

### Customization

Threshold percentages, the display format and token formatting are all plain shell at the bottom of the script. See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for technical details.

## Troubleshooting

### Token counter missing

The segment is omitted when the payload carries no `context_window` object — that means Claude Code is older than 2.1.6. Check with `claude --version`.

Otherwise:
- Check that `jq` is installed: `which jq`
- Verify the script is executable: `ls -l ~/.claude/statusline-with-tokens.sh`

### Numbers don't match `/context`

From Claude Code 2.1.336 the percentages should match. On older versions they intentionally differ: `/context` shows usage against the full window, this script shows it against the effective one. On a 1M window, 750k reads as `75%` in `/context` and `78%` here (750k / 967k).

If the *token* count differs, compare the "Autocompact buffer" row from `/context` with `AUTOCOMPACT_BUFFER` in the script.

### Status line not updating

- Restart Claude Code
- Check that `settings.json` points to the correct script path
- Verify the script runs: `echo '{}' | ~/.claude/statusline-with-tokens.sh`

### jq not found

```bash
brew install jq  # macOS
sudo apt install jq  # Linux
```

For more issues, see [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md).

## Documentation

- [Installation Guide](INSTALL.md) - Detailed installation instructions
- [Architecture](docs/ARCHITECTURE.md) - Technical implementation details
- [Troubleshooting](docs/TROUBLESHOOTING.md) - Common issues and solutions
- [Changelog](CHANGELOG.md) - Version history

## Contributing

Contributions are welcome! Please feel free to submit issues or pull requests.

## License

MIT License - see [LICENSE](LICENSE) file for details.

## Author

**Lukas Kraic** - [GitHub](https://github.com/lukaskraic)

## Acknowledgments

- Built for [Claude Code](https://code.claude.com)
- Inspired by the need for better context window visibility
- Uses `jq` for JSON parsing
