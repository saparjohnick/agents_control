# frozen_string_literal: true

require "test_helper"
require "tmpdir"

module AgentsControl
  class ScreenWatcherTest < Minitest::Test
    # Real examples captured from live sessions: the folder-trust dialog
    # and the model-switch dialog. Both use the same drawing convention.
    TRUST_SCREEN = <<~SCREEN
      ────────────────────────────────────────────
       Accessing workspace:
       /tmp/probe
       Quick safety check: Is this a project you trust?
       Claude Code'll be able to read, edit, and execute files here.
       Security guide
       ❯ 1. Yes, I trust this folder
         2. No, exit
       Enter to confirm · Esc to cancel
    SCREEN

    MODEL_SCREEN = <<~SCREEN
      This conversation is cached for the current model.

      ❯ 1. Yes, switch to Opus 5
          2. No, go back
    SCREEN

    NORMAL_PROMPT = <<~SCREEN
      ⏺ Done.
      ────────────────────────────────────────────
      ❯ Try "write a test for <filepath>"
      ────────────────────────────────────────────
        ⏸ manual mode on · ? for shortcuts
    SCREEN

    # A real dialog the parser missed: a skill's own wizard menu, where
    # each option carries a couple of lines of description underneath
    # it, and a divider sets a trailing meta-option apart from the rest.
    RICH_WIZARD_SCREEN = <<~SCREEN
      ←  ☒ Направление  ☐ Тип макетов  ✔ Submit  →

      Макеты статичные или кликабельные?

      ❯ 1. Игровой экран живой
           Все экраны статичные, но на игровом реально рисуется путь по сетке — можно потрогать саму механику. Рекомендую: именно тут решается, приятная игра или нет.
        2. Всё статично
           Чистые визуальные макеты всех экранов. Быстрее, проще править, но механику не пощупать.
        3. Кликабельный прототип
           Переходы между экранами, работающие кнопки, живая сетка. Дольше собирать, зато можно пройти весь путь игрока насквозь.
        4. Type something.
      ───────────────────────────────────────────────────────────────────
        5. Chat about this

      Enter to select · Tab/Arrow keys to navigate · Esc to cancel
    SCREEN

    # Live-captured Antigravity CLI 1.5.28 cards and normal prompt.
    AGY_COMMAND_CARD = <<~SCREEN
      ● Bash(echo hello_from_probe)
      Command
      ────────────────────────────────────────────────────────────────────────────
      Requesting permission for:
         echo hello_from_probe
      Run this command?
      > 1. Yes, run command
        2. Yes, and always allow in this conversation for commands that start with 'echo'
        3. Yes, and always allow for commands that start with 'echo' (Persist to settings.json)
        4. No, cancel
        ↑/↓ Navigate · tab Amend · ctrl+g edit/expand command
      esc to cancel
    SCREEN

    AGY_CREATE_FILE_CARD = <<~SCREEN
      ● Create(/tmp/agy-ui-probe/a.txt)
      Create file
      ────────────────────────────────────────────────────────────────────────────
      /private/tmp/agy-ui-probe/a.txt  +1
        1  +  ok
      Reason: outside workspace
      Allow creation of this file?
      > 1. Yes, allow creation
        2. Yes, and always allow non-workspace access
        3. No, deny creation
        ↑/↓ Navigate · f full diff
      esc to cancel
    SCREEN

    AGY_TRUST_CARD = <<~SCREEN
      Accessing workspace:

      /tmp/agy-ui-probe

      Do you trust the contents of this project?

      Antigravity CLI requires permission to read, edit, and execute files here.

      > Yes, I trust this folder
        No, exit

        ↑/↓ Navigate · enter Confirm
    SCREEN

    AGY_NORMAL_PROMPT = <<~SCREEN
      ────────────────────────────────────────────────────────────────────────────
      > Auto mode: edits & safe commands auto-approved (shift+tab to cycle)
      ────────────────────────────────────────────────────────────────────────────
      ? for shortcuts                                 auto · Orchestrator · high
    SCREEN

    def setup
      @dir = Dir.mktmpdir
      @store = Store.new(path: File.join(@dir, "store.json"))
      @api = FakeApi.new
      @config = Config.new({ "telegram" => { "allowed_chat_ids" => [424_242] } })
    end

    def teardown = FileUtils.remove_entry(@dir)

    # ── menu recognition ───────────────────────────────────────────────

    def test_recognises_the_trust_folder_dialog
      watcher_with(FakeBackend.new(TRUST_SCREEN)).tick

      assert_includes @api.last_text, "Yes, I trust this folder"
    end

    def test_recognises_the_model_switch_dialog
      watcher_with(FakeBackend.new(MODEL_SCREEN)).tick

      assert_includes @api.last_text, "switch to Opus 5"
    end

    # Regression: a menu whose options each carry a couple of lines of
    # description used to break detection entirely — the very first
    # description line didn't look like a numbered option, so the scan
    # stopped right there and never found a second option at all.
    def test_recognises_a_menu_with_multi_line_descriptions
      watcher_with(FakeBackend.new(RICH_WIZARD_SCREEN)).tick

      assert_includes @api.last_text, "Игровой экран живой"
      assert_includes @api.last_text, "Всё статично"
      assert_includes @api.last_text, "Кликабельный прототип"
    end

    # The divider before the trailing meta-option doesn't end the scan
    # either — it's just another line that isn't itself a numbered
    # option, same as a description line.
    def test_recognises_an_option_past_a_divider
      watcher_with(FakeBackend.new(RICH_WIZARD_SCREEN)).tick

      assert_includes @api.last_text, "Chat about this"
    end

    def test_rich_wizard_menu_gets_one_button_per_option
      watcher_with(FakeBackend.new(RICH_WIZARD_SCREEN)).tick

      rows = @api.sent.first[:markup][:inline_keyboard]

      assert_equal 5, rows.size
    end

    # A normal Claude Code input prompt also starts with "❯", but with no
    # numbered options — that's not a menu, and there should be no notification.
    def test_normal_prompt_is_not_a_menu
      watcher_with(FakeBackend.new(NORMAL_PROMPT)).tick

      assert_empty @api.sent
    end

    def test_empty_screen_is_not_a_menu
      watcher_with(FakeBackend.new("")).tick

      assert_empty @api.sent
    end

    # ── candidate source ──────────────────────────────────────────────

    # The candidate source is Registry.agents, same as RateLimitWatcher:
    # bare iTerm2 tabs are needed on equal footing with tmux panes.
    def test_sees_sessions_regardless_of_terminal_backend
      watcher_with(FakeBackend.new(TRUST_SCREEN), session: session(backend: :iterm2)).tick

      refute_empty @api.sent
    end

    # A terminalless session (VS Code) is in the registry, but there's
    # nothing to capture — there'd be nobody to type a choice into.
    def test_terminalless_sessions_are_skipped
      watcher_with(FakeBackend.new(TRUST_SCREEN), session: session(backend: nil, tty: nil)).tick

      assert_empty @api.sent
    end

    # ── deduplication ──────────────────────────────────────────────────────

    def test_the_same_menu_is_not_repeated_every_tick
      watcher = watcher_with(FakeBackend.new(TRUST_SCREEN))

      3.times { watcher.tick }

      assert_equal 1, @api.sent.size
    end

    def test_a_different_menu_notifies_again
      backend = FakeBackend.new(TRUST_SCREEN)
      watcher = watcher_with(backend)
      watcher.tick

      backend.text = MODEL_SCREEN
      watcher.tick

      assert_equal 2, @api.sent.size
    end

    def test_menu_disappearing_and_reappearing_notifies_again
      backend = FakeBackend.new(TRUST_SCREEN)
      watcher = watcher_with(backend)
      watcher.tick

      backend.text = NORMAL_PROMPT
      watcher.tick

      backend.text = TRUST_SCREEN
      watcher.tick

      assert_equal 2, @api.sent.size
    end

    # ── buttons ────────────────────────────────────────────────────────────

    def test_buttons_carry_one_choice_each
      watcher_with(FakeBackend.new(TRUST_SCREEN)).tick

      rows = @api.sent.first[:markup][:inline_keyboard]

      assert_equal 2, rows.size
    end

    def test_every_button_fits_the_callback_limit
      watcher_with(FakeBackend.new(TRUST_SCREEN)).tick

      buttons = @api.sent.first[:markup][:inline_keyboard].flatten
      buttons.each { |b| assert_operator b[:callback_data].bytesize, :<=, 64 }
    end

    # ── reply ────────────────────────────────────────────────────────────

    # Replying (e.g. simply typing "1") must work the same way as
    # replying to any other notification.
    def test_reply_target_is_remembered_for_the_menu_notification
      watcher_with(FakeBackend.new(TRUST_SCREEN)).tick

      target = @store.get("reply:424242:#{@api.sent.size}")

      refute_nil target
      assert_equal "S1", target["session_id"]
      assert_equal "claude_code", target["agent"]
      assert_equal true, target["from_agent"]
    end

    # ── settings ─────────────────────────────────────────────────────────

    def test_can_be_switched_off
      config = Config.new({ "terminal" => { "watch_menus" => false } })

      watcher_with(FakeBackend.new(TRUST_SCREEN), config: config).tick

      assert_empty @api.sent
    end

    # ── robustness ──────────────────────────────────────────────────────────

    def test_a_broken_registry_does_not_raise
      registry = Object.new
      def registry.refresh = self
      def registry.agents = raise("registry fell over")

      ScreenWatcher.new(registry: registry, config: @config, store: @store, api: @api).tick
    end

    # A failure in the log write itself must not escape the rescue that
    # handles it — or it would kill the thread for good.
    def test_a_broken_logger_does_not_kill_the_thread
      backend = Object.new
      def backend.capture(_id, lines: 30) = raise("screen unreadable")

      logger = Object.new
      def logger.puts(_msg) = raise("log unwritable too")

      watcher = ScreenWatcher.new(registry: FakeRegistry.new(session, backend),
                                  config: @config, store: @store, api: @api, logger: logger)

      watcher.tick
    end

    # ── Antigravity prompt cards ────────────────────────────────────────

    def test_recognises_antigravity_command_card_and_includes_header
      agy = session(agent: :antigravity)
      watcher_with(FakeBackend.new(AGY_COMMAND_CARD), session: agy).tick

      assert_includes @api.last_text, "echo hello_from_probe"
      assert_includes @api.last_text, "1. Yes, run command"
      assert_includes @api.last_text, "4. No, cancel"
    end

    def test_antigravity_numbered_card_buttons_send_bare_digit_without_newline
      agy = session(agent: :antigravity)
      watcher_with(FakeBackend.new(AGY_CREATE_FILE_CARD), session: agy).tick

      rows = @api.sent.last[:markup][:inline_keyboard]
      assert_equal 3, rows.size

      allow_payload = @store.get(rows[0][0][:callback_data])
      deny_payload = @store.get(rows[2][0][:callback_data])

      assert_equal "card_choice", allow_payload["action"]
      assert_equal "1", allow_payload["key"]
      assert_equal false, allow_payload["newline"]
      assert_equal "3", deny_payload["key"]
      assert_equal false, deny_payload["newline"]
    end

    def test_recognises_antigravity_trust_card_with_arrow_and_enter_payloads
      agy = session(agent: :antigravity)
      watcher_with(FakeBackend.new(AGY_TRUST_CARD), session: agy).tick

      assert_includes @api.last_text, "Do you trust the contents of this project?"
      rows = @api.sent.last[:markup][:inline_keyboard]
      assert_equal 2, rows.size

      first = @store.get(rows[0][0][:callback_data])
      second = @store.get(rows[1][0][:callback_data])

      assert_equal({ "action" => "card_choice", "session_id" => "S1", "key" => "", "newline" => true,
                     "label" => "Yes, I trust this folder" }, first)
      assert_equal({ "action" => "card_choice", "session_id" => "S1", "downs" => 1, "newline" => true,
                     "label" => "No, exit" }, second)
    end

    def test_antigravity_normal_prompt_and_overlays_do_not_trigger_card_detection
      agy = session(agent: :antigravity)
      watcher_with(FakeBackend.new(AGY_NORMAL_PROMPT), session: agy).tick

      assert_empty @api.sent
    end

    # The bottom status bar always shows "esc to cancel" while agy is busy
    # streaming — only a genuine card with "↑/↓ Navigate" should trigger.
    def test_antigravity_streaming_list_with_status_bar_esc_to_cancel_does_not_trigger
      streaming = <<~SCREEN
        ● Reading files...
        > 1. Checking step one
          2. Checking step two
        ────────────────────────────────────────────────────────────────────────
        esc to cancel                               auto · Gemini 4 Hydrogen · high
      SCREEN
      agy = session(agent: :antigravity)

      watcher_with(FakeBackend.new(streaming), session: agy).tick

      assert_empty @api.sent
    end

    def test_antigravity_three_option_card_with_enter_to_select_footer_triggers
      card = <<~SCREEN
        Choose how to proceed:

        > 1. Keep current config
          2. Reset to defaults
          3. Skip this step

        Enter to select · Esc to cancel
      SCREEN
      agy = session(agent: :antigravity)

      watcher_with(FakeBackend.new(card), session: agy).tick

      rows = @api.sent.last[:markup][:inline_keyboard]
      assert_equal ["1. Keep current config", "2. Reset to defaults", "3. Skip this step"],
                   rows.flatten.map { |b| b[:text] }
    end

    def test_antigravity_list_separated_from_footer_by_horizontal_rule_does_not_trigger
      prose = <<~SCREEN
        > 1. Listed option in output
          2. Second option in output
        ────────────────────────────────────────────────────────────────────────
        Use arrow keys in your terminal
      SCREEN
      agy = session(agent: :antigravity)

      watcher_with(FakeBackend.new(prose), session: agy).tick

      assert_empty @api.sent
    end

    def test_antigravity_card_header_includes_tool_directory_and_hash
      agy = session(agent: :antigravity)
      watcher_with(FakeBackend.new(AGY_COMMAND_CARD), session: agy).tick

      assert_includes @api.last_text, "agy · probe #s1"
    end

    def test_antigravity_card_deduplicates_and_remembers_reply_target
      agy = session(agent: :antigravity)
      watcher = watcher_with(FakeBackend.new(AGY_COMMAND_CARD), session: agy)

      3.times { watcher.tick }

      assert_equal 1, @api.sent.size
      assert_equal "S1", @store.get("reply:424242:1")["session_id"]
    end

    private

    def session(backend: :iterm2, tty: "/dev/ttys017", agent: :claude_code)
      Session.new(id: "S1", backend: backend, tty: tty,
                 title: "work", cwd: "/tmp/probe", agent: agent)
    end

    def watcher_with(backend, config: @config, session: session())
      registry = FakeRegistry.new(session, backend)
      ScreenWatcher.new(registry: registry, config: config, store: @store, api: @api)
    end

    class FakeRegistry
      def initialize(session, backend)
        @session = session
        @backend = backend
      end

      def refresh = self

      def agents = [@session]

      def backend_for(_session) = @backend
    end

    class FakeBackend
      attr_accessor :text

      def initialize(text) = @text = text

      def capture(_id, lines: 30) = @text
    end
  end
end
