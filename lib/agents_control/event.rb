# frozen_string_literal: true

module AgentsControl
  # A normalized event from an agent.
  #
  # The core and the notification channel operate only on this type and
  # know nothing about Claude Code or Codex. An agent adapter's job is to
  # bring its own payload into this shape, and that's the extent of its
  # knowledge of the outside world.
  #
  # The shape wasn't picked arbitrarily: Claude Code and Codex independently
  # converged on nearly the same set of events and the same way of
  # returning a decision, so this describes an existing commonality rather
  # than a speculative abstraction.
  class Event
    KINDS = %i[
      needs_permission
      needs_input
      finished
      error
      started
      ended
      progress
    ].freeze

    attr_reader :kind, :agent, :session_id, :cwd, :text, :options,
                :tool_name, :tool_input, :transcript_path, :terminal_id, :raw

    # terminal_id: the tab this fired from, if a hook could capture one
    # (see TerminalId) — nil for a terminalless session, or an older
    # adapter payload that carries no such signal.
    def initialize(kind:, agent:, session_id:, cwd: nil, text: nil, options: [],
                   tool_name: nil, tool_input: nil, transcript_path: nil, terminal_id: nil, raw: {})
      raise ArgumentError, "unknown event kind: #{kind}" unless KINDS.include?(kind)

      @kind = kind
      @agent = agent
      @session_id = session_id
      @cwd = cwd
      @text = text
      @options = options
      @tool_name = tool_name
      @tool_input = tool_input
      @transcript_path = transcript_path
      @terminal_id = terminal_id
      @raw = raw
    end

    # Does a human need to weigh in. Everything else is background info.
    def question? = %i[needs_permission needs_input].include?(kind)

    ASK_USER_QUESTION_TOOLS = %w[AskUserQuestion ask_question].freeze

    # AskUserQuestion / ask_question are questions with options rather
    # than permission prompts — answering means picking a listed option,
    # and Dispatcher delivers them immediately without blocking the hook.
    def ask_user_question? = ASK_USER_QUESTION_TOOLS.include?(tool_name)

    # Short name of where this is happening. The full path in a
    # notification only gets in the way — what matters in a list is
    # recognizing the project, not seeing /Users/...
    def label
      return File.basename(cwd) if cwd && !cwd.empty?

      session_id.to_s[0, 8]
    end

    def tool_label = Session::TOOL_NAMES.fetch(agent, agent.to_s)

    # Description of what the agent is about to do.
    def summary
      case kind
      when :needs_permission then permission_summary
      when :needs_input then text.to_s
      when :error then "error: #{text}"
      else text.to_s
      end
    end

    private

    # AskUserQuestion isn't a "permission" — it's a question with options
    # to pick from; the tool name won't tell a human anything, the
    # question itself is what matters.
    def permission_summary
      return describe_questions if ask_user_question?

      "#{tool_name}: #{describe_tool}"
    end

    # Every tool has its own main field; show that, not the whole JSON.
    def describe_tool
      return "" unless tool_input.is_a?(Hash)

      value = tool_input["command"] || tool_input["file_path"] ||
              tool_input["pattern"] || tool_input["url"] ||
              tool_input["CommandLine"] || tool_input["Path"] ||
              tool_input["TargetFile"] || tool_input["AbsolutePath"] ||
              tool_input["Url"] || tool_input["Query"]

      value.to_s
    end

    def describe_questions
      questions = tool_input.is_a?(Hash) ? tool_input["questions"] : nil
      return "" unless questions.is_a?(Array)

      questions.map { |question| describe_question(question) }.join("\n\n")
    end

    def describe_question(question)
      header = question["header"].to_s.strip
      prompt = question["question"].to_s
      lines = [header.empty? ? prompt : "#{header}: #{prompt}"]

      Array(question["options"]).each_with_index do |option, index|
        lines << format_option(index + 1, option)
      end

      lines.join("\n")
    end

    def format_option(number, option)
      return "#{number}. #{option}" unless option.is_a?(Hash)

      "#{number}. #{option['label']} — #{option['description']}"
    end
  end
end
