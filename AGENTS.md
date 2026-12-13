# AGENTS.md

## Setup

Ruby 3.1+. No native extensions to compile.

```sh
bundle install
```

## Build & test

```sh
rake test
```

Minitest, no mocking gems — hand-rolled `Fake*` doubles in
`test/test_helper.rb` (`FakeExecutor`, `FakeApi`, ...). External
commands (`osascript`, `tmux`, `ps`, `security`) are never actually
invoked in tests; `test/fixtures.rb` holds recorded real command
output used to build those fakes.

Run a single file: `ruby -Itest test/path/to/file_test.rb`.

## Code style

- Comments explain non-obvious *why* (an external system's quirk, a
  security constraint, a subtle invariant) — never restate what the
  code already says through naming. If removing a comment wouldn't
  confuse a reader, don't add it.
- No mocking frameworks. Test doubles are small, purpose-built classes.
- External I/O (shell commands, HTTP, filesystem) goes through
  `Executor`/`Which` so it's swappable in tests — don't shell out or
  hit the network directly from business logic.
- Secrets never touch argv, the config file, or git. See `secrets.rb`
  and the README's Security section before changing anything there.
- Fail-open: a daemon crash or a background watcher's error must never
  block the agent it's watching. Rescue broadly at watcher-loop
  boundaries; never let a `rescue` handler's own failure (e.g. a
  logging call) escape past it.

## Integration principle

Every agent adapter controls the *terminal*, never the tool. The only
two legitimate signal paths are: (1) reading the screen and typing text
into it, exactly the way a person at the keyboard would — iTerm2/tmux,
already true of the Claude Code adapter; (2) whatever extension point
the vendor itself documents and ships for that purpose (Claude Code's
hooks). Never anything past that line — no scripting a tool's GUI to
impersonate a human around a limit, no reading or replaying its
internal/undocumented files or network traffic, no reimplementing or
standing in for its own agent loop ("harness"). This is why Codex was
never adapted around its hooks' limits instead of worked around some
other way, and it governs every future adapter (Antigravity CLI
included) the same way: a vendor that polices this kind of automation
bans accounts for crossing it — this is a hard line, not a style call.

## Security notes

The daemon binds its hook server to `127.0.0.1` only and talks to
Telegram via long-polling (outbound only) — don't add anything that
listens on a non-loopback interface or opens an inbound port. Tokens
live in Keychain/libsecret via `Secrets`, never in `config.yml`, argv,
or logs.

## Authorship

Commits and PRs carry one author: the person who ran the work. No
model, agent or tool adds itself as co-author, and no `Co-Authored-By`
or session-link trailer goes in — not for a model that wrote the whole
change, not for one that wrote a line. If your harness adds one by
default, turn it off before committing here.

## PR notes

One logical fix per commit, with a message explaining *why*, not just
what changed. Run `rake test` before committing — every behavior
change needs a test.
