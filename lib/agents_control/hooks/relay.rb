# frozen_string_literal: true

require "json"
require "net/http"

module AgentsControl
  module Hooks
    # Stdio-to-HTTP relay for agents that only support command hooks.
    #
    # Antigravity spawns a local command and exchanges JSON over stdin/stdout,
    # while our daemon listens on loopback HTTP. This class bridges the two
    # without putting the hook secret into hooks.json or argv, and always
    # exits 0 with valid JSON so a stopped daemon or timeout never blocks
    # the agent.
    class Relay
      def initialize(stdin: $stdin, stdout: $stdout, config: nil, secrets: nil, http: nil, env: ENV)
        @stdin = stdin
        @stdout = stdout
        @config = config
        @secrets = secrets
        @http = http || DefaultHttp.new
        @env = env
      end

      def run
        raw = @stdin.read.to_s
        payload = parse(raw)
        event_name = payload["hookEventName"].to_s

        return emit(fallback_for(nil)) if event_name.empty?

        response = forward(event_name, raw)
        emit(usable?(response) ? response : fallback_for(event_name))
      rescue StandardError
        emit(fallback_for(event_name))
      end

      private

      def parse(raw)
        return {} if raw.strip.empty?

        parsed = JSON.parse(raw)
        parsed.is_a?(Hash) ? parsed : {}
      rescue JSON::ParserError
        {}
      end

      # This relay is a real subprocess of the tab Antigravity is running
      # in — unlike Claude Code's HTTP hook, which fires from the
      # `claude` process itself — so the tab's own ITERM_SESSION_ID or
      # TMUX_PANE is sitting right here in @env, free for the taking.
      def forward(event_name, raw)
        port = config.get("hooks.port", Daemon::DEFAULT_PORT).to_i
        secret = secrets.get(:hook_secret)
        timeout = config.get("answers.reply_timeout", 600).to_i + 60

        @http.post(host: Server::HOST, port: port, path: "/#{event_name}",
                   body: raw, secret: secret, timeout: timeout, headers: TerminalId.headers_for(@env))
      end

      def usable?(response) = response.is_a?(Hash) && !response.empty?

      # Antigravity treats an empty {} response on PreToolUse as a denial,
      # so fail-open / no-decision must emit an explicit "allow" (defer to
      # Antigravity's own permission engine) rather than {}.
      def fallback_for(event_name)
        case event_name
        when "PreToolUse", "Stop" then { "decision" => "allow" }
        else {}
        end
      end

      def emit(payload)
        @stdout.puts(JSON.generate(payload))
        0
      rescue StandardError
        0
      end

      def config = @config ||= Config.load

      def secrets = @secrets ||= Secrets.new

      # Loopback-only HTTP client for the local daemon.
      class DefaultHttp
        def post(host:, port:, path:, body:, secret:, timeout:, headers: {})
          request = Net::HTTP::Post.new(path)
          request["Content-Type"] = "application/json"
          request["Authorization"] = "Bearer #{secret}" if secret && !secret.empty?
          headers.each { |name, value| request[name] = value }
          request.body = body

          response = Net::HTTP.start(host, port, open_timeout: 5, read_timeout: timeout) do |http|
            http.request(request)
          end
          return nil unless response.code.to_i == 200

          parsed = JSON.parse(response.body.to_s)
          parsed.is_a?(Hash) ? parsed : nil
        rescue StandardError
          nil
        end
      end
    end
  end
end
