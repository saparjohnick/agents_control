# frozen_string_literal: true

require "test_helper"

module AgentsControl
  class HookWatcherTest < Minitest::Test
    class FakeAgent
      attr_reader :key, :installs

      def initialize(key, installed:, install_raises: nil)
        @key = key
        @installed = installed
        @installs = 0
        @install_raises = install_raises
      end

      def installed? = @installed

      def install!(_url, secret:, timeout:)
        raise @install_raises if @install_raises

        @installs += 1
        @installed = true
      end
    end

    def test_reinstalls_an_agent_whose_hook_has_gone_missing
      agent = FakeAgent.new(:antigravity, installed: false)

      build(agents: [agent]).tick

      assert_equal 1, agent.installs
    end

    def test_leaves_an_already_installed_agent_alone
      agent = FakeAgent.new(:claude_code, installed: true)

      build(agents: [agent]).tick

      assert_equal 0, agent.installs
    end

    def test_one_agents_failed_reinstall_does_not_stop_the_others
      broken = FakeAgent.new(:antigravity, installed: false, install_raises: StandardError.new("boom"))
      fine = FakeAgent.new(:claude_code, installed: false)

      build(agents: [broken, fine]).tick

      assert_equal 0, broken.installs
      assert_equal 1, fine.installs
    end

    def test_disabled_by_config_never_reinstalls
      agent = FakeAgent.new(:antigravity, installed: false)
      config = Config.new({ "daemon" => { "hook_watch" => false } })

      build(agents: [agent], config: config).tick

      assert_equal 0, agent.installs
    end

    private

    def build(agents:, config: Config.new({}))
      HookWatcher.new(agents: agents, url: "http://127.0.0.1:47653", secret: "s", timeout: 660, config: config)
    end
  end
end
