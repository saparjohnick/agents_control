# frozen_string_literal: true

require "json"

module AgentsControl
  # The tail of a conversation with an agent.
  #
  # Read from the JSONL file whose path the agent sends with every hook.
  # This beats scraping text off the screen for three reasons: it works
  # the same for a terminal tab and for a VS Code session, which has no
  # screen at all; it gives structure instead of ANSI noise; and it isn't
  # limited to what fit in the visible area.
  class Transcript
    # The file grows without bound, and only the end matters. Read from
    # the end in blocks, so a multi-megabyte history never has to be
    # pulled fully into memory.
    TAIL_BYTES = 256 * 1024

    PROJECTS = File.expand_path("~/.claude/projects")

    class << self
      # The transcript of a tab the hooks never sent anything about.
      #
      # Claude Code lays out histories in directories named after the
      # working path, with `/` and `_` replaced by `-`. If that scheme
      # ever changes, this method just returns an empty transcript
      # instead of breaking its caller.
      def for_cwd(cwd, root: PROJECTS)
        return new(nil) if cwd.to_s.empty? || %w[. ..].include?(cwd.to_s)

        directory = File.join(root, slug(cwd))
        new(newest_in(directory))
      end

      def slug(cwd) = cwd.to_s.tr("/_", "--")

      private

      # One directory maps to many sessions — take the most recently modified.
      def newest_in(directory)
        Dir.glob(File.join(directory, "*.jsonl")).max_by { |path| File.mtime(path) }
      end
    end

    def initialize(path)
      @path = path
    end

    def exists? = @path && File.file?(@path)

    # The last N messages as [{role:, text:}].
    def last(count = 6)
      return [] unless exists?

      messages = parse(tail)
      messages.last(count)
    end

    # Ready-to-send text, in full — splitting across multiple Telegram
    # messages, if needed, is the caller's job (Router#say_chunked).
    def render(count = 6)
      entries = last(count)
      return "The conversation is empty." if entries.empty?

      entries.map { |entry| "#{prefix(entry[:role])} #{entry[:text]}" }.join("\n\n")
    end

    # The final prose message from the assistant, used by agents whose
    # Stop hook does not embed last_assistant_message in the payload.
    def last_assistant_text
      return nil unless exists?

      tail.each_line.reverse_each do |line|
        entry = JSON.parse(line)
        next unless entry.is_a?(Hash)

        text = assistant_prose(entry)
        return text if text && !text.empty?
      rescue JSON::ParserError
        next
      end

      nil
    end

    SINGLE_FILE_TOOLS = %w[Read Edit Write NotebookEdit].freeze
    AGY_FILE_TOOLS = %w[
      read_file write_file edit_file view_file write_to_file
      replace_file_content multi_replace_file_content
    ].freeze
    FILE_PATH_KEYS = %w[file_path Path TargetFile AbsolutePath].freeze

    # The N most recently touched files, most recent first and deduplicated.
    def recent_files(count = 2)
      return [] unless exists?

      touched_file_paths(tail).reverse.uniq.first(count)
    end

    private

    MAX_TAIL_BYTES = 2 * 1024 * 1024

    def tail
      size = File.size(@path)
      return "" if size.zero?

      window = TAIL_BYTES
      loop do
        offset = [size - window, 0].max
        chunk = read_tail_chunk(offset)
        return chunk if !chunk.empty? || offset.zero? || window >= MAX_TAIL_BYTES

        window = [window * 2, MAX_TAIL_BYTES].min
      end
    rescue SystemCallError
      ""
    end

    def read_tail_chunk(offset)
      File.open(@path, "rb") do |file|
        file.seek(offset)
        # The first line after the offset is almost certainly cut off — discard it.
        file.gets if offset.positive?
        file.read.to_s
      end
    end

    def parse(raw)
      raw.each_line.filter_map do |line|
        entry = JSON.parse(line)
        next unless entry.is_a?(Hash)

        parsed = extract_entry(entry)
        next if parsed.nil? || parsed[:text].empty?

        parsed
      rescue JSON::ParserError
        nil
      end
    end

    def extract_entry(entry)
      case entry["type"]
      when "USER_INPUT"
        { role: "user", text: unwrap_user_request(entry["content"]) }
      when "PLANNER_RESPONSE"
        parts = [entry["content"].to_s.strip]
        calls = entry["tool_calls"]
        parts.concat(calls.filter_map { |tc| "→ #{tc['name']}" if tc.is_a?(Hash) && tc["name"] }) if calls.is_a?(Array)
        { role: "assistant", text: parts.reject(&:empty?).join("\n").strip }
      else
        text = extract(entry)
        return nil if text.nil? || text.empty?

        { role: entry["type"] || message_hash(entry)["role"], text: text }
      end
    end

    def unwrap_user_request(content)
      raw = content.to_s
      open = raw.index("<USER_REQUEST>")
      close = open && raw.index("</USER_REQUEST>", open + 14)
      return raw.strip unless open && close

      raw[(open + 14)...close].strip
    end

    def message_hash(entry)
      msg = entry["message"]
      msg.is_a?(Hash) ? msg : {}
    end

    # Content is either a string or an array of blocks; tool calls are
    # shown by name, not as the full argument JSON — a notification needs
    # to convey what's happening, not reproduce the call.
    def extract(entry)
      content = message_hash(entry)["content"]

      case content
      when String then content
      when Array then extract_blocks(content)
      end
    end

    def extract_blocks(blocks)
      blocks.filter_map do |block|
        next unless block.is_a?(Hash)

        case block["type"]
        when "text" then block["text"]
        when "tool_use" then "→ #{block['name']}"
        end
      end.join("\n").strip
    end

    def touched_file_paths(raw)
      raw.each_line.flat_map do |line|
        entry = JSON.parse(line)
        next [] unless entry.is_a?(Hash)

        blocks = message_hash(entry)["content"]
        calls = entry["tool_calls"]

        paths = blocks.is_a?(Array) ? blocks.filter_map { |block| touched_file_path(block) } : []
        paths + (calls.is_a?(Array) ? calls.filter_map { |call| touched_agy_file_path(call) } : [])
      rescue JSON::ParserError
        []
      end
    end

    def touched_file_path(block)
      return nil unless block.is_a?(Hash) && block["type"] == "tool_use" && SINGLE_FILE_TOOLS.include?(block["name"])

      input = block["input"]
      path = input.is_a?(Hash) ? input["file_path"] : nil
      path unless path.to_s.empty?
    end

    def touched_agy_file_path(call)
      return nil unless call.is_a?(Hash) && AGY_FILE_TOOLS.include?(call["name"])

      args = call["args"]
      return nil unless args.is_a?(Hash)

      FILE_PATH_KEYS.each do |key|
        path = args[key]
        return path unless path.to_s.empty?
      end
      nil
    end

    def assistant_prose(entry)
      return entry["content"].to_s.strip if entry["type"] == "PLANNER_RESPONSE"
      return nil unless entry["type"] == "assistant"

      content = message_hash(entry)["content"]
      return content.strip if content.is_a?(String)
      return nil unless content.is_a?(Array)

      content.filter_map { |b| b["text"] if b.is_a?(Hash) && b["type"] == "text" }.join("\n").strip
    end

    def prefix(role)
      case role.to_s
      when "user" then "🙋"
      when "assistant" then "🤖"
      else "·"
      end
    end
  end
end
