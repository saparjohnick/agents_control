# frozen_string_literal: true

require "test_helper"

module AgentsControl
  class TerminalIdTest < Minitest::Test
    def test_capture_prefers_iterm_session_id
      assert_equal "w0t1p2:UUID", TerminalId.capture({ "ITERM_SESSION_ID" => "w0t1p2:UUID", "TMUX_PANE" => "%3" })
    end

    def test_capture_falls_back_to_tmux_pane
      assert_equal "%3", TerminalId.capture({ "TMUX_PANE" => "%3" })
    end

    def test_capture_is_nil_outside_any_terminal
      assert_nil TerminalId.capture({})
    end

    def test_capture_treats_an_empty_value_as_absent
      assert_nil TerminalId.capture({ "ITERM_SESSION_ID" => "" })
    end

    def test_from_headers_reads_the_lowercase_header_names_the_server_uses
      assert_equal "w0t1p2:UUID", TerminalId.from_headers({ "x-iterm-session" => "w0t1p2:UUID" })
    end

    def test_from_headers_is_nil_with_no_headers_at_all
      assert_nil TerminalId.from_headers(nil)
    end

    # Claude Code's env-var interpolation fills an unset var in with an
    # empty string rather than dropping the header — this must not be
    # mistaken for a real (if oddly blank) identifier.
    def test_from_headers_treats_an_empty_header_as_absent
      assert_nil TerminalId.from_headers({ "x-iterm-session" => "", "x-tmux-pane" => "" })
    end

    def test_headers_for_only_includes_what_is_actually_set
      assert_equal({ "x-iterm-session" => "w0t1p2:UUID" },
                   TerminalId.headers_for({ "ITERM_SESSION_ID" => "w0t1p2:UUID" }))
    end

    def test_headers_for_is_empty_outside_any_terminal
      assert_empty TerminalId.headers_for({})
    end
  end
end
