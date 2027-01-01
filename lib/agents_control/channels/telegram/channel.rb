# frozen_string_literal: true

module AgentsControl
  module Channels
    module Telegram
      # Telegram as a notification and reply channel.
      #
      # Deliberately split from Router: Router parses incoming traffic,
      # Channel produces outgoing traffic. Both share the same Store,
      # because a button physically can't carry more than 64 bytes, and
      # the whole content of an action lives on our side anyway.
      class Channel < Channels::Base
        # Roughly a quarter of an hour in all: long enough to ride out
        # a switch between networks or a VPN reconnecting, short enough
        # that a message doesn't turn up hours after it stopped mattering.
        RESEND_AFTER = [5, 15, 30, 60, 120, 300, 300].freeze

        def initialize(api:, store:, config:, registry: nil,
                       later: ->(&work) { Thread.new(&work) }, sleeper: ->(seconds) { sleep(seconds) })
          @api = api
          @store = store
          @config = config
          @registry = registry
          @later = later
          @sleeper = sleeper
        end

        def ready? = !chats.empty?

        # Notify, expecting nothing back.
        def notify(event)
          return notify_ask_user_question(event) if event.ask_user_question?

          broadcast(headline(event), event: event)
        end

        # Ask and wait. Blocks the calling thread — and through it, the
        # agent itself, which is holding the hook's HTTP request open.
        #
        # Never called with an AskUserQuestion event: Dispatcher routes
        # those through notify instead, since their answer never flows
        # through a hook response in the first place.
        def ask(event, pending:, timeout:)
          pending.ask(event, timeout: timeout) do |question_id|
            broadcast(question_text(event), markup: buttons_for(event, question_id),
                                            event: event, question_id: question_id)
          end
        end

        # Ties Claude's hook session_id (unrelated to any terminal) to
        # the registry session actually running it, resolved once while
        # unambiguous and trusted afterward — Router's exact-match
        # lookup depends on this. Called for every event, including
        # SessionStart, which Dispatcher otherwise keeps silent.
        def remember_session(event)
          return unless event.session_id && event.cwd

          key = session_map_key(event.session_id)
          terminal_id = mapped_terminal_id(event, key)

          unless terminal_id
            session = resolve_session(event)
            if session
              terminal_id = session.id
              @store.put(terminal_id, ttl: REPLY_TARGET_TTL, key: key)
              remember_as_last(event, session) if event.kind == :started
            end
          end

          cache_transcript(terminal_id, event)
        end

        private

        def registry = @registry ||= Registry.new

        def chats = Array(@config.get("telegram.allowed_chat_ids", []))

        # Headroom for the continuation marker ("↪️ 2/3 · claude · dir #abcd\n\n"),
        # appended to a chunk after Chunker has already measured its length.
        MARKER_HEADROOM = 120

        # Buttons and the "message → session" link are attached to every
        # chunk: a reply can target any of them, not just the last one.
        def broadcast(text, markup: nil, event: nil, question_id: nil)
          chunks = Chunker.split(text, limit: Chunker::MAX_MESSAGE - MARKER_HEADROOM)
          chunks = [""] if chunks.empty?

          chats.each do |chat_id|
            stuck = send_chunks(chat_id, chunks, 0, markup, event, question_id)
            resend_later(chat_id, chunks, stuck, markup, event, question_id) if stuck
          end
        end

        # Returns the index of the first chunk the network kept from
        # going out, or nil once there's nothing left to send.
        def send_chunks(chat_id, chunks, from, markup, event, question_id)
          (from...chunks.size).each do |i|
            body = "#{continuation_marker(i, chunks.size, event)}#{chunks[i]}"
            sent = begin
              send_formatted(chat_id, body, i == chunks.size - 1 ? markup : nil)
            rescue Api::Unavailable, Api::TooManyRequests
              # Both transient, same as Bot's own getUpdates loop and
              # Router's attachment delivery treat them — a rate limit
              # outlasted here is exactly what resend_later's backoff is
              # for, not a reason to give up on the message.
              return i
            end
            remember(chat_id, sent, event, question_id) if event
          end

          nil
        rescue Api::Error
          # One unreachable chat must not affect the rest, and
          # definitely must not take down the thread holding the agent.
          nil
        end

        # Off the calling thread: that thread is holding the agent's
        # hook open, and the agent must not sit waiting for the Wi-Fi
        # to come back. Dropping the message instead is how an agent
        # that finished during a network switch went unheard of.
        def resend_later(chat_id, chunks, from, markup, event, question_id)
          @later.call do
            RESEND_AFTER.each do |delay|
              @sleeper.call(delay)
              from = send_chunks(chat_id, chunks, from, markup, event, question_id)
              break unless from
            end
          rescue StandardError
            nil
          end
        end

        def continuation_marker(index, total, event = nil)
          return "" if index.zero?

          prefix = "↪️ #{index + 1}/#{total}"
          event ? "#{prefix} · #{event_header(event)}\n\n" : "#{prefix}\n\n"
        end

        # MarkdownV2 is strict: one incorrectly escaped period and
        # Telegram rejects the whole send, so there's a fallback to plain
        # text. Losing a message to a formatting error isn't an option:
        # on the other end is a thread holding the hook's HTTP request open.
        def send_formatted(chat_id, text, markup)
          @api.send_message(chat_id: chat_id, text: Markdown.convert(text),
                            reply_markup: markup, parse_mode: "MarkdownV2")
        rescue Api::Error => e
          raise unless e.message.include?("can't parse entities")

          @api.send_message(chat_id: chat_id, text: text, reply_markup: markup)
        end

        # The link between a chat message and the session it's about.
        #
        # Needed so an agent's message can just be replied to, without
        # figuring out tab numbers. It outlives the question itself:
        # replying to an old message still makes sense even after the
        # agent has stopped waiting.
        #
        # TTL is 30 days, not a day: the whole point is answering not
        # right away but whenever convenient, and an old message has to stay addressable.
        REPLY_TARGET_TTL = 30 * 86_400

        def remember(chat_id, sent, event, question_id)
          id = sent.is_a?(Hash) ? sent["message_id"] : nil
          return unless id

          resolved_id = mapped_session_id(event)
          target = { "session_id" => resolved_id || event.session_id,
                     "hook_session_id" => event.session_id,
                     "question_id" => question_id, "cwd" => event.cwd, "label" => event.label,
                     "agent" => event.agent.to_s, "from_agent" => true, "resolved" => !resolved_id.nil? }
          @store.put(target, ttl: REPLY_TARGET_TTL, key: "reply:#{chat_id}:#{id}")
          # Where a message sent without a reply goes — see the Router.
          @store.put(target, ttl: REPLY_TARGET_TTL, key: "last:#{chat_id}") unless downgrades_a_resolved_last?(chat_id, target)
        end

        # An unresolved event mustn't bump a "last" that already points
        # at a real tab — an unrelated agent's own notification would
        # otherwise knock the live conversation off course.
        def downgrades_a_resolved_last?(chat_id, target)
          return false if target["resolved"]

          current = @store.get("last:#{chat_id}")
          current && current["resolved"] != false
        end

        # Makes a freshly started session the target for Router's
        # reply-less messages, with no notification needed to set it —
        # but only an empty slot: starting carries no signal that the
        # person wants to talk to it right now, unlike a notification or
        # a reply, which at least follow something that happened. Without
        # this check, a session starting anywhere — another tab, another
        # project, even a background restart — silently stole the "last"
        # slot for every chat out from under a conversation already in
        # progress, and the next reply-less message went to it instead.
        def remember_as_last(event, session)
          target = { "session_id" => session.id, "question_id" => nil, "cwd" => event.cwd,
                     "label" => event.label, "agent" => event.agent.to_s, "from_agent" => true }

          chats.each do |chat_id|
            @store.put_if_absent(target, ttl: REPLY_TARGET_TTL, key: "last:#{chat_id}")
          end
        end

        def mapped_session_id(event) = @store.get(session_map_key(event.session_id))

        # On SessionStart (--resume in another tab, or a reused pane), verify any
        # cached terminal id still holds a live session of the same tool.
        def mapped_terminal_id(event, key)
          terminal_id = @store.get(key)
          return nil unless terminal_id
          return terminal_id unless event.kind == :started

          live = registry.refresh.agents.find { |s| s.id == terminal_id && s.agent == event.agent }
          return terminal_id if live

          @store.delete(key)
          nil
        end

        def session_map_key(session_id) = "agent_session:#{session_id}"

        def cache_transcript(terminal_id, event)
          return unless terminal_id && !event.transcript_path.to_s.empty?

          @store.put(event.transcript_path, ttl: REPLY_TARGET_TTL, key: "transcript:#{terminal_id}")
        end

        # A short session tag in the header. Needed so that in a chat
        # with several agents it's clear which one a message belongs to
        # — especially when they work in the same directory and the
        # label is identical.
        def tag(event) = "##{event.session_id.to_s.delete('-')[0, 4].downcase}"

        def event_header(event) = "#{event.tool_label} · #{event.label} #{tag(event)}"

        def headline(event)
          case event.kind
          when :error then "🔴 #{event_header(event)}\n#{event.text}"
          when :finished then "✅ #{event_header(event)} — done"
          else "🔔 #{event_header(event)}\n#{event.summary}"
          end
        end

        # The reply hint lives right in the message: nobody's going to
        # look it up in the help text.
        def question_text(event)
          head = case event.kind
                 when :needs_permission
                   "🔐 #{event_header(event)} needs permission\n\n`#{event.summary}`"
                 else
                   "❓ #{event_header(event)} is waiting for a reply\n\n#{event.text.to_s}"
                 end

          "#{head}\n\n↩️ reply to this message to write to the agent"
        end

        def buttons_for(event, question_id)
          rows = action_rows(event, question_id)
          rows << [context_button(event, question_id)]

          { inline_keyboard: rows }
        end

        def action_rows(event, question_id)
          event.kind == :needs_permission ? permission_rows(question_id) : input_rows(question_id)
        end

        def permission_rows(question_id)
          [
            [answer_button("✅ Allow", question_id, kind: :allow),
             answer_button("❌ Deny", question_id, kind: :deny)],
            [answer_button("✅ Allow and don't ask again", question_id,
                           kind: :allow, remember: true)]
          ]
        end

        def input_rows(question_id)
          [
            [answer_button("▶️ Continue", question_id, kind: :text, text: "Continue."),
             answer_button("⏹ Stop", question_id, kind: :text, text: "Stop and wait for me.")],
            [{ text: "✍️ Answer in my own words",
               callback_data: @store.put({ "action" => "compose", "question_id" => question_id },
                                         ttl: ttl) }]
          ]
        end

        # Show the tail of the conversation — for when a single line
        # doesn't make it clear what's going on. Context shouldn't be
        # dumped by default: it's a tool for when in doubt, not a
        # mandatory part of every notification.
        def context_button(event, _question_id)
          {
            text: "📄 context",
            callback_data: @store.put({ "action" => "transcript",
                                        "path" => event.transcript_path,
                                        "label" => event_header(event) }, ttl: ttl)
          }
        end

        def answer_button(text, question_id, kind:, remember: false, text_value: nil, **extra)
          payload = {
            "action" => "answer",
            "question_id" => question_id,
            "reply" => { "kind" => kind.to_s, "remember" => remember,
                         "text" => extra[:text] || text_value }
          }

          { text: text, callback_data: @store.put(payload, ttl: ttl) }
        end

        def ttl = @config.get("answers.reply_timeout", 600) + 300

        # ── AskUserQuestion ────────────────────────────────────────────

        # This never blocks the hook and never carries a question_id:
        # the answer doesn't come back as a hook decision, it gets typed
        # straight into the terminal — by a button tap (ask_question_choice,
        # handled in Router) or by replying with free text (already
        # routed there by Router#type_into_session, since there's no
        # pending question tied to this message for it to be mistaken for).
        def notify_ask_user_question(event)
          text = "❓ #{event_header(event)}\n\n```\n#{event.summary}\n```\n\n" \
                 "↩️ reply to this message to answer in your own words"

          rows = option_rows(event)
          rows << [context_button(event, nil)]

          broadcast(text, markup: { inline_keyboard: rows }, event: event)
        end

        # Only offered when there's exactly one question and exactly one
        # matching terminal session for its cwd. With more than one
        # question we don't know whether the terminal expects them
        # answered one at a time or needs a final submit; with an
        # ambiguous cwd we don't know which pane to type into. Both
        # cases fall back to no option buttons — replying still works either way.
        def option_rows(event)
          questions = Array(event.tool_input.is_a?(Hash) ? event.tool_input["questions"] : nil)
          return [] unless questions.size == 1

          question = questions.first
          return [] if question.is_a?(Hash) && (question["is_multi_select"] || question["multiSelect"])

          session = resolve_session(event)
          return [] unless session

          option_buttons(session, question)
        end

        # A captured terminal_id (see TerminalId) names the exact tab a
        # hook fired from, independent of cwd or which agent runs there
        # — so it's checked first and, if it's live, settles this with
        # no guessing at all. The cwd/agent heuristic stays as a
        # fallback for what it can't cover: a terminalless session (no
        # tab to have a terminal_id in the first place), or an older
        # cached target from before this was captured.
        def resolve_session(event)
          if event.terminal_id
            exact = registry.refresh.find(event.terminal_id)
            return exact if exact
          end

          matches = registry.refresh.agents.select do |s|
            s.cwd == event.cwd && !s.terminalless? && s.agent == event.agent
          end
          matches.size == 1 ? matches.first : nil
        end

        # Options that read as an open-ended "type your own answer"
        # invitation rather than a concrete choice get skipped here —
        # tapping a button for one would be meaningless, since there's
        # nothing to type into the terminal on the user's behalf.
        # Replying with free text already covers this case regardless.
        OPEN_ENDED_OPTION = /\b(other|something else|none of (?:these|the above)|custom|
                              explain|describe|my own|not (?:listed|here))\b/xi

        def option_buttons(session, question)
          Array(question["options"]).each_with_index.filter_map do |option, index|
            next if open_ended?(option)

            [{ text: "#{index + 1}. #{option_label(option)}"[0, 60],
               callback_data: @store.put({ "action" => "ask_question_choice",
                                           "session_id" => session.id, "choice" => index + 1 },
                                         ttl: ttl) }]
          end
        end

        def option_label(option) = option.is_a?(Hash) ? option["label"].to_s : option.to_s

        def open_ended?(option)
          text = option.is_a?(Hash) ? "#{option['label']} #{option['description']}" : option.to_s
          text.match?(OPEN_ENDED_OPTION)
        end
      end
    end
  end
end
