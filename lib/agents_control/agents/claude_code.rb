# frozen_string_literal: true

require "json"
require "fileutils"

module AgentsControl
  module Agents
    # Claude Code.
    #
    # `{"decision":"block","reason":"..."}` returned to a Stop hook comes
    # back to the agent as user input, and the agent continues working
    # with that text — this is what the whole idea of answering from
    # Telegram rests on.
    class ClaudeCode < Base
      # Claude Code's config directory honors CLAUDE_CONFIG_DIR — just
      # like the agent itself. This matters both for anyone keeping
      # settings outside the home directory, and for tests: without this
      # override a test run would edit the user's real file.
      def self.settings_path
        base = ENV["CLAUDE_CONFIG_DIR"] || File.expand_path("~/.claude")

        File.join(base, "settings.json")
      end

      # The events we care about. Others arrive too but are ignored:
      # subscribing to everything is extra overhead on every agent call.
      EVENTS = %w[SessionStart SessionEnd PermissionRequest Stop Notification StopFailure].freeze

      class << self
        def key = :claude_code

        def binaries = %w[claude]

        # Our own Stop entry, found by url shape rather than by
        # position. merge_hook appends ours last, so index 0 is someone
        # else's the moment the user has a Stop hook of their own —
        # which is common, and which made the startup self-check probe a
        # stranger's endpoint with a stranger's credentials.
        def own_hook(path = settings_path)
          return unless File.exist?(path)

          groups = JSON.parse(File.read(path, encoding: "UTF-8")).dig("hooks", "Stop")
          Array(groups).flat_map { |group| Array(group["hooks"]) }
                       .find { |hook| ours_hook?(hook) }
        rescue JSON::ParserError
          nil
        end

        # The "_agents_control" marker alone isn't enough: Claude Code's
        # own settings writer round-trips this file for reasons that
        # have nothing to do with hooks at all (switching models,
        # toggling a plugin, anything), and keeps only the fields its
        # own hook schema recognizes — a hook object's custom extra key
        # doesn't survive that trip. Once it was gone, the next
        # install! no longer recognized its own past entries as ours,
        # so instead of replacing them it appended a fresh duplicate
        # group on top — sixteen generations of it, found sitting in
        # one real settings.json. The url's shape — loopback, one of
        # our own event names as the path — is checked too, since it's
        # a field no hook schema can drop.
        def ours_hook?(hook)
          hook["_agents_control"] ||
            hook["url"].to_s.match?(%r{\Ahttp://127\.0\.0\.1:\d+/(?:#{EVENTS.join('|')})\z})
        end

        def handles?(payload)
          payload.is_a?(Hash) && payload.key?("hook_event_name")
        end
      end

      def initialize(settings_path: self.class.settings_path)
        @settings_path = settings_path
      end

      def capabilities = %i[push blocking_reply]

      def to_event(payload, terminal_id: nil)
        case payload["hook_event_name"]
        when "SessionStart" then build(payload, :started, terminal_id: terminal_id)
        when "SessionEnd" then build(payload, :ended, terminal_id: terminal_id)
        when "PermissionRequest" then permission_event(payload, terminal_id)
        when "Stop" then stop_event(payload, terminal_id)
        when "Notification" then notification_event(payload, terminal_id)
        when "StopFailure" then build(payload, :error, text: payload["error"], terminal_id: terminal_id)
        end
      end

      # Reply → the hook response body. The shape depends on the event:
      # granting permission and continuing a dialog are structured
      # differently in the API.
      def to_response(event, reply)
        case event.raw["hook_event_name"]
        when "PermissionRequest" then permission_response(event, reply)
        when "Stop" then stop_response(reply)
        else {}
        end
      end

      # ── installation ──────────────────────────────────────────────────

      # Merge, not overwrite: settings.json holds other settings we don't
      # own, and they must not be clobbered. The timeout is set
      # explicitly: Claude Code waits longer than the documented 600
      # seconds, and how long to wait is our call.
      def install!(url, secret: nil, timeout: 660)
        settings = read_settings
        settings["hooks"] ||= {}

        EVENTS.each do |name|
          settings["hooks"][name] = merge_hook(settings["hooks"][name],
                                               hook_entry(url, name, secret, timeout))
        end

        write_settings(settings)
      end

      def uninstall!
        settings = read_settings
        hooks = settings["hooks"] || {}

        EVENTS.each do |name|
          next unless hooks[name]

          hooks[name] = hooks[name].filter_map { |group| without_ours(group) }
          hooks.delete(name) if hooks[name].empty?
        end

        # If the key wasn't there before us, it shouldn't be there after
        # us either: cleaning up after ourselves means not leaving an
        # empty shell behind.
        settings.delete("hooks") if hooks.empty?

        write_settings(settings)
      end

      def installed?
        hooks = read_settings["hooks"] || {}

        EVENTS.all? { |name| Array(hooks[name]).any? { |group| ours?(group) } }
      end

      private

      def build(payload, kind, text: nil, **extra)
        Event.new(
          kind: kind,
          agent: key,
          session_id: payload["session_id"],
          cwd: payload["cwd"],
          transcript_path: payload["transcript_path"],
          text: text,
          raw: payload,
          **extra
        )
      end

      def permission_event(payload, terminal_id)
        build(payload, :needs_permission, terminal_id: terminal_id,
              tool_name: payload["tool_name"],
              tool_input: payload["tool_input"])
      end

      # Stop fires at the end of every turn, not only when the agent is
      # actually asking something. The payload alone can't tell them
      # apart — whether to bother the human is a decision the Dispatcher
      # makes based on settings.
      #
      # stop_hook_active means we're already holding this turn blocked.
      # Answering with another block would produce an infinite loop.
      def stop_event(payload, terminal_id)
        return nil if payload["stop_hook_active"]

        build(payload, :needs_input, text: payload["last_assistant_message"], terminal_id: terminal_id)
      end

      def notification_event(payload, terminal_id)
        kind = payload["notificationType"] == "agent_completed" ? :finished : :progress

        build(payload, kind, text: payload["message"], terminal_id: terminal_id)
      end

      def permission_response(event, reply)
        behavior = reply.permits? ? "allow" : "deny"
        decision = { "behavior" => behavior }

        # "Allow and don't ask again" — the rule is remembered by the
        # agent itself, we don't need to store it afterward.
        decision["storeRule"] = { "matcher" => event.tool_name } if reply.allow? && reply.remember

        {
          "hookSpecificOutput" => {
            "hookEventName" => "PermissionRequest",
            "decision" => decision
          }
        }
      end

      # An empty reply means "let the agent stop". A block with text
      # feeds that text back to the agent as input.
      def stop_response(reply)
        return {} unless reply.text? && !reply.text.to_s.empty?

        { "decision" => "block", "reason" => reply.text }
      end

      # ── settings.json handling ─────────────────────────────────────────

      # The secret is written as a literal value, not via $VAR:
      # environment substitution pulls variables from the agent's own
      # process, which the user launches by hand — our environment isn't
      # there.
      #
      # The settings file is already readable only by its owner, and the
      # secret protects against another process on the local port, not
      # against another user on the same account.
      #
      # The terminal-id headers rely on that very substitution instead
      # — deliberately: ITERM_SESSION_ID/TMUX_PANE belong to the shell
      # Claude Code itself was launched in, which is exactly the
      # process whose environment this interpolation draws from (see
      # TerminalId). An unset one expands to an empty string, which
      # TerminalId.from_headers treats as absent.
      def hook_entry(url, name, secret, timeout)
        hook = {
          "type" => "http",
          "url" => "#{url}/#{name}",
          "timeout" => timeout,
          "statusMessage" => "agents_control: waiting for a reply in Telegram",
          # This marker is how our own entries are found on uninstall,
          # without touching anyone else's.
          "_agents_control" => true,
          "headers" => terminal_headers,
          "allowedEnvVars" => TerminalId::HEADERS.keys
        }
        hook["headers"]["Authorization"] = "Bearer #{secret}" if secret

        { "hooks" => [hook] }
      end

      def terminal_headers
        TerminalId::HEADERS.each_with_object({}) { |(var, header), out| out[header] = "$#{var}" }
      end

      def merge_hook(existing, entry)
        groups = Array(existing).reject { |group| ours?(group) }

        groups + [entry]
      end

      def ours?(group)
        Array(group["hooks"]).any? { |hook| self.class.ours_hook?(hook) }
      end

      def without_ours(group)
        remaining = Array(group["hooks"]).reject { |hook| self.class.ours_hook?(hook) }

        remaining.empty? ? nil : group.merge("hooks" => remaining)
      end

      def read_settings
        return {} unless File.exist?(@settings_path)

        parsed = JSON.parse(File.read(@settings_path, encoding: "UTF-8"))
        parsed.is_a?(Hash) ? parsed : {}
      rescue JSON::ParserError
        # A broken file that isn't ours to fix, but we definitely have
        # no right to overwrite its contents either.
        raise Error, "could not parse #{@settings_path}: file is corrupted"
      end

      # Via a temporary file: an interrupted write must not leave the
      # user with no Claude Code settings at all. This file carries our
      # hook secret in plaintext once install! runs, and it must never
      # sit world-readable — not even for the moment between a plain
      # File.write and a chmod landing after it, so the permission goes
      # to the open call itself instead. The pid in the name keeps an
      # install! and an uninstall! racing from colliding on one temp path.
      def write_settings(settings)
        FileUtils.mkdir_p(File.dirname(@settings_path))
        temporary = "#{@settings_path}.agents_control.#{Process.pid}.tmp"

        File.open(temporary, "w", 0o600) { |file| file.write(JSON.pretty_generate(settings)) }
        File.rename(temporary, @settings_path)
        true
      ensure
        FileUtils.rm_f(temporary) if temporary && File.exist?(temporary)
      end
    end
  end
end
