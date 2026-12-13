# agents_control

Remote-control iTerm2 and tmux terminal sessions along with Claude Code, Antigravity CLI (`agy`), and Codex from your own personal Telegram bot.

## What it does

- **Turn notifications & reply buttons:** Get notified in Telegram when Claude Code or Antigravity CLI stops for input, asks a multiple-choice question, or requests tool confirmation, and tap a button or reply from your phone.
- **Terminal remote control:** List open tabs and agent sessions, inspect terminal screens, read recent session context, and create or message tabs from Telegram.
- **Two-way media & files:** Send screenshots, photos, videos, voice notes, logs, and documents from Telegram into an active agent tab, and fetch recently touched files back.

## Security & privacy

- **Zero public ports:** Nothing is exposed to the internet; local event listeners bind strictly to loopback, and Telegram communication uses outbound long polling only.
- **Single-owner bot:** You create your own Telegram bot, and the daemon responds only to your paired owner chat ID.
- **OS secret storage:** Bot tokens and optional destructive-command passphrases are stored in macOS Keychain or Linux libsecret rather than plaintext config files.

## Platforms & installation

Supports **macOS** (iTerm2 or tmux, Ruby 3.1+) and **Linux** (tmux, Ruby 3.1+).

Install the Claude Code plugin from the repository marketplace:

```text
/plugin install agents-control --marketplace saparjohnick/agents_control
```

Follow the official installation, setup wizard, and command reference in the [agents_control repository README](https://github.com/saparjohnick/agents_control#readme) or view the Ruby package listing on [RubyGems](https://rubygems.org/gems/agents_control).

For troubleshooting or bug reports, open an issue on [GitHub Issues](https://github.com/saparjohnick/agents_control/issues).
