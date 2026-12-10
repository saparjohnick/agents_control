# frozen_string_literal: true

module AgentsControl
  # Restarts into code that's already on disk — never fetched, just
  # noticed. Something else (the person at a keyboard, an agent, a cron
  # job) already made the call to `git pull`; this exists so that
  # choice doesn't also require remembering to restart the daemon by
  # hand. See AutoUpdater for the other half — going and fetching that
  # code in the first place — which is a separate, more cautious call
  # to make, gated by its own config key and a multi-day delay.
  #
  # Watches HEAD moving, requiring it to land exactly on the upstream
  # ref: a pull is the only thing that moves HEAD itself to match
  # upstream in one step. A local commit moves HEAD alone, leaving it
  # short of upstream — caught by requiring the two to match. A later
  # `git push` of that commit then catches upstream up to HEAD, but
  # that isn't a pull either: HEAD itself doesn't move a second time —
  # confirmed the hard way, when this daemon restarted itself (and
  # then didn't come back on its own) within a minute of `git push`
  # from this very checkout, a push, not a pull.
  #
  # No delay here on purpose, unlike AutoUpdater: whoever pulled the
  # code already decided to trust it today, not after it's sat
  # untested for two days — that waiting period belongs to
  # AutoUpdater's own, unattended fetch-and-merge.
  class AutoReloader
    def self.default_root = File.expand_path("../..", __dir__)

    def initialize(root: self.class.default_root, interval: 60, config: nil,
                   executor: Executor.new, logger: nil, &on_update)
      @git = GitRoot.new(root: root, executor: executor)
      @interval = interval
      @config = config
      @logger = logger
      @on_update = on_update
      @running = false
    end

    def start
      return self unless enabled? && @on_update && @git.checkout?

      @last_head = head
      @running = true
      @thread = Thread.new { tick while @running }
      self
    end

    # `on_update` (Daemon#reload!) calls back into Daemon#stop, which
    # calls this very method — from inside the thread #tick is already
    # running on, the moment a pull is detected. Thread#kill on your
    # own thread ends it right there: Daemon#reload!'s @reexec.call,
    # which comes after its own call to #stop, would never run, and
    # the daemon would simply die instead of restarting into the new
    # code. @running alone is enough to stop the loop in that case —
    # the thread is already past its last `while @running` check.
    def stop
      @running = false
      @thread.kill if @thread && @thread != Thread.current
    end

    def tick
      restart_if_pulled if enabled?
    rescue StandardError => e
      log("failure: #{e.class}: #{e.message}")
    ensure
      sleep(@interval) if @running
    end

    private

    def enabled? = @config.nil? || @config.get("daemon.auto_reload", true)

    def restart_if_pulled
      current = head
      moved = current && current != @last_head
      @last_head = current
      return unless moved && current == upstream

      log("pulled to #{current.slice(0, 7)} — restarting into it")
      @running = false
      @on_update.call
    end

    def upstream
      result = @git.run("rev-parse", "@{u}", timeout: 10)
      result.success? ? result.stdout.strip : nil
    end

    def head
      result = @git.run("rev-parse", "HEAD", timeout: 10)
      result.success? ? result.stdout.strip : nil
    end

    def log(message)
      @logger&.puts("[auto-reload] #{message}")
    rescue StandardError
      nil
    end
  end
end
