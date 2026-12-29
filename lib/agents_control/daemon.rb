# frozen_string_literal: true

require "net/http"
require "json"
require "rbconfig"
require "io/console"

module AgentsControl
  # Brings everything together: receiving hooks from agents and talking to Telegram.
  #
  # One process, because one Telegram token allows exactly one update
  # reader, and a thread waiting on a question's answer has to get that
  # answer from the same process that asked it.
  class Daemon
    # The port is fixed, not picked freely on every start: the address
    # is written into an agent's own settings and has to survive a
    # daemon restart, or every restart would leave hooks firing into nothing.
    DEFAULT_PORT = 47_653

    # Overridden in tests: the real one replaces the running process outright.
    REEXEC = ->(ruby, script, *args) { Kernel.exec(ruby, script, *args) }

    def initialize(config: nil, store: nil, secrets: nil, logger: $stdout, reexec: REEXEC, executor: Executor.new)
      @config = config || Config.load
      @store = store || Store.new
      @secrets = secrets || Secrets.new
      @logger = logger
      @reexec = reexec
      @executor = executor
      @reload_mutex = Mutex.new
      @reloading = false

      # Without this, output buffers until the process exits. Under
      # launchd that means an empty log for a daemon that's actually
      # running — blind exactly when the log is what you'd reach for.
      @logger.sync = true if @logger.respond_to?(:sync=)
    end

    attr_reader :bot

    # Exposed: the console needs to show how many questions are
    # currently waiting for an answer.
    def pending = @pending ||= Pending.new

    # Bring everything up and return control immediately.
    #
    # Split from waiting for the sake of the interactive console: it
    # holds its own input loop while the daemon runs alongside. The
    # `daemon` command is this same start plus waiting.
    def start
      return false unless ready?

      prune_store
      start_hooks
      start_anchors
      start_screen_watcher
      start_rate_limit_watcher
      start_auto_reloader
      start_auto_updater
      trap_reload
      install_agents
      verify_hooks
      start_hook_watcher
      publish_commands
      start_bot

      log("hooks listening on #{server.url}, agents connected: #{installed_agents.size}")
      log("mode: #{away_label}")
      true
    rescue Hooks::Server::PortBusy => e
      fail_with(e.message)
    end

    def wait = @bot&.wait

    def stop
      @bot&.stop
      server&.stop
      @scheduler&.stop
      @screen_watcher&.stop
      @rate_limit_watcher&.stop
      @hook_watcher&.stop
      @auto_reloader&.stop
      @auto_updater&.stop
      remove_agents
    end

    def run
      return false unless start

      Signal.trap("INT") { @bot&.stop }
      Signal.trap("TERM") { @bot&.stop }
      wait
    ensure
      stop
    end

    def away_label
      @config.get("answers.away", false) ? "away — questions go to Telegram" : "present — notifications only"
    end

    def ready?
      return fail_with("Token not found. Enter /token or run agents_control setup") unless
        @secrets.get(:telegram_token)
      return fail_with("The allowed-chats list is empty. Run: agents_control setup") if chats.empty?

      true
    end

    private

    def chats = Array(@config.get("telegram.allowed_chat_ids", []))

    def port = @config.get("hooks.port", DEFAULT_PORT)

    def agents = @agents ||= [Agents::ClaudeCode.new, Agents::Antigravity.new]

    def installed_agents = agents.select(&:installed?)

    def server
      @server ||= Hooks::Server.new(port: port, secret: hook_secret, logger: @logger)
    end

    # The secret doesn't protect against another user on the same
    # machine — they can already read the settings file — it protects
    # against outside requests to the local port, including whatever a
    # page open in a browser might send.
    def hook_secret
      @hook_secret ||= @secrets.get(:hook_secret) || begin
        generated = SecureRandom.hex(16)
        @secrets.set(:hook_secret, generated)
        generated
      end
    end

    def start_hooks
      dispatcher = Dispatcher.new(
        agents: agents,
        channel: channel,
        config: @config,
        pending: pending,
        logger: @logger
      )

      server.start do |_path, payload, headers|
        # Any event means a human was just working with the agent. This
        # is how the anchor scheduler knows whether a rate-limit window
        # is open — no separate polling needed.
        @store.put(Time.now.to_i, ttl: 86_400, key: Anchors::Scheduler::ACTIVITY_KEY)

        dispatcher.handle(payload, terminal_id: TerminalId.from_headers(headers))
      end
    end

    def start_anchors
      @scheduler = Anchors::Scheduler.new(
        config: @config, store: @store, logger: @logger
      ).start

      return unless @config.get("anchors.enabled", false)

      log("anchors enabled, next one at #{@scheduler.next_run_at&.strftime('%d.%m %H:%M') || 'never'}")
    end

    def channel
      @channel ||= Channels::Telegram::Channel.new(api: api, store: @store, config: @config,
                                                    registry: Registry.new(logger: @logger))
    end

    def start_screen_watcher
      @screen_watcher = ScreenWatcher.new(
        registry: Registry.new(logger: @logger), config: @config, store: @store, api: api, logger: @logger
      ).start
    end

    # Goes through the full Registry, like ScreenWatcher, but polls
    # noticeably less often (once a minute, not every 20 seconds) — a
    # limit doesn't hit every few seconds, and an AppleScript scan
    # (~0.9s) at that frequency costs less this way.
    def start_rate_limit_watcher
      @rate_limit_watcher = RateLimitWatcher.new(
        registry: Registry.new(logger: @logger), config: @config, store: @store, api: api,
        interval: @config.get("terminal.rate_limit_poll_interval", 60), logger: @logger
      ).start
    end

    # Catches a hook entry going missing between reloads — someone
    # else's tool rewriting the same config file wholesale, a hand
    # edit, anything — long before the next `git pull` would.
    def start_hook_watcher
      @hook_watcher = HookWatcher.new(
        agents: agents, url: server.url, secret: hook_secret, timeout: hook_timeout,
        interval: @config.get("daemon.hook_watch_interval", 300), config: @config, logger: @logger
      ).start
    end

    def start_auto_reloader
      @auto_reloader = AutoReloader.new(config: @config, logger: @logger) { reload! }.start
    end

    def start_auto_updater
      @auto_updater = AutoUpdater.new(
        interval: @config.get("daemon.update_check_interval", 7 * 86_400),
        delay: @config.get("daemon.update_delay", 2 * 86_400),
        config: @config, logger: @logger
      ) { reload! }.start
    end

    # `agents_control reload` and Router's /reload both send HUP here.
    # The trap only spawns a thread — same reasoning as Bot#trap_signals'
    # bare Queue#push: real work doesn't belong in signal-handler context.
    def trap_reload
      Signal.trap("HUP") { Thread.new { reload! } }
    end

    # exec, not fork, into the same entry point and arguments this
    # process started with. Guarded by a mutex so overlapping triggers
    # (SIGHUP, AutoReloader, AutoUpdater) cannot race on stop/exec.
    def reload!
      @reload_mutex.synchronize do
        return if @reloading

        script = $PROGRAM_NAME
        return log("couldn't find #{script} to restart into — restart by hand") unless File.exist?(script)

        failure = boot_failure(script)
        return log("updated code doesn't start up — not restarting into it: #{failure}") if failure

        @reloading = true
        log("restarting to pick up updated code")
        stop
        $stdin.cooked! if $stdin.tty? && $stdin.respond_to?(:cooked!)
        @reexec.call(RbConfig.ruby, script, *ARGV)
      end
    rescue StandardError => e
      @reloading = false
      log("reload failed: #{e.class}: #{e.message}")
    end

    def prune_store
      @store.prune
    rescue StandardError => e
      log("couldn't prune store: #{e.class}: #{e.message}")
    end

    # stop tears down hooks and the bot before exec runs — no going back
    # if the new code can't even boot, so `version` proves it first,
    # side-effect-free and through the exact same require chain.
    def boot_failure(script)
      result = @executor.run(RbConfig.ruby, script, "version", timeout: 20)
      result.success? ? nil : result.stderr.lines.last&.strip
    end

    def api = @api ||= Channels::Telegram::Api.new(@secrets.get(:telegram_token))

    def install_agents
      @installed = true

      agents.each do |agent|
        agent.install!(server.url, secret: hook_secret, timeout: hook_timeout)
      rescue StandardError => e
        log("couldn't connect #{agent.key}: #{e.message}")
      end
    end

    # Headroom over the reply timeout: the hook has to outlive our own
    # timeout, not get cut off a second before it.
    def hook_timeout = @config.get("answers.reply_timeout", 600) + 60

    # Self-check: does an event from the agent actually reach us. The
    # entry in settings.json and the live server can drift apart — for
    # instance, if another agents_control is already running nearby with
    # a different secret.
    def verify_hooks
      hook = Agents::ClaudeCode.own_hook
      unless hook
        return if Agents::Antigravity.new.installed?

        return log("couldn't find our own hooks in settings — events won't arrive")
      end

      code = probe_hook(hook)
      return if code == 200

      if code == :not_loopback
        return log("WARNING: the hook in settings.json doesn't point at this machine — " \
                   "run `agents_control hooks install` to put it back.")
      end

      log("WARNING: the hook returned #{code}, agent events won't reach me.")
      log("This usually means another agents_control is running nearby — stop it.")
    rescue StandardError => e
      log("couldn't verify hooks: #{e.message}")
    end

    # Our own hook is always loopback, and this replays the entry's
    # headers — which carry its bearer secret. Anything but 127.0.0.1
    # means the file was edited by something other than us, and the
    # answer to that is to reinstall the hooks, not to send our
    # credentials to whatever address is now written there.
    LOOPBACK = %w[127.0.0.1 localhost ::1].freeze

    def probe_hook(hook)
      uri = URI(hook["url"])
      return :not_loopback unless LOOPBACK.include?(uri.host)

      request = Net::HTTP::Post.new(uri)
      request["Content-Type"] = "application/json"
      hook.fetch("headers", {}).each { |key, value| request[key] = value }
      request.body = JSON.generate({ "hook_event_name" => "Ping" })

      # use_ssl follows the scheme rather than defaulting to off: without
      # it Net::HTTP writes the request, Authorization header and all, as
      # cleartext to an https port.
      Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https",
                                          read_timeout: 5) { |http| http.request(request) }.code.to_i
    end

    def publish_commands
      api.set_my_commands(Channels::Telegram::Router::COMMANDS)
    rescue Channels::Telegram::Api::Error => e
      log("couldn't update the command menu: #{e.message}")
    end

    # Hooks are removed on stop: otherwise the agent prints ECONNREFUSED
    # for every hook it has nowhere to reach. If the daemon crashes they
    # stay dangling; fixed with the hooks uninstall command.
    def remove_agents
      return unless @installed

      agents.each do |agent|
        agent.uninstall!
      rescue StandardError => e
        log("couldn't disconnect #{agent.key}: #{e.message}")
      end

      log("hooks disconnected")
    end

    def start_bot
      # Two independent Registry instances, not one shared: Router
      # reaches one of them from its poll thread and the other from
      # its attachment queue's own worker thread, and each scans iTerm2
      # (and the process tree) on its own, so neither ever shares —
      # or races — the other's cache. See Router#registry.
      router = Channels::Telegram::Router.new(
        api: api, registry: Registry.new(logger: @logger), attachment_registry: Registry.new(logger: @logger),
        store: @store, config: @config, pending: pending, logger: @logger
      )

      router.announce(@config.get("telegram.allowed_chat_ids", []))

      @bot = Channels::Telegram::Bot.new(api: api, router: router, store: @store,
                                         config: @config, logger: @logger).start
    end

    def fail_with(message)
      log(message)
      false
    end

    def log(message)
      @logger&.puts("[#{Time.now.strftime('%H:%M:%S')}] #{message}")
    rescue StandardError
      nil
    end
  end
end
