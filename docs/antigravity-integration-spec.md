# Antigravity CLI integration — spec

Status: not started. This is the brief for building a third agent
adapter, after Claude Code (full) and Codex (terminal-only). Written
2026-12-10, researched against Google's current docs — Gemini CLI was
retired into **Antigravity CLI** around 2026-06-18, so anything found
under the old `gemini-cli`/`geminicli.com` docs no longer applies;
everything below is Antigravity-specific.

## Governing principle — read this before writing any code

agents_control controls the **terminal, never the tool**. See
AGENTS.md's "Integration principle" section — this spec is bound by
it, not an exception to it. Concretely, for this integration:

1. **Terminal control** — reading the screen and typing text into it,
   the same way a person at the keyboard would, via the existing
   iTerm2/tmux backends. This is the primary mechanism and must work
   completely on its own, with zero Antigravity-specific code beyond
   recognizing its process name.
2. **hooks.json** — Antigravity's own, officially documented, shipped
   extension point. Used exactly the way Google's docs describe: a
   local command Antigravity spawns and waits on, nothing more. This
   is an *additive* enhancement layered on top of (1), mirroring
   exactly how the existing Claude Code adapter uses Claude Code's
   hooks — not a different, riskier model.

Nothing in this integration may: script Antigravity's GUI to
impersonate a human around a limit; read, write, or replay any
undocumented internal file, session format, or network traffic;
reimplement or stand in for Antigravity's own agent loop. If a wanted
feature can only be built by crossing that line, the answer is "don't
build it," not "build it carefully." Google polices exactly this kind
of automation; crossing the line risks the account behind it, not
just a lint warning.

## What's confirmed about Antigravity CLI right now

- Binary name: **`agy`**, a standalone Go binary (not npm). Installed
  via Google's own curl/PowerShell script, winget, or Homebrew, to
  `~/.local/bin/agy` on macOS/Linux. `agy --version` checks it's there.
- It already shows up, unprompted, in a live scan of this machine's
  iTerm2 tabs: several tabs' *title* reads literally `agy` — almost
  certainly the raw process name echoed via OSC the same way `-zsh`
  shows for a bare shell. **Verify this is the real `comm` value from
  `ps`** (not just a title) before relying on it — same caution the
  codebase already applies to Claude Code titles (see "Why a tab's
  title can't be trusted" in the README).
- Hooks are configured in a **dedicated `hooks.json`**, not
  `settings.json`:
  - Workspace: `.agents/hooks.json` at the project root.
  - Global: `~/.gemini/config/hooks.json` (yes, still under `~/.gemini`
    — the product kept its old config namespace through the rename).
  - A hook can also ship inside an installed plugin.
  - Docs don't state workspace/global merge precedence. **Install only
    at the global path**, same as the existing Claude Code adapter
    only ever touches `~/.claude/settings.json` — this sidesteps the
    whole question instead of needing to reason about it.
- There is **no "http"/webhook hook type** — only `"command"` (a local
  subprocess), same constraint Gemini CLI had. A relay process is
  required; see "Shim design" below.
- **Unconfirmed but real risk**: a Google forum thread
  ([discuss.ai.google.dev/t/.../178288](https://discuss.ai.google.dev/t/stop-and-posttooluse-hooks-in-agents-hooks-json-never-fire-antigravity-ide-1-107-0-windows/178288))
  reports Stop and PostToolUse hooks never firing at all on Antigravity
  IDE 1.107.0, Windows, as of August 2026, with no resolution visible
  in the thread. That's the IDE, not the CLI, and it may already be
  fixed — but it means hooks here get treated as a best-effort
  enhancement, never the only path to a working feature.

## Event model

Antigravity's documented events (from `antigravity.google/docs/hooks`,
no others listed): `SessionStart`, `PreToolUse`, `PostToolUse`,
`PreInvocation`, `PostInvocation`, `Stop`. No `Notification`, no
`SessionEnd`, no `UserPromptSubmit`.

Two JSON shapes, by event:

```json
{
  "my-adapter": {
    "PostToolUse": [
      { "matcher": "*", "hooks": [{ "type": "command", "command": "...", "timeout": 600 }] }
    ],
    "Stop": [
      { "type": "command", "command": "...", "timeout": 600 }
    ]
  }
}
```

- `PreToolUse`/`PostToolUse`: array of `{matcher, hooks: [...]}` groups
  — `matcher` is a tool-name pattern.
- `SessionStart`/`PreInvocation`/`PostInvocation`/`Stop`: a **flat**
  array of handler objects directly under the event key — no
  `matcher` wrapper, and `matcher` is ignored here even if present.
- Handler fields: `type` (optional, defaults to `"command"`),
  `command` (required), `timeout` (optional integer, **seconds**,
  default 30 — not milliseconds; set it explicitly, same reasoning as
  Claude Code's `timeout` override for `answers.reply_timeout`).

Command I/O, confirmed from the docs:

- **Input**: JSON on stdin, **camelCase**. Common fields:
  `conversationId`, `workspacePaths`, `transcriptPath`,
  `artifactDirectoryPath`, `modelName`, `lastUserInput`,
  `hookEventName`, `cwd` (documented as *not* the hook process's own
  cwd — don't use it as a path signal; prefer `workspacePaths`).
  No session-id environment variable is documented — `conversationId`
  in the JSON body is the only identifier, unlike Claude Code which
  also offers env vars as a fallback.
- **Output**: JSON on stdout.
  - `PreToolUse`: `decision` (required: `allow` / `auto_approve` /
    `deny` / `ask` / `force_ask` / `deny_unless_prior_grant`), plus
    `reason`, `overwrite`, `permissionOverrides`.
  - `PostToolUse`: `{}`.
  - `SessionStart`/`PreInvocation`/`PostInvocation`: `injectSteps`
    (accepts `systemMessage`, `userMessage`, `errorMessage` — whether
    `userMessage` actually becomes a real user turn is **ambiguous in
    the docs**; verify empirically before relying on it).
  - `Stop`: `decision` (`"continue"` re-enters the loop; anything else
    allows the stop) plus `reason` — **the docs say `reason` is
    injected as a system message, not a user turn.** This differs
    from Claude Code's Stop, where the blocked reason is replayed as
    if the user typed it. Treat this as unverified until tested: a
    Telegram reply relayed this way may carry less weight with the
    model than it does today with Claude Code.
  - **Exit codes are undocumented.** Don't depend on them — always
    print valid JSON to stdout and exit 0, mirroring how the shim
    should behave defensively regardless of what Antigravity actually
    does with a non-zero exit.
- `Stop`'s payload also carries `terminationReason`, `fullyIdle`, and
  `continuationActive` (guards against re-triggering your own loop,
  the equivalent of Claude Code's `stop_hook_active`). `fullyIdle`
  looks like the right signal for telling "the agent is genuinely done
  and idle" apart from "stopped mid-turn, waiting on something" —
  Claude Code's own `:finished` vs `:needs_input` split has no
  dedicated Antigravity event to key off, so it has to come from this
  field instead. Confirm its actual values against a live hook call
  before trusting it.

## Mapping to the existing `Event`/`Dispatcher` model

| Claude Code (today) | Dispatcher `Event#kind` | Antigravity | Notes |
|---|---|---|---|
| `SessionStart` | `:started` | `SessionStart` | Direct. |
| `SessionEnd` | `:ended` | *(none)* | No equivalent event exists. Leave unimplemented rather than inventing one. |
| `PermissionRequest` | `:needs_permission` | `PreToolUse` (matcher `"*"`) | Antigravity's `decision` has more values than we need; emit only `allow`/`deny` for v1. |
| `Stop` | `:needs_input` / `:finished` | `Stop` | Split by `fullyIdle` (needs verification) instead of a `stop_hook_active`-style flag; response semantics differ — see above. |
| `Notification` | `:finished` / `:progress` | *(none)* | No documented equivalent. `PostInvocation` is the closest per-call signal but fires on every model call, not on "agent idle" specifically — likely too noisy to map 1:1. |
| `StopFailure` | `:error` | `Stop`'s/`PostToolUse`'s `error` field | Not a separate event — check for a non-empty `error` field on the payload instead. |

`handles?` disambiguation is free: Antigravity's payload uses
camelCase (`hookEventName`), Claude Code's uses snake_case
(`hook_event_name`) — `Agents::Antigravity.handles?(payload) =
payload.is_a?(Hash) && payload.key?("hookEventName")` never collides
with `Agents::ClaudeCode.handles?`.

## Shim design (no http hook type exists)

A tiny relay is unavoidable: Antigravity only spawns local commands.
Keep it inside the existing `agents_control` executable rather than a
separate shipped file — it needs no new distribution mechanism and no
new way to find the daemon's port/secret:

1. New hidden CLI entry point (e.g. `agents_control internal-hook-relay`)
   that `hooks.json`'s `command` field points to, identically for
   every event (the event name arrives via `hookEventName` in stdin,
   so one script serves all of them — exactly how `hook_entry` already
   works for Claude Code, just inverted: there, we build the URL per
   event; here, the one relay command reads which event it got).
2. It reads stdin, loads `Config` and `Secrets` exactly as `Daemon`
   does (`@secrets.get(:hook_secret)`, `config.get("hooks.port", ...)`)
   — the bearer secret never touches argv or the hooks.json file
   itself, consistent with the project's existing secrets handling.
3. POSTs the stdin JSON, with the same `Authorization: Bearer` header
   Claude Code's hooks use, to the *same* existing `Hooks::Server`
   endpoint (`http://127.0.0.1:<port>/<hookEventName>`) — no server
   changes needed at all; `Dispatcher#handle` already dispatches by
   `agent.class.handles?(payload)`.
4. Translates the HTTP JSON response into whatever Antigravity expects
   on stdout for that event (per the table above), and always exits 0
   with valid JSON — see "exit codes are undocumented" above.

## Matching "our own" hook entries — apply the lesson already paid for

The Claude Code adapter just had a real incident: Claude Code's own
settings writer round-trips `settings.json` for reasons that have
nothing to do with hooks, and keeps only fields its own hook schema
recognizes — a custom `"_agents_control"` marker key silently vanished
on the next unrelated settings change, so `install!` stopped
recognizing its own past entry and piled up sixteen duplicate groups
over time (fixed in `agents/claude_code.rb` — matching by the hook's
`url` shape now, not only the marker).

`hooks.json` is a dedicated file we fully own, which lowers this risk,
but Antigravity's own `/hooks` enable/disable command (or the IDE's
Settings > Customizations > Hooks toggle) could still rewrite it.
Apply the same fix from day one here instead of rediscovering it:
recognize an "ours" handler by the **`command` field's shape** (an
absolute path to this gem's own executable with the relay subcommand),
not a custom marker alone.

## Rollout order

**Phase 1 — ships now, zero new risk.**

1. Confirm the process name first: with an `agy` session running, run
   `ps -A -o comm=` (what `ProcessProbe#refresh` itself runs) and check
   the exact string it prints for that pid — `agy`, not a wrapper
   script path or `antigravity`. The iTerm2 tab title alone is not
   proof; see the caution above.
2. Add `"agy" => :antigravity` to `ProcessProbe::AGENT_BINARIES`
   (`lib/agents_control/process_probe.rb`) — the only line this phase
   needs.
3. Add a test to `test/process_probe_test.rb` the same way
   `test_finds_agent_in_tab_where_it_actually_runs` does for Claude
   Code, using a fixture `ps` line with `agy` as the command.

That's the whole phase: it alone makes Antigravity CLI sessions show
up in `/tabs`, typeable and readable through Telegram — matching the
Codex tier described in the README's status line ("visible and
controllable through the terminal, but without the question relay").
No hooks, no vendor-specific risk, nothing to get wrong.

**Phase 2 — experimental, validate by hand first.**

1. Build the relay CLI command and `Agents::Antigravity` adapter per
   the mapping above, closely mirroring `agents/claude_code.rb`'s
   shape (`to_event`/`to_response`/`install!`/`uninstall!`/`installed?`
   /`handles?`). In particular, `install!` and `uninstall!` must
   preserve any foreign hooks already in `hooks.json` exactly the way
   `ClaudeCode#install!`/`#uninstall!` do for `settings.json` —
   `test_install_keeps_foreign_settings_and_hooks` and
   `test_uninstall_removes_only_ours` in `claude_code_test.rb` are the
   tests to mirror for this, word for word if useful.
2. Wire it in: add `Agents::Antigravity.new` to the `agents` array in
   `lib/agents_control/daemon.rb` (`def agents = @agents ||= [...]`)
   once the adapter exists — forgetting this step means a correctly-
   built adapter that `Dispatcher` never calls.
3. Register the relay command in `cli.rb` as a Thor command with no
   preceding `desc` call, the same way this project would hide any
   internal-only entry point from `agents_control help` — it's a
   plumbing target for `hooks.json`, not something a person runs by hand.
4. Prove each documented ambiguity by hand in a throwaway project
   before trusting it in `Dispatcher` for real: does `Stop` actually
   fire at all (the forum report above is reason enough not to assume
   it); does a `userMessage` from `injectSteps` really land as a user
   turn or only as context; what a non-zero exit or malformed stdout
   on the relay's part actually does on Antigravity's side.
5. Every behavior change still needs a test, per AGENTS.md — mirror
   `claude_code_test.rb`'s structure (event parsing, install/uninstall/
   dedup, response shaping) for the new adapter and relay.
