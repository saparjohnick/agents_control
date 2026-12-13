# frozen_string_literal: true

module AgentsControl
  # Built-in Telegram bot avatar presets shipped in assets/ so both CLI
  # setup and `/avatar` in Telegram can preview and apply them.
  module BotAvatars
    ASSETS = File.expand_path("../../assets", __dir__)

    LIST = [
      { id: "origami", name: "Circuit Origami Switch", file: "icon.jpg",
        caption: "Circuit glass paper plane on a mechanical terminal switch" },
      { id: "coffee", name: "Coffee Break Robot", file: "mascot.jpg",
        caption: "Chrome robot with espresso beside a quota-reset hourglass" }
    ].freeze

    module_function

    def all = LIST.select { |entry| File.file?(path_for(entry[:id])) }

    def find(id) = LIST.find { |entry| entry[:id] == id.to_s }

    def path_for(id)
      entry = find(id)
      entry ? File.join(ASSETS, entry[:file]) : nil
    end
  end
end
