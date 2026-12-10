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

## Co-existence with Claude Code, Codex, and plain terminal sessions

Nothing about adding Antigravity is exclusive with any other agent or
with a bare shell — worth stating plainly, because it's already
guaranteed by the existing architecture, not something this
integration needs to build:

- `Registry#sessions` always returns every session from every
  backend — iTerm2 tabs and tmux panes alike — regardless of what's
  running in each one; `Registry#agents` is just the subset where
  `session.agent?` is true (`registry.rb:35-46`). A Claude Code tab, a
  Codex tab, a bare shell, and (once Phase 1 lands) an Antigravity tab
  all sit side by side in the same list today, with zero extra code.
- `ProcessProbe::AGENT_BINARIES` is already a dict, not a single
  value — `{"claude" => :claude_code, "codex" => :codex}`
  (`process_probe.rb:19-22`). Adding `"agy" => :antigravity` is one
  more entry in that same dict, not a switch to a different mode.
- `Daemon#agents` is an array (`@agents ||= [Agents::ClaudeCode.new]`,
  `daemon.rb:110`), and `Dispatcher` picks the right one per incoming
  hook payload via `handles?`. Adding `Agents::Antigravity.new` to
  that array (Phase 2) means Claude Code hooks and Antigravity hooks
  arrive on the very same `Hooks::Server`, same port, routed by
  payload shape (camelCase `hookEventName` vs snake_case
  `hook_event_name`) — not by any "which agent is active right now"
  global state, because there isn't one.
- Codex already has no hooks adapter at all, by deliberate choice
  (AGENTS.md's "Integration principle"), and still coexists today —
  terminal-controlled only, same tier as a plain shell tab. Phase 1
  puts Antigravity at exactly that same tier before Phase 2 exists.

So: Claude Code in one tab, Codex in another, a bare shell in a third,
Antigravity in a fourth, all at once, in the same Telegram chat —
already works once Antigravity is recognized, no coordination code
needed beyond what's already in this spec's two phases.

## tmux across windows and terminals

`Terminals::Tmux#sessions` runs `tmux list-panes -a`
(`terminals/tmux.rb:39`) — `-a` lists every pane, in every window, of
every session, on the tmux **server**, not just whatever's attached
to the terminal window currently in focus. That already covers a tmux
session split across several windows, multiple tmux sessions, and a
pane attached inside one iTerm2 window while another pane from the
same server sits attached elsewhere (or detached entirely) — no new
code, it's a property of the one `list-panes -a` call already made on
every scan.

Two real edges, worth naming rather than silently assuming either way:

- **A second tmux server on a custom socket** (`tmux -L somename`)
  is invisible to a bare `list-panes -a`, which only talks to the
  default socket. Only matters if a non-default `-L`/`-S` is actually
  part of the workflow — if every tmux session here uses the default
  server, there's nothing to do.
- **tmux reached over SSH, running on a different machine**, is out
  of scope by the governing principle itself, not an oversight:
  agents_control only ever controls terminals on the machine the
  daemon runs on. A session that's `ssh`'d elsewhere and runs tmux
  there is a tmux server this daemon has no socket path to — the fix,
  if it's ever needed, is a second agents_control daemon running on
  that remote machine, not reaching across the SSH connection from
  this one.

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

## Terminal-level parity: menus, rate limits, auto-variants

Three things Claude Code already gets through pure terminal control —
no hooks involved — must work for Antigravity too, and per the
governing principle above, **the same way**: reading the screen and
typing into it, never a hook's structured `decision` field, even once
Phase 2 hooks exist.

1. **Buttons when the agent is waiting on the user.**
   `ScreenWatcher` (`lib/agents_control/screen_watcher.rb`) already
   does this — and it is *not* Claude-Code-specific where it matters:
   `candidates` pulls from `@registry.refresh.agents`, i.e.
   `Registry#agents` (`sessions.select(&:agent?)`), which is agent-
   agnostic by construction. The only Claude-Code-specific part is the
   two regexes that recognize *how Claude Code draws* a menu on
   screen (`CURSOR_OPTION` / `OPTION`, keyed to its `❯ 1. … / 2. …`
   style).
   **This almost certainly needs a different detector, not just a
   different regex.** Research against `antigravity.google/docs/
   permissions.md` and `/docs/cli/reference` turned up no numbered-
   list prompts at all — Antigravity's interactive moments are
   keybinding cards: `y`/`n` to allow/reject a tool or command,
   Ctrl+R to open the Artifact Review panel (Shift+A approves
   everything in it), Ctrl+K to approve a waiting subagent, Alt+J to
   jump to one. None of these are "pick 1 of N options drawn as a
   list" the way Claude Code's folder-trust or model-switch menus
   are — they're a single yes/no-shaped decision, or a jump-to-it
   shortcut. So the Antigravity detector's job isn't `parse_menu`
   with a different regex; it's: notice the *card itself* is on
   screen (its own literal marker text — capture this from a live
   session), and reply with the matching **keystroke**, not a typed
   line. The two Telegram buttons for this case are just "✅ allow" /
   "❌ reject" mapped to `y`/`n`, same spirit as `ScreenWatcher`'s
   buttons but a different `backend.send_text` payload under the
   hood. **Verify by hand**: trigger a real Ask-tier prompt in a live
   `agy` session (e.g. a command outside the sandbox under Request
   Review) and capture the literal screen text and the keys that
   dismiss it, before writing any detection regex.

2. **Rate-limit auto-resume, including weekly windows.**
   `RateLimitWatcher` (`lib/agents_control/rate_limit_watcher.rb`) is
   the same story: `candidates` is the same agent-agnostic
   `registry.agents`, and it already distinguishes a bare
   session-length reset ("resets 3pm") from a weekly one ("resets
   Oct 9, 10am") via `HAS_DATE`. What's unverified is only whether
   Antigravity's own limit message matches `PATTERN`
   (`/\blimit\b.{0,60}?\bresets?\b.../i`) — the two official pages
   fetched for this spec say nothing about quota-message wording at
   all, so there's no shortcut here: capture the literal text of both
   a 5-hour and a weekly Antigravity limit message from a live
   session before assuming either does or doesn't match; adjust
   `PATTERN` (or add an Antigravity-specific one) based on what's
   actually seen, not on the Claude Code wording above. Forum reports
   (not official docs — treat as a hint, not a spec) describe the
   5-hour allowance and the weekly pool as coupled: the 5-hour quota
   only keeps refreshing while the weekly pool isn't exhausted, so a
   "resets in 5 hours" message can later turn into a multi-day one —
   `RateLimitWatcher#check`'s existing behavior of overwriting a
   stored `spec` whenever the detected text changes already handles
   that case correctly (`saved["spec"] != spec` re-triggers
   `remember`), so no new logic should be needed there, only the
   pattern/wording check above.
   A second signal worth building in alongside the reactive one:
   `/usage` (or the `usageIndicators: "reset"` status-line option,
   which shows "time until the active model's quota resets" and a
   quota percentage continuously) can be read proactively — typed
   into the pane and the response screen-scraped, same terminal
   control as everything else — rather than only reacting after a
   limit message appears. Worth prototyping once the exact `/usage`
   output format is captured from a live session.

3. **Auto-selecting an "Auto" variant — corrected after reading the
   actual docs, scope narrower than first assumed.** There is no
   evidence of a per-prompt "Auto" *choice inside a menu* anywhere in
   `antigravity.google/docs/permissions.md` or `/docs/cli/reference`
   — no numbered list offers it, and the `/model` picker's own
   Orchestrator planner choices (Neon / Carbon / Argon) don't include
   one either. "Auto" in Antigravity is a **session-wide permission
   preset/mode**, not a per-question option: the App's permission
   preset list is Request Review / Auto / Turbo (`"Auto"` = "Automatically
   decide if commands run" — safe, reversible commands run without
   asking; risky or irreversible ones still do), and the CLI's
   equivalent is `agentMode` (`default` / `accept-edits` / `auto` /
   `plan`, cycled with Shift+Tab) plus the separate `toolPermission`
   setting (`request-review` / `proceed-in-sandbox` / `always-proceed`
   / `strict`). Flipping either of those is a standing decision about
   how much autonomy to grant the agent — not something this
   integration should silently do on the user's behalf, any more than
   the Claude Code adapter changes Claude Code's own permission mode
   today. **So: don't build a "type the auto option" feature against
   a menu that doesn't appear to exist.** What the user actually asked
   for ("выбирать автоварианты если такие есть" — pick the auto
   variant *if one exists*) is better served by: (a) leaving mode
   selection to the user, who can already set `agentMode: auto` or a
   permission preset themselves to get fewer prompts in the first
   place, and (b) treating this as a standing question to re-check
   once Phase 2 is being built and more of the real UI has been seen
   firsthand — if a genuine in-menu "Auto" choice does turn up
   somewhere these two pages didn't cover (the `/model` or
   `/permissions` picker overlays weren't fetched), the same
   immediate-select-and-notify idea from the original draft of this
   section still applies; it just isn't confirmed to be needed yet.

## File transfer: sending files in, offering files out

Three distinct mechanisms today, with different amounts of new work:

1. **Telegram → agent (free, Phase 1).** `Router#deliver_file`
   (`channels/telegram/router.rb:385`) downloads whatever Telegram
   attachment arrived via `Inbox`, then types the resulting local
   path into whichever session the caption/reply/album points at —
   `with_path`/`type_into_session`, pure terminal control, nothing
   agent-specific. The moment an Antigravity session shows up as a
   recognized agent (Phase 1, step 2 above), sending it a photo or a
   document from Telegram already works, unchanged.
2. **Agent → Telegram via `/send <path>` (free, Phase 1).**
   `Router#send_file` (`router.rb:995`) just calls
   `@api.send_document` on whatever local path the user names — no
   agent awareness at all. Already works for any session, Antigravity
   included, the moment it's visible in `/tabs`.
3. **"Recent files" auto-offer (Phase 2, hooks-only — don't port the
   fallback path).** `Router#offer_recent_files` (`router.rb:978`)
   is the one piece with real agent-specific plumbing: it reads
   `Transcript.for_cwd(session.cwd, root: transcript_root)`
   (`lib/agents_control/transcript.rb`) to find which files the agent
   recently touched (by scanning `Read`/`Edit`/`Write`/`NotebookEdit`
   tool-use blocks) and offers them as download buttons. `Transcript`
   itself documents the *primary* source as "the JSONL file whose
   path the agent sends with every hook" — `for_cwd`'s directory-slug
   reconstruction (`~/.claude/projects/<cwd-with-/-and-_-replaced-by-
   -->`) is explicitly a **fallback** "for a tab the hooks never sent
   anything about," used only when no hook has told it the real path
   yet.
   For Antigravity, build only the hook-fed path, skip the fallback:
   the hook payload already carries `transcriptPath` (and
   `artifactDirectoryPath`) directly (see "Event model" above) — cache
   it per `conversationId` as hook events arrive, same as Claude
   Code's handler does implicitly by having the path handed to it
   every time. Reconstructing Antigravity's own project-directory
   naming convention independently (the way `for_cwd`'s fallback does
   for Claude Code) means guessing at an undocumented on-disk layout
   that Google hasn't published — exactly the kind of thing the
   governing principle above rules out, for a vendor that's already
   named as the one that polices this. Skip it; a session with no
   hook data yet simply has no "recent files" button, same as it
   would for Claude Code before its first hook fires.
   Also unverified and worth capturing from a live session before
   writing the parser: Antigravity's transcript JSON schema (is it
   JSONL like Claude Code's? same `message.content` block shape?) and
   its own tool names for file-touching operations — `Read`/`Edit`/
   `Write`/`NotebookEdit` are Claude Code's names, not necessarily
   Antigravity's.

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
4. Capture real screen text from a live `agy` session for an Ask-tier
   prompt card and, separately, a rate-limit message (both the
   5-hour and the weekly wording) — see "Terminal-level parity"
   above. Build the card detector + keystroke reply for (1), and
   check the limit text against `RateLimitWatcher`'s `PATTERN` for
   (2), extending it if Antigravity's wording differs from Claude
   Code's.
5. No extra work needed for file transfer — sending a file in via
   Telegram and `/send`-ing one out both already work the moment
   step 2 lands (see "File transfer" above, items 1–2). The "recent
   files" auto-offer is Phase 2 only (item 3 there).

Step 2 alone (recognizing the process) already makes Antigravity CLI
sessions show up in `/tabs`, typeable and readable through Telegram,
including sending and receiving files by hand. Step 4 brings it to
parity with Claude Code on waiting-for-a-decision prompts and rate
limits too — all of it through reading the screen and typing into it,
no hooks, no vendor-specific risk, nothing to get wrong.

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
6. "Recent files" auto-offer: cache each session's `transcriptPath`/
   `artifactDirectoryPath` as hook events arrive, and feed it to a
   `Router#offer_recent_files`-equivalent — hook-fed path only, no
   independent directory-slug reconstruction; see "File transfer"
   above for why.
