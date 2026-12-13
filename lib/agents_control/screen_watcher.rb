# frozen_string_literal: true

require "digest"

module AgentsControl
  # Notices Claude Code's local menus on a session's screen.
  #
  # Dialogs the CLI shows itself in response to a local human command —
  # switching models via /model, folder trust on first launch — never
  # produce a hook event at all. The only way to see this state is to
  # read the screen itself.
  #
  # Goes through the full Registry — sees bare iTerm2 tabs too, not just
  # tmux panes, same as RateLimitWatcher.
  #
  # The heuristic is narrow: consecutive lines "❯ 1. …" and "  2. …" —
  # this is how Claude Code draws any choice (folder trust, model switch,
  # a tool permission if it ever made it to the screen), and almost
  # nothing else draws like this.
  class ScreenWatcher
    # "1." next to the cursor marks the first option — the start of a menu.
    CURSOR_OPTION = /^\s*❯\s*1\.\s+(.+?)\s*$/

    # Later options come without the cursor, just numbered.
    OPTION = /^\s*(\d+)\.\s+(.+?)\s*$/

    # Antigravity CLI Ask-tier cards use an ASCII `>` cursor on `1.` and
    # an explicit navigation/cancel footer underneath.
    AGY_CURSOR_OPTION = /^\s*>\s*1\.\s+(.+?)\s*$/
    AGY_CARD_FOOTER = %r{↑/↓|enter to (?:select|confirm)|arrow keys}i
    AGY_TRUST_FOOTER = %r{↑/↓ Navigate.*enter Confirm}i
    AGY_UNNUMBERED_CURSOR = /^\s*>\s+(?!\d+\.)(.+?)\s*$/
    HORIZONTAL_RULE = /^\s*[─━\-]{4,}\s*$/

    # A 30-line screen comfortably covers any CLI dialog worth catching —
    # Claude Code doesn't draw menus that long.
    LINES = 30

    def initialize(registry:, config:, store:, api:, logger: nil)
      @registry = registry
      @config = config
      @store = store
      @api = api
      @logger = logger
      @running = false
    end

    def start
      return self unless enabled?

      @running = true
      @thread = Thread.new do
        tick while @running
      ensure
        nil
      end

      self
    end

    def stop
      @running = false
      @thread&.kill
    end

    # One pass over all agent sessions. Public method — tests call it
    # directly, without spinning up a real background thread.
    def tick
      candidates.each { |session| check(session) }
    rescue StandardError => e
      log("failure: #{e.class}: #{e.message}")
    ensure
      sleep(safe_interval) if @running
    end

    private

    def safe_interval
      value = interval.to_f
      value.positive? ? value : 20
    rescue StandardError
      20
    end

    def enabled? = @config.get("terminal.watch_menus", true)

    def interval = @config.get("terminal.menu_poll_interval", 20)

    def candidates
      @registry.refresh.agents.reject(&:terminalless?)
    rescue StandardError
      []
    end

    def check(session)
      text = @registry.backend_for(session).capture(session.id, lines: LINES)
      key = menu_key(session)

      if session.agent == :antigravity && (card = parse_antigravity_card(text))
        return handle_card(session, key, card)
      end

      options = parse_menu(text)
      return @store.delete(key) if options.empty?

      digest = Digest::SHA1.hexdigest(options.join("\n"))
      return if @store.get(key) == digest # the same dialog — already notified

      @store.put(digest, ttl: 3600, key: key)
      notify(session, options)
    end

    def handle_card(session, key, card)
      digest = Digest::SHA1.hexdigest((card[:header] + card[:options]).join("\n"))
      return if @store.get(key) == digest

      @store.put(digest, ttl: 3600, key: key)
      notify_card(session, card)
    end

    def parse_antigravity_card(text)
      lines = text.to_s.each_line.map(&:chomp)
      parse_agy_numbered_card(lines) || parse_agy_trust_card(lines)
    end

    def parse_agy_numbered_card(lines)
      start = lines.rindex { |line| line.match?(AGY_CURSOR_OPTION) }
      return nil unless start

      options = [lines[start][AGY_CURSOR_OPTION, 1]]
      end_index = start

      lines[(start + 1)..].to_a.each_with_index do |line, offset|
        break if line.match?(AGY_CARD_FOOTER)

        m = line.match(OPTION)
        next unless m
        break unless m[1].to_i == options.size + 1

        options << m[2]
        end_index = start + 1 + offset
      end

      return nil if options.size < 2
      return nil unless card_footer_below?(lines, end_index)

      { header: extract_card_header(lines, start), options: options, kind: :numbered }
    end

    def card_footer_below?(lines, end_index)
      lines[(end_index + 1)..].to_a.each do |line|
        return false if line.match?(HORIZONTAL_RULE)
        return true if line.match?(AGY_CARD_FOOTER)
      end
      false
    end

    def parse_agy_trust_card(lines)
      footer_idx = lines.rindex { |line| line.match?(AGY_TRUST_FOOTER) }
      return nil unless footer_idx

      trailing = []
      cursor_idx = nil
      (footer_idx - 1).downto(0) do |idx|
        line = lines[idx]
        next if line.strip.empty?

        if line.match?(AGY_UNNUMBERED_CURSOR)
          cursor_idx = idx
          break
        elsif line.match?(/^\s{2,}(\S.+?)\s*$/)
          trailing << line.strip
        else
          break
        end
      end

      return nil unless cursor_idx

      options = [lines[cursor_idx][AGY_UNNUMBERED_CURSOR, 1]] + trailing.reverse
      return nil if options.size < 2

      { header: extract_card_header(lines, cursor_idx), options: options, kind: :unnumbered }
    end

    def extract_card_header(lines, before_index)
      collected = []
      (before_index - 1).downto(0) do |idx|
        line = lines[idx]
        break if line.match?(HORIZONTAL_RULE)
        next if line.strip.empty?

        collected << line.strip
        break if collected.size >= 6
      end

      collected.reverse
    end

    def menu_key(session) = "menu:#{session.id}"

    # Looks for the last textual occurrence of "❯ 1. …" — the one
    # closest to the screen's current state, not a random numbered list
    # left over somewhere higher in the scrollback.
    #
    # Options don't have to be adjacent lines: a richer menu (a skill's
    # own wizard, say) draws a couple of lines of description under
    # each one, or a divider before a trailing meta-option ("Chat about
    # this"). Anything that isn't itself the next numbered option is
    # just skipped over rather than ending the scan — the option only
    # actually ends once a numbered line shows up out of sequence
    # (a stray list elsewhere on screen), which is what keeps this from
    # picking up something unrelated further down.
    def parse_menu(text)
      lines = text.to_s.each_line.map(&:chomp)
      start = lines.rindex { |line| line.match?(CURSOR_OPTION) }
      return [] unless start

      options = [lines[start][CURSOR_OPTION, 1]]

      lines[(start + 1)..].to_a.each do |line|
        m = line.match(OPTION)
        next unless m
        break unless m[1].to_i == options.size + 1

        options << m[2]
      end

      options.size >= 2 ? options : []
    end

    def notify(session, options)
      text = "🖥 #{session_header(session)} is waiting for a choice in the terminal:\n\n" +
             options.each_with_index.map { |option, i| "#{i + 1}. #{option}" }.join("\n")

      deliver_notification(session, text, buttons(session, options))
    end

    def notify_card(session, card)
      lines = card[:header] + (card[:header].empty? ? [] : [""]) +
              card[:options].each_with_index.map { |option, i| "#{i + 1}. #{option}" }
      text = "🖥 #{session_header(session)} is waiting for a choice in the terminal:\n\n#{lines.join("\n")}"

      deliver_notification(session, text, card_buttons(session, card))
    end

    def session_header(session) = "#{session.tool_label} · #{session.label} #{session.short_tag}"

    def deliver_notification(session, text, reply_markup)
      chats.each do |chat_id|
        sent = @api.send_message(chat_id: chat_id, text: text, reply_markup: reply_markup)
        remember_reply(chat_id, sent, session)
      rescue StandardError
        # One unreachable chat must not affect the rest.
        next
      end
    end

    def card_buttons(session, card)
      rows = card[:options].each_with_index.map do |option, i|
        payload = if card[:kind] == :numbered && i < 9
                    { "action" => "card_choice", "session_id" => session.id,
                      "key" => (i + 1).to_s, "newline" => false, "label" => option }
                  elsif i.zero?
                    { "action" => "card_choice", "session_id" => session.id,
                      "key" => "", "newline" => true, "label" => option }
                  else
                    { "action" => "card_choice", "session_id" => session.id,
                      "downs" => i, "newline" => true, "label" => option }
                  end

        [{ text: "#{i + 1}. #{option}"[0, 60], callback_data: @store.put(payload, ttl: 3600) }]
      end

      { inline_keyboard: rows }
    end

    def remember_reply(chat_id, sent, session)
      id = sent.is_a?(Hash) ? sent["message_id"] : nil
      return unless id

      @store.put({ "session_id" => session.id, "cwd" => session.cwd, "label" => session.label,
                   "agent" => session.agent.to_s, "from_agent" => session.agent? },
                 ttl: 30 * 86_400, key: "reply:#{chat_id}:#{id}")
    end

    def buttons(session, options)
      rows = options.each_with_index.map do |option, i|
        [{
          text: "#{i + 1}. #{option}"[0, 60],
          callback_data: @store.put({ "action" => "menu_choice", "session_id" => session.id,
                                      "choice" => i + 1 }, ttl: 3600)
        }]
      end

      { inline_keyboard: rows }
    end

    def chats = Array(@config.get("telegram.allowed_chat_ids", []))

    # log() catches any write failure itself: an exception raised inside
    # a rescue isn't caught by that same rescue, and would kill the
    # thread for good.
    def log(message)
      @logger&.puts("[screen-watcher] #{message}")
    rescue StandardError
      nil
    end
  end
end
