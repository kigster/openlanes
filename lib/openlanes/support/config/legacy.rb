# frozen_string_literal: true

require "yaml"

module OpenLanes
  class Config
    # What an older openlanes wrote into the project file that this one
    # spells differently. v3.1.0's `init` wrote `lane:` into every file it
    # made; 4.0 renamed it to `starts:` and refuses unknown keys, so a
    # project it initialised was refused by every command, `config move`
    # among them, and the only way out was editing the file by hand.
    #
    # The old spelling is read ({.translate}), said once per process
    # ({.notice}), and rewritten where it stands by `openlanes config move`
    # ({.rewrite}). The old key and what each of its values became are written
    # down once, in {Plans::Spec}, which reads the same key in a plan's spec.md.
    module Legacy
      # The key v3.1.0 wrote, at the top level and under `commands.create`.
      KEY = Plans::Spec::LANE_KEY

      # What it is called now.
      NOW = "starts"

      # Each lane as where its plans start. {Plans::Spec} owns the table,
      # because a plan's spec.md held the same key; this is not a copy.
      STARTS = Plans::Spec::STARTS_FOR_LANE

      # The command whose `commands:` section took the key as an option.
      OWNER = "create"

      # One line of a file, as YAML block style spells the old key: its
      # indentation, the value with its quotes, and a trailing comment.
      LINE = /\A(?<indent>[ \t]*)#{KEY}:(?<gap>[ \t]*)(?<quote>["']?)(?<value>[A-Za-z]+)\k<quote>(?<tail>[ \t]*(?:#.*)?)\z/

      # One old spelling and what it reads as.
      #
      # @!attribute [r] was
      #   @return [String] e.g. `lane: full`
      # @!attribute [r] now
      #   @return [String] e.g. `starts: research`
      Change = Data.define(:was, :now) do
        # @return [String] e.g. `lane: full as starts: research`
        def to_s = "#{was} as #{now}"
      end

      module_function

      # The settings with every old spelling replaced, each key where the old
      # one stood, so a file written back keeps its order.
      #
      # @param settings [Hash{String => Object}] the file, parsed, keys as strings
      # @param path [String] named in every error
      # @return [Array(Hash{String => Object}, Array<Change>)] the settings as
      #   this release spells them, and what was changed to get there
      # @raise [OpenLanes::Error] for a lane that never existed, or a file
      #   holding both spellings of the one setting
      def translate(settings, path:)
        changes = []
        translated = renamed(settings, nil, path, changes)
        commands = translated["commands"]
        section = commands[OWNER] if commands.is_a?(Hash)
        return [translated, changes] unless section.is_a?(Hash)

        inner = renamed(section.transform_keys(&:to_s), "commands.#{OWNER}", path, changes)
        [translated.merge("commands" => commands.merge(OWNER => inner)), changes]
      end

      # The file's text with every old spelling rewritten in place, so the
      # comments and the order a person gave it survive; a dump of the parsed
      # file would drop both.
      #
      # A file that is not YAML is returned as it is: saying so is the
      # reader's job, and moving a file must not need it to be valid.
      #
      # @param text [String] the whole file
      # @param path [String] named in every error
      # @return [Array(String, Array<Change>)] the text to write, and what changed
      # @raise [OpenLanes::Error] when the file spells the old key in a way
      #   that cannot be rewritten line by line (a flow mapping, an anchor),
      #   or on more lines than are read (a repeated key, a second document):
      #   every change reported is a line rewritten, and the other way round
      def rewrite(text, path:)
        wanted, changes = translate(mapping(text), path:)
        return [text, []] if changes.empty?

        lines = text.lines
        rewritten = lines.map { line(it) }
        raise Error, repeated(path, changes) if lines.zip(rewritten).count { |was, now| was != now } > changes.size
        return [rewritten.join, changes] if mapping(rewritten.join) == wanted

        raise Error, by_hand(path, changes)
      rescue Psych::Exception
        [text, []]
      end

      # Said once per process per file, like the notice for the file's old
      # path: a tick loop reads the file every time it changes.
      #
      # @param path [String] the file that still holds the old spelling
      # @param changes [Array<Change>]
      # @return [void]
      def notice(path, changes)
        return if changes.empty?

        Project.say_once([path, KEY],
          "#{path}: #{changes.map(&:was).join(", ")} now reads as #{changes.map(&:now).join(", ")}; " \
          "run `#{Project::MOVE_COMMAND}` to rewrite it")
      end

      # @param mapping [Hash{String => Object}] the top level, or one section
      # @param prefix [String, nil] the section's dotted name; nil at the top
      # @return [Hash{String => Object}] with {KEY} replaced by {NOW}
      # @raise [OpenLanes::Error]
      def renamed(mapping, prefix, path, changes)
        return mapping unless mapping.key?(KEY)

        was, now = [KEY, NOW].map { [prefix, it].compact.join(".") }
        raise Error, "#{path}: #{was} and #{now} are the same setting; keep #{now}" if mapping.key?(NOW)
        return mapping.except(KEY) if mapping[KEY].nil?

        starts = starts_for(mapping[KEY], was, now, path)
        changes << Change.new(was: "#{was}: #{mapping[KEY]}", now: "#{now}: #{starts}")
        mapping.to_h { |key, held| key == KEY ? [NOW, starts] : [key, held] }
      end

      # @param lane [Object] the old key's value, as YAML gave it
      # @param was [String] the old key's dotted name, for the error
      # @param now [String] the key to write instead, dotted the same way
      # @return [String] where a plan in that lane starts
      # @raise [OpenLanes::Error] for a lane that never existed
      def starts_for(lane, was, now, path)
        Plans::Spec.starts_for_lane(lane) or raise Error, "#{path}: #{Plans::Spec.not_a_lane(lane, was:, now:)}"
      end

      # @return [String] the refusal for a spelling {.rewrite} cannot change in place
      def by_hand(path, changes)
        "#{path}: cannot rewrite #{changes.map(&:was).join(", ")} where it stands; " \
          "change it by hand to #{changes.map(&:now).join(", ")}"
      end

      # YAML reads the last of a repeated key and the first of several
      # documents, so the lines holding the old key outnumber what is read.
      # Rewriting them all would change lines nobody is told about.
      #
      # @return [String] the refusal for a file {.rewrite} would change more of than it reports
      def repeated(path, changes)
        "#{path}: #{KEY}: is written on more lines than are read (a repeated key, or a second YAML document); " \
          "leave one, or change each by hand to #{changes.map(&:now).join(", ")}, then run `#{Project::MOVE_COMMAND}` again"
      end

      # @param text [String]
      # @return [Hash{String => Object}] empty for a file that holds no mapping
      # @raise [Psych::Exception] for a file that is not YAML
      def mapping(text)
        data = YAML.safe_load(text, permitted_classes: [Date])
        data.is_a?(Hash) ? data.transform_keys(&:to_s) : {}
      end

      # @param text [String] one line, with its line ending
      # @return [String] the line, its old key and value rewritten when it holds them
      def line(text)
        found = LINE.match(text.chomp)
        starts = found && STARTS[found[:value].downcase]
        return text unless starts

        "#{found[:indent]}#{NOW}:#{found[:gap]}#{found[:quote]}#{starts}#{found[:quote]}#{found[:tail]}#{text[/\R\z/]}"
      end

      private_class_method :renamed, :starts_for, :by_hand, :repeated, :mapping, :line
    end
  end
end
