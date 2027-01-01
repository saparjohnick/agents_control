# frozen_string_literal: true

require "test_helper"
require "tmpdir"

module AgentsControl
  module Channels
    module Telegram
      class ChannelTest < Minitest::Test
        def setup
          @dir = Dir.mktmpdir
          @api = FakeApi.new
          @store = Store.new(path: File.join(@dir, "store.json"))
          @config = Config.new({ "telegram" => { "allowed_chat_ids" => [424_242] } })
          @channel = Channel.new(api: @api, store: @store, config: @config)
        end

        def teardown = FileUtils.remove_entry(@dir)

        # A long agent message usually ends with the point — the
        # question itself or the result of the work. Clipping the tail
        # means hiding exactly what the notification was sent for.
        def test_long_notification_keeps_the_tail_not_the_head
          text = "#{'intro ' * 200}THE MOST IMPORTANT QUESTION AT THE END"

          @channel.notify(event(text: text))

          assert_includes @api.last_text, "THE MOST IMPORTANT QUESTION AT THE END"
        end

        def test_long_question_keeps_the_tail_too
          text = "#{'context ' * 200}what should I do next?"

          Thread.new { @channel.ask(event(text: text), pending: Pending.new, timeout: 0.3) }
          wait_for_message

          assert_includes @api.last_text, "what should I do next?"
        end

        # ── formatting ──────────────────────────────────────────────────────
        #
        # This is the original complaint: an agent's last message almost
        # always carries code or a list of changes, and it's unreadable
        # without formatting.

        def test_agent_code_arrives_as_a_formatted_block
          text = "Done:\n\n```ruby\ndef f; end\n```"

          @channel.notify(event(text: text))

          assert_equal "MarkdownV2", @api.sent.last[:parse_mode]
          assert_includes @api.last_text, "```ruby\ndef f; end\n```"
        end

        def test_underscores_in_agent_text_are_escaped_not_swallowed
          @channel.notify(event(text: "field filePath_v2 not found"))

          assert_includes @api.last_text, "filePath\\_v2"
        end

        # An open hook holds the agent blocked until a reply arrives —
        # losing a notification to a formatting error is not acceptable
        # under any circumstance, so a plain-text fallback is mandatory.
        def test_falls_back_to_plain_text_when_markdown_is_rejected
          @api.fail_markdown_once = true

          @channel.notify(event(text: "whatever"))

          assert_equal 1, @api.sent.size
          assert_nil @api.sent.last[:parse_mode]
        end

        def test_short_text_is_not_clipped_at_all
          @channel.notify(event(text: "short"))

          assert_includes @api.last_text, "short"
          refute_includes @api.last_text, "…"
        end

        # A long agent response is delivered in full — as several
        # messages in a row, without losing a single character.
        def test_long_text_is_sent_as_several_messages_without_losing_content
          @channel.notify(event(text: "x" * 9000))

          assert_operator @api.sent.size, :>, 1
          assert_equal 9000, @api.texts.join.count("x")
        end

        # A continuation is marked so it doesn't look like a separate,
        # unrelated notification — while the first chunk stays clean, with no marker.
        def test_continuation_chunks_are_marked
          @channel.notify(event(text: "word " * 2000))

          assert_operator @api.sent.size, :>, 1
          refute_match(/^↪️/, @api.sent.first[:text])
          assert_match(/^↪️ 2\/\d+/, @api.sent[1][:text])
        end

        # Buttons logically belong to the whole message — attaching them
        # to every chunk would mean offering to press "allow" before the
        # question is even fully read.
        def test_buttons_attach_only_to_the_last_chunk
          markup = { inline_keyboard: [[{ text: "ok", callback_data: "x" }]] }

          @channel.send(:broadcast, "word " * 2000, markup: markup)

          assert_operator @api.sent.size, :>, 1
          assert_nil @api.sent.first[:markup]
          assert_equal markup, @api.sent.last[:markup]
        end

        def test_the_last_message_becomes_the_target_of_text_without_a_reply
          @channel.notify(event(text: "hello"))

          assert_equal event(text: "hello").session_id, @store.get("last:424242")["session_id"]
        end

        # A reply can target any of the chunks, not just the last one —
        # replying to the middle of a long response must not get lost.
        def test_every_chunk_is_a_valid_reply_target
          @channel.notify(event(text: "word " * 2000))

          assert_operator @api.sent.size, :>, 1
          (1..@api.sent.size).each do |message_id|
            refute_nil @store.get("reply:424242:#{message_id}")
          end
        end

        # Every message is tagged with the session — otherwise, in a chat
        # with several agents, it's unclear who's asking.
        def test_notification_carries_the_session_tag
          @channel.notify(event)

          assert_match(/claude · flightlog #\h{4}/, unescape_markdown(@api.last_text))
        end

        def test_continuation_chunks_repeat_tool_directory_and_hash
          @channel.notify(event(text: "word " * 2000))

          assert_match(/\A↪️ 2\/\d+ · claude · flightlog #\h{4}/, unescape_markdown(@api.sent[1][:text]))
        end

        def test_remember_session_matches_same_agent_tool_when_claude_and_agy_share_cwd
          claude_tab = Session.new(id: "C1", backend: :iterm2, tty: "/dev/ttys001",
                                   cwd: Fixtures::CWD, agent: :claude_code)
          agy_tab = Session.new(id: "A1", backend: :iterm2, tty: "/dev/ttys002",
                                cwd: Fixtures::CWD, agent: :antigravity)
          channel = channel_with_registry(FakeRegistry.new([claude_tab, agy_tab]))

          agy_event = Agents::Antigravity.new.to_event(Fixtures::AGY_HOOK_SESSION_START)
          channel.remember_session(agy_event)

          assert_equal "A1", @store.get("agent_session:#{agy_event.session_id}")
        end

        # Reproduces a real report: hrtechai had two live `agy` tabs open
        # in the same directory at once, so cwd+agent matched both and
        # the first message had to ask "which one?". A captured
        # terminal_id (iTerm2's ITERM_SESSION_ID, forwarded by the
        # Antigravity relay — see TerminalId) names the exact tab a hook
        # fired from, so this resolves immediately even though the
        # cwd/agent ambiguity is still there underneath.
        def test_remember_session_resolves_exactly_via_terminal_id_even_when_cwd_is_ambiguous
          tab_a = Session.new(id: "A1", backend: :iterm2, tty: "/dev/ttys031",
                             cwd: Fixtures::CWD, agent: :antigravity)
          tab_b = Session.new(id: "A2", backend: :iterm2, tty: "/dev/ttys040",
                             cwd: Fixtures::CWD, agent: :antigravity)
          channel = channel_with_registry(FakeRegistry.new([tab_a, tab_b]))
          event = Agents::Antigravity.new.to_event(Fixtures::AGY_HOOK_SESSION_START, terminal_id: "A2")

          channel.remember_session(event)

          assert_equal "A2", @store.get("agent_session:#{event.session_id}")
        end

        # A terminal_id that matches nothing live (a closed tab, or a
        # stray header) falls back to the cwd/agent heuristic instead of
        # giving up outright.
        def test_remember_session_falls_back_to_cwd_match_when_terminal_id_is_stale
          channel = channel_with_registry(FakeRegistry.new([agent_session("S1")]))
          event = Agents::ClaudeCode.new.to_event(Fixtures::HOOK_SESSION_START, terminal_id: "closed-tab")

          channel.remember_session(event)

          assert_equal "S1", @store.get("agent_session:#{event.session_id}")
        end

        # ── session routing ────────────────────────────────────────────────
        #
        # Claude's own session_id is unrelated to any terminal — remember_session
        # ties it to the registry session actually running it, so a reply to
        # the agent's own message can resolve to one exact tab instead of
        # falling back to an ambiguous cwd match (Router#session_for).

        def test_remember_session_maps_claude_session_id_to_the_resolved_tab
          channel = channel_with_registry(FakeRegistry.new([agent_session("S1")]))

          channel.remember_session(event)

          assert_equal "S1", @store.get("agent_session:#{event.session_id}")
        end

        def test_remember_session_does_nothing_when_the_tab_is_ambiguous
          channel = channel_with_registry(FakeRegistry.new([agent_session("S1"), agent_session("S2")]))

          channel.remember_session(event)

          assert_nil @store.get("agent_session:#{event.session_id}")
        end

        # Once resolved, a second tab landing on the same cwd must not
        # undo it — re-resolving every time is exactly the ambiguity this
        # mapping exists to avoid.
        def test_remember_session_keeps_its_first_resolution_once_the_cwd_turns_ambiguous
          channel_with_registry(FakeRegistry.new([agent_session("S1")])).remember_session(event)

          channel_with_registry(FakeRegistry.new([agent_session("S1"), agent_session("S2")]))
            .remember_session(event)

          assert_equal "S1", @store.get("agent_session:#{event.session_id}")
        end

        # Once a session is mapped, every reply target built for it uses
        # the resolved tab, not Claude's own session id — this is what
        # makes Router's exact-match path actually match.
        def test_notification_uses_the_resolved_session_once_mapped
          channel = channel_with_registry(FakeRegistry.new([agent_session("S1")]))
          channel.remember_session(event)

          channel.notify(event)

          assert_equal "S1", @store.get("last:424242")["session_id"]
        end

        # Reproduces a real report: two agents share one cwd, so neither
        # ever resolves (test_remember_session_does_nothing_when_the_tab_is_ambiguous).
        # One of them notifying must not knock a focused, exact "last"
        # off course and onto cwd-guessing ambiguity the human never asked for.
        def test_an_unresolved_notification_does_not_clobber_an_already_resolved_last_target
          @store.put({ "session_id" => "S1", "cwd" => Fixtures::CWD, "label" => "S1", "resolved" => true },
                     key: "last:424242")

          @channel.notify(event)

          assert_equal "S1", @store.get("last:424242")["session_id"]
        end

        # Router's /focus and the /tabs button write a "last" target with
        # no "resolved" key at all — it came straight from an exact
        # Session object, not from this ambiguity bookkeeping, so it's
        # just as trustworthy and just as worth protecting.
        def test_an_unresolved_notification_does_not_clobber_a_last_target_set_by_focus
          @store.put({ "session_id" => "S1", "cwd" => Fixtures::CWD, "label" => "S1" }, key: "last:424242")

          @channel.notify(event)

          assert_equal "S1", @store.get("last:424242")["session_id"]
        end

        # With nothing better already in place, the ambiguous guess is
        # still better than no target at all — Router's own cwd fallback
        # is what turns it into a "has several tabs" message.
        def test_an_unresolved_notification_still_sets_last_with_nothing_better_to_protect
          @channel.notify(event)

          refute_nil @store.get("last:424242")
          assert_equal false, @store.get("last:424242")["resolved"]
        end

        # Launching Claude in a tab alone — before it has said anything —
        # still makes that tab the target for whatever comes next with no
        # reply attached. SessionStart never sends a Telegram message
        # (Dispatcher silences it), so this can't rely on notify at all.
        def test_session_start_becomes_the_last_target_with_no_message_sent
          channel = channel_with_registry(FakeRegistry.new([agent_session("S1")]))

          channel.remember_session(started_event)

          assert_empty @api.sent
          assert_equal "S1", @store.get("last:424242")["session_id"]
        end

        def test_session_start_is_a_no_op_when_the_tab_is_ambiguous
          channel = channel_with_registry(FakeRegistry.new([agent_session("S1"), agent_session("S2")]))

          channel.remember_session(started_event)

          assert_nil @store.get("last:424242")
        end

        # The actual shape of a real incident: a second, unrelated
        # session (re)started while the chat was mid-conversation with
        # a different one, and a reply-less message that followed went
        # to the wrong agent with no error at all. Starting carries no
        # signal that the person wants to talk to it right now — only
        # an empty slot is fair game.
        def test_session_start_does_not_steal_last_from_an_active_conversation
          @store.put({ "session_id" => "S1", "cwd" => Fixtures::CWD, "label" => "S1" }, key: "last:424242")
          channel = channel_with_registry(FakeRegistry.new([agent_session("S2")]))

          channel.remember_session(started_event)

          assert_equal "S1", @store.get("last:424242")["session_id"]
        end

        def test_remember_session_caches_hook_transcript_path_for_the_terminal_session
          channel = channel_with_registry(FakeRegistry.new([agent_session("S1", agent: :antigravity)]))
          event = Agents::Antigravity.new.to_event(Fixtures::AGY_HOOK_SESSION_START)

          channel.remember_session(event)

          assert_equal Fixtures::AGY_TRANSCRIPT, @store.get("transcript:S1")
        end

        def test_remember_session_rebinds_on_session_start_if_cached_tab_switched_tools
          started = started_event
          @store.put("S1", key: "agent_session:#{started.session_id}")
          channel = channel_with_registry(
            FakeRegistry.new([agent_session("S1", agent: :antigravity), agent_session("S2", agent: :claude_code)])
          )

          channel.remember_session(started)

          assert_equal "S2", @store.get("agent_session:#{started.session_id}")
        end

        def test_notification_preserves_hook_session_id_separately_from_resolved_tab
          channel = channel_with_registry(FakeRegistry.new([agent_session("S1")]))
          channel.remember_session(event)

          channel.notify(event)

          target = @store.get("reply:424242:#{@api.sent.size}")
          assert_equal "S1", target["session_id"]
          assert_equal event.session_id, target["hook_session_id"]
        end

        # ── AskUserQuestion ──────────────────────────────────────────────
        #
        # Not a request for tool access, so "Allow"/"Deny" don't apply —
        # and unlike a regular permission request, this never blocks the
        # hook (see dispatcher_test.rb), so it always goes through
        # notify, never ask.

        def test_ask_user_question_question_and_options_reach_the_message
          @channel.notify(ask_user_question_event)

          text = unescape_markdown(@api.last_text)

          assert_includes text, "Short or detailed?"
          assert_includes text, "Detailed — Question and options"
        end

        def test_ask_user_question_mentions_replying_works
          @channel.notify(ask_user_question_event)

          assert_includes @api.last_text, "reply to this message"
        end

        def test_ask_user_question_still_offers_the_context_button
          @channel.notify(ask_user_question_event)

          rows = @api.sent.last[:markup][:inline_keyboard]
          context = rows.flatten.find { |b| b[:text].include?("context") }

          refute_nil context
          assert_match(/claude · flightlog #\h{4}/, @store.get(context[:callback_data])["label"])
        end

        # A real option button, unlike Allow/Deny, has to know which
        # terminal pane to type into — only offered when the event's cwd
        # matches exactly one live agent session.
        def test_ask_user_question_offers_real_buttons_for_an_unambiguous_session
          channel = channel_with_registry(FakeRegistry.new([agent_session("S1")]))

          channel.notify(ask_user_question_event)

          rows = @api.sent.last[:markup][:inline_keyboard]
          labels = rows.flatten.map { |b| b[:text] }

          assert_includes labels, "1. Short"
          assert_includes labels, "2. Detailed"
        end

        def test_ask_user_question_button_types_the_choice_into_the_resolved_session
          channel = channel_with_registry(FakeRegistry.new([agent_session("S1")]))

          channel.notify(ask_user_question_event)

          rows = @api.sent.last[:markup][:inline_keyboard]
          key = rows.flatten.find { |b| b[:text] == "2. Detailed" }[:callback_data]

          assert_equal({ "action" => "ask_question_choice", "session_id" => "S1", "choice" => 2 },
                       @store.get(key))
        end

        # With no session, or more than one tab sharing the same cwd,
        # there's no way to know which pane to type into — replying
        # still works either way, so this isn't a dead end.
        def test_ask_user_question_has_no_option_buttons_without_a_unique_session
          channel = channel_with_registry(FakeRegistry.new([]))

          channel.notify(ask_user_question_event)

          rows = @api.sent.last[:markup][:inline_keyboard]

          refute(rows.flatten.any? { |b| b[:text].start_with?("1.") })
        end

        def test_ask_user_question_has_no_option_buttons_with_an_ambiguous_session
          channel = channel_with_registry(FakeRegistry.new([agent_session("S1"), agent_session("S2")]))

          channel.notify(ask_user_question_event)

          rows = @api.sent.last[:markup][:inline_keyboard]

          refute(rows.flatten.any? { |b| b[:text].start_with?("1.") })
        end

        # An option that reads as "type your own answer" rather than a
        # concrete choice has nothing meaningful for a button to type
        # into the terminal — replying covers it instead.
        def test_open_ended_options_are_not_turned_into_buttons
          channel = channel_with_registry(FakeRegistry.new([agent_session("S1")]))
          event = permission_event(
            tool_name: "AskUserQuestion",
            tool_input: {
              "questions" => [
                { "header" => "Approach", "question" => "Which one?",
                  "options" => [
                    { "label" => "Rewrite it", "description" => "Start over" },
                    { "label" => "Something else", "description" => "Explain what you'd like instead" }
                  ] }
              ]
            }
          )

          channel.notify(event)

          labels = @api.sent.last[:markup][:inline_keyboard].flatten.map { |b| b[:text] }

          assert_includes labels, "1. Rewrite it"
          refute_includes labels, "2. Something else"
        end

        def test_antigravity_ask_question_offers_string_option_buttons_and_skips_open_ended
          agy = Session.new(id: "A1", backend: :iterm2, tty: "/dev/ttys019",
                            title: "work", cwd: "/tmp/proj", agent: :antigravity)
          channel = channel_with_registry(FakeRegistry.new([agy]))
          event = Event.new(
            kind: :needs_permission,
            agent: :antigravity,
            session_id: "conv-1",
            cwd: "/tmp/proj",
            tool_name: "ask_question",
            tool_input: {
              "questions" => [
                { "question" => "Which approach?",
                  "options" => %w[Fast Safe Thorough Other] }
              ]
            }
          )

          channel.notify(event)

          labels = @api.sent.last[:markup][:inline_keyboard].flatten.map { |b| b[:text] }

          assert_includes labels, "1. Fast"
          assert_includes labels, "2. Safe"
          assert_includes labels, "3. Thorough"
          refute_includes labels, "4. Other"
        end

        def test_multi_select_question_gets_no_option_buttons
          agy = Session.new(id: "A1", backend: :iterm2, tty: "/dev/ttys019",
                            title: "work", cwd: "/tmp/proj", agent: :antigravity)
          channel = channel_with_registry(FakeRegistry.new([agy]))
          event = Event.new(
            kind: :needs_permission,
            agent: :antigravity,
            session_id: "conv-1",
            cwd: "/tmp/proj",
            tool_name: "ask_question",
            tool_input: {
              "questions" => [
                { "question" => "Select features?", "is_multi_select" => true,
                  "options" => %w[Auth Billing] }
              ]
            }
          )

          channel.notify(event)

          rows = @api.sent.last[:markup][:inline_keyboard]
          refute(rows.flatten.any? { |b| b[:text].start_with?("1.") })
        end

        # More than one question at once — we don't know whether the
        # terminal expects them answered one at a time or needs a final
        # submit, so no option buttons are offered rather than guessing.
        def test_multiple_questions_get_no_option_buttons
          channel = channel_with_registry(FakeRegistry.new([agent_session("S1")]))
          event = permission_event(
            tool_name: "AskUserQuestion",
            tool_input: {
              "questions" => [
                { "header" => "A", "question" => "First?", "options" => [{ "label" => "Yes", "description" => "" }] },
                { "header" => "B", "question" => "Second?", "options" => [{ "label" => "No", "description" => "" }] }
              ]
            }
          )

          channel.notify(event)

          rows = @api.sent.last[:markup][:inline_keyboard]

          refute(rows.flatten.any? { |b| b[:text].start_with?("1.") })
        end

        # A regular permission request (not AskUserQuestion) must not
        # lose its "Allow"/"Deny" buttons because of this branch.
        def test_a_regular_permission_request_keeps_its_buttons
          event = permission_event(tool_name: "Bash", tool_input: { "command" => "npm run build" })
          Thread.new { @channel.ask(event, pending: Pending.new, timeout: 0.3) }
          wait_for_message

          rows = @api.sent.last[:markup][:inline_keyboard]

          assert(rows.flatten.any? { |b| b[:text].include?("Allow") })
        end

        # ── the network drops ───────────────────────────────────────────

        def test_a_message_the_network_dropped_goes_out_once_it_is_back
          api = OfflineApi.new(@api, failures: 2)
          deferred = []
          channel = Channel.new(api: api, store: @store, config: @config,
                                later: ->(&work) { deferred << work }, sleeper: ->(_) {})

          channel.notify(event(text: "build finished"))

          assert_empty @api.sent, "the hook must not wait for the network"
          deferred.each(&:call)
          assert_includes @api.last_text, "build finished"
          assert @store.get("reply:424242:1"), "the late message still has to be replyable"
        end

        def test_resending_gives_up_rather_than_trying_forever
          api = OfflineApi.new(@api, failures: Float::INFINITY)
          channel = Channel.new(api: api, store: @store, config: @config,
                                later: ->(&work) { work.call }, sleeper: ->(_) {})

          channel.notify(event(text: "build finished"))

          assert_equal Channel::RESEND_AFTER.size + 1, api.attempts
          assert_empty @api.sent
        end

        # Every send fails as a dropped network until `failures` run out.
        class OfflineApi < SimpleDelegator
          attr_reader :attempts

          def initialize(api, failures:)
            super(api)
            @failures = failures
            @attempts = 0
          end

          def send_message(**args)
            @attempts += 1
            raise Api::Unavailable, "Net::OpenTimeout" if @attempts <= @failures

            super
          end
        end

        # ── Telegram rate-limits us ─────────────────────────────────────

        # A 429 is as transient as a dropped network — it must be
        # resent, not treated like a rejection nothing will fix.
        def test_a_rate_limited_message_goes_out_once_the_limit_clears
          api = RateLimitedApi.new(@api, failures: 2)
          deferred = []
          channel = Channel.new(api: api, store: @store, config: @config,
                                later: ->(&work) { deferred << work }, sleeper: ->(_) {})

          channel.notify(event(text: "build finished"))

          assert_empty @api.sent, "the hook must not wait for Telegram's rate limit"
          deferred.each(&:call)
          assert_includes @api.last_text, "build finished"
        end

        # Every send gets a 429 until `failures` run out.
        class RateLimitedApi < SimpleDelegator
          def initialize(api, failures:)
            super(api)
            @failures = failures
            @attempts = 0
          end

          def send_message(**args)
            @attempts += 1
            raise Api::TooManyRequests.new("sendMessage: too many requests", 1) if @attempts <= @failures

            super
          end
        end

        private

        def event(text: "question")
          Agents::ClaudeCode.new.to_event(
            Fixtures::HOOK_STOP.merge("last_assistant_message" => text)
          )
        end

        def started_event
          Agents::ClaudeCode.new.to_event(Fixtures::HOOK_SESSION_START)
        end

        def permission_event(tool_name:, tool_input:)
          Agents::ClaudeCode.new.to_event(
            Fixtures::HOOK_PERMISSION.merge("tool_name" => tool_name, "tool_input" => tool_input)
          )
        end

        def ask_user_question_event
          permission_event(
            tool_name: "AskUserQuestion",
            tool_input: {
              "questions" => [
                { "header" => "Format", "question" => "Short or detailed?",
                  "options" => [
                    { "label" => "Short", "description" => "Just the question" },
                    { "label" => "Detailed", "description" => "Question and options" }
                  ] }
              ]
            }
          )
        end

        def unescape_markdown(text)
          text.to_s.gsub(/\\([_*\[\]()~`>#+\-=|{}.!\\])/, '\1')
        end

        def wait_for_message(seconds: 2)
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
          sleep(0.01) until @api.sent.any? || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        end

        def channel_with_registry(registry)
          Channel.new(api: @api, store: @store, config: @config, registry: registry)
        end

        def agent_session(id, agent: :claude_code)
          Session.new(id: id, backend: :iterm2, tty: "/dev/ttys0#{id[-1]}",
                     cwd: Fixtures::CWD, agent: agent)
        end

        class FakeRegistry
          def initialize(sessions) = @sessions = sessions

          def refresh = self

          def agents = @sessions

          def find(id) = @sessions.find { |session| session.id == id }
        end
      end
    end
  end
end
