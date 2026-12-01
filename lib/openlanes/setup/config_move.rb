# frozen_string_literal: true

require "fileutils"

module OpenLanes
  module Setup
    # Moves a project's legacy config file into {Project::DIR}, through
    # {OpenLanes.move_directory}, so a tracked file goes by `git mv` and its
    # history follows it, and rewrites the keys an older openlanes wrote
    # ({Config::Legacy}) where they stand. It never commits: the move is left
    # staged, and the rewrite unstaged beside it, for a person to review.
    #
    # It reads the file as text and never through {Config.load}: this is the
    # way out for a file the current schema refuses, so it cannot ask for a
    # file the schema accepts.
    class ConfigMove
      # What one call did, or under a dry run would do.
      #
      # @!attribute [r] moves
      #   @return [Array<Array(String, String)>] each [from, to]
      # @!attribute [r] rewrites
      #   @return [Array<OpenLanes::Config::Legacy::Change>] each old spelling
      #     rewritten in {#path}
      # @!attribute [r] path
      #   @return [String] where the project file is once the call is done
      Outcome = Data.define(:moves, :rewrites, :path) do
        # @return [Boolean] whether there was nothing to move and nothing to rewrite
        def empty? = moves.empty? && rewrites.empty?
      end

      # @param root [String] the project root
      def initialize(root:)
        @root = root
      end

      # @param dry_run [Boolean] report the move and the rewrite without making either
      # @return [OpenLanes::Setup::ConfigMove::Outcome]
      # @raise [OpenLanes::Error] when the move or the rewrite cannot be made as asked
      def call(dry_run: false)
        from = File.join(@root, Project::LEGACY_FILE)
        to = File.join(@root, Project::FILE)
        moving = File.file?(from) || File.symlink?(from)
        refuse!(from, to) if moving
        text, rewrites = rewritten(moving ? from : to)
        unless dry_run
          OpenLanes.move_directory(from, to) if moving
          File.write(to, text) unless rewrites.empty?
        end
        Outcome.new(moves: moving ? [[from, to]] : [], rewrites:, path: to)
      end

      private

      # Every refusal, decided before anything moves and under a dry run too:
      # a preview that says "would move" for a move that will fail is wrong.
      #
      # @param from [String]
      # @param to [String]
      # @return [void]
      # @raise [OpenLanes::Error]
      def refuse!(from, to)
        raise Error, symlink(from) if File.symlink?(from)

        dir = File.dirname(to)
        raise Error, "#{dir} is a file, not a folder; move it aside so #{to} can be written" if File.exist?(dir) && !File.directory?(dir)
        raise Error, "#{to} is a directory; remove it so the config file can take its place" if File.directory?(to)
        raise Error, Project.both(to, from) if File.exist?(to)
      end

      # Decided before anything moves, like every refusal: a file whose old
      # keys cannot be rewritten is left where it is, whole.
      #
      # @param path [String] the file as it stands now
      # @return [Array(String, Array<OpenLanes::Config::Legacy::Change>)]
      # @raise [OpenLanes::Error]
      def rewritten(path)
        return [nil, []] unless File.file?(path)

        Config::Legacy.rewrite(File.read(path, encoding: "UTF-8"), path:)
      end

      # A relative link moved one folder down points at nothing, and a
      # project whose config file cannot be read runs on defaults, silently.
      #
      # @param from [String]
      # @return [String]
      def symlink(from)
        "#{from} is a symbolic link; replace it with the file it points to, " \
          "then run `#{Project::MOVE_COMMAND}` again"
      end
    end
  end
end
