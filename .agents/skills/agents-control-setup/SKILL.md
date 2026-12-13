---
name: agents-control-setup
description: Install, configure, and troubleshoot agents_control to remote-control iTerm2/tmux terminals and Claude Code, Antigravity CLI (agy), or Codex sessions from your own Telegram bot.
---

# agents_control Setup & Remote Control

`agents_control` is a local Ruby daemon (`Ruby 3.1+`, zero native extensions)
that bridges your local terminal tabs (iTerm2 on macOS, tmux on macOS/Linux)
and AI coding agents (Claude Code, Antigravity CLI `agy`, Codex) with a
personal Telegram bot you own via `@BotFather`.

Security model:
- No shared server or cloud proxy — all traffic goes directly between your
  machine and your Telegram bot over outbound long polling.
- The local hook server binds strictly to `127.0.0.1`.
- Bot tokens and optional destructive-command passphrases live in macOS
  Keychain or Linux `libsecret`, never in git, `config.yml`, or `argv`.

## Installation & Setup

1. Verify `Ruby 3.1+` (`ruby -v`) and terminal support (`iTerm2` or `tmux` on
   macOS; `tmux` on Linux).
2. Install via RubyGems or from source:
   ```sh
   gem install agents_control
   ```
   Or from a git checkout:
   ```sh
   git clone https://github.com/saparjohnick/agents_control
   cd agents_control
   bundle install
   ```
3. Create a bot with `@BotFather` in Telegram, then run interactive setup in
   your own terminal (never automate token input through an agent tool call):
   ```sh
   agents_control setup
   ```
4. Verify environment, permissions, and hook wiring:
   ```sh
   agents_control doctor
   ```
5. Start the interactive console (default) or background service:
   ```sh
   agents_control
   # or install launchd / systemd autostart:
   agents_control service install
   ```

## Usage Notes

- `/away` switches from passive mirroring (`present` mode) to waiting for your
  Telegram reply on supported blocking hooks (`ClaudeCode` `Stop` /
  `PermissionRequest`, `Antigravity` `Stop`).
- Antigravity Ask-tier cards (`Command`, `Create file`, trust cards) and
  Codex/Claude local menus are handled by `ScreenWatcher` reading the terminal
  pane and typing the chosen keystroke.
- After updating code on disk, run `agents_control reload` or `/reload` in
  Telegram.
