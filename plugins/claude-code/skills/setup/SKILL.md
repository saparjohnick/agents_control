---
name: setup
description: Use when the user wants Telegram notifications for a Claude Code, Antigravity CLI, or Codex session, or remote control for terminal AI agent sessions — guides setup of agents_control using the official documentation.
---

`agents_control` is a local Ruby daemon that connects terminal AI coding sessions (Claude Code, Antigravity CLI, and Codex inside iTerm2 or tmux) to a personal Telegram bot created by the user. When a session stops for input, asks a question, or prompts for confirmation, the user receives the context and reply buttons in Telegram.

Everything stays on the user's machine: no inbound public ports are opened, Telegram updates use outbound long polling only, only the paired owner chat ID is accepted, and credentials are stored in macOS Keychain or Linux libsecret.

## Helping the user set it up

1. **Check prerequisites:** Verify the user is on macOS (with iTerm2 or tmux) or Linux (with tmux) and has Ruby 3.1+ installed.
2. **Direct to installation instructions:** Point the user to the installation section of the [agents_control README](https://github.com/saparjohnick/agents_control#readme) or the package page on [RubyGems](https://rubygems.org/gems/agents_control) to install the daemon on their machine.
3. **Create a personal Telegram bot:** Have the user create a bot with [BotFather](https://t.me/BotFather) on Telegram.
4. **Interactive setup in the user's own terminal:** Instruct the user to run the interactive setup wizard documented in the README directly in their own terminal (never inside an automated tool call), because it prompts for the bot token without echoing and waits for a live `/start` message from Telegram to pair the owner chat ID.
5. **Running & verifying:** Point the user to the README for starting the always-on console, running the built-in health check, setting an optional destructive-command passphrase, and using the Telegram bot commands.
