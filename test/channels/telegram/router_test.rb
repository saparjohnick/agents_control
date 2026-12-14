# frozen_string_literal: true

require "test_helper"
require "tmpdir"
require "timeout"

module AgentsControl
  module Channels
    module Telegram
      class RouterTest < Minitest::Test
        OWNER = 424_242
        STRANGER = 999_999

        def setup
          @dir = Dir.mktmpdir
          @api = FakeApi.new
          @store = Store.new(path: File.join(@dir, "store.json"))
          @executor = FakeExecutor.new(
            "-o" => Fixtures::PS,
            "-Fn" => Fixtures::LSOF,
            "osascript" => Fixtures::ITERM
          )
          @config = Config.new({ "telegram" => { "allowed_chat_ids" => [OWNER] } })
          @router = build_router
        end

        def teardown = FileUtils.remove_entry(@dir)

        # ── access ────────────────────────────────────────────────────────

        # The bot's name is public, anyone can write to it. The only
        # boundary is the allowed-chats list.
        def test_stranger_gets_no_response_at_all
          @router.handle(incoming("/agents", chat_id: STRANGER))

          assert_empty @api.sent
        end

        def test_stranger_cannot_press_buttons
          key = @store.put({ "action" => "list_tabs" })

          @router.handle(pressed(key, chat_id: STRANGER))

          assert_empty @api.sent
          assert_empty @api.answered
        end

        # An empty list means "nobody", not "everybody".
        def test_empty_allowlist_answers_nobody
          router = build_router(config: Config.new)

          router.handle(incoming("/agents", chat_id: OWNER))

          assert_empty @api.sent
        end

        def test_owner_gets_a_response
          @router.handle(incoming("/agents", chat_id: OWNER))

          refute_empty @api.sent
        end

        # ── lists ────────────────────────────────────────────────────────

        def test_agents_list_shows_only_confirmed_agents
          @router.handle(incoming("/agents", chat_id: OWNER))

          text = unescape_markdown(@api.last_text)

          assert_includes text, "backend_api"
          # A tab with a stale title doesn't count as an agent.
          refute_includes text, "mobile-app"
        end

        def test_tabs_list_shows_everything
          @router.handle(incoming("/tabs", chat_id: OWNER))

          assert_includes unescape_markdown(@api.last_text), "mobile-app"
        end

        # /tabs gets a number button per row so a tab can be reached
        # with a tap — /agents doesn't, to keep this change scoped to
        # what was asked for.
        def test_tabs_list_has_a_tappable_button_for_every_number_shown
          @router.handle(incoming("/tabs", chat_id: OWNER))
          number = number_of("backend_api")

          assert button_key(@api.sent.last, number), "no button labelled #{number}"
        end

        def test_tapping_a_tab_number_focuses_that_session
          @router.handle(incoming("/tabs", chat_id: OWNER))
          number = number_of("backend_api")
          key = button_key(@api.sent.last, number)

          @router.handle(pressed(key, chat_id: OWNER))

          text = unescape_markdown(@api.last_text)
          assert_includes text, "Switched to"
          assert_includes text, "backend_api"
        end

        def test_agents_list_has_no_number_buttons
          @router.handle(incoming("/agents", chat_id: OWNER))

          buttons = @api.sent.last[:markup][:inline_keyboard].flatten.map { |b| b[:text] }
          refute(buttons.any? { |text| text.match?(/\A\d+\z/) })
        end

        # The number goes out escaped ("3\.", not "3.") — the period is
        # one of the characters MarkdownV2 requires escaped outside code,
        # confirmed by a direct request to the real Bot API.
        def test_list_is_numbered_for_addressing_by_command
          @router.handle(incoming("/agents", chat_id: OWNER))

          assert_match(/^\s*\d+\\?\./, @api.last_text.lines[2])
        end

        # The menu and the help text are built from the same list: a
        # menu that's drifted is worse than none.
        def test_help_is_built_from_the_command_list
          Router::COMMANDS.each do |name, _|
            assert_includes Router::HELP, "/#{name}"
          end
        end

        # Telegram's menu button (☰) is easy to lose track of — the
        # buttons under /start and /help stay available at any moment
        # right in the message.
        def test_start_shows_a_button_menu
          @router.handle(incoming("/start", chat_id: OWNER))

          texts = @api.sent.last[:markup][:inline_keyboard].flatten.map { |b| b[:text] }

          assert_includes texts, "🤖 agents"
          assert_includes texts, "📋 all tabs"
          assert_includes texts, "📊 status"
          assert_includes texts, "⚙️ settings"
        end

        def test_status_button_shows_status
          @router.handle(incoming("/start", chat_id: OWNER))

          @router.handle(pressed(button_key(@api.sent.last, "📊 status"), chat_id: OWNER))

          assert_includes @api.last_text, "Tabs"
        end

        def test_settings_button_shows_settings
          @router.handle(incoming("/start", chat_id: OWNER))

          @router.handle(pressed(button_key(@api.sent.last, "⚙️ settings"), chat_id: OWNER))

          refute_includes @api.last_text, "I don't know"
        end

        def test_every_listed_command_is_actually_handled
          Router::COMMANDS.each do |name, _|
            @api.sent.clear
            @router.handle(incoming("/#{name}", chat_id: OWNER))

            refute_includes @api.texts.join, "I don't know that command", "/#{name} is not handled"
          end
        end

        def test_unknown_command_explains_itself
          @router.handle(incoming("/whatisthis", chat_id: OWNER))

          assert_includes @api.last_text, "I don't know that command"
        end

        # ── buttons ────────────────────────────────────────────────────────

        def test_button_is_answered_before_work_starts
          key = @store.put({ "action" => "list_tabs" })

          @router.handle(pressed(key, chat_id: OWNER))

          assert_equal 1, @api.answered.size
        end

        # Telegram redelivers a callback if the connection drops, and a
        # finger can easily press twice.
        def test_second_press_does_nothing
          key = @store.put({ "action" => "list_tabs" })

          @router.handle(pressed(key, chat_id: OWNER))
          @router.handle(pressed(key, chat_id: OWNER))

          assert_includes @api.texts.last, "expired"
        end

        def test_unknown_key_is_rejected_politely
          @router.handle(pressed("no-such-key", chat_id: OWNER))

          assert_includes @api.last_text, "expired"
        end

        def test_expired_key_is_rejected
          store = Store.new(path: File.join(@dir, "store.json"), clock: -> { @clock ||= 1000 })
          router = build_router(store: store)
          key = store.put({ "action" => "list_tabs" }, ttl: 60)

          @clock = 2000
          router.handle(pressed(key, chat_id: OWNER))

          assert_includes @api.last_text, "expired"
        end

        # Bot API constraint: 64 bytes per button.
        def test_every_button_fits_the_callback_data_limit
          @router.handle(incoming("/agents", chat_id: OWNER))

          buttons = @api.sent.flat_map { |m| (m[:markup] || {})[:inline_keyboard].to_a.flatten }

          refute_empty buttons
          buttons.each { |button| assert_operator button[:callback_data].bytesize, :<=, 64 }
        end

        # ── running commands ─────────────────────────────────────────────

        def test_run_requires_a_command
          @router.handle(incoming("/run 1", chat_id: OWNER))

          assert_includes @api.last_text, "Usage"
        end

        # The command check is off unless it's switched on, and off
        # means the command goes where it always went — no button, no
        # extra round trip. Someone upgrading for an unrelated fix must
        # not find /run suddenly asking them things.
        def test_a_dangerous_command_is_sent_as_before_by_default
          executor, router = shell_tab
          router.handle(incoming("/tabs", chat_id: OWNER))
          number = number_of_in(@api.last_text, "mobile-app")

          router.handle(incoming("/run #{number} rm -rf /tmp/x", chat_id: OWNER))

          assert executor.called?(Fixtures::MOBILE_APP_ID)
        end

        # The exception to "off by default": a handful of commands that
        # destroy a disk or the machine outright are held back with no
        # setting involved. `rm -rf /tmp/x` above goes straight through;
        # `rm -rf ~` doesn't, and nobody types it from a phone meaning it.
        def test_wiping_the_home_directory_is_held_back_without_any_setting
          executor, router = shell_tab
          router.handle(incoming("/tabs", chat_id: OWNER))
          number = number_of_in(@api.last_text, "mobile-app")

          router.handle(incoming("/run #{number} rm -rf ~", chat_id: OWNER))

          refute_includes typed(executor), "rm -rf"
          assert_includes @api.last_text, "no undo"
        end

        # The confirmation is a button, not a dead end: the whole point
        # is that the owner can still say yes from the phone.
        def test_the_confirmation_can_be_taken_and_the_command_then_runs
          executor, router = shell_tab
          number = tab_number(router)
          router.handle(incoming("/run #{number} rm -rf ~", chat_id: OWNER))

          router.handle(pressed(@api.sent.last[:markup][:inline_keyboard][0][0][:callback_data], chat_id: OWNER))

          assert executor.called?(Fixtures::MOBILE_APP_ID)
        end

        def test_new_creates_a_tab_in_the_given_directory
          executor = FakeExecutor.new(
            "/tmp/newproj" => "NEW-TAB-ID",
            "-o" => Fixtures::PS, "-Fn" => Fixtures::LSOF, "osascript" => Fixtures::ITERM
          )
          router = build_router(executor: executor)

          router.handle(incoming("/new /tmp/newproj", chat_id: OWNER))

          assert_includes @api.last_text, "Created tab"
        end

        def test_new_reports_failure_when_the_backend_cant_create_a_tab
          executor = FakeExecutor.new(
            "-o" => Fixtures::PS, "-Fn" => Fixtures::LSOF, "osascript" => 1
          )
          router = build_router(executor: executor)

          router.handle(incoming("/new /tmp/whatever", chat_id: OWNER))

          assert_includes @api.last_text, "Couldn't create"
        end

        # ── formatting ──────────────────────────────────────────────────────

        def test_replies_are_sent_as_markdownv2
          @router.handle(incoming("/status", chat_id: OWNER))

          assert_equal "MarkdownV2", @api.sent.last[:parse_mode]
        end

        # Confirmed against the real API: an unescaped period outside
        # code causes the send to fail. A tab's label contains
        # underscores and dashes, and they must arrive escaped.
        def test_reserved_characters_in_labels_are_escaped
          @router.handle(incoming("/agents", chat_id: OWNER))

          assert_includes @api.last_text, "backend\\_api"
        end

        # A message isn't required to arrive formatted — it's required
        # to arrive. If Telegram rejects it over formatting anyway
        # (whatever text the agent happened to write), the same text
        # goes out again with no parse_mode at all.
        def test_falls_back_to_plain_text_when_markdown_is_rejected
          @api.fail_markdown_once = true

          @router.handle(incoming("/status", chat_id: OWNER))

          assert_equal 1, @api.sent.size, "should arrive as one message, not get lost"
          assert_nil @api.sent.last[:parse_mode]
        end

        # /run doesn't just confirm the command was typed — it reads the
        # screen back afterward and shows the actual result, the same
        # way /screen would.
        def test_run_sends_text_to_the_tab_and_shows_the_result
          executor = FakeExecutor.new(
            "-o" => Fixtures::PS, "-Fn" => Fixtures::LSOF,
            Fixtures::MOBILE_APP_ID => ["mobile-app $ ",
                                         "mobile-app $ \ntotal 8\ndrwxr-xr-x 3 devbox staff 96 some_file"],
            "osascript" => Fixtures::ITERM
          )
          router = build_router(executor: executor)
          router.handle(incoming("/tabs", chat_id: OWNER))
          number = number_of_in(@api.last_text, "mobile-app")

          router.handle(incoming("/run #{number} ls -la", chat_id: OWNER))

          assert executor.called?(Fixtures::MOBILE_APP_ID)
          assert_includes @api.last_text, "some_file"
        end

        # With several tabs sharing the same label (same project directory
        # open twice), the label alone can't tell them apart — the reply
        # needs to name the actual tab the result came from.
        def test_run_result_names_the_tty_so_identically_labeled_tabs_are_distinguishable
          executor = FakeExecutor.new(
            "-o" => Fixtures::PS, "-Fn" => Fixtures::LSOF,
            Fixtures::MOBILE_APP_ID => ["mobile-app $ ",
                                         "mobile-app $ \ntotal 8\ndrwxr-xr-x 3 devbox staff 96 some_file"],
            "osascript" => Fixtures::ITERM
          )
          router = build_router(executor: executor)
          router.handle(incoming("/tabs", chat_id: OWNER))
          number = number_of_in(@api.last_text, "mobile-app")

          router.handle(incoming("/run #{number} ls -la", chat_id: OWNER))

          assert_includes @api.last_text, "mobile\\-app"
          assert_includes @api.last_text, "ttys002"
        end

        # The result shown is only what appeared after the command was
        # typed, not whatever was already sitting on screen — the
        # pre-command prompt line must not leak into the reply.
        def test_run_shows_only_new_output_not_the_pre_command_screen
          executor = FakeExecutor.new(
            "-o" => Fixtures::PS, "-Fn" => Fixtures::LSOF,
            Fixtures::MOBILE_APP_ID => ["stale content from before",
                                         "stale content from before\nfresh command output"],
            "osascript" => Fixtures::ITERM
          )
          router = build_router(executor: executor)
          router.handle(incoming("/tabs", chat_id: OWNER))
          number = number_of_in(@api.last_text, "mobile-app")

          router.handle(incoming("/run #{number} ls", chat_id: OWNER))

          assert_includes @api.last_text, "fresh command output"
          refute_includes @api.last_text, "stale content from before"
        end

        # A shell prompt repeats after every command, so stale repeats
        # from earlier runs can already be sitting on screen before this
        # one is even typed — the "before" snapshot itself already
        # contains them. Only what's typed *after* that snapshot counts
        # as new; the two stale repeats already there must not leak in
        # alongside the real result.
        def test_run_finds_the_most_recent_prompt_not_a_stale_repeat
          stale = "prompt> git st\nOn branch main\nnothing to commit\n"
          before = "#{stale * 2}prompt> "
          after = "#{before}git st\nOn branch main\nnothing to commit\nprompt> "

          executor = FakeExecutor.new(
            "-o" => Fixtures::PS, "-Fn" => Fixtures::LSOF,
            Fixtures::MOBILE_APP_ID => [before, after],
            "osascript" => Fixtures::ITERM
          )
          router = build_router(executor: executor)
          router.handle(incoming("/tabs", chat_id: OWNER))
          number = number_of_in(@api.last_text, "mobile-app")

          router.handle(incoming("/run #{number} git st", chat_id: OWNER))

          assert_equal 1, @api.last_text.scan("On branch main").size
        end

        # A prompt-matching approach breaks the moment the *new* run's own
        # trailing prompt looks identical to the boundary marker — search
        # naturally finds the newest, wrong occurrence, right at the very
        # end of the capture, and returns next to nothing. This is the
        # actual bug that shipped live: re-running an identical command
        # against an already-repeating prompt produced an empty result.
        # An exact prefix match sidesteps the ambiguity entirely — no
        # searching needed when nothing scrolled out of the window.
        def test_run_result_is_not_swallowed_by_the_commands_own_new_prompt
          before = "prompt> git st\nOn branch main\nnothing to commit\nprompt> "
          after = "#{before}git st\nOn branch main\nnothing to commit\nprompt> "

          executor = FakeExecutor.new(
            "-o" => Fixtures::PS, "-Fn" => Fixtures::LSOF,
            Fixtures::MOBILE_APP_ID => [before, after],
            "osascript" => Fixtures::ITERM
          )
          router = build_router(executor: executor)
          router.handle(incoming("/tabs", chat_id: OWNER))
          number = number_of_in(@api.last_text, "mobile-app")

          router.handle(incoming("/run #{number} git st", chat_id: OWNER))

          assert_includes @api.last_text, "On branch main"
        end

        # The regression this session actually shipped live: /run against
        # an agent used to unconditionally try to capture a "result" a
        # couple of seconds later — far too soon for a real task, so the
        # diff comes back empty and falls back to dumping the whole
        # transcript instead. An agent gets the same treatment replying
        # to its own question already gets: confirm the send and let
        # hooks report back whenever it's actually done.
        def test_run_against_an_agent_just_confirms_the_send
          project = File.join(@dir, "projects", Transcript.slug("/Users/devbox/projects/backend_api"))
          FileUtils.mkdir_p(project)
          File.write(File.join(project, "s.jsonl"), Fixtures::TRANSCRIPT_LINES)

          # An empty capture is exactly what a real agent looks like a
          # moment after typing — no result yet, nowhere near done. If
          # show_result were (wrongly) true here, this is precisely what
          # would fall through to dumping the transcript.
          executor = FakeExecutor.new(
            "-o" => Fixtures::PS, "-Fn" => Fixtures::LSOF,
            Fixtures::BACKEND_API_ID => "",
            "osascript" => Fixtures::ITERM
          )
          router = build_router(config: config_with_transcripts, executor: executor)
          router.handle(incoming("/agents", chat_id: OWNER))
          number = number_of_in(@api.last_text, "backend_api")

          router.handle(incoming("/run #{number} implement the new feature", chat_id: OWNER))

          assert_includes @api.last_text, "Sent to"
          refute_includes @api.last_text, "fix the build"
          captures = executor.calls.select do |c|
            c[:argv].include?(Fixtures::BACKEND_API_ID) && c[:stdin].to_s.include?("contents of")
          end
          assert_empty captures, "an agent shouldn't have its screen captured at all — hooks own reporting back"
        end

        # The actual incident this guards against: a tab left inside
        # `less` (from a plain `git log`), and /run typed a command into
        # it anyway — the letters became pager navigation, not a shell
        # command, and none of it ran at all. Sending straight in was
        # wrong; a confirmation first is the fix.
        def test_run_asks_before_sending_into_a_pager
          pager_ps = Fixtures::PS.sub("ttys000   6378 S+   ssh", "ttys000   6378 S+   less")
          executor = FakeExecutor.new(
            "-o" => pager_ps, "-Fn" => Fixtures::LSOF,
            "osascript" => Fixtures::ITERM
          )
          router = build_router(executor: executor)
          router.handle(incoming("/tabs", chat_id: OWNER))
          number = number_of("ttys000")

          router.handle(incoming("/run #{number} git status", chat_id: OWNER))

          assert_includes @api.last_text, "less"
          refute executor.called?("D63D6009-F477-44EE-B890-54C1B30E8B69")
          markup = @api.sent.last[:markup]
          assert markup, "should offer a confirm/cancel choice, not send blindly"
        end

        # Confirming sends it through exactly like a normal /run would.
        def test_confirmed_pager_send_goes_through
          pager_ps = Fixtures::PS.sub("ttys000   6378 S+   ssh", "ttys000   6378 S+   less")
          session_id = "D63D6009-F477-44EE-B890-54C1B30E8B69"
          executor = FakeExecutor.new(
            "-o" => pager_ps, "-Fn" => Fixtures::LSOF,
            session_id => "",
            "osascript" => Fixtures::ITERM
          )
          router = build_router(executor: executor)
          router.handle(incoming("/tabs", chat_id: OWNER))
          number = number_of("ttys000")
          router.handle(incoming("/run #{number} git status", chat_id: OWNER))

          key = @api.sent.last[:markup][:inline_keyboard][0][0][:callback_data]
          router.handle(pressed(key, chat_id: OWNER))

          assert executor.called?(session_id)
        end

        # interactive? only recognizes a fixed list of pagers by name —
        # a custom $PAGER wouldn't be on it. The screen itself still
        # gives it away: a bare `:` as the whole last line is the
        # classic less/more "waiting on you" prompt, regardless of what
        # the foreground process is actually called.
        def test_run_asks_before_sending_when_the_screen_ends_in_a_bare_colon
          custom_pager_ps = Fixtures::PS.sub("ttys002   1747 S+   -zsh", "ttys002   1747 S+   customviewer")
          executor = FakeExecutor.new(
            "-o" => custom_pager_ps, "-Fn" => Fixtures::LSOF,
            Fixtures::MOBILE_APP_ID => "some long paginated output\n:",
            "osascript" => Fixtures::ITERM
          )
          router = build_router(executor: executor)
          router.handle(incoming("/tabs", chat_id: OWNER))
          number = number_of_in(@api.last_text, "mobile-app")

          router.handle(incoming("/run #{number} git status", chat_id: OWNER))

          writes = executor.calls.select { |c| c[:argv].include?("git status") }
          assert_empty writes, "should not have sent the command in — it looks like a pager"
          assert @api.sent.last[:markup], "should offer a confirm/cancel choice, not send blindly"
        end

        # An agent's input field is live: while it's busy, typed text
        # lands there as a delayed message, and a merged newline can end
        # up staying part of the text instead of submitting — in the
        # window where it's "just typed."
        def test_agent_receives_text_and_enter_separately
          @router.handle(incoming("/agents", chat_id: OWNER))
          number = number_of_in(@api.last_text, "backend_api")
          @router.handle(incoming("/run #{number} hello", chat_id: OWNER))

          writes = @executor.calls.select { |c| c[:argv].join.include?("osascript") && c[:argv].include?("hello") }

          assert_equal 1, writes.size
          assert_includes writes.first[:stdin], "newline false"
        end

        # The two-step send — text, then a separate Enter — works the
        # same way for any session, not only agent sessions: a merged
        # call can fail to send a multi-line command at all.
        def test_plain_tab_also_gets_text_and_enter_separately
          @router.handle(incoming("/tabs", chat_id: OWNER))
          number = number_of("mobile-app")
          before = @executor.calls.size

          @router.handle(incoming("/run #{number} ls", chat_id: OWNER))

          # Filtered by "write text" in stdin, not just "osascript" in
          # argv: /run first refreshes the tab registry (also an
          # osascript call, but a session list, not text input), and
          # that must not be mistaken for the write.
          writes = @executor.calls[before..].select { |c| c[:stdin].to_s.include?("write text") }

          assert_equal 2, writes.size
          assert_includes writes.first[:stdin], "newline false"
          assert_includes writes.last[:stdin], "newline true"
        end

        def test_run_refuses_sessions_without_a_terminal
          @router.handle(incoming("/tabs", chat_id: OWNER))
          number = number_of("flightlog", terminalless: true)

          @router.handle(incoming("/run #{number} ls", chat_id: OWNER))

          assert_includes @api.last_text, "no terminal"
        end

        # A terminalless session (VS Code) doesn't support focus/close/send_text
        # at all — Terminals::Null doesn't implement them, and
        # Terminals::Base raises Unsupported by default. Buttons on such
        # a session's card must report that in the chat, not just do
        # nothing: a generic top-level rescue StandardError would only
        # log to the daemon's log, leaving a button tap with no response at all.
        def test_focus_button_on_a_terminalless_session_is_reported_not_silent
          key = @store.put({ "action" => "focus", "session_id" => "pid:1752" })

          @router.handle(pressed(key, chat_id: OWNER))

          assert_includes @api.last_text, "not supported"
        end

        def test_close_button_on_a_terminalless_session_is_reported_not_silent
          key = @store.put({ "action" => "close", "session_id" => "pid:1752" })

          @router.handle(pressed(key, chat_id: OWNER))

          assert_includes @api.last_text, "not supported"
        end

        # A command in an ssh tab goes to a remote server, not the laptop.
        def test_run_on_remote_tab_asks_for_confirmation_first
          @router.handle(incoming("/tabs", chat_id: OWNER))
          number = number_of("ttys000")

          @router.handle(incoming("/run #{number} rm -rf /", chat_id: OWNER))

          assert_includes @api.last_text, "remote machine"
          refute_includes @api.last_text, "Sent"
        end

        def test_confirmed_remote_command_is_executed
          ssh_session_id = "D63D6009-F477-44EE-B890-54C1B30E8B69"
          executor = FakeExecutor.new(
            "-o" => Fixtures::PS, "-Fn" => Fixtures::LSOF,
            ssh_session_id => ["dev@relay:~$ ", "dev@relay:~$ \nuptime output here"],
            "osascript" => Fixtures::ITERM
          )
          router = build_router(executor: executor)
          router.handle(incoming("/tabs", chat_id: OWNER))
          router.handle(incoming("/run #{number_of('ttys000')} uptime", chat_id: OWNER))

          key = @api.sent.last[:markup][:inline_keyboard][0][0][:callback_data]
          router.handle(pressed(key, chat_id: OWNER))

          assert executor.called?(ssh_session_id)
          assert_includes @api.last_text, "uptime output here"
        end

        # If "All tabs" and "Agents" numbered against their own filtered
        # view instead of the shared universe, opening one would rewrite
        # the other's numbering, and /run with a remembered number could
        # hit the wrong session.
        def test_same_session_keeps_its_number_across_agents_and_tabs_view
          @router.handle(incoming("/tabs", chat_id: OWNER))
          from_tabs = number_of("backend_api")

          @router.handle(incoming("/agents", chat_id: OWNER))
          from_agents = number_of_in(@api.last_text, "backend_api")

          assert_equal from_tabs, from_agents
        end

        # After viewing "Agents", a number from "All tabs" must keep
        # addressing that exact session, not whatever ended up at that
        # position in the shorter list.
        def test_run_still_hits_the_right_session_after_switching_views
          @router.handle(incoming("/tabs", chat_id: OWNER))
          number = number_of("backend_api")

          @router.handle(incoming("/agents", chat_id: OWNER))
          @router.handle(incoming("/run #{number} echo hello", chat_id: OWNER))

          writes = @executor.calls.select { |c| c[:argv].include?("echo hello") }
          assert_equal 1, writes.size
          assert_includes writes.first[:argv], Fixtures::BACKEND_API_ID
        end

        # A reply to a local CLI menu (ScreenWatcher): there's no
        # structured decision here like with hooks — just type the
        # number and Enter into the pane.
        def test_menu_choice_sends_the_number_into_the_pane
          key = @store.put({ "action" => "menu_choice", "session_id" => Fixtures::BACKEND_API_ID,
                            "choice" => 1 })

          @router.handle(pressed(key, chat_id: OWNER))

          call = @executor.call_with(Fixtures::BACKEND_API_ID)
          assert_includes call[:stdin], "1"
          assert_includes @api.last_text, "Chose"
        end

        def test_menu_choice_on_a_closed_session_is_reported
          key = @store.put({ "action" => "menu_choice", "session_id" => "no-such-session", "choice" => 1 })

          @router.handle(pressed(key, chat_id: OWNER))

          assert_includes @api.last_text, "already closed"
        end

        def test_card_choice_sends_bare_digit_without_newline_and_supports_arrow_navigation
          agy = Session.new(id: "AGY1", backend: :tmux, tty: "/dev/ttys099", cwd: Fixtures::CWD, agent: :antigravity)
          sent = []
          backend = Object.new
          backend.define_singleton_method(:send_text) do |id, text, newline: true|
            sent << { id: id, text: text, newline: newline }
            true
          end
          router = Router.new(api: @api, registry: FakeMultiRegistry.new([agy], backend),
                              store: @store, config: @config, passphrase: FakePassphrase.new(nil),
                              reload_trigger: -> {}, attachment_queue: FakeAttachmentQueue.new)

          digit_key = @store.put({ "action" => "card_choice", "session_id" => "AGY1",
                                   "key" => "1", "newline" => false })
          router.handle(pressed(digit_key, chat_id: OWNER))

          assert_equal [{ id: "AGY1", text: "1", newline: false }], sent
          assert_includes @api.last_text, "Sent choice"

          sent.clear
          arrow_key = @store.put({ "action" => "card_choice", "session_id" => "AGY1",
                                   "downs" => 1, "newline" => true })
          router.handle(pressed(arrow_key, chat_id: OWNER))

          assert_equal [
            { id: "AGY1", text: "\e[B", newline: false },
            { id: "AGY1", text: "", newline: true }
          ], sent
        end

        # A tapped AskUserQuestion option button, same idea as
        # menu_choice: no hook involved, just the same keystroke a human
        # would type into the pane.
        def test_ask_question_choice_sends_the_number_into_the_pane
          key = @store.put({ "action" => "ask_question_choice", "session_id" => Fixtures::BACKEND_API_ID,
                            "choice" => 2 })

          @router.handle(pressed(key, chat_id: OWNER))

          call = @executor.call_with(Fixtures::BACKEND_API_ID)
          assert_includes call[:stdin], "2"
          assert_includes @api.last_text, "Sent"
        end

        def test_ask_question_choice_on_a_closed_session_is_reported
          key = @store.put({ "action" => "ask_question_choice", "session_id" => "no-such-session",
                            "choice" => 1 })

          @router.handle(pressed(key, chat_id: OWNER))

          assert_includes @api.last_text, "already closed"
        end

        def test_stale_number_is_reported
          @router.handle(incoming("/run 99 ls", chat_id: OWNER))

          assert_includes @api.last_text, "No such number"
        end

        # ── screen output ──────────────────────────────────────────────────

        # An agent's screen is read directly — that's the first choice
        # for /screen, not just for regular tabs. The transcript stays
        # the fallback for when the screen is empty (a tab just created,
        # say) — simulated here with a separate executor response
        # targeted specifically at the capture call, not the listing, or
        # the test would be checking the wrong behavior.
        def test_agent_screen_falls_back_to_the_transcript_when_the_screen_is_empty
          project = File.join(@dir, "projects", Transcript.slug("/Users/devbox/projects/backend_api"))
          FileUtils.mkdir_p(project)
          File.write(File.join(project, "s.jsonl"), Fixtures::TRANSCRIPT_LINES)

          executor = empty_screen_executor
          router = build_router(config: config_with_transcripts, executor: executor)
          router.handle(incoming("/agents", chat_id: OWNER))
          number = number_of_in(@api.last_text, "backend_api")
          router.handle(incoming("/screen #{number}", chat_id: OWNER))

          assert_includes @api.last_text, "fix the build"
        end

        def test_agent_without_a_transcript_says_so_plainly
          executor = empty_screen_executor
          router = build_router(config: config_with_transcripts, executor: executor)
          router.handle(incoming("/agents", chat_id: OWNER))
          number = number_of_in(@api.last_text, "backend_api")
          router.handle(incoming("/screen #{number}", chat_id: OWNER))

          assert_includes @api.last_text, "no transcript was found"
        end

        # The transcript fallback is keyed by cwd, not by session — a
        # plain (non-agent) tab sharing a project directory with some
        # unrelated Claude session must never surface that session's
        # transcript as if it were its own screen. A transcript file is
        # deliberately planted here to prove it stays untouched, not just
        # absent.
        def test_plain_tabs_empty_screen_never_leaks_an_unrelated_transcript
          project = File.join(@dir, "projects", Transcript.slug("/Users/devbox/projects/mobile-app"))
          FileUtils.mkdir_p(project)
          File.write(File.join(project, "s.jsonl"), Fixtures::TRANSCRIPT_LINES)

          executor = FakeExecutor.new(
            "-o" => Fixtures::PS, "-Fn" => Fixtures::LSOF,
            "AD9E50DB-91C0-4966-994C-62091639B101" => "",
            "osascript" => Fixtures::ITERM
          )
          router = build_router(config: config_with_transcripts, executor: executor)
          router.handle(incoming("/tabs", chat_id: OWNER))
          number = number_of_in(@api.last_text, "mobile-app")

          router.handle(incoming("/screen #{number}", chat_id: OWNER))

          assert_includes @api.last_text, "screen is empty"
          refute_includes @api.last_text, "fix the build"
        end

        # Same guarantee for /run's result: an actually-empty screen on a
        # plain tab must not turn into an unrelated Claude session's
        # transcript.
        def test_plain_tabs_empty_run_result_never_leaks_an_unrelated_transcript
          project = File.join(@dir, "projects", Transcript.slug("/Users/devbox/projects/mobile-app"))
          FileUtils.mkdir_p(project)
          File.write(File.join(project, "s.jsonl"), Fixtures::TRANSCRIPT_LINES)

          executor = FakeExecutor.new(
            "-o" => Fixtures::PS, "-Fn" => Fixtures::LSOF,
            "AD9E50DB-91C0-4966-994C-62091639B101" => "",
            "osascript" => Fixtures::ITERM
          )
          router = build_router(config: config_with_transcripts, executor: executor)
          router.handle(incoming("/tabs", chat_id: OWNER))
          number = number_of_in(@api.last_text, "mobile-app")

          router.handle(incoming("/run #{number} git status", chat_id: OWNER))

          assert_includes @api.last_text, "screen is empty"
          refute_includes @api.last_text, "fix the build"
        end

        # No clean boundary doesn't mean nothing to show — the whole
        # point of /run is seeing the result sitting on screen, so
        # "couldn't confidently isolate what's new" must still surface
        # the actual current screen, not go silent.
        def test_run_shows_the_current_screen_when_no_new_growth_can_be_found
          executor = FakeExecutor.new(
            "-o" => Fixtures::PS, "-Fn" => Fixtures::LSOF,
            Fixtures::MOBILE_APP_ID => "mobile-app $ git st\nOn branch main",
            "osascript" => Fixtures::ITERM
          )
          router = build_router(executor: executor)
          router.handle(incoming("/tabs", chat_id: OWNER))
          number = number_of_in(@api.last_text, "mobile-app")

          router.handle(incoming("/run #{number} git st", chat_id: OWNER))

          assert_includes @api.last_text, "On branch main"
        end

        # The scenario that actually shipped live: the tab is also being
        # used by hand at the same time, so `before` and `after` share
        # no prefix and no common marker at all by the time they're
        # captured. The command's own echo is still there regardless —
        # anchoring on it directly recovers the precise result instead
        # of falling back to the whole (noisy) capture.
        def test_run_recovers_the_result_even_when_before_and_after_share_nothing
          before = "totally unrelated screen state from a moment ago\n$ "
          after = "completely different content now\ngit st\nOn branch main\nnothing to commit\n$ "

          executor = FakeExecutor.new(
            "-o" => Fixtures::PS, "-Fn" => Fixtures::LSOF,
            Fixtures::MOBILE_APP_ID => [before, after],
            "osascript" => Fixtures::ITERM
          )
          router = build_router(executor: executor)
          router.handle(incoming("/tabs", chat_id: OWNER))
          number = number_of_in(@api.last_text, "mobile-app")

          router.handle(incoming("/run #{number} git st", chat_id: OWNER))

          assert_includes @api.last_text, "On branch main"
          refute_includes @api.last_text, "totally unrelated"
          refute_includes @api.last_text, "completely different content now"
        end

        # Same reasoning as the /run result: with several tabs sharing a
        # label, the tty is what actually tells them apart. The capture
        # text is deliberately something that doesn't itself contain
        # "backend_api" or "ttys017" — the assertions must be exercising
        # the header, not coincidentally matching the fixture's own cwd.
        def test_screen_names_the_tty_in_its_header
          executor = FakeExecutor.new(
            "-o" => Fixtures::PS, "-Fn" => Fixtures::LSOF,
            Fixtures::BACKEND_API_ID => "$ some unrelated screen contents",
            "osascript" => Fixtures::ITERM
          )
          router = build_router(executor: executor)
          router.handle(incoming("/agents", chat_id: OWNER))
          number = number_of_in(@api.last_text, "backend_api")

          router.handle(incoming("/screen #{number}", chat_id: OWNER))

          assert_includes @api.last_text, "backend\\_api"
          assert_includes @api.last_text, "ttys017"
        end

        # capture hands back an agent's full screen for a live session,
        # and a large one is delivered in full — as several messages in a
        # row, each of which still fits the Bot API's real limit (4096
        # UTF-16 units after markup parsing, not UTF-8 bytes: a non-Latin
        # character is 2 bytes but 1 UTF-16 unit).
        def test_agent_screen_is_read_directly_and_sent_in_full_across_several_messages
          # capture() itself clips output to terminal.context_lines (80
          # lines by default) — so the "huge" input is built as 80 long
          # lines, not many short ones: otherwise it would never reach
          # the chunking threshold, no matter how many lines a real
          # screen would actually hand back.
          screen = (1..80).map { |i| "line #{i} #{'x' * 100}" }.join("\n")
          executor = FakeExecutor.new(
            "-o" => Fixtures::PS, "-Fn" => Fixtures::LSOF,
            Fixtures::BACKEND_API_ID => screen,
            "osascript" => Fixtures::ITERM
          )
          router = build_router(executor: executor)
          router.handle(incoming("/agents", chat_id: OWNER))
          number = number_of_in(@api.last_text, "backend_api")
          before = @api.sent.size

          router.handle(incoming("/screen #{number}", chat_id: OWNER))

          sent = @api.sent[before..]
          assert_operator sent.size, :>, 1
          sent.each { |m| assert_operator Chunker.utf16_length(m[:text]), :<=, Router::MAX_MESSAGE }
          assert_equal 80, sent.map { |m| m[:text] }.join.scan(/line \d+/).size
        end

        # ── /reload ───────────────────────────────────────────────────────

        def test_reload_replies_then_fires_the_trigger
          fired = false
          router = build_router(reload_trigger: -> { fired = true })

          router.handle(incoming("/reload", chat_id: OWNER))

          assert fired
          assert_includes @api.last_text, "Restarting"
        end

        # ── /getfile ──────────────────────────────────────────────────────

        def test_getfile_with_a_path_sends_that_file
          file = File.join(@dir, "report.csv")
          File.write(file, "a,b,c")

          @router.handle(incoming("/getfile #{file}", chat_id: OWNER))

          assert_equal [{ chat_id: OWNER, path: file, caption: nil }], @api.documents
        end

        def test_getfile_with_no_such_path_says_so_without_touching_the_api
          @router.handle(incoming("/getfile /no/such/file.txt", chat_id: OWNER))

          assert_empty @api.documents
          assert_includes @api.last_text, "No such file"
        end

        def test_getfile_with_no_argument_and_no_active_conversation_says_so
          @router.handle(incoming("/getfile", chat_id: OWNER))

          assert_includes @api.last_text, "No active conversation"
        end

        # A tab number lists its recently touched files as buttons
        # instead of sending anything — Gemfile's later (second) touch
        # in the fixture puts it ahead of app.rb, and the one-off Bash
        # call with no file attached is never offered as a button.
        def test_getfile_with_a_tab_number_lists_its_recent_files_as_buttons
          project = File.join(@dir, "projects", Transcript.slug("/Users/devbox/projects/backend_api"))
          FileUtils.mkdir_p(project)
          File.write(File.join(project, "s.jsonl"), Fixtures::TRANSCRIPT_WITH_FILES)
          router = build_router(config: config_with_transcripts)
          router.handle(incoming("/agents", chat_id: OWNER))
          number = number_of_in(@api.last_text, "backend_api")

          router.handle(incoming("/getfile #{number}", chat_id: OWNER))

          labels = @api.sent.last[:markup][:inline_keyboard].flatten.map { |b| b[:text] }
          assert_equal %w[Gemfile app.rb], labels
        end

        def test_getfile_with_no_recent_files_says_so
          router = build_router(config: config_with_transcripts)
          router.handle(incoming("/agents", chat_id: OWNER))
          number = number_of_in(@api.last_text, "backend_api")

          router.handle(incoming("/getfile #{number}", chat_id: OWNER))

          assert_includes @api.last_text, "No recently touched files"
        end

        # With no number given, the session of the ongoing conversation
        # is used — the same "last target" a plain reply-less message
        # already lands on.
        def test_getfile_with_no_argument_uses_the_active_conversation
          project = File.join(@dir, "projects", Transcript.slug("/Users/devbox/projects/backend_api"))
          FileUtils.mkdir_p(project)
          File.write(File.join(project, "s.jsonl"), Fixtures::TRANSCRIPT_WITH_FILES)
          router = build_router(config: config_with_transcripts)
          router.handle(incoming("/agents", chat_id: OWNER))
          number = number_of_in(@api.last_text, "backend_api")
          router.handle(incoming("/context #{number}", chat_id: OWNER))

          router.handle(incoming("/getfile", chat_id: OWNER))

          labels = @api.sent.last[:markup][:inline_keyboard].flatten.map { |b| b[:text] }
          assert_equal %w[Gemfile app.rb], labels
        end

        # Tapping a recent-file button sends exactly that path, the same
        # as typing /getfile PATH by hand.
        def test_tabs_lists_all_tabs_with_short_tool_names
          agy = Session.new(id: "AGY1", backend: :iterm2, tty: "/dev/ttys099",
                            cwd: "/Users/devbox/projects/agents_control", agent: :antigravity)
          claude = Session.new(id: "CL1", backend: :iterm2, tty: "/dev/ttys017",
                               cwd: "/Users/devbox/projects/backend_api", agent: :claude_code)
          router = Router.new(api: @api, registry: FakeMultiRegistry.new([agy, claude], RecordingBackend.new),
                              store: @store, config: @config, passphrase: FakePassphrase.new(nil),
                              reload_trigger: -> {}, attachment_queue: FakeAttachmentQueue.new)

          router.handle(incoming("/tabs", chat_id: OWNER))
          text = unescape_markdown(@api.last_text)

          assert_includes text, "agy · agents_control · ttys099"
          assert_includes text, "claude · backend_api · ttys017"
          refute_includes text, "antigravity ·"
          refute_includes text, "claude_code ·"
        end

        def test_tapping_a_recent_file_button_sends_it
          file = File.join(@dir, "notes.txt")
          File.write(file, "hi")
          key = @store.put({ "action" => "getfile", "path" => file })

          @router.handle(pressed(key, chat_id: OWNER))

          assert_equal [{ chat_id: OWNER, path: file, caption: nil }], @api.documents
        end

        # Antigravity transcripts are fed exclusively from the hook payload's
        # transcriptPath — never by reconstructing undocumented on-disk project slugs.
        def test_antigravity_getfile_and_context_use_cached_hook_transcript_without_cwd_fallback
          agy_session = Session.new(id: "AGY1", backend: :iterm2, tty: "/dev/ttys099",
                                    cwd: "/Users/devbox/projects/backend_api", agent: :antigravity)
          backend = RecordingBackend.new
          # Plant a Claude-style transcript at transcript_root to prove it is never read for :antigravity.
          project = File.join(@dir, "projects", Transcript.slug(agy_session.cwd))
          FileUtils.mkdir_p(project)
          File.write(File.join(project, "s.jsonl"), Fixtures::TRANSCRIPT_WITH_FILES)

          router = Router.new(
            api: @api,
            registry: FakeMultiRegistry.new([agy_session], backend),
            store: @store,
            config: config_with_transcripts,
            passphrase: FakePassphrase.new(nil),
            reload_trigger: -> {},
            attachment_queue: FakeAttachmentQueue.new
          )

          router.handle(incoming("/agents", chat_id: OWNER))
          number = number_of_in(@api.last_text, "backend_api")

          router.handle(incoming("/getfile #{number}", chat_id: OWNER))
          assert_includes @api.last_text, "No recently touched files"

          agy_transcript = File.join(@dir, "agy_transcript_full.jsonl")
          File.write(agy_transcript, Fixtures::AGY_TRANSCRIPT_LINES)
          @store.put(agy_transcript, key: "transcript:AGY1")

          router.handle(incoming("/getfile #{number}", chat_id: OWNER))
          labels = @api.sent.last[:markup][:inline_keyboard].flatten.map { |b| b[:text] }
          assert_equal %w[app.rb Gemfile], labels

          router.handle(incoming("/context #{number}", chat_id: OWNER))
          assert_includes unescape_markdown(@api.last_text), "Should I update the lockfile too?"
        end

        # ── replies to service messages ────────────────────────────────

        # /context shows the transcript, and must work the same way /run
        # and agent notifications do: a reply must address the session.
        def test_reply_to_context_message_reaches_the_session
          project = File.join(@dir, "projects", Transcript.slug("/Users/devbox/projects/backend_api"))
          FileUtils.mkdir_p(project)
          File.write(File.join(project, "s.jsonl"), Fixtures::TRANSCRIPT_LINES)

          router = build_router(config: config_with_transcripts)
          router.handle(incoming("/agents", chat_id: OWNER))
          number = number_of_in(@api.last_text, "backend_api")
          router.handle(incoming("/context #{number}", chat_id: OWNER))
          context_message_id = @api.sent.size

          router.handle(reply_to("hello", context_message_id, chat_id: OWNER))

          refute_includes @api.last_text, "don't remember"
          writes = @executor.calls.select { |c| c[:stdin].to_s.include?("write text") }
          refute_empty writes
        end

        # Same for /screen — it also shows a session's content and
        # should accept a reply on the same principle.
        def test_reply_to_screen_message_reaches_the_session
          router = build_router
          router.handle(incoming("/agents", chat_id: OWNER))
          number = number_of_in(@api.last_text, "backend_api")
          router.handle(incoming("/screen #{number}", chat_id: OWNER))
          screen_message_id = @api.sent.size

          router.handle(reply_to("hello", screen_message_id, chat_id: OWNER))

          refute_includes @api.last_text, "don't remember"
        end

        # Typing without a reply continues with whichever session the bot
        # spoke for last.
        def test_text_without_a_reply_goes_to_the_session_of_the_last_message
          tab_a = Session.new(id: "TAB-A", backend: :iterm2, tty: "/dev/ttys030",
                              cwd: "/tmp/flightlog", agent: :claude_code)
          tab_b = Session.new(id: "TAB-B", backend: :iterm2, tty: "/dev/ttys031",
                              cwd: "/tmp/other", agent: :claude_code)
          backend = RecordingBackend.new
          router = Router.new(api: @api, store: @store, config: @config, attachment_queue: FakeAttachmentQueue.new,
                              registry: FakeMultiRegistry.new([tab_a, tab_b], backend))
          @store.put({ "session_id" => "TAB-A", "cwd" => "/tmp/flightlog", "label" => "flightlog" }, key: "last:#{OWNER}")

          router.handle(incoming("continue", chat_id: OWNER))

          assert_equal [["TAB-A", "continue"], ["TAB-A", ""]], backend.calls
        end

        def test_a_reply_wins_over_the_last_message
          tab_a = Session.new(id: "TAB-A", backend: :iterm2, tty: "/dev/ttys030",
                              cwd: "/tmp/flightlog", agent: :claude_code)
          tab_b = Session.new(id: "TAB-B", backend: :iterm2, tty: "/dev/ttys031",
                              cwd: "/tmp/other", agent: :claude_code)
          backend = RecordingBackend.new
          router = Router.new(api: @api, store: @store, config: @config, attachment_queue: FakeAttachmentQueue.new,
                              registry: FakeMultiRegistry.new([tab_a, tab_b], backend))
          @store.put({ "session_id" => "TAB-A", "cwd" => "/tmp/flightlog", "label" => "flightlog" }, key: "last:#{OWNER}")
          @store.put({ "session_id" => "TAB-B", "cwd" => "/tmp/other", "label" => "other" }, key: "reply:#{OWNER}:555")

          router.handle(reply_to("continue", 555, chat_id: OWNER))

          assert_equal [["TAB-B", "continue"], ["TAB-B", ""]], backend.calls
        end

        # Reproduces a real report: a correction typed as a reply to one of
        # the user's own earlier messages (easy to tap by mistake in a
        # thread mixing several projects) has no stored target under that
        # message_id — this must not dead-end with "I don't remember" when
        # the conversation's last session is known, same as deliver_file's
        # fallback chain for a replied attachment.
        def test_a_reply_to_the_users_own_message_falls_back_to_the_last_message
          tab_a = Session.new(id: "TAB-A", backend: :iterm2, tty: "/dev/ttys030",
                              cwd: "/tmp/flightlog", agent: :claude_code)
          backend = RecordingBackend.new
          router = Router.new(api: @api, store: @store, config: @config, attachment_queue: FakeAttachmentQueue.new,
                              registry: FakeMultiRegistry.new([tab_a], backend))
          @store.put({ "session_id" => "TAB-A", "cwd" => "/tmp/flightlog", "label" => "flightlog" }, key: "last:#{OWNER}")

          router.handle(reply_to("no, keep the original shape", 999, chat_id: OWNER, from_bot: false))

          refute_includes @api.last_text.to_s, "don't remember"
          assert_equal [["TAB-A", "no, keep the original shape"], ["TAB-A", ""]], backend.calls
        end

        # A reply quoting a *bot* message whose target was lost (expired,
        # or from before this was tracked) names a specific conversation —
        # one that may well not be the one that last spoke. Falling back
        # to "last" there would risk typing a correction for one project
        # into whatever unrelated session happens to be last active, so
        # this must keep refusing instead of guessing.
        def test_a_reply_to_an_untracked_bot_message_does_not_guess_the_last_session
          tab_a = Session.new(id: "TAB-A", backend: :iterm2, tty: "/dev/ttys030",
                              cwd: "/tmp/flightlog", agent: :claude_code)
          backend = RecordingBackend.new
          router = Router.new(api: @api, store: @store, config: @config, attachment_queue: FakeAttachmentQueue.new,
                              registry: FakeMultiRegistry.new([tab_a], backend))
          @store.put({ "session_id" => "TAB-A", "cwd" => "/tmp/flightlog", "label" => "flightlog" }, key: "last:#{OWNER}")

          router.handle(reply_to("revert that", 999, chat_id: OWNER, from_bot: true))

          assert_includes @api.last_text.to_s, "don't remember"
          assert_empty backend.calls
        end

        # Reproduces a real report: tapping a tab's focus button switched
        # the terminal, but a plain follow-up message kept going to
        # whichever session had spoken last over the hook — focusing a
        # tab didn't make it the target for the next message.
        def test_tapping_a_focus_button_redirects_the_next_plain_message
          tab_a = Session.new(id: "TAB-A", backend: :iterm2, tty: "/dev/ttys030",
                              cwd: "/tmp/flightlog", agent: :claude_code)
          tab_b = Session.new(id: "TAB-B", backend: :iterm2, tty: "/dev/ttys031",
                              cwd: "/tmp/other", agent: :claude_code)
          backend = RecordingBackend.new
          router = Router.new(api: @api, store: @store, config: @config, attachment_queue: FakeAttachmentQueue.new,
                              registry: FakeMultiRegistry.new([tab_a, tab_b], backend))
          @store.put({ "session_id" => "TAB-A", "cwd" => "/tmp/flightlog", "label" => "flightlog" }, key: "last:#{OWNER}")

          key = @store.put({ "action" => "focus", "session_id" => "TAB-B" })
          router.handle(pressed(key, chat_id: OWNER))
          router.handle(incoming("continue", chat_id: OWNER))

          assert_equal [["TAB-B", "continue"], ["TAB-B", ""]], backend.calls
        end

        def test_the_focus_command_also_redirects_the_next_plain_message
          tab_a = Session.new(id: "TAB-A", backend: :iterm2, tty: "/dev/ttys030",
                              cwd: "/tmp/flightlog", agent: :claude_code)
          tab_b = Session.new(id: "TAB-B", backend: :iterm2, tty: "/dev/ttys031",
                              cwd: "/tmp/other", agent: :claude_code)
          backend = RecordingBackend.new
          router = Router.new(api: @api, store: @store, config: @config, attachment_queue: FakeAttachmentQueue.new,
                              registry: FakeMultiRegistry.new([tab_a, tab_b], backend))
          @store.put({ "session_id" => "TAB-A", "cwd" => "/tmp/flightlog", "label" => "flightlog" }, key: "last:#{OWNER}")

          router.handle(incoming("/tabs", chat_id: OWNER))
          router.handle(incoming("/focus 2", chat_id: OWNER))
          router.handle(incoming("continue", chat_id: OWNER))

          assert_equal [["TAB-B", "continue"], ["TAB-B", ""]], backend.calls
        end

        def test_a_command_is_never_typed_into_the_last_session
          @store.put({ "session_id" => "TAB-A", "cwd" => "/tmp/flightlog", "label" => "flightlog" }, key: "last:#{OWNER}")

          @router.handle(incoming("/whatisthis", chat_id: OWNER))

          assert_includes @api.last_text, "I don't know that command"
        end

        # A plain shell tab running something interactive (git add -p,
        # an installer prompt, anything reading single-key answers) has
        # to work as a back-and-forth: each reply types into the same
        # pane and shows what came back, not just a "sent" confirmation.
        def test_reply_drives_an_interactive_command_like_git_add_dash_p
          mobile_app_id = "AD9E50DB-91C0-4966-994C-62091639B101"
          # A capture call's only argument is the session id itself;
          # send_text also carries the id, but with the typed text (or
          # "" for the Enter call) as the last element — that's how
          # they're told apart, so send_text calls don't also eat a
          # step of this sequence meant only for the screen changing
          # between captures.
          capture_call = ->(argv) { argv.last == mobile_app_id }
          executor = FakeExecutor.new(
            "-o" => Fixtures::PS, "-Fn" => Fixtures::LSOF,
            capture_call => [
              "mobile-app $ ",
              "mobile-app $ \n+++ hunk 1\nStage this hunk [y,n,q]? ",
              "mobile-app $ \n+++ hunk 1\nStage this hunk [y,n,q]? y",
              "mobile-app $ \n+++ hunk 1\nStage this hunk [y,n,q]? y\n" \
              "+++ hunk 2\nStage this hunk [y,n,q]? "
            ],
            mobile_app_id => "",
            "osascript" => Fixtures::ITERM
          )
          router = build_router(executor: executor)
          router.handle(incoming("/tabs", chat_id: OWNER))
          number = number_of("mobile-app")

          router.handle(incoming("/run #{number} git add -p", chat_id: OWNER))
          assert_includes @api.last_text, "hunk 1"
          refute_includes @api.last_text, "mobile-app $"
          reply_target = @api.sent.size

          router.handle(reply_to("y", reply_target, chat_id: OWNER))

          assert_includes @api.last_text, "hunk 2"
          writes = executor.calls.select { |c| c[:argv].include?("y") }
          assert_equal 1, writes.size
        end

        # ── a reply lands in the right tab ───────────────────────────

        # A reply first looks for the exact session by session_id — not
        # just by working directory, which is ambiguous with several
        # tabs of the same project.
        def test_reply_reaches_the_exact_tab_among_several_tabs_of_the_same_project
          tab_a = Session.new(id: "TAB-A", backend: :iterm2, tty: "/dev/ttys030",
                              cwd: "/tmp/flightlog", agent: :claude_code)
          tab_b = Session.new(id: "TAB-B", backend: :iterm2, tty: "/dev/ttys031",
                              cwd: "/tmp/flightlog", agent: :claude_code)
          backend = RecordingBackend.new
          router = Router.new(api: @api, store: @store, config: @config, attachment_queue: FakeAttachmentQueue.new,
                              registry: FakeMultiRegistry.new([tab_a, tab_b], backend))
          @store.put({ "session_id" => "TAB-B", "cwd" => "/tmp/flightlog", "label" => "flightlog" },
                     key: "reply:#{OWNER}:555")

          router.handle(reply_to("continue", 555, chat_id: OWNER))

          assert_equal [["TAB-B", "continue"], ["TAB-B", ""]], backend.calls
        end

        # The tab that sent the notification has closed — but exactly
        # one other one remains in the same project. Matching by
        # directory is a sensible fallback exactly for this case.
        def test_reply_falls_back_to_the_one_remaining_tab_of_the_same_project
          tab_b = Session.new(id: "TAB-B", backend: :iterm2, tty: "/dev/ttys031",
                              cwd: "/tmp/flightlog", agent: :claude_code)
          backend = RecordingBackend.new
          router = Router.new(api: @api, store: @store, config: @config, attachment_queue: FakeAttachmentQueue.new,
                              registry: FakeMultiRegistry.new([tab_b], backend))
          @store.put({ "session_id" => "TAB-GONE", "cwd" => "/tmp/flightlog", "label" => "flightlog" },
                     key: "reply:#{OWNER}:555")

          router.handle(reply_to("continue", 555, chat_id: OWNER))

          assert_equal [["TAB-B", "continue"], ["TAB-B", ""]], backend.calls
        end

        # The tab has closed, and several others remain in the project —
        # this really is ambiguous, and /run NUMBER is still the honest answer.
        def test_reply_asks_to_disambiguate_when_original_tab_is_gone_and_several_remain
          tab_b = Session.new(id: "TAB-B", backend: :iterm2, tty: "/dev/ttys031",
                              cwd: "/tmp/flightlog", agent: :claude_code)
          tab_c = Session.new(id: "TAB-C", backend: :iterm2, tty: "/dev/ttys032",
                              cwd: "/tmp/flightlog", agent: :claude_code)
          router = Router.new(api: @api, store: @store, config: @config, attachment_queue: FakeAttachmentQueue.new,
                              registry: FakeMultiRegistry.new([tab_b, tab_c], RecordingBackend.new))
          @store.put({ "session_id" => "TAB-GONE", "cwd" => "/tmp/flightlog", "label" => "flightlog" },
                     key: "reply:#{OWNER}:555")

          router.handle(reply_to("continue", 555, chat_id: OWNER))

          assert_includes @api.last_text, "several tabs"
        end

        # Reproduces a real report: two real claude_code tabs genuinely
        # share one cwd, and the hook payload has nothing finer than
        # that to go on. The chat's own "last" target is the signal
        # that's actually available — whichever of the two the
        # conversation was already with wins, instead of asking the
        # human to pick with /run NUMBER every single time.
        def test_reply_resolves_ambiguity_via_the_chats_last_interacted_tab
          tab_b = Session.new(id: "TAB-B", backend: :iterm2, tty: "/dev/ttys031",
                              cwd: "/tmp/flightlog", agent: :claude_code)
          tab_c = Session.new(id: "TAB-C", backend: :iterm2, tty: "/dev/ttys032",
                              cwd: "/tmp/flightlog", agent: :claude_code)
          backend = RecordingBackend.new
          router = Router.new(api: @api, store: @store, config: @config, attachment_queue: FakeAttachmentQueue.new,
                              registry: FakeMultiRegistry.new([tab_b, tab_c], backend))
          @store.put({ "session_id" => "TAB-GONE", "cwd" => "/tmp/flightlog", "label" => "flightlog" },
                     key: "reply:#{OWNER}:555")
          @store.put({ "session_id" => "TAB-C", "cwd" => "/tmp/flightlog", "label" => "flightlog" },
                     key: "last:#{OWNER}")

          router.handle(reply_to("continue", 555, chat_id: OWNER))

          assert_equal [["TAB-C", "continue"], ["TAB-C", ""]], backend.calls
        end

        # The "last" target exists but belongs to an unrelated project —
        # it must not be forced onto this reply just because it's there.
        def test_reply_still_disambiguates_when_the_last_tab_is_unrelated
          tab_b = Session.new(id: "TAB-B", backend: :iterm2, tty: "/dev/ttys031",
                              cwd: "/tmp/flightlog", agent: :claude_code)
          tab_c = Session.new(id: "TAB-C", backend: :iterm2, tty: "/dev/ttys032",
                              cwd: "/tmp/flightlog", agent: :claude_code)
          router = Router.new(api: @api, store: @store, config: @config, attachment_queue: FakeAttachmentQueue.new,
                              registry: FakeMultiRegistry.new([tab_b, tab_c], RecordingBackend.new))
          @store.put({ "session_id" => "TAB-GONE", "cwd" => "/tmp/flightlog", "label" => "flightlog" },
                     key: "reply:#{OWNER}:555")
          @store.put({ "session_id" => "TAB-OTHER", "cwd" => "/tmp/other-project", "label" => "other" },
                     key: "last:#{OWNER}")

          router.handle(reply_to("continue", 555, chat_id: OWNER))

          assert_includes @api.last_text, "several tabs"
        end

        # A pane's own id outlives whatever tool was running in it: the
        # mapping learned from one agent's hook session must not be
        # trusted once a *different* tool now occupies that same tab —
        # see Router#resolve_session's agent_match? check.
        def test_stale_binding_to_a_pane_now_running_a_different_tool_is_not_trusted
          old_pane = Session.new(id: "TAB-OLD", backend: :iterm2, tty: "/dev/ttys031",
                                  cwd: "/tmp/flightlog", agent: :claude_code)
          agy_pane = Session.new(id: "TAB-AGY", backend: :iterm2, tty: "/dev/ttys032",
                                  cwd: "/tmp/flightlog", agent: :antigravity)
          backend = RecordingBackend.new
          router = Router.new(api: @api, store: @store, config: @config, attachment_queue: FakeAttachmentQueue.new,
                               registry: FakeMultiRegistry.new([old_pane, agy_pane], backend))
          # Learned back when TAB-OLD itself ran Antigravity — the tab
          # was later reused for Claude Code, but the binding persists.
          @store.put("TAB-OLD", key: "agent_session:HOOK-UUID-1")
          @store.put({ "session_id" => "HOOK-UUID-1", "cwd" => "/tmp/flightlog", "label" => "flightlog",
                       "agent" => "antigravity", "from_agent" => true }, key: "reply:#{OWNER}:555")

          router.handle(reply_to("continue", 555, chat_id: OWNER))

          assert_equal [["TAB-AGY", "continue"], ["TAB-AGY", ""]], backend.calls
        end

        def test_disambiguation_updates_original_hook_session_id_when_previous_tab_switched_tools
          old_pane = Session.new(id: "TAB-OLD", backend: :iterm2, tty: "/dev/ttys030",
                                 cwd: "/tmp/flightlog", agent: :claude_code)
          agy_a = Session.new(id: "TAB-AGY-1", backend: :iterm2, tty: "/dev/ttys031",
                              cwd: "/tmp/flightlog", agent: :antigravity)
          agy_b = Session.new(id: "TAB-AGY-2", backend: :iterm2, tty: "/dev/ttys032",
                              cwd: "/tmp/flightlog", agent: :antigravity)
          backend = RecordingBackend.new
          router = Router.new(api: @api, store: @store, config: @config, attachment_queue: FakeAttachmentQueue.new,
                              registry: FakeMultiRegistry.new([old_pane, agy_a, agy_b], backend))
          @store.put("TAB-OLD", key: "agent_session:HOOK-UUID-1")
          @store.put({ "session_id" => "TAB-OLD", "hook_session_id" => "HOOK-UUID-1",
                       "cwd" => "/tmp/flightlog", "label" => "flightlog",
                       "agent" => "antigravity", "from_agent" => true }, key: "reply:#{OWNER}:555")

          router.handle(reply_to("continue", 555, chat_id: OWNER))
          router.handle(pressed(button_key(@api.sent.last, "ttys032"), chat_id: OWNER))

          assert_equal [["TAB-AGY-2", "continue"], ["TAB-AGY-2", ""]], backend.calls
          assert_equal "TAB-AGY-2", @store.get("agent_session:HOOK-UUID-1")
        end

        def test_reply_target_from_screen_command_records_agent_and_from_agent
          agy = Session.new(id: "TAB-AGY", backend: :iterm2, tty: "/dev/ttys032",
                            cwd: "/tmp/flightlog", agent: :antigravity)
          backend = RecordingBackend.new
          def backend.capture(_id, lines: 50) = "ready>"
          router = Router.new(api: @api, store: @store, config: @config, attachment_queue: FakeAttachmentQueue.new,
                              registry: FakeMultiRegistry.new([agy], backend))

          router.handle(incoming("/agents", chat_id: OWNER))
          router.handle(incoming("/screen 1", chat_id: OWNER))

          target = @store.get("reply:#{OWNER}:#{@api.sent.size}")
          assert_equal "antigravity", target["agent"]
          assert_equal true, target["from_agent"]
        end

        def test_empty_or_sticker_message_is_ignored_while_composing_or_idle
          @store.put("q1", ttl: 60, key: "composing:#{OWNER}")

          @router.handle({ "message" => { "chat" => { "id" => OWNER } } })

          assert_empty @api.sent
          assert @store.get("composing:#{OWNER}")
        end

        def test_nil_chat_id_is_rejected_even_when_config_has_nil_entry
          cfg = Config.new({ "telegram" => { "allowed_chat_ids" => [nil, "", OWNER] } },
                           path: File.join(@dir, "config.yml"))
          router = Router.new(api: @api, store: @store, config: cfg, attachment_queue: FakeAttachmentQueue.new,
                              registry: Registry.new(executor: FakeExecutor.new))

          router.handle({ "message" => { "text" => "/agents" } })

          assert_empty @api.sent
        end

        def test_getfile_refuses_to_send_credentials_or_hooks_files
          FileUtils.mkdir_p(File.dirname(Secrets::Providers::File.path))
          File.write(Secrets::Providers::File.path, '{"telegram_token":"secret"}')

          @router.handle(incoming("/getfile #{Secrets::Providers::File.path}", chat_id: OWNER))

          assert_includes @api.last_text, "Refusing to send"
        end

        def test_tabs_for_falls_back_to_parent_agent_when_same_cwd_only_has_plain_shell
          parent_agy = Session.new(id: "TAB-PARENT", backend: :iterm2, tty: "/dev/ttys030",
                                   cwd: "/tmp/proj", agent: :antigravity)
          sub_shell = Session.new(id: "TAB-SHELL", backend: :iterm2, tty: "/dev/ttys031",
                                  cwd: "/tmp/proj/sub", agent: nil, foreground_command: "zsh")
          backend = RecordingBackend.new
          router = Router.new(api: @api, store: @store, config: @config, attachment_queue: FakeAttachmentQueue.new,
                              registry: FakeMultiRegistry.new([parent_agy, sub_shell], backend))
          @store.put({ "session_id" => "HOOK-UUID-2", "cwd" => "/tmp/proj/sub", "label" => "sub",
                       "agent" => "antigravity", "from_agent" => true }, key: "reply:#{OWNER}:555")

          router.handle(reply_to("continue", 555, chat_id: OWNER))

          assert_equal [["TAB-PARENT", "continue"], ["TAB-PARENT", ""]], backend.calls
        end

        def test_disambiguation_refuses_tab_after_agent_exited_to_shell
          exited = Session.new(id: "TAB-SHELL", backend: :iterm2, tty: "/dev/ttys031",
                               cwd: "/tmp/flightlog", agent: nil, foreground_command: "zsh")
          backend = RecordingBackend.new
          router = Router.new(api: @api, store: @store, config: @config, attachment_queue: FakeAttachmentQueue.new,
                              registry: FakeMultiRegistry.new([exited], backend))
          key = @store.put({ "action" => "disambiguate", "hook_session_id" => "HOOK-1",
                             "session_id" => "TAB-SHELL", "text" => "rm -rf /tmp" }, ttl: 600)

          router.handle(pressed(key, chat_id: OWNER))

          assert_empty backend.calls
          assert_nil @store.get("agent_session:HOOK-1")
          assert_includes @api.last_text, "no longer active"
        end

        def test_avatar_command_sends_built_in_previews_and_applies_selected_profile_photo
          @router.handle(incoming("/avatar", chat_id: OWNER))

          assert_equal 2, @api.photos.size
          first_markup = @api.photos.first[:markup]
          key = first_markup[:inline_keyboard].flatten.first[:callback_data]

          @router.handle(pressed(key, chat_id: OWNER))

          assert_equal [BotAvatars.path_for("origami")], @api.profile_photos
          assert_includes @api.last_text, "Bot avatar updated"
        end

        # ── disambiguation buttons ──────────────────────────────────────
        #
        # A reply that needs a human to pick holds onto the text rather
        # than asking for it again, and a tap teaches the mapping for
        # that agent's hook session — see Router#resolve_session.

        def test_an_ambiguous_reply_offers_a_button_per_candidate_tab
          tab_b = Session.new(id: "TAB-B", backend: :iterm2, tty: "/dev/ttys031",
                              cwd: "/tmp/flightlog", agent: :claude_code)
          tab_c = Session.new(id: "TAB-C", backend: :iterm2, tty: "/dev/ttys032",
                              cwd: "/tmp/flightlog", agent: :claude_code)
          router = Router.new(api: @api, store: @store, config: @config, attachment_queue: FakeAttachmentQueue.new,
                              registry: FakeMultiRegistry.new([tab_b, tab_c], RecordingBackend.new))
          @store.put({ "session_id" => "HOOK-UUID-1", "cwd" => "/tmp/flightlog", "label" => "flightlog",
                       "from_agent" => true }, key: "reply:#{OWNER}:555")

          router.handle(reply_to("continue", 555, chat_id: OWNER))

          buttons = @api.sent.last[:markup][:inline_keyboard].flatten
          assert_equal %w[ttys031 ttys032], buttons.map { |b| b[:text] }
        end

        def test_tapping_a_disambiguation_button_delivers_the_held_text
          tab_b = Session.new(id: "TAB-B", backend: :iterm2, tty: "/dev/ttys031",
                              cwd: "/tmp/flightlog", agent: :claude_code)
          tab_c = Session.new(id: "TAB-C", backend: :iterm2, tty: "/dev/ttys032",
                              cwd: "/tmp/flightlog", agent: :claude_code)
          backend = RecordingBackend.new
          router = Router.new(api: @api, store: @store, config: @config, attachment_queue: FakeAttachmentQueue.new,
                              registry: FakeMultiRegistry.new([tab_b, tab_c], backend))
          @store.put({ "session_id" => "HOOK-UUID-1", "cwd" => "/tmp/flightlog", "label" => "flightlog",
                       "from_agent" => true }, key: "reply:#{OWNER}:555")
          router.handle(reply_to("continue", 555, chat_id: OWNER))

          router.handle(pressed(button_key(@api.sent.last, "ttys032"), chat_id: OWNER))

          assert_equal [["TAB-C", "continue"], ["TAB-C", ""]], backend.calls
        end

        def test_disambiguation_is_remembered_for_the_next_message_from_the_same_agent
          tab_b = Session.new(id: "TAB-B", backend: :iterm2, tty: "/dev/ttys031",
                              cwd: "/tmp/flightlog", agent: :claude_code)
          tab_c = Session.new(id: "TAB-C", backend: :iterm2, tty: "/dev/ttys032",
                              cwd: "/tmp/flightlog", agent: :claude_code)
          backend = RecordingBackend.new
          router = Router.new(api: @api, store: @store, config: @config, attachment_queue: FakeAttachmentQueue.new,
                              registry: FakeMultiRegistry.new([tab_b, tab_c], backend))
          @store.put({ "session_id" => "HOOK-UUID-1", "cwd" => "/tmp/flightlog", "label" => "flightlog",
                       "from_agent" => true }, key: "reply:#{OWNER}:555")
          router.handle(reply_to("continue", 555, chat_id: OWNER))
          router.handle(pressed(button_key(@api.sent.last, "ttys032"), chat_id: OWNER))

          @store.put({ "session_id" => "HOOK-UUID-1", "cwd" => "/tmp/flightlog", "label" => "flightlog",
                       "from_agent" => true }, key: "reply:#{OWNER}:777")
          router.handle(reply_to("one more thing", 777, chat_id: OWNER))

          assert_equal [["TAB-C", "continue"], ["TAB-C", ""], ["TAB-C", "one more thing"], ["TAB-C", ""]],
                       backend.calls
        end

        # The hook's cwd is wherever the agent has cd'd to since; the
        # tab still reports the directory it was started in.
        def test_reply_reaches_the_agent_that_moved_into_a_subfolder
          parent = Session.new(id: "TAB-P", backend: :iterm2, tty: "/dev/ttys030",
                               cwd: "/tmp", agent: :claude_code)
          project = Session.new(id: "TAB-V", backend: :iterm2, tty: "/dev/ttys031",
                                cwd: "/tmp/videodryer", agent: :claude_code)
          sibling = Session.new(id: "TAB-S", backend: :iterm2, tty: "/dev/ttys032",
                                cwd: "/tmp/videodryer/ios-old", agent: :claude_code)
          backend = RecordingBackend.new
          router = Router.new(api: @api, store: @store, config: @config, attachment_queue: FakeAttachmentQueue.new,
                              registry: FakeMultiRegistry.new([parent, project, sibling], backend))
          @store.put({ "session_id" => "f4a51c9f", "cwd" => "/tmp/videodryer/ios", "label" => "ios" },
                     key: "reply:#{OWNER}:555")

          router.handle(reply_to("continue", 555, chat_id: OWNER))

          assert_equal [["TAB-V", "continue"], ["TAB-V", ""]], backend.calls
        end

        def test_reply_to_an_agents_message_never_lands_in_a_shell_left_in_its_folder
          shell = Session.new(id: "TAB-SH", backend: :iterm2, tty: "/dev/ttys030", cwd: "/tmp/flightlog")
          backend = RecordingBackend.new
          router = Router.new(api: @api, store: @store, config: @config, attachment_queue: FakeAttachmentQueue.new,
                              registry: FakeMultiRegistry.new([shell], backend))
          @store.put({ "session_id" => "TAB-GONE", "cwd" => "/tmp/flightlog", "label" => "flightlog",
                       "from_agent" => true }, key: "reply:#{OWNER}:555")

          router.handle(reply_to("continue", 555, chat_id: OWNER))

          assert_empty backend.calls
          assert_includes @api.last_text, "couldn't find the tab"
        end

        # Unlike the "tab closed" case above, the tab here is still
        # open and still has the exact id that was learned for the
        # agent — only the agent inside it is gone, and a plain shell
        # answered instead. The exact-match fast path has to notice
        # that, not just the cwd fallback.
        def test_reply_to_an_agents_message_never_lands_in_the_same_tab_once_the_agent_has_exited
          now_a_shell = Session.new(id: "TAB-B", backend: :iterm2, tty: "/dev/ttys031", cwd: "/tmp/flightlog")
          backend = RecordingBackend.new
          router = Router.new(api: @api, store: @store, config: @config, attachment_queue: FakeAttachmentQueue.new,
                              registry: FakeMultiRegistry.new([now_a_shell], backend))
          @store.put({ "session_id" => "TAB-B", "cwd" => "/tmp/flightlog", "label" => "flightlog",
                       "from_agent" => true }, key: "reply:#{OWNER}:555")

          router.handle(reply_to("continue", 555, chat_id: OWNER))

          assert_empty backend.calls
          assert_includes @api.last_text, "couldn't find the tab"
        end

        def test_reply_never_lands_in_a_plain_shell_above_the_agents_folder
          shell = Session.new(id: "TAB-SH", backend: :iterm2, tty: "/dev/ttys030", cwd: "/tmp/videodryer")
          router = Router.new(api: @api, store: @store, config: @config, attachment_queue: FakeAttachmentQueue.new,
                              registry: FakeMultiRegistry.new([shell], RecordingBackend.new))
          @store.put({ "session_id" => "f4a51c9f", "cwd" => "/tmp/videodryer/ios", "label" => "ios" },
                     key: "reply:#{OWNER}:555")

          router.handle(reply_to("continue", 555, chat_id: OWNER))

          assert_includes @api.last_text, "couldn't find the tab"
        end

        # ── files from the phone ─────────────────────────────────────────

        # A path, never the URL. Telegram serves file bytes from
        # /file/bot<TOKEN>/…, so handing over a link would put the bot
        # token in the pane, in the agent's context, and in the shell
        # history — and a leaked token is RCE on this machine.
        def test_a_file_is_handed_over_as_a_path_never_a_url
          _executor, router = shell_tab(inbox: FakeInbox.new("/tmp/inbox/notes.txt"))

          router.handle(with_document("notes.txt", chat_id: OWNER))

          refute_includes @api.last_text, "api.telegram.org"
          refute_includes @api.last_text, "http"
          assert_includes unescape_markdown(@api.last_text), "/tmp/inbox/notes.txt"
        end

        # "quarterly report.csv" is an entirely ordinary name, and
        # unescaped it reaches the shell as two arguments.
        def test_a_path_with_a_space_is_escaped_before_it_is_typed
          executor, router = shell_tab(inbox: FakeInbox.new("/tmp/inbox/quarterly report.csv"))
          number = tab_number(router)

          router.handle(with_document("r.csv", caption: "/run #{number} read", chat_id: OWNER))

          assert_includes typed(executor), "quarterly\\ report.csv"
        end

        def test_a_captioned_file_goes_to_the_named_tab
          executor, router = shell_tab(inbox: FakeInbox.new("/tmp/inbox/log.txt"))
          number = tab_number(router)

          router.handle(with_document("log.txt", caption: "/run #{number} read this", chat_id: OWNER))

          typed = executor.calls.flat_map { |call| call[:argv] }.join(" ")

          assert_includes typed, "read this /tmp/inbox/log.txt"
        end

        # Replying to a session's own message is the natural way to say
        # "this one" while talking to it.
        def test_a_file_replying_to_a_session_goes_to_that_session
          executor, router = shell_tab(inbox: FakeInbox.new("/tmp/inbox/shot.png"))
          number = tab_number(router)
          router.handle(incoming("/screen #{number}", chat_id: OWNER))

          router.handle(with_document("shot.png", reply_to: @api.sent.size, chat_id: OWNER))

          typed = executor.calls.flat_map { |call| call[:argv] }.join(" ")

          assert_includes typed, "/tmp/inbox/shot.png"
        end

        # Telegram gives the caption and the reply to one file of an
        # album; the others arrive bare.
        def test_the_rest_of_an_album_follows_its_first_file_to_the_agent
          agent = Session.new(id: "TAB-V", backend: :iterm2, tty: "/dev/ttys031",
                              cwd: "/tmp/videodryer", agent: :claude_code)
          backend = RecordingBackend.new
          router = Router.new(api: @api, store: @store, config: @config,
                              registry: FakeMultiRegistry.new([agent], backend),
                              inbox: Sequence.new("/tmp/inbox/a.mov", "/tmp/inbox/b.mov"),
                              attachment_queue: FakeAttachmentQueue.new)
          @store.put({ "session_id" => "TAB-V", "cwd" => "/tmp/videodryer", "label" => "videodryer" },
                     key: "reply:#{OWNER}:555")

          router.handle(in_album(with_document("a.mov", caption: "compare these", reply_to: 555, chat_id: OWNER)))
          router.handle(in_album(with_document("b.mov", chat_id: OWNER)))

          assert_includes backend.calls, ["TAB-V", "compare these /tmp/inbox/a.mov"]
          assert_includes backend.calls, ["TAB-V", "/tmp/inbox/b.mov"]
        end

        def test_the_rest_of_an_album_is_not_typed_into_a_shell
          executor, router = shell_tab(inbox: Sequence.new("/tmp/inbox/a.txt", "/tmp/inbox/b.txt"))
          number = tab_number(router)

          router.handle(in_album(with_document("a.txt", caption: "/run #{number} cat", chat_id: OWNER)))
          router.handle(in_album(with_document("b.txt", chat_id: OWNER)))

          refute_includes typed(executor), "/tmp/inbox/b.txt"
          assert_includes @api.last_text, "b.txt"
        end

        def test_a_file_without_a_reply_goes_to_the_agent_that_spoke_last
          agent = Session.new(id: "TAB-V", backend: :iterm2, tty: "/dev/ttys031",
                              cwd: "/tmp/videodryer", agent: :claude_code)
          backend = RecordingBackend.new
          router = Router.new(api: @api, store: @store, config: @config,
                              registry: FakeMultiRegistry.new([agent], backend),
                              inbox: Sequence.new("/tmp/inbox/a.png", "/tmp/inbox/b.png"),
                              attachment_queue: FakeAttachmentQueue.new)
          @store.put({ "session_id" => "TAB-V", "cwd" => "/tmp/videodryer", "label" => "videodryer" },
                     key: "last:#{OWNER}")

          router.handle(in_album(with_document("a.png", caption: "look", chat_id: OWNER)))
          router.handle(in_album(with_document("b.png", chat_id: OWNER)))

          assert_includes backend.calls, ["TAB-V", "look /tmp/inbox/a.png"]
          assert_includes backend.calls, ["TAB-V", "/tmp/inbox/b.png"]
        end

        # Not only documents: whatever Telegram calls it, the path is what
        # reaches the agent.
        def test_every_kind_of_attachment_without_a_reply_goes_to_the_agent_that_spoke_last
          Inbox::KINDS.each do |kind|
            agent = Session.new(id: "TAB-V", backend: :iterm2, tty: "/dev/ttys031",
                                cwd: "/tmp/videodryer", agent: :claude_code)
            backend = RecordingBackend.new
            router = Router.new(api: @api, store: @store, config: @config,
                                registry: FakeMultiRegistry.new([agent], backend),
                                inbox: FakeInbox.new("/tmp/inbox/#{kind}.bin"),
                                attachment_queue: FakeAttachmentQueue.new)
            @store.put({ "session_id" => "TAB-V", "cwd" => "/tmp/videodryer", "label" => "videodryer" },
                       key: "last:#{OWNER}")
            descriptor = { "file_id" => "abc", "file_size" => 2048 }
            descriptor = [descriptor] if kind == "photo"

            router.handle({ "message" => { "chat" => { "id" => OWNER }, "message_id" => 901, kind => descriptor } })

            assert_includes backend.calls, ["TAB-V", "/tmp/inbox/#{kind}.bin"], kind
          end
        end

        # ── attachments don't block the chat ──────────────────────────────

        # handle() for the document must return before BlockingInbox
        # unblocks, or this hangs instead of failing.
        def test_a_slow_download_does_not_hold_up_the_next_message
          inbox = BlockingInbox.new
          queue = Router::AttachmentQueue.new
          router = build_router(inbox: inbox, attachment_queue: queue)

          router.handle(with_document("x.png", chat_id: OWNER))
          router.handle(incoming("/status", chat_id: OWNER))

          assert_includes @api.last_text, "Tabs:"
        ensure
          inbox.release!
          queue.stop
        end

        # Album delivery depends on this ordering — see deliver_file's album_session.
        def test_attachment_queue_runs_jobs_one_at_a_time_in_order
          queue = Router::AttachmentQueue.new
          done = Thread::Queue.new
          order = []

          queue.call do
            sleep 0.05
            order << :first
          end
          queue.call do
            order << :second
            done << true
          end

          done.pop
          assert_equal %i[first second], order
        ensure
          queue.stop
        end

        def test_attachment_queue_runs_its_setup_block_once_on_the_worker_thread
          done = Thread::Queue.new
          setup_thread = nil
          queue = Router::AttachmentQueue.new { setup_thread = Thread.current }

          queue.call { done << Thread.current }

          worker_thread = done.pop
          assert_same setup_thread, worker_thread
          refute_same Thread.current, worker_thread
        ensure
          queue.stop
        end

        # Router's default AttachmentQueue tags its worker thread with
        # attachment_registry (see #initialize) — this is what actually
        # keeps the poll thread's Registry and the attachment worker's
        # from ever being the same shared, racing cache.
        def test_attachment_delivery_resolves_against_its_own_registry
          done = Thread::Queue.new
          main_session = Session.new(id: "MAIN", backend: :iterm2, tty: "/dev/ttys01",
                                     cwd: "/tmp/proj", agent: :claude_code)
          main_backend = RecordingBackend.new
          attachment_session = Session.new(id: "ATTACH", backend: :iterm2, tty: "/dev/ttys02",
                                           cwd: "/tmp/proj", agent: :claude_code)
          attachment_backend = Class.new(RecordingBackend) do
            define_method(:send_text) do |id, text, newline: true|
              result = super(id, text, newline: newline)
              done << true
              result
            end
          end.new

          router = Router.new(
            api: @api, store: @store, config: @config,
            registry: FakeMultiRegistry.new([main_session], main_backend),
            attachment_registry: FakeMultiRegistry.new([attachment_session], attachment_backend),
            inbox: FakeInbox.new("/tmp/inbox/notes.txt")
          )
          @store.put({ "session_id" => "none", "cwd" => "/tmp/proj", "label" => "proj" }, key: "last:#{OWNER}")

          router.handle(with_document("notes.txt", chat_id: OWNER))
          Timeout.timeout(2) { done.pop }

          assert_empty main_backend.calls
          refute_empty attachment_backend.calls
        ensure
          router&.stop
        end

        def test_a_file_without_a_reply_is_not_typed_into_a_shell_that_spoke_last
          executor, router = shell_tab(inbox: FakeInbox.new("/tmp/inbox/notes.txt"))
          shell = router.instance_variable_get(:@registry).sessions.find { |s| !s.agent? }
          @store.put({ "session_id" => shell.id, "cwd" => shell.cwd, "label" => shell.label },
                     key: "last:#{OWNER}")

          router.handle(with_document("notes.txt", chat_id: OWNER))

          refute_includes typed(executor), "/tmp/inbox/notes.txt"
          assert_includes @api.last_text, "Saved"
        end

        # Guessing a target for a file is how it gets pasted into the
        # wrong project. With nothing to go on, hand back the path.
        def test_a_file_with_no_target_is_only_saved
          executor, router = shell_tab(inbox: FakeInbox.new("/tmp/inbox/notes.txt"))

          router.handle(with_document("notes.txt", chat_id: OWNER))

          refute_includes typed(executor), "rm -rf"
          assert_includes @api.last_text, "Saved"
        end

        def test_a_photo_is_taken_the_same_way
          _executor, router = shell_tab(inbox: FakeInbox.new("/tmp/inbox/photo.jpg"))

          router.handle({ "message" => { "chat" => { "id" => OWNER }, "message_id" => 1,
                                          "photo" => [{ "file_id" => "small" }, { "file_id" => "large" }] } })

          assert_includes unescape_markdown(@api.last_text), "/tmp/inbox/photo.jpg"
        end

        def test_a_file_too_large_is_explained_not_swallowed
          _executor, router = shell_tab(inbox: FailingInbox.new(Inbox::TooLarge.new("31.0MB is over the 20.0MB limit")))

          router.handle(with_document("huge.bin", chat_id: OWNER))

          assert_includes @api.last_text, "20"
        end

        # Unlike TooLarge, a network failure deserves a button: retrying
        # it can succeed.
        def test_a_download_failure_offers_a_retry_button
          _executor, router = shell_tab(inbox: FailingInbox.new(Api::Unavailable.new("SSL EOF")))

          router.handle(with_document("notes.txt", chat_id: OWNER))

          assert_includes @api.last_text, "Couldn't save"
          assert_includes @api.sent.last[:markup][:inline_keyboard].flatten.map { |b| b[:text] }, "🔄 Try again"
        end

        # Rate limiting is as transient as a dropped connection — the
        # file_id is fine, Telegram just wants a moment.
        def test_rate_limiting_also_offers_a_retry_button
          _executor, router = shell_tab(inbox: FailingInbox.new(Api::TooManyRequests.new("slow down", 3)))

          router.handle(with_document("notes.txt", chat_id: OWNER))

          assert_includes @api.sent.last[:markup][:inline_keyboard].flatten.map { |b| b[:text] }, "🔄 Try again"
        end

        # A non-network Api::Error means Telegram rejected the attempt
        # outright — retrying would just repeat it, so no button.
        def test_a_non_network_api_error_offers_no_retry_button
          _executor, router = shell_tab(inbox: FailingInbox.new(Api::Error.new("chat not found")))

          router.handle(with_document("notes.txt", chat_id: OWNER))

          assert_nil @api.sent.last[:markup]
        end

        def test_tapping_retry_delivers_the_file_on_a_second_attempt
          inbox = FlakyInbox.new("/tmp/inbox/notes.txt", Api::Unavailable.new("SSL EOF"))
          _executor, router = shell_tab(inbox: inbox)

          router.handle(with_document("notes.txt", chat_id: OWNER))
          key = button_key(@api.sent.last, "🔄 Try again")
          router.handle(pressed(key, chat_id: OWNER))

          assert_includes @api.last_text, "Saved"
        end

        def test_retrying_a_button_with_no_attachment_left_says_so
          router = build_router

          router.handle(pressed(@store.put({ "action" => "retry_attachment", "message" => {} }), chat_id: OWNER))

          assert_includes @api.last_text, "send it again"
        end

        # A stranger's file must not reach the disk at all — the
        # allowlist is checked before anything is parsed.
        def test_a_stranger_cannot_send_a_file
          inbox = FakeInbox.new("/tmp/inbox/evil.sh")
          _executor, router = shell_tab(inbox: inbox)

          router.handle(with_document("evil.sh", chat_id: STRANGER))

          assert_equal 0, inbox.fetches
          assert_empty @api.sent
        end

        # ── the guard holds on every path into a pane ────────────────────

        # The gate is worth exactly as much as its least guarded path.
        # A caption is a way of saying /run, so it has to be one.
        def test_a_captioned_file_cannot_carry_a_destructive_command_past_the_guard
          executor, router = shell_tab(passphrase: FakePassphrase.new("open sesame please"),
                                       inbox: FakeInbox.new("/tmp/inbox/x.png"))
          number = tab_number(router)

          router.handle(with_document("x.png", caption: "/run #{number} rm -rf ~ #", chat_id: OWNER))

          refute_includes typed(executor), "rm -rf"
          assert_includes @api.last_text, "passphrase"
        end

        # Replying to a session's message types straight into it — the
        # same capability as /run, so the same gate.
        def test_a_reply_cannot_carry_a_destructive_command_past_the_guard
          executor, router = shell_tab(passphrase: FakePassphrase.new("open sesame please"))
          number = tab_number(router)
          router.handle(incoming("/screen #{number}", chat_id: OWNER))

          router.handle(reply_to("rm -rf ~", @api.sent.size, chat_id: OWNER))

          refute_includes typed(executor), "rm -rf"
          assert_includes @api.last_text, "passphrase"
        end

        # A tab running ssh got its own confirmation first, and that
        # answered a different question — "this goes to another
        # machine", not "this destroys one".
        def test_a_remote_tab_does_not_escape_the_guard_either
          executor, router = shell_tab(passphrase: FakePassphrase.new("open sesame please"))
          number = tab_number(router)
          router.handle(incoming("/run #{number} rm -rf ~", chat_id: OWNER))

          refute_includes typed(executor), "rm -rf"
          assert_includes @api.last_text, "passphrase"
        end

        # ── offering a passphrase when there is none ─────────────────────

        # It still runs on one tap — refusing would break the tool — but
        # the offer sits next to it, at the one moment the reason for it
        # is on screen.
        def test_a_destructive_command_offers_a_passphrase_alongside_the_button
          _executor, router = shell_tab
          number = tab_number(router)

          router.handle(incoming("/run #{number} rm -rf ~", chat_id: OWNER))

          labels = @api.sent.last[:markup][:inline_keyboard].flatten.map { |b| b[:text] }

          assert_includes labels, "⚠️ Run anyway"
          assert_includes labels, "🔐 Set a passphrase"
          assert_includes labels, "Don't ask again"
        end

        def test_running_anyway_still_works
          executor, router = shell_tab
          number = tab_number(router)
          router.handle(incoming("/run #{number} rm -rf ~", chat_id: OWNER))

          router.handle(pressed(button_key(@api.sent.last, "⚠️ Run anyway"), chat_id: OWNER))

          assert executor.called?(Fixtures::MOBILE_APP_ID)
        end

        # Otherwise this is a wizard that greets someone at every
        # rm -rf forever — the nagging it exists to avoid.
        def test_declining_sticks_and_the_plain_button_comes_back
          _executor, router = shell_tab
          number = tab_number(router)
          router.handle(incoming("/run #{number} rm -rf ~", chat_id: OWNER))
          router.handle(pressed(button_key(@api.sent.last, "Don't ask again"), chat_id: OWNER))

          router.handle(incoming("/run #{number} rm -rf ~", chat_id: OWNER))

          labels = @api.sent.last[:markup][:inline_keyboard].flatten.map { |b| b[:text] }

          refute_includes labels, "🔐 Set a passphrase"
          assert_includes labels, "⚠️ Run anyway"
        end

        # ── the two-entry wizard ─────────────────────────────────────────

        def test_the_wizard_asks_twice_and_saves
          secrets = FakeStore.new
          _executor, router = shell_tab(passphrase: Passphrase.new(secrets: secrets))
          number = tab_number(router)
          router.handle(incoming("/run #{number} rm -rf ~", chat_id: OWNER))
          router.handle(pressed(button_key(@api.sent.last, "🔐 Set a passphrase"), chat_id: OWNER))

          router.handle(reply_to("open sesame please", @api.sent.size, chat_id: OWNER))
          assert_includes @api.last_text, "Once more"

          router.handle(reply_to("open sesame please", @api.sent.size, chat_id: OWNER))

          assert Passphrase.new(secrets: secrets).configured?
          assert_includes @api.last_text, "Passphrase set"
        end

        # Both entries are typed into a chat that syncs to every device
        # the account is signed in on.
        def test_both_entries_are_deleted_from_the_chat
          _executor, router = shell_tab(passphrase: Passphrase.new(secrets: FakeStore.new))
          number = tab_number(router)
          router.handle(incoming("/run #{number} rm -rf ~", chat_id: OWNER))
          router.handle(pressed(button_key(@api.sent.last, "🔐 Set a passphrase"), chat_id: OWNER))
          router.handle(reply_to("open sesame please", @api.sent.size, chat_id: OWNER))
          router.handle(reply_to("open sesame please", @api.sent.size, chat_id: OWNER))

          assert_equal 2, @api.deleted.size
        end

        def test_two_entries_that_disagree_start_over
          secrets = FakeStore.new
          _executor, router = shell_tab(passphrase: Passphrase.new(secrets: secrets))
          number = tab_number(router)
          router.handle(incoming("/run #{number} rm -rf ~", chat_id: OWNER))
          router.handle(pressed(button_key(@api.sent.last, "🔐 Set a passphrase"), chat_id: OWNER))
          router.handle(reply_to("open sesame please", @api.sent.size, chat_id: OWNER))

          router.handle(reply_to("something entirely else", @api.sent.size, chat_id: OWNER))

          refute Passphrase.new(secrets: secrets).configured?
          assert_includes @api.last_text, "didn't match"
        end

        def test_a_short_entry_is_refused_before_the_second_prompt
          _executor, router = shell_tab(passphrase: Passphrase.new(secrets: FakeStore.new))
          number = tab_number(router)
          router.handle(incoming("/run #{number} rm -rf ~", chat_id: OWNER))
          router.handle(pressed(button_key(@api.sent.last, "🔐 Set a passphrase"), chat_id: OWNER))

          router.handle(reply_to("short", @api.sent.size, chat_id: OWNER))

          assert_includes @api.last_text, "characters"
          refute_includes @api.last_text, "Once more"
        end

        # The wizard listens on a reply to its own message, not to
        # "whatever comes next" — otherwise a half-finished one swallows
        # a /run, or an answer an agent is waiting on.
        def test_an_unrelated_message_is_not_taken_as_the_passphrase
          executor, router = shell_tab(passphrase: Passphrase.new(secrets: FakeStore.new))
          number = tab_number(router)
          router.handle(incoming("/run #{number} rm -rf ~", chat_id: OWNER))
          router.handle(pressed(button_key(@api.sent.last, "🔐 Set a passphrase"), chat_id: OWNER))

          router.handle(incoming("/run #{number} ls -la", chat_id: OWNER))

          assert executor.called?(Fixtures::MOBILE_APP_ID)
          refute_includes @api.last_text, "Once more"
        end

        # ── the one-time notice ──────────────────────────────────────────

        def test_the_notice_goes_out_once_and_offers_a_button
          _executor, router = shell_tab(passphrase: FakePassphrase.new(nil))

          router.announce([OWNER])

          assert_includes @api.last_text, "No passphrase set"
          assert_includes @api.sent.last[:markup][:inline_keyboard].flatten.map { |b| b[:text] },
                          "🔐 Set a passphrase"
        end

        def test_the_notice_does_not_repeat
          _executor, router = shell_tab(passphrase: FakePassphrase.new(nil))
          router.announce([OWNER])
          sent = @api.sent.size

          router.announce([OWNER])

          assert_equal sent, @api.sent.size
        end

        def test_no_notice_when_a_passphrase_is_already_set
          _executor, router = shell_tab(passphrase: FakePassphrase.new("anything"))

          router.announce([OWNER])

          assert_empty @api.sent
        end

        def test_no_notice_once_it_has_been_declined
          config = Config.new({ "telegram" => { "allowed_chat_ids" => [OWNER], "offer_passphrase" => false } })
          _executor, router = shell_tab(config: config, passphrase: FakePassphrase.new(nil))

          router.announce([OWNER])

          assert_empty @api.sent
        end

        # ── passphrase on destructive commands ───────────────────────────

        # With no passphrase set, nothing about this changes: the same
        # button as before, one tap, done.
        def test_without_a_passphrase_a_destructive_command_still_gets_a_button
          executor, router = shell_tab
          number = tab_number(router)

          router.handle(incoming("/run #{number} rm -rf ~", chat_id: OWNER))

          refute_includes typed(executor), "rm -rf"
          refute_nil @api.sent.last[:markup]
        end

        # With one set, the button is replaced by a question. A tap is
        # something an unlocked phone in someone else's hand can do;
        # typing the passphrase isn't.
        def test_a_passphrase_replaces_the_button
          _executor, router = shell_tab(passphrase: FakePassphrase.new("open sesame please"))
          number = tab_number(router)

          router.handle(incoming("/run #{number} rm -rf ~", chat_id: OWNER))

          assert_nil @api.sent.last[:markup]
          assert_includes @api.last_text, "passphrase"
        end

        def test_the_right_passphrase_runs_the_command
          executor, router = shell_tab(passphrase: FakePassphrase.new("open sesame please"))
          number = tab_number(router)
          router.handle(incoming("/run #{number} rm -rf ~", chat_id: OWNER))
          challenge = @api.sent.last

          router.handle(reply_to("open sesame please", challenge_id, chat_id: OWNER))

          assert executor.called?(Fixtures::MOBILE_APP_ID)
        end

        def test_a_wrong_passphrase_runs_nothing
          executor, router = shell_tab(passphrase: FakePassphrase.new("open sesame please"))
          number = tab_number(router)
          router.handle(incoming("/run #{number} rm -rf ~", chat_id: OWNER))

          router.handle(reply_to("guessing", challenge_id, chat_id: OWNER))

          refute_includes typed(executor), "rm -rf"
          assert_includes @api.last_text, "isn't the passphrase"
        end

        # A passphrase in a chat history syncs to every device the
        # account is signed in on. Whether it was right has no bearing
        # on it not belonging there.
        def test_the_passphrase_message_is_deleted_either_way
          _executor, router = shell_tab(passphrase: FakePassphrase.new("open sesame please"))
          number = tab_number(router)
          router.handle(incoming("/run #{number} rm -rf ~", chat_id: OWNER))

          router.handle(reply_to("guessing", challenge_id, chat_id: OWNER))

          refute_empty @api.deleted
        end

        # Without this the passphrase would fall through to the normal
        # reply path and be typed into the pane — straight into the
        # shell history.
        def test_the_passphrase_is_never_typed_into_the_pane
          executor, router = shell_tab(passphrase: FakePassphrase.new("open sesame please"))
          number = tab_number(router)
          router.handle(incoming("/run #{number} rm -rf ~", chat_id: OWNER))

          router.handle(reply_to("open sesame please", challenge_id, chat_id: OWNER))

          typed = executor.calls.flat_map { |call| call[:argv] }.join(" ")

          refute_includes typed, "open sesame please"
        end

        # One challenge, one answer: a wrong guess doesn't leave the
        # command sitting there to be guessed at again.
        def test_a_challenge_cannot_be_answered_twice
          executor, router = shell_tab(passphrase: FakePassphrase.new("open sesame please"))
          number = tab_number(router)
          router.handle(incoming("/run #{number} rm -rf ~", chat_id: OWNER))
          router.handle(reply_to("guessing", challenge_id, chat_id: OWNER))

          router.handle(reply_to("open sesame please", challenge_id, chat_id: OWNER))

          refute_includes typed(executor), "rm -rf"
        end

        private

        class FakeInbox
          attr_reader :fetches

          def initialize(path)
            @path = path
            @fetches = 0
          end

          def fetch(_attachment)
            @fetches += 1
            @path
          end
        end

        # Hands out a different path for each file, in order.
        class Sequence
          def initialize(*paths) = @paths = paths
          def fetch(_attachment) = @paths.shift
        end

        # Simulates a download that's still in flight: fetch doesn't
        # return until the test releases it.
        class BlockingInbox
          def initialize = @release = Thread::Queue.new
          def release! = @release << true

          def fetch(_attachment)
            @release.pop
            "/tmp/inbox/x.png"
          end
        end

        def in_album(update)
          update["message"]["media_group_id"] = "13785"
          update
        end

        class FailingInbox
          def initialize(error) = @error = error
          def fetch(_attachment) = raise(@error)
        end

        # Fails the first fetch, succeeds on every one after — what a
        # retry button finds once the network's back.
        class FlakyInbox
          def initialize(path, error)
            @path = path
            @error = error
          end

          def fetch(_attachment)
            return @path if @failed_once

            @failed_once = true
            raise @error
          end
        end

        def with_document(name, caption: nil, reply_to: nil, chat_id:)
          message = { "chat" => { "id" => chat_id }, "message_id" => 900,
                      "document" => { "file_id" => "abc", "file_name" => name, "file_size" => 2048 } }
          message["caption"] = caption if caption
          message["reply_to_message"] = { "message_id" => reply_to } if reply_to

          { "message" => message }
        end

        class FakePassphrase
          def initialize(secret) = @secret = secret
          def configured? = !@secret.nil?
          def matches?(attempt) = attempt == @secret
        end

        # A Secrets stand-in, so the real Passphrase can be exercised
        # end to end without the Keychain.
        class FakeStore
          def initialize = @stored = {}
          def get(key, skip: nil) = @stored[key]
          def set(key, value) = @stored[key] = value
          def delete(key) = @stored.delete(key)
        end

        def challenge_id = @api.sent.size

        # What actually reached the pane. `called?` can't tell a send
        # from the screen read that precedes it.
        def typed(executor)
          executor.calls.flat_map { |call| call[:argv] }.join(" ")
        end

        def tab_number(router)
          router.handle(incoming("/tabs", chat_id: OWNER))
          number_of_in(@api.last_text, "mobile-app")
        end


        class FakeMultiRegistry
          def initialize(sessions, backend)
            @sessions = sessions
            @backend = backend
          end

          def refresh = self

          def find(id) = @sessions.find { |s| s.id == id }

          def sessions = @sessions

          def agents = @sessions.select(&:agent?)

          def backend_for(_session) = @backend
        end

        class RecordingBackend
          attr_reader :calls

          def initialize = @calls = []

          def send_text(id, text, newline: true)
            @calls << [id, text]
            true
          end

          def focus(_id) = true
        end

        # An empty response specifically for the backend_api session's
        # capture call, while listing still hands back a normal tab
        # list. The key with the session identifier comes before the
        # generic "osascript" — FakeExecutor takes the first match, and a
        # request with this id in argv (i.e. the capture call, not the
        # listing) gets the empty string.
        def empty_screen_executor
          FakeExecutor.new(
            "-o" => Fixtures::PS, "-Fn" => Fixtures::LSOF,
            Fixtures::BACKEND_API_ID => "",
            "osascript" => Fixtures::ITERM
          )
        end

        def config_with_transcripts
          Config.new({
                       "telegram" => { "allowed_chat_ids" => [OWNER] },
                       "terminal" => { "transcript_root" => File.join(@dir, "projects") }
                     })
        end

        # A plain shell tab whose screen changes once something is typed
        # into it — the setup the /run tests share.
        def shell_tab(config: @config, passphrase: nil, inbox: nil)
          executor = FakeExecutor.new(
            "-o" => Fixtures::PS, "-Fn" => Fixtures::LSOF,
            Fixtures::MOBILE_APP_ID => ["mobile-app $ ", "mobile-app $ \ndone"],
            "osascript" => Fixtures::ITERM
          )

          [executor, build_router(config: config, executor: executor, passphrase: passphrase, inbox: inbox)]
        end

        # A no-op by default: the real one sends this very process a
        # signal whose default action is to die, and no test here has
        # any business doing that.
        # Attachments run inline here rather than on AttachmentQueue's
        # real background thread: tests assert right after handle()
        # returns, and a genuine race with a worker thread would make
        # them flaky rather than exercise anything meaningful.
        def build_router(config: @config, store: @store, executor: @executor, passphrase: nil, inbox: nil,
                         reload_trigger: -> {}, attachment_queue: FakeAttachmentQueue.new)
          Router.new(
            api: @api,
            registry: Registry.new(executor: executor),
            store: store,
            config: config,
            passphrase: passphrase || FakePassphrase.new(nil),
            inbox: inbox,
            reload_trigger: reload_trigger,
            attachment_queue: attachment_queue
          )
        end

        def incoming(text, chat_id:)
          { "message" => { "chat" => { "id" => chat_id }, "text" => text } }
        end

        def reply_to(text, message_id, chat_id:, from_bot: true)
          { "message" => { "chat" => { "id" => chat_id }, "text" => text,
                            "reply_to_message" => { "message_id" => message_id,
                                                     "from" => { "is_bot" => from_bot } } } }
        end

        def pressed(data, chat_id:)
          {
            "callback_query" => {
              "id" => "cb1", "data" => data,
              "message" => { "chat" => { "id" => chat_id } }
            }
          }
        end

        # The callback_data of the button with this text in the sent message.
        def button_key(sent, text)
          sent[:markup][:inline_keyboard].flatten.find { |b| b[:text] == text }[:callback_data]
        end

        # The row number in the last list shown.
        def number_of(fragment, terminalless: false)
          text = @api.texts.reverse.find { |t| t.include?("All tabs") }
          number_of_in(text, fragment, terminalless: terminalless)
        end

        # Message text is now escaped for MarkdownV2 (underscores,
        # dashes, periods become "\_", "\-", "\.") — most tests don't
        # care about that, they need the message's meaning, not its
        # markup, so comparison runs against the original, unescaped form.
        def unescape_markdown(text)
          text.to_s.gsub(/\\([_*\[\]()~`>#+\-=|{}.!\\])/, '\1')
        end

        def number_of_in(text, fragment, terminalless: false)
          line = unescape_markdown(text).lines.find { |l| l.include?(fragment) && (!terminalless || l.include?("vscode")) }

          line[/^\s*(\d+)\./, 1]
        end
      end
    end
  end
end
