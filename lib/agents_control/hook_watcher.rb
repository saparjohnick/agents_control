# frozen_string_literal: true

module AgentsControl
  # Notices when an agent's own hook entry has gone missing from its
  # config file and reinstalls it.
  #
  # install_agents (Daemon#start) only runs at boot or reload — but the
  # daemon can sit running for days in between (AutoReloader only fires
  # on a `git pull`). In that window, anything else that rewrites the
  # same config file wholesale instead of merging — confirmed in
  # practice with a third-party tool overwriting Antigravity's
  # hooks.json — silently erases our entry, and nothing arrives again
  # until someone notices and restarts by hand. Checked on an interval
  # instead, the same way `verify_hooks` checks once at boot.
  class HookWatcher
    def initialize(agents:, url:, secret:, timeout:, config:, interval: 300, logger: nil)
      @agents = agents
      @url = url
      @secret = secret
      @timeout = timeout
      @config = config
      @interval = interval
      @logger = logger
      @running = false
    end

    def start
      return self unless enabled?

      @running = true
      @thread = Thread.new { tick while @running }
      self
    end

    def stop
      @running = false
      @thread&.kill
    end

    def tick
      reinstall_missing if enabled?
    rescue StandardError => e
      log("failure: #{e.class}: #{e.message}")
    ensure
      sleep(@interval) if @running
    end

    private

    def enabled? = @config.get("daemon.hook_watch", true)

    def reinstall_missing
      @agents.each do |agent|
        next if agent.installed?

        agent.install!(@url, secret: @secret, timeout: @timeout)
        log("#{agent.key}: hook had gone missing — reinstalled")
      rescue StandardError => e
        log("couldn't reinstall #{agent.key}: #{e.message}")
      end
    end

    def log(message)
      @logger&.puts("[hook-watcher] #{message}")
    rescue StandardError
      nil
    end
  end
end
