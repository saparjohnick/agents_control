# frozen_string_literal: true

require "json"
require "fileutils"
require "rbconfig"
require "shellwords"

module AgentsControl
  module Agents
    # Antigravity CLI (`agy`).
    #
    # Uses Antigravity's documented ~/.gemini/config/hooks.json command hooks
    # via the hidden `agents_control internal-hook-relay` subcommand so secrets
    # never appear in hooks.json or argv.
    class Antigravity < Base
      HOOK_NAME = "agents_control"
      RELAY_SUBCOMMAND = "internal-hook-relay"
      EVENTS = %w[SessionStart PreToolUse Stop].freeze
      CLEANUP_EVENTS = (EVENTS + %w[PostToolUse]).freeze
      GROUPED_EVENTS = %w[PreToolUse PostToolUse].freeze

      def self.hooks_path
        base = ENV["ANTIGRAVITY_CONFIG_DIR"] || File.expand_path("~/.gemini/config")
        File.join(base, "hooks.json")
      end

      # Pin the active Ruby interpreter so Antigravity's `sh -c` does not
      # fall back to a stale system Ruby (e.g. macOS 2.6) without our gems.
      def self.default_command
        script = File.expand_path("../../../exe/agents_control", __dir__)
        "#{Shellwords.escape(RbConfig.ruby)} #{Shellwords.escape(script)} #{RELAY_SUBCOMMAND}"
      end

      class << self
        def key = :antigravity

        def binaries = %w[agy]

        def handles?(payload)
          payload.is_a?(Hash) && payload.key?("hookEventName")
        end

        # Match by the command shape rather than a custom marker key:
        # Antigravity's protojson / config writers can strip unknown keys.
        def ours_hook?(hook)
          hook.is_a?(Hash) && hook["command"].to_s.match?(/\bagents_control\b.*\b#{RELAY_SUBCOMMAND}\b/)
        end
      end

      def initialize(hooks_path: self.class.hooks_path, command: self.class.default_command)
        @hooks_path = hooks_path
        @command = command
      end

      def capabilities = %i[push blocking_reply]

      def to_event(payload, terminal_id: nil)
        return nil if subagent_event?(payload)

        case payload["hookEventName"]
        when "SessionStart" then build(payload, :started, terminal_id: terminal_id)
        when "PreToolUse" then pre_tool_event(payload, terminal_id)
        when "Stop" then stop_event(payload, terminal_id)
        end
      end

      def to_response(event, reply)
        case event.raw["hookEventName"]
        when "PreToolUse" then pre_tool_response(reply)
        when "Stop" then stop_response(reply)
        else {}
        end
      end

      def install!(_url = nil, secret: nil, timeout: 660)
        hooks = strip_ours(read_hooks)
        handler = { "type" => "command", "command" => @command, "timeout" => timeout }
        hooks[HOOK_NAME] = build_hook_spec(handler)
        write_hooks(hooks)
      end

      def uninstall!
        return true unless File.exist?(@hooks_path)

        hooks = strip_ours(read_hooks)
        write_hooks(hooks)
      end

      def installed?
        hooks = read_hooks
        enabled_entries = hooks.values.select { |entry| entry.is_a?(Hash) && entry["enabled"] != false }

        EVENTS.all? do |event|
          enabled_entries.any? { |entry| event_has_ours?(entry[event], event) }
        end
      rescue Error
        false
      end

      private

      def build(payload, kind, text: nil, **extra)
        Event.new(
          kind: kind,
          agent: key,
          session_id: payload["conversationId"],
          cwd: Array(payload["workspacePaths"]).find { |p| !p.to_s.empty? } || payload["cwd"],
          transcript_path: payload["transcriptPath"],
          text: text,
          raw: payload,
          **extra
        )
      end

      # PreToolUse fires for every tool call, unlike Claude Code's PermissionRequest.
      # Only ask_question is subscribed/forwarded here so normal tools run without
      # spawning a relay subprocess on every safe read/edit; Ask-tier terminal
      # permission cards are caught by ScreenWatcher.
      def pre_tool_event(payload, terminal_id)
        return nil unless payload.dig("toolCall", "name") == "ask_question"

        build(payload, :needs_permission, terminal_id: terminal_id,
              tool_name: "ask_question",
              tool_input: payload.dig("toolCall", "args") || {})
      end

      def stop_event(payload, terminal_id)
        return nil if payload["continuationActive"]
        return nil if payload["terminationReason"] == "USER_CANCELED"

        error = payload["error"].to_s.strip
        if !error.empty? || payload["terminationReason"] == "ERROR"
          return build(payload, :error, text: error.empty? ? "Stopped with error" : error, terminal_id: terminal_id)
        end

        return nil if payload["fullyIdle"] == false

        build(payload, :needs_input, text: last_assistant_text(payload["transcriptPath"]), terminal_id: terminal_id)
      end

      def subagent_event?(payload)
        root = payload["rootConversationId"].to_s
        !root.empty? && root != payload["conversationId"].to_s
      end

      def last_assistant_text(path)
        return "" if path.to_s.empty?

        transcript = Transcript.new(path)
        return "" unless transcript.exists?

        transcript.last_assistant_text.to_s
      end

      def pre_tool_response(reply)
        if reply.permits?
          { "decision" => "auto_approve" }
        else
          reason = reply.none? ? "No reply in Telegram" : "Denied via Telegram"
          { "decision" => "deny", "reason" => reason }
        end
      end

      def stop_response(reply)
        return { "decision" => "allow" } unless reply.text? && !reply.text.to_s.empty?

        { "decision" => "continue", "reason" => reply.text }
      end

      def build_hook_spec(handler)
        {
          "SessionStart" => [handler.dup],
          "PreToolUse" => [{ "matcher" => "ask_question", "hooks" => [handler.dup] }],
          "Stop" => [handler.dup]
        }
      end

      def strip_ours(hooks)
        hooks.each_with_object({}) do |(name, entry), cleaned|
          next cleaned[name] = entry unless entry.is_a?(Hash)

          updated, removed = strip_entry(entry)
          cleaned[name] = updated unless removed && updated.except("enabled").empty?
        end
      end

      def strip_entry(entry)
        entry_removed = false
        cleaned = entry.each_with_object({}) do |(event, list), kept|
          unless CLEANUP_EVENTS.include?(event) && list.is_a?(Array)
            kept[event] = list
            next
          end

          remaining, removed = GROUPED_EVENTS.include?(event) ? strip_grouped(list) : strip_flat(list)
          entry_removed ||= removed
          kept[event] = remaining unless removed && remaining.empty?
        end
        [cleaned, entry_removed]
      end

      def strip_grouped(groups)
        any_removed = false
        cleaned = groups.filter_map do |group|
          next group unless group.is_a?(Hash)

          hooks = Array(group["hooks"])
          remaining = hooks.reject { |hook| self.class.ours_hook?(hook) }
          removed = remaining.size < hooks.size
          any_removed ||= removed
          if removed && remaining.empty?
            nil
          else
            removed ? group.merge("hooks" => remaining) : group
          end
        end
        [cleaned, any_removed]
      end

      def strip_flat(handlers)
        remaining = handlers.reject { |hook| self.class.ours_hook?(hook) }
        [remaining, remaining.size < handlers.size]
      end

      def event_has_ours?(list, event)
        return false unless list.is_a?(Array)

        if GROUPED_EVENTS.include?(event)
          list.any? { |group| group.is_a?(Hash) && Array(group["hooks"]).any? { |h| self.class.ours_hook?(h) } }
        else
          list.any? { |hook| self.class.ours_hook?(hook) }
        end
      end

      def read_hooks
        return {} unless File.exist?(@hooks_path)

        parsed = JSON.parse(File.read(@hooks_path, encoding: "UTF-8"))
        parsed.is_a?(Hash) ? parsed : {}
      rescue JSON::ParserError
        raise Error, "could not parse #{@hooks_path}: file is corrupted"
      end

      def write_hooks(hooks)
        FileUtils.mkdir_p(File.dirname(@hooks_path))
        temporary = "#{@hooks_path}.agents_control.#{Process.pid}.tmp"

        File.open(temporary, "w", 0o600) { |file| file.write(JSON.pretty_generate(hooks)) }
        File.rename(temporary, @hooks_path)
        true
      ensure
        FileUtils.rm_f(temporary) if temporary && File.exist?(temporary)
      end
    end
  end
end
