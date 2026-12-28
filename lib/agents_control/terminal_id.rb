# frozen_string_literal: true

module AgentsControl
  # The one thing a terminal backend already stamps into a shell's
  # environment before anything we control ever runs in it: iTerm2 sets
  # ITERM_SESSION_ID, tmux sets TMUX_PANE. Once normalized (see below),
  # both are the exact Session#id the matching backend hands back from
  # its own scan (Terminals::ITerm2::LIST, Terminals::Tmux::FORMAT_FIELDS)
  # — so whichever one is present at the moment a hook fires names the
  # tab it fired from directly. No cwd/agent guessing, and no ambiguity
  # even when several tabs share both.
  #
  # A hook reaches us two different ways, and each needs its own side
  # of this. Antigravity's hook is a real subprocess of the tab (see
  # Hooks::Relay), so it reads its own ENV directly. Claude Code's hook
  # is an HTTP call made by the `claude` process itself, so the
  # identifier has to ride along as a header Claude Code fills in via
  # its own env-var interpolation (see Agents::ClaudeCode#hook_entry).
  # Either way it lands on Hooks::Server under the same two header names.
  module TerminalId
    HEADERS = { "ITERM_SESSION_ID" => "x-iterm-session", "TMUX_PANE" => "x-tmux-pane" }.freeze

    # iTerm2's own env var carries a "w<window>t<tab>p<pane>:" prefix
    # (e.g. "w1t7p0:397E8907-4731-4ED7-97E8-870D40CEDF3F") that its
    # AppleScript scripting bridge does not — `id of s` hands back the
    # bare UUID alone. Confirmed live, not a doc assumption: querying a
    # real session both ways gave the same UUID minus that prefix every
    # time. Session#id (what Registry#find compares against) is always
    # the AppleScript form, so the prefix has to come off before the two
    # can ever match — tmux's TMUX_PANE needs no such treatment, it's
    # already identical to tmux's own #{pane_id}.
    NORMALIZE = {
      "ITERM_SESSION_ID" => ->(value) { value.sub(/\Aw\d+t\d+p\d+:/, "") },
      "TMUX_PANE" => ->(value) { value }
    }.freeze

    # Only one of these is ever actually set in a given shell — a tab
    # can't be both backends at once — so the first present wins.
    def self.capture(env = ENV)
      resolve(HEADERS.keys) { |var| env[var] }
    end

    def self.from_headers(headers)
      return nil unless headers

      resolve(HEADERS.keys) { |var| headers[HEADERS[var]] }
    end

    # Headers to attach when forwarding a request on behalf of `env` —
    # only the Antigravity relay does this; Claude Code's own process
    # fills the same headers in itself via allowedEnvVars. Sent as
    # captured, unnormalized: from_headers does that once, on the way
    # back out, so what's on the wire still matches `env` byte for byte
    # if anyone ever needs to debug it.
    def self.headers_for(env = ENV)
      HEADERS.each_with_object({}) do |(var, header), out|
        value = env[var]
        out[header] = value unless value.to_s.empty?
      end
    end

    def self.resolve(vars)
      vars.each do |var|
        value = yield(var)
        next if value.to_s.empty?

        return NORMALIZE.fetch(var).call(value)
      end
      nil
    end
    private_class_method :resolve
  end
end
