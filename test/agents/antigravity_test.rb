# frozen_string_literal: true

require "test_helper"
require "tmpdir"

module AgentsControl
  module Agents
    class AntigravityTest < Minitest::Test
      def setup
        @dir = Dir.mktmpdir
        @hooks_path = File.join(@dir, "hooks.json")
        @transcript_path = File.join(@dir, "transcript_full.jsonl")
        @agent = Antigravity.new(hooks_path: @hooks_path)
      end

      def teardown = FileUtils.remove_entry(@dir)

      # ── event parsing ────────────────────────────────────────────────

      def test_recognises_its_own_payloads
        assert Antigravity.handles?(Fixtures::AGY_HOOK_STOP)
        refute Antigravity.handles?(Fixtures::HOOK_STOP)
        refute Antigravity.handles?({ "something" => "foreign" })
      end

      def test_session_start_maps_to_started_with_workspace_cwd
        event = @agent.to_event(Fixtures::AGY_HOOK_SESSION_START)

        assert_equal :started, event.kind
        assert_equal :antigravity, event.agent
        assert_equal Fixtures::AGY_CONVERSATION_ID, event.session_id
        assert_equal Fixtures::CWD, event.cwd
        assert_equal Fixtures::AGY_TRANSCRIPT, event.transcript_path
      end

      # PreToolUse fires on every tool call (not only permission prompts);
      # returning nil lets Relay defer to Antigravity without spamming Telegram,
      # except for ask_question which Dispatcher delivers immediately.
      def test_pre_tool_use_is_ignored_so_tool_calls_do_not_spam_telegram
        assert_nil @agent.to_event(Fixtures::AGY_HOOK_PRE_TOOL_USE)
      end

      def test_pre_tool_use_ask_question_maps_to_ask_user_question_event
        payload = Fixtures::AGY_HOOK_PRE_TOOL_USE.merge(
          "toolCall" => {
            "name" => "ask_question",
            "args" => {
              "questions" => [
                { "question" => "Which approach?", "options" => ["Option A", "Option B", "Option C"],
                  "is_multi_select" => false }
              ]
            }
          }
        )

        event = @agent.to_event(payload)

        assert_equal :needs_permission, event.kind
        assert_equal "ask_question", event.tool_name
        assert event.ask_user_question?
        assert_equal "Which approach?\n1. Option A\n2. Option B\n3. Option C", event.summary
      end

      def test_post_tool_use_and_subagent_events_are_ignored
        assert_nil @agent.to_event(Fixtures::AGY_HOOK_POST_TOOL_USE_ERROR)
        assert_nil @agent.to_event(Fixtures::AGY_HOOK_SESSION_START.merge("rootConversationId" => "parent-id"))

        ask = Fixtures::AGY_HOOK_PRE_TOOL_USE.merge(
          "rootConversationId" => "parent-id",
          "toolCall" => { "name" => "ask_question", "args" => { "questions" => [] } }
        )
        assert_nil @agent.to_event(ask)
      end

      def test_stop_reads_last_assistant_text_from_transcript
        File.write(@transcript_path, Fixtures::AGY_TRANSCRIPT_LINES)
        payload = Fixtures::AGY_HOOK_STOP.merge("transcriptPath" => @transcript_path)

        event = @agent.to_event(payload)

        assert_equal :needs_input, event.kind
        assert_equal "Should I update the lockfile too?", event.text
      end

      def test_stop_ignores_continuation_active_loops
        assert_nil @agent.to_event(Fixtures::AGY_HOOK_STOP_ACTIVE)
      end

      def test_stop_ignores_partial_idle_user_canceled_and_subagent_stops
        assert_nil @agent.to_event(Fixtures::AGY_HOOK_STOP.merge("fullyIdle" => false))
        assert_nil @agent.to_event(Fixtures::AGY_HOOK_STOP.merge("terminationReason" => "USER_CANCELED"))
        assert_nil @agent.to_event(Fixtures::AGY_HOOK_STOP.merge("rootConversationId" => "parent-id"))
      end

      def test_stop_with_error_maps_to_error
        event = @agent.to_event(Fixtures::AGY_HOOK_STOP.merge("terminationReason" => "ERROR", "error" => "quota hit"))

        assert_equal :error, event.kind
        assert_equal "quota hit", event.text
      end

      def test_unknown_event_is_skipped
        assert_nil @agent.to_event(Fixtures.agy_hook("PreInvocation"))
      end

      # Threaded through from Hooks::Server so Channel can match the
      # exact tab a hook fired from (see TerminalId), not just cwd/agent.
      def test_to_event_carries_the_captured_terminal_id
        event = @agent.to_event(Fixtures::AGY_HOOK_SESSION_START, terminal_id: "w0t1p2:UUID")

        assert_equal "w0t1p2:UUID", event.terminal_id
      end

      # ── building responses ────────────────────────────────────────────

      def test_pre_tool_use_allow_maps_to_auto_approve
        event = Event.new(kind: :needs_permission, agent: :antigravity,
                          session_id: Fixtures::AGY_CONVERSATION_ID, raw: Fixtures::AGY_HOOK_PRE_TOOL_USE)

        assert_equal({ "decision" => "auto_approve" }, @agent.to_response(event, Reply.allow))
      end

      def test_pre_tool_use_deny_and_silence_deny_execution
        event = Event.new(kind: :needs_permission, agent: :antigravity,
                          session_id: Fixtures::AGY_CONVERSATION_ID, raw: Fixtures::AGY_HOOK_PRE_TOOL_USE)

        assert_equal "deny", @agent.to_response(event, Reply.deny)["decision"]
        assert_equal "deny", @agent.to_response(event, Reply.none)["decision"]
      end

      def test_stop_text_reply_becomes_continue_with_reason
        event = @agent.to_event(Fixtures::AGY_HOOK_STOP)

        response = @agent.to_response(event, Reply.text("Update the lockfile too."))

        assert_equal({ "decision" => "continue", "reason" => "Update the lockfile too." }, response)
      end

      def test_stop_empty_reply_explicitly_allows_stop
        event = @agent.to_event(Fixtures::AGY_HOOK_STOP)

        assert_equal({ "decision" => "allow" }, @agent.to_response(event, Reply.none))
      end

      # ── installation ─────────────────────────────────────────────────

      def test_install_creates_hooks_with_documented_shapes_and_permissions
        @agent.install!("http://127.0.0.1:47653", secret: "s3cret", timeout: 960)

        hooks = JSON.parse(File.read(@hooks_path))
        entry = hooks[Antigravity::HOOK_NAME]

        assert_equal Antigravity::EVENTS.sort, entry.keys.sort
        assert_equal "ask_question", entry["PreToolUse"].first["matcher"]
        assert_equal 960, entry["Stop"].first["timeout"]
        assert_equal "600", format("%o", File.stat(@hooks_path).mode & 0o777)
        assert_predicate @agent, :installed?
        refute_includes File.read(@hooks_path), "s3cret"
      end

      def test_install_keeps_foreign_settings_and_hooks
        File.write(@hooks_path, JSON.generate({
          "lint-checker" => {
            "PostToolUse" => [{ "matcher" => "run_command", "hooks" => [{ "type" => "command", "command" => "foreign.sh" }] }]
          }
        }))

        @agent.install!
        hooks = JSON.parse(File.read(@hooks_path))

        assert_equal "foreign.sh", hooks.dig("lint-checker", "PostToolUse", 0, "hooks", 0, "command")
        assert_predicate @agent, :installed?
      end

      def test_uninstall_removes_only_ours
        File.write(@hooks_path, JSON.generate({
          "lint-checker" => {
            "PostToolUse" => [{ "matcher" => "run_command", "hooks" => [{ "type" => "command", "command" => "foreign.sh" }] }]
          }
        }))

        @agent.install!
        @agent.uninstall!
        hooks = JSON.parse(File.read(@hooks_path))

        assert_equal(["lint-checker"], hooks.keys)
        assert_equal "foreign.sh", hooks.dig("lint-checker", "PostToolUse", 0, "hooks", 0, "command")
        refute_predicate @agent, :installed?
      end

      def test_install_then_uninstall_restores_the_file_exactly
        File.write(@hooks_path, JSON.generate({ "custom" => { "Stop" => [{ "command" => "keep.sh" }] } }))
        before = JSON.parse(File.read(@hooks_path))

        @agent.install!
        @agent.uninstall!

        assert_equal before, JSON.parse(File.read(@hooks_path))
      end

      def test_uninstall_preserves_empty_foreign_entries_and_removes_legacy_post_tool_use
        legacy = "/usr/bin/ruby /opt/exe/agents_control internal-hook-relay"
        File.write(@hooks_path, JSON.generate({
          "other-plugin" => { "enabled" => false, "Stop" => [] },
          Antigravity::HOOK_NAME => {
            "PostToolUse" => [{ "matcher" => "*", "hooks" => [{ "type" => "command", "command" => legacy }] }]
          }
        }))

        @agent.uninstall!
        hooks = JSON.parse(File.read(@hooks_path))

        assert_equal({ "enabled" => false, "Stop" => [] }, hooks["other-plugin"])
        refute hooks.key?(Antigravity::HOOK_NAME)
      end

      # Recognizing by command shape rather than a marker ensures repeated
      # installs never pile up even if an external tool strips unknown keys.
      def test_repeated_install_collapses_handlers_recognized_by_command_shape
        File.write(@hooks_path, JSON.generate({
          "legacy_name" => {
            "Stop" => [{ "type" => "command", "command" => "/usr/bin/ruby /opt/exe/agents_control internal-hook-relay" }]
          }
        }))

        2.times { @agent.install! }
        hooks = JSON.parse(File.read(@hooks_path))

        refute hooks.key?("legacy_name")
        assert_equal 1, hooks[Antigravity::HOOK_NAME]["Stop"].size
      end

      def test_uninstall_on_missing_file_does_not_create_one
        @agent.uninstall!

        refute File.exist?(@hooks_path)
      end

      def test_refuses_to_touch_a_corrupted_hooks_file
        File.write(@hooks_path, "{broken json")

        assert_raises(Error) { @agent.install! }
        assert_equal "{broken json", File.read(@hooks_path)
      end

      def test_installed_reads_non_ascii_hooks_regardless_of_default_external_encoding
        @agent.install!
        hooks = JSON.parse(File.read(@hooks_path))
        hooks["заметка"] = { "Stop" => [{ "command" => "echo привет" }] }
        File.write(@hooks_path, JSON.generate(hooks))

        previous = Encoding.default_external
        Encoding.default_external = Encoding::US_ASCII

        assert_predicate @agent, :installed?
      ensure
        Encoding.default_external = previous
      end
    end
  end
end
