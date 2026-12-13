# Changelog

Newest first. While the major is 0, a minor bump may change behaviour —
entries say so where it does.

## 0.7.0 — 2026-12-13

### Added

- **Native Antigravity and Codex plugin manifests** (`.antigravity-plugin/plugin.json`,
  `.codex-plugin/plugin.json`) alongside the existing `.claude-plugin/`, and a
  mirrored setup skill under `.agents/skills/agents-control-setup/SKILL.md` for
  open Agent Skills compatibility.
- **`rake version:sync`** keeps every plugin manifest's version in lockstep
  with `lib/agents_control/version.rb` via a targeted regex substitution, so a
  bump never leaves one manifest behind; `rake ship` runs it automatically as
  part of a full release (tests, manifest sync, tag/push, gem build, GitHub
  release, Claude Code marketplace tag, then the gem push last since it's the
  one step waiting on a human's OTP).
- **Chosen icon and mascot artwork** (`assets/icon.png`, `assets/mascot.jpg`),
  wired into the Antigravity/Codex plugin manifests and shown in `README.md`.
- **Built-in Telegram bot avatars** (`assets/icon.jpg`, `assets/mascot.jpg`)
  selectable during `agents_control setup` or from Telegram via `/avatar`,
  using `Api#send_photo` to preview and `Api#set_my_profile_photo`
  (Telegram's `InputProfilePhotoStatic` multipart format) to apply.

## 0.6.0 — 2026-12-13

### Added

- **Antigravity CLI (`agy`) integration**, staying strictly within the
  terminal-not-tool rule:
  - Recognizes `agy` processes alongside `claude` and `codex` in
    `ProcessProbe`.
  - Adds `Agents::Antigravity` and hidden `agents_control internal-hook-relay`
    bridging `~/.gemini/config/hooks.json` command hooks over stdin/stdout to
    the loopback HTTP server without putting secrets in `hooks.json` or `argv`.
  - Forwards `ask_question` calls immediately with clickable option buttons
    (skipping multi-select prompts and open-ended choices), reads root `Stop`
    assistant text from the hook-delivered `transcriptPath` (filtering subagent
    and partial-idle stops), and offers recent files exclusively from the
    hook-delivered transcript path.
  - Extends `ScreenWatcher` to detect Antigravity numbered Ask-tier prompt
    cards and unnumbered folder-trust cards (replied to via matching
    keystrokes), without false-triggering on `esc to cancel` status bars.
  - Extends `RateLimitWatcher` to parse Antigravity's relative quota reset
    durations (`Resets in 167h34m54s`) and persist weekly TTLs past 24 hours.
- **Unified `tool · dir #hash` headers** across `/tabs`, Telegram
  notifications, continuation chunks, `ScreenWatcher`, `RateLimitWatcher`, and
  `📄 context` transcript views.
- **`Doctor` now checks both `claude` and `agy` binaries and hook status.**

### Changed

- **Strict cross-tool pane isolation in routing:** `Router`, `Channel`,
  `ScreenWatcher`, and `RateLimitWatcher` record `agent`, `from_agent`, and
  `hook_session_id` separately so reusing a terminal tab for a different tool
  or leaving a plain shell never misroutes replies, corrupts transcript caches,
  or breaks disambiguation rebinding.
- **Hardened `RateLimitWatcher`** to require explicit exhaustion wording before
  `resets` and ignore diff/code lines and quoted strings.
- **`Hooks::Relay` emits explicit `"allow"` on ignored `PreToolUse` / `Stop`**
  so `Antigravity` handles Auto vs Ask tiers natively and never interprets an
  empty `{}` response as a denial.

### Fixed

- **Ruby 3.1 compatibility restored:** replaced Ruby 3.2-only
  `Thread::Queue#pop(timeout:)` in `Pending` with `Mutex` + `ConditionVariable`,
  and aligned `Doctor#ruby_check` with `gemspec`'s `>= 3.1` requirement.
- **Stopped `Bot#poll_once` / `/reload` restart loops** by advancing the
  update offset before handling updates, guarding `Daemon#reload!` with a
  mutex, and restoring cooked tty mode before `exec`.
- **Security & reliability hardening:**
  - Restricted `/getfile` from serving `agents_control`'s own credential,
    config, store, and hook files.
  - Hardened `Policy.reckless_delete` against chained shell operators (`;`,
    `&&`, `||`, `|`) and `sh -c`/`bash -c` wrappers.
  - Rescued logger I/O errors in `Dispatcher#log`, `Hooks::Server#log`,
    `Router#log`, and `Daemon#log` so fail-open handlers stay fail-open.
  - Added `Mutex` synchronization + atomic `0600` temp-file writes to `Config`
    and `Secrets::Providers::File`, `0600` creation to Telegram downloads,
    `CGI.escape` path-segment escaping in `Api#file_url_for`, request size
    limits and empty-secret rejection in `Hooks::Server`, and malformed/large
    JSONL guards in `Transcript`.
  - Fixed `Router` handling of empty/non-text updates while composing,
    `allowed?(nil)` with blank config entries, `tabs_for` fallback past plain
    subshell tabs, `resolve_disambiguation` after an agent exits, and
    `Console#open_settings` row 9 + `Console#hooks` secret generation.
  - Fixed `Store` atomic temp names, `put_if_absent` for `last:`, startup
    pruning in `Daemon`, `AutoReloader` local pushes, `Registry` mutex
    serialization, single iTerm2 scan retry, and `ClaudeCode.ours_hook?` URL
    matching.

## 0.5.0 — 2026-11-06

### Added

- **`/reload`** restarts the daemon into updated code. A preflight
  proves the updated code at least loads before committing to it —
  the restart tears down hooks and the bot first, so there's no way
  back if the new code can't even boot.
- **`/getfile`** sends a session's recently touched file straight back
  — a tab number lists the recent ones to pick from, instead of
  needing the path.
- **A tappable number button under every `/tabs` entry** switches to
  and starts talking to that session, the same as `/run N` but without
  typing it.
- **Ambiguous sessions are resolved by a button, not a bare error.**
  Two real tabs sharing a directory can't be told apart from Claude
  Code's hook payload alone — it carries no OS-level identifier.
  Tapping the right one now teaches the mapping, so every later
  message from that same agent resolves on its own from then on.
- **A failed file send or download offers a "Try again" button**
  instead of just reporting the error — for a dropped connection or
  Telegram rate-limiting, not for a file that's simply too large or an
  outright rejection, where retrying would just fail the same way.
- **`daemon.auto_reload`**: the daemon notices when the code on disk
  has already been updated — by hand, or by an agent — and restarts
  into it, so that doesn't also have to be remembered separately. On
  by default.

### Changed

- **A slow file download no longer blocks the rest of the chat.** It
  used to run inline, holding up every other message queued behind it;
  it now runs on its own queue.
- **Fetching and pulling new code on its own (`daemon.auto_update`) is
  now off by default**, separate from `auto_reload` above. It's the
  one that decides, unattended, to trust whatever's newest upstream —
  `auto_reload` never decides anything on its own, it only notices
  code that's already there.

### Fixed

- **The daemon crash-looped under launchd on any non-ASCII byte** (a
  Cyrillic character, for instance) in `~/.claude/settings.json`.
  launchd's minimal environment has no `LANG`/`LC_ALL`, so Ruby's
  external encoding defaulted to US-ASCII there.
- **A manually launched daemon could crash with `cannot load such file
  — thor (LoadError)`** on `/reload`, from relying on the ambient gem
  environment instead of the project's own bundle. The entry point now
  pins itself to `vendor/bundle` whenever one is present.

## 0.4.1 — 2026-10-14

### Fixed

- **A photo or file sent without a reply now goes to the session that
  spoke last**, the same as text does since 0.4.0. It was only saved,
  and the path handed back, so it had to be sent again as a reply. The
  caption goes with it, and so does the rest of an album. Photos, video,
  audio, voice messages, video notes and animations are all covered.
  Only an agent receives it: a bare path typed into a shell is a
  command, not a file handed over, so a shell still just gets the file
  saved.

## 0.4.0 — 2026-10-10

### Changed

- **Text sent without a reply now goes to the session that spoke
  last.** Until now it got "I don't know that command". The last
  session is whichever one the bot most recently sent a message about
  — a notification, `/screen`, `/context` — and the text is handled
  exactly as a reply to that message would be. A reply still wins over
  it, and commands (`/…`) are never typed into a session. If that
  session is a plain shell, the text is typed into the shell.

### Fixed

- **A tab's agent was missed by a daemon that had been running a
  while.** The per-tab view of the process list was never refreshed, so
  an agent started after the daemon did showed as a plain shell
  in `/tabs`.
- **An agent was shown as a plain shell once Claude Code renamed its
  own process** to `Claude` partway through a long session.
- **A reply to an agent that had `cd`'d into a subfolder found no
  tab.** The nearest agent in a directory above is now taken to be the
  same one; a plain shell up there never is.
- **A dropped network lost what it carried.** A notification that hit
  an outage is retried in the background for about a quarter of an
  hour, a file from the phone is downloaded again a few times before it
  is reported, and the poller's pause after a network error now tops
  out at 10 seconds instead of a minute.
- **The rest of an album now follows its first file** to the agent it
  was sent to, instead of only being saved. Never into a shell.
- **The daemon's log lines no longer land on top of the line being
  typed** in the console.

## 0.3.1 — 2026-09-11

### Fixed

- **The daemon went permanently deaf on a routine network error.**
  Network failures were translated into a retry by matching a
  hand-written list of `Errno` constants. `EADDRNOTAVAIL` — what a VPN
  reconnecting produces — wasn't on it, so it escaped every rescue and
  killed the polling thread. The process stayed up, the hook port kept
  answering, agent events kept arriving, and nothing from Telegram ever
  did again. The list is now the whole `SystemCallError` family, and a
  backstop catches anything still unaccounted for.

### Added

- **`doctor` reports whether the daemon is still listening**, not just
  whether it's running — the hook port answers the same either way, so
  a dead poller was indistinguishable from a healthy one. A successful
  poll leaves a timestamp; `doctor` reads it and says how long ago.

## 0.3.0 — 2026-09-11

### Changed

- **`/run` now holds back a few destructive commands.** A recursive
  force delete aimed at `/` or `$HOME`, a fork bomb, `mkfs`, `dd` to a
  raw device. They come back naming what they do, and one tap sends
  anyway.
- Nothing else is affected: `rm -rf /tmp/build`, `cat .env` and
  `git push --force` go straight through. A seatbelt against the wrong
  tab number, not a filter — `bash -c 'rm -rf ~'` is not caught.

### Added

- **Optional passphrase** for those commands, instead of a tap.
  `agents_control passphrase set|clear|status`, offered during `setup`
  and from the bot itself.
  - PBKDF2-HMAC-SHA256, 210k iterations, salted; Keychain or libsecret;
    never argv.
  - The message carrying it is deleted from the chat once read.
  - Set from the chat, it guards against whoever reaches that chat
    later, not whoever has it now.
- **Files can be sent to a session** — photos, video, voice, documents.
  - Saved to `~/.local/state/agents_control/inbox/`; the pane gets the
    local path, never a link (the download URL contains the bot token).
  - Target: caption `/run N …`, or reply with the file to a session's
    message. Otherwise the path just comes back in the chat.
  - Kept `telegram.inbox_keep_days` (14), then swept.
- `/status`, `/settings` and `doctor` report whether a passphrase is set.

### Fixed

- **No panes were listed on tmux 3.5** — Debian 13's and Ubuntu
  24.10's. It prints the record separators as octal escapes where 3.7
  emits the bytes, so the parse found nothing and `/tabs` came back
  empty with no error.
- **The startup hook check probed whichever hook was listed first** —
  ours only until you have a `Stop` hook of your own. It replayed that
  entry's headers to its URL without TLS, sending a third party's
  bearer token in cleartext once per daemon start. Found by its marker
  now, and only probed on loopback.

### Internal

- The suite runs on Linux (554 tests, both platforms). It was green on
  macOS and 88 failures deep on Linux, which is how the tmux bug above
  survived a release.
- The suite fails if a test is written where Minitest won't collect it.

## 0.2.3 — 2026-09-04

- Menus whose options span several lines reach Telegram as buttons.
- A pager is caught by what's on screen, not only by its name.

## 0.2.2 — 2026-09-01

- Confirm before sending text into a pager, editor or REPL — a tab
  inside `less` reads a command as keystrokes and nothing runs.

## 0.2.1 — 2026-09-01

- `/run` against an agent confirms the send instead of dumping the
  transcript.

## 0.2.0 — 2026-09-01

- `/run` shows the command's actual result, anchored on the echoed
  command rather than a screen diff.

## 0.1.1 — 2026-09-01

- Name Claude Code explicitly wherever a feature is Claude-only.

## 0.1.0 — 2026-08-31

First release. Tab list, commands, screen and new sessions from
Telegram; for Claude Code, its questions and permission requests as
buttons, AskUserQuestion with one button per option.
