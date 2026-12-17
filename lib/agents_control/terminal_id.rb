# frozen_string_literal: true

module AgentsControl
  # The one thing a terminal backend already stamps into a shell's
  # environment before anything we control ever runs in it: iTerm2 sets
  # ITERM_SESSION_ID, tmux sets TMUX_PANE. Both are already the exact
  # Session#id the matching backend hands back from its own scan (see
  # Terminals::ITerm2::LIST, Terminals::Tmux::FORMAT_FIELDS) — so
  # whichever one is present at the moment a hook fires names the tab
  # it fired from directly. No cwd/agent guessing, and no ambiguity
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

    # Only one of these is ever actually set in a given shell — a tab
    # can't be both backends at once — so the first present wins.
    def self.capture(env = ENV)
      first_present(HEADERS.keys) { |name| env[name] }
    end

    def self.from_headers(headers)
      return nil unless headers

      first_present(HEADERS.values) { |header| headers[header] }
    end

    # Headers to attach when forwarding a request on behalf of `env` —
    # only the Antigravity relay does this; Claude Code's own process
    # fills the same headers in itself via allowedEnvVars.
    def self.headers_for(env = ENV)
      HEADERS.each_with_object({}) do |(var, header), out|
        value = env[var]
        out[header] = value unless value.to_s.empty?
      end
    end

    def self.first_present(keys)
      keys.filter_map { |key| yield(key) }.find { |value| !value.to_s.empty? }
    end
    private_class_method :first_present
  end
end
