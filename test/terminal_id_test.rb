# frozen_string_literal: true

require "test_helper"

module AgentsControl
  class TerminalIdTest < Minitest::Test
    # iTerm2's own env var carries a "w<window>t<tab>p<pane>:" prefix
    # that its AppleScript scripting bridge's `id of s` doesn't —
    # confirmed against a live session, not an assumption (see
    # TerminalId::NORMALIZE). Without stripping it, this would never
    # match the Session#id Registry#find compares against.
    def test_capture_strips_iterms_window_tab_pane_prefix
      assert_equal "397E8907-4731-4ED7-97E8-870D40CEDF3F",
                  TerminalId.capture({ "ITERM_SESSION_ID" => "w1t7p0:397E8907-4731-4ED7-97E8-870D40CEDF3F" })
    end

    def test_capture_falls_back_to_tmux_pane_unchanged
      assert_equal "%3", TerminalId.capture({ "TMUX_PANE" => "%3" })
    end

    def test_capture_is_nil_outside_any_terminal
      assert_nil TerminalId.capture({})
    end

    def test_capture_treats_an_empty_value_as_absent
      assert_nil TerminalId.capture({ "ITERM_SESSION_ID" => "" })
    end

    def test_from_headers_strips_the_same_prefix_as_capture
      assert_equal "397E8907-4731-4ED7-97E8-870D40CEDF3F",
                  TerminalId.from_headers({ "x-iterm-session" => "w1t7p0:397E8907-4731-4ED7-97E8-870D40CEDF3F" })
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

    # Sent as captured, unnormalized: what's on the wire matches `env`
    # byte for byte, which is what you want staring at a raw request
    # while debugging. from_headers does the one normalization that
    # matters, on the way back out.
    def test_headers_for_sends_the_raw_unnormalized_value
      assert_equal({ "x-iterm-session" => "w1t7p0:397E8907-4731-4ED7-97E8-870D40CEDF3F" },
                   TerminalId.headers_for({ "ITERM_SESSION_ID" => "w1t7p0:397E8907-4731-4ED7-97E8-870D40CEDF3F" }))
    end

    def test_headers_for_is_empty_outside_any_terminal
      assert_empty TerminalId.headers_for({})
    end
  end
end
