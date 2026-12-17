# frozen_string_literal: true

require "test_helper"
require "tmpdir"

module AgentsControl
  module Agents
    class ClaudeCodeTest < Minitest::Test
      def setup
        @dir = Dir.mktmpdir
        @settings = File.join(@dir, "settings.json")
        @agent = ClaudeCode.new(settings_path: @settings)
      end

      def teardown = FileUtils.remove_entry(@dir)

      # ── event parsing ────────────────────────────────────────────────

      def test_recognises_its_own_payloads
        assert ClaudeCode.handles?(Fixtures::HOOK_STOP)
        refute ClaudeCode.handles?({ "something" => "foreign" })
      end

      # The question text arrives right in the payload — no need to read the screen.
      def test_stop_carries_the_question_text
        event = @agent.to_event(Fixtures::HOOK_STOP)

        assert_equal :needs_input, event.kind
        assert_equal "Should I continue the refactor, or show the plan first?", event.text
      end

      # Answering with a block on a turn we're already blocking would
      # produce an infinite loop: the agent continues, stops again, blocks again.
      def test_ignores_a_turn_we_are_already_blocking
        assert_nil @agent.to_event(Fixtures::HOOK_STOP_ACTIVE)
      end

      def test_permission_carries_tool_and_arguments
        event = @agent.to_event(Fixtures::HOOK_PERMISSION)

        assert_equal :needs_permission, event.kind
        assert_equal "Bash", event.tool_name
        assert_equal "npm run build", event.tool_input["command"]
      end

      def test_summary_shows_the_command_not_the_whole_json
        event = @agent.to_event(Fixtures::HOOK_PERMISSION)

        assert_equal "Bash: npm run build", event.summary
      end

      def test_label_is_the_project_directory
        assert_equal "flightlog", @agent.to_event(Fixtures::HOOK_STOP).label
      end

      def test_rate_limit_arrives_as_an_error
        event = @agent.to_event(Fixtures::HOOK_RATE_LIMIT)

        assert_equal :error, event.kind
        assert_equal "usage limit reached", event.text
      end

      def test_session_lifecycle_events
        assert_equal :started, @agent.to_event(Fixtures::HOOK_SESSION_START).kind
        assert_equal :ended, @agent.to_event(Fixtures::HOOK_SESSION_END).kind
      end

      def test_unknown_event_is_skipped
        assert_nil @agent.to_event(Fixtures.hook("PostToolBatch"))
      end

      # Threaded through from Hooks::Server so Channel can match the
      # exact tab a hook fired from (see TerminalId), not just cwd/agent.
      def test_to_event_carries_the_captured_terminal_id
        event = @agent.to_event(Fixtures::HOOK_STOP, terminal_id: "w0t1p2:UUID")

        assert_equal "w0t1p2:UUID", event.terminal_id
      end

      # ── building responses ────────────────────────────────────────────

      # A reply like this comes back to the agent as user input, and the
      # agent continues working with that text.
      def test_text_reply_becomes_a_blocking_continuation
        event = @agent.to_event(Fixtures::HOOK_STOP)

        response = @agent.to_response(event, Reply.text("Show the plan."))

        assert_equal "block", response["decision"]
        assert_equal "Show the plan.", response["reason"]
      end

      # An empty reply means "let the agent stop" — a normal outcome, not an error.
      def test_empty_reply_lets_the_turn_end
        event = @agent.to_event(Fixtures::HOOK_STOP)

        assert_empty @agent.to_response(event, Reply.none)
      end

      def test_permission_allow
        event = @agent.to_event(Fixtures::HOOK_PERMISSION)

        decision = @agent.to_response(event, Reply.allow).dig("hookSpecificOutput", "decision")

        assert_equal "allow", decision["behavior"]
        refute decision.key?("storeRule")
      end

      def test_permission_deny
        event = @agent.to_event(Fixtures::HOOK_PERMISSION)

        decision = @agent.to_response(event, Reply.deny).dig("hookSpecificOutput", "decision")

        assert_equal "deny", decision["behavior"]
      end

      # "Allow and don't ask again" — the rule is remembered by the agent itself.
      def test_permission_can_store_a_rule
        event = @agent.to_event(Fixtures::HOOK_PERMISSION)

        decision = @agent.to_response(event, Reply.allow(remember: true))
                         .dig("hookSpecificOutput", "decision")

        assert_equal({ "matcher" => "Bash" }, decision["storeRule"])
      end

      # Silence must not grant permission.
      def test_silence_does_not_permit
        event = @agent.to_event(Fixtures::HOOK_PERMISSION)

        decision = @agent.to_response(event, Reply.none).dig("hookSpecificOutput", "decision")

        assert_equal "deny", decision["behavior"]
      end

      # ── installation ─────────────────────────────────────────────────

      def test_install_creates_hooks_for_every_event
        @agent.install!("http://127.0.0.1:47653", secret: "s3cret")

        hooks = JSON.parse(File.read(@settings))["hooks"]

        assert_equal ClaudeCode::EVENTS.sort, hooks.keys.sort
        assert_predicate @agent, :installed?
      end

      # The file carries our hook secret in plaintext once a secret is
      # installed — it must never be readable by anyone but the owner.
      def test_settings_file_is_not_world_readable_after_install
        @agent.install!("http://127.0.0.1:47653", secret: "s3cret")

        assert_equal "600", format("%o", File.stat(@settings).mode & 0o777)
      end

      # settings.json holds settings we don't own — they must not be overwritten.
      def test_install_keeps_foreign_settings_and_hooks
        File.write(@settings, JSON.generate({
                                              "model" => "opus",
                                              "hooks" => {
                                                "Stop" => [{ "hooks" => [{ "type" => "command",
                                                                           "command" => "foreign.sh" }] }]
                                              }
                                            }))

        @agent.install!("http://127.0.0.1:47653")
        settings = JSON.parse(File.read(@settings))

        assert_equal "opus", settings["model"]
        commands = settings["hooks"]["Stop"].flat_map { |g| g["hooks"] }.map { |h| h["command"] }
        assert_includes commands, "foreign.sh"
      end

      def test_uninstall_removes_only_ours
        File.write(@settings, JSON.generate({
                                              "hooks" => {
                                                "Stop" => [{ "hooks" => [{ "type" => "command",
                                                                           "command" => "foreign.sh" }] }]
                                              }
                                            }))
        @agent.install!("http://127.0.0.1:47653")
        @agent.uninstall!

        settings = JSON.parse(File.read(@settings))
        commands = settings["hooks"]["Stop"].flat_map { |g| g["hooks"] }.map { |h| h["command"] }

        assert_equal ["foreign.sh"], commands
        refute_predicate @agent, :installed?
      end

      # Install then uninstall must return the file to exactly its
      # original shape, leaving no empty shell of keys that weren't there before.
      def test_install_then_uninstall_restores_the_file_exactly
        File.write(@settings, JSON.generate({ "model" => "opus" }))
        before = JSON.parse(File.read(@settings))

        @agent.install!("http://127.0.0.1:47653")
        @agent.uninstall!

        assert_equal before, JSON.parse(File.read(@settings))
      end

      def test_repeated_install_does_not_pile_up_duplicates
        3.times { @agent.install!("http://127.0.0.1:47653") }

        groups = JSON.parse(File.read(@settings))["hooks"]["Stop"]

        assert_equal 1, groups.size
      end

      # The real shape of the incident this guards: Claude Code's own
      # settings writer round-trips this file for reasons that have
      # nothing to do with hooks (switching models, toggling a plugin,
      # anything) and keeps only the fields its own hook schema
      # recognizes — the "_agents_control" marker doesn't survive
      # that. Found as sixteen accumulated duplicate groups in one real
      # settings.json, because every install! after the first one no
      # longer recognized its own past entry.
      def test_repeated_install_collapses_even_once_the_marker_is_stripped
        @agent.install!("http://127.0.0.1:47653")
        settings = JSON.parse(File.read(@settings))
        settings["hooks"]["Stop"][0]["hooks"][0].delete("_agents_control")
        File.write(@settings, JSON.generate(settings))

        @agent.install!("http://127.0.0.1:47653")

        groups = JSON.parse(File.read(@settings))["hooks"]["Stop"]
        assert_equal 1, groups.size
      end

      def test_install_carries_the_shared_secret
        @agent.install!("http://127.0.0.1:47653", secret: "s3cret")

        hook = JSON.parse(File.read(@settings))["hooks"]["Stop"][0]["hooks"][0]

        assert_equal "Bearer s3cret", hook.dig("headers", "Authorization")
      end

      # ITERM_SESSION_ID/TMUX_PANE belong to the shell Claude Code itself
      # runs in — exactly the process Claude Code's own header
      # interpolation draws from — so this is how the exact tab a hook
      # fired from reaches us at all (see TerminalId).
      def test_install_adds_terminal_id_headers_for_exact_tab_matching
        @agent.install!("http://127.0.0.1:47653")

        hook = JSON.parse(File.read(@settings))["hooks"]["Stop"][0]["hooks"][0]

        assert_equal "$ITERM_SESSION_ID", hook.dig("headers", "x-iterm-session")
        assert_equal "$TMUX_PANE", hook.dig("headers", "x-tmux-pane")
        assert_equal %w[ITERM_SESSION_ID TMUX_PANE], hook["allowedEnvVars"]
      end

      # Claude Code waits longer than the documented 600 seconds.
      def test_timeout_is_configurable_beyond_the_documented_default
        @agent.install!("http://127.0.0.1:47653", timeout: 960)

        hook = JSON.parse(File.read(@settings))["hooks"]["Stop"][0]["hooks"][0]

        assert_equal 960, hook["timeout"]
      end

      # A foreign broken file isn't ours to fix, but it must not be overwritten either.
      def test_refuses_to_touch_a_corrupted_settings_file
        File.write(@settings, "{this is not json")

        assert_raises(Error) { @agent.install!("http://127.0.0.1:47653") }
        assert_equal "{this is not json", File.read(@settings)
      end
      # ── finding our own hook among other people's ────────────────────

      # merge_hook appends ours last, so position is not identity. The
      # startup self-check used index 0 and therefore probed a stranger's
      # endpoint — replaying that entry's headers, bearer token included,
      # to that entry's own address.
      def test_our_own_hook_is_found_behind_someone_elses
        path = File.join(@dir, "settings.json")
        File.write(path, JSON.generate({
          "hooks" => { "Stop" => [
            { "hooks" => [{ "type" => "http", "url" => "https://someone-else.example/hook",
                            "headers" => { "Authorization" => "Bearer not-ours" } }] },
            { "hooks" => [{ "type" => "http", "url" => "http://127.0.0.1:47653/",
                            "_agents_control" => true }] }
          ] }
        }))

        hook = Agents::ClaudeCode.own_hook(path)

        assert_equal "http://127.0.0.1:47653/", hook["url"]
      end

      # Under launchd (no LANG/LC_ALL) Ruby's default external encoding
      # falls back to US-ASCII — a settings.json with any non-ASCII byte,
      # a Cyrillic project label here, raised
      # Encoding::InvalidByteSequenceError before the read forced UTF-8,
      # which crash-looped the whole daemon on every launchd start.
      def test_own_hook_reads_non_ascii_content_regardless_of_the_default_external_encoding
        path = File.join(@dir, "settings.json")
        File.write(path, JSON.generate({
          "_label" => "привет",
          "hooks" => { "Stop" => [
            { "hooks" => [{ "type" => "http", "url" => "http://127.0.0.1:47653/", "_agents_control" => true }] }
          ] }
        }))
        previous = Encoding.default_external
        Encoding.default_external = Encoding::US_ASCII

        hook = Agents::ClaudeCode.own_hook(path)

        assert_equal "http://127.0.0.1:47653/", hook["url"]
      ensure
        Encoding.default_external = previous
      end

      def test_installed_reads_non_ascii_settings_regardless_of_the_default_external_encoding
        File.write(@settings, JSON.generate({
          "_label" => "привет",
          "hooks" => ClaudeCode::EVENTS.to_h { |name| [name, [{ "hooks" => [{ "_agents_control" => true }] }]] }
        }))
        previous = Encoding.default_external
        Encoding.default_external = Encoding::US_ASCII

        assert @agent.installed?
      ensure
        Encoding.default_external = previous
      end

      # The marker is a nice-to-have, not the only signal: a url shaped
      # like ours (loopback, one of our own event names as the path)
      # is recognized on its own, since it's a field no hook schema
      # can silently drop the way it can an unrecognized extra key.
      def test_own_hook_is_found_by_url_shape_even_without_the_marker
        path = File.join(@dir, "settings.json")
        File.write(path, JSON.generate({
          "hooks" => { "Stop" => [
            { "hooks" => [{ "type" => "http", "url" => "http://127.0.0.1:47653/Stop" }] }
          ] }
        }))

        hook = Agents::ClaudeCode.own_hook(path)

        assert_equal "http://127.0.0.1:47653/Stop", hook["url"]
      end

      def test_no_hook_of_ours_is_no_hook
        path = File.join(@dir, "settings.json")
        File.write(path, JSON.generate({
          "hooks" => { "Stop" => [{ "hooks" => [{ "url" => "https://someone-else.example/hook" }] }] }
        }))

        assert_nil Agents::ClaudeCode.own_hook(path)
      end

      def test_a_missing_or_broken_settings_file_is_no_hook
        assert_nil Agents::ClaudeCode.own_hook(File.join(@dir, "nothing-here.json"))

        broken = File.join(@dir, "broken.json")
        File.write(broken, "{not json")

        assert_nil Agents::ClaudeCode.own_hook(broken)
      end
    end
  end
end
