# frozen_string_literal: true

require "test_helper"
require "stringio"
require "tmpdir"

module AgentsControl
  module Hooks
    class RelayTest < Minitest::Test
      class FakeRelayHttp
        attr_reader :requests

        def initialize(response: nil, error: nil)
          @response = response
          @error = error
          @requests = []
        end

        def post(host:, port:, path:, body:, secret:, timeout:, headers: {})
          @requests << { host: host, port: port, path: path, body: body, secret: secret,
                        timeout: timeout, headers: headers }
          raise @error if @error

          @response
        end
      end

      def setup
        @dir = Dir.mktmpdir
        @config = Config.new({ "hooks" => { "port" => 49_001 }, "answers" => { "reply_timeout" => 300 } },
                             path: File.join(@dir, "config.yml"))
        provider = Secrets::Providers::File.new(path: File.join(@dir, "creds.json"))
        provider.set("hook_secret", "s3cret")
        @secrets = Secrets.new(providers: [provider])
      end

      def teardown = FileUtils.remove_entry(@dir)

      def test_forwards_payload_with_bearer_secret_and_emits_daemon_response
        http = FakeRelayHttp.new(response: { "decision" => "auto_approve" })
        out = run_relay(Fixtures::AGY_HOOK_PRE_TOOL_USE, http: http)

        assert_equal({ "decision" => "auto_approve" }, JSON.parse(out))
        req = http.requests.first
        assert_equal "127.0.0.1", req[:host]
        assert_equal 49_001, req[:port]
        assert_equal "/PreToolUse", req[:path]
        assert_equal "s3cret", req[:secret]
        assert_equal 360, req[:timeout]
      end

      # Antigravity denies PreToolUse when {} is returned — empty daemon
      # responses (present mode) must translate to explicit "allow".
      # The relay is a real subprocess of the tab Antigravity runs in, so
      # the tab's own ITERM_SESSION_ID is just sitting in its ENV —
      # forwarded here so Hooks::Server can match the exact tab instead
      # of guessing by cwd/agent (see TerminalId).
      def test_forwards_the_tabs_terminal_id_as_a_header
        http = FakeRelayHttp.new(response: { "decision" => "auto_approve" })
        out = run_relay(Fixtures::AGY_HOOK_PRE_TOOL_USE, http: http, env: { "ITERM_SESSION_ID" => "w0t1p2:UUID" })

        assert_equal({ "decision" => "auto_approve" }, JSON.parse(out))
        assert_equal({ "x-iterm-session" => "w0t1p2:UUID" }, http.requests.first[:headers])
      end

      def test_forwards_no_terminal_header_outside_any_terminal
        http = FakeRelayHttp.new(response: { "decision" => "auto_approve" })
        run_relay(Fixtures::AGY_HOOK_PRE_TOOL_USE, http: http, env: {})

        assert_empty http.requests.first[:headers]
      end

      def test_empty_daemon_response_falls_back_to_allow_for_pre_tool_use_and_stop
        pre_out = run_relay(Fixtures::AGY_HOOK_PRE_TOOL_USE, http: FakeRelayHttp.new(response: {}))
        stop_out = run_relay(Fixtures::AGY_HOOK_STOP, http: FakeRelayHttp.new(response: {}))
        start_out = run_relay(Fixtures::AGY_HOOK_SESSION_START, http: FakeRelayHttp.new(response: {}))

        assert_equal({ "decision" => "allow" }, JSON.parse(pre_out))
        assert_equal({ "decision" => "allow" }, JSON.parse(stop_out))
        assert_equal({}, JSON.parse(start_out))
      end

      def test_network_failure_fails_open_with_valid_json_and_zero_exit
        http = FakeRelayHttp.new(error: Errno::ECONNREFUSED.new("refused"))
        stdout = StringIO.new
        stdin = StringIO.new(JSON.generate(Fixtures::AGY_HOOK_PRE_TOOL_USE))

        status = Relay.new(stdin: stdin, stdout: stdout, config: @config, secrets: @secrets, http: http).run

        assert_equal 0, status
        assert_equal({ "decision" => "allow" }, JSON.parse(stdout.string))
      end

      def test_invalid_stdin_json_emits_empty_object_and_exits_zero
        stdout = StringIO.new
        status = Relay.new(stdin: StringIO.new("{bad json"), stdout: stdout,
                           config: @config, secrets: @secrets, http: FakeRelayHttp.new).run

        assert_equal 0, status
        assert_equal({}, JSON.parse(stdout.string))
      end

      private

      def run_relay(payload, http:, env: {})
        stdout = StringIO.new
        stdin = StringIO.new(JSON.generate(payload))
        status = Relay.new(stdin: stdin, stdout: stdout, config: @config, secrets: @secrets,
                           http: http, env: env).run

        assert_equal 0, status
        stdout.string
      end
    end
  end
end
