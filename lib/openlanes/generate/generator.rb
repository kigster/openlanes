# frozen_string_literal: true

require "tmpdir"

module OpenLanes
  module Generate
    # Appends one plan per open issue that no plan stands for yet.
    #
    # Each plan is made the way `openlanes create --from FILE --no-draft`
    # makes one, so it takes the next free number after every plan already
    # here (the inactive subfolders included), and its spec.md opens with the
    # issue's own words. The issue's url is then stamped into the frontmatter
    # as `issue:`, which is how the next run knows to leave it alone.
    #
    # Nothing is drafted by an agent: generating thirty plans should not
    # start thirty `claude` sessions. The researcher picks them up from ⚪.
    class Generator
      # What happened to one issue.
      #
      # @!attribute [r] issue
      #   @return [OpenLanes::Generate::OpenIssue]
      # @!attribute [r] outcome
      #   @return [Symbol] :created, :pending (a dry run would create it),
      #     :known (a plan already stands for it) or :failed
      # @!attribute [r] detail
      #   @return [String, nil] the new folder, or why it failed
      Result = Data.define(:issue, :outcome, :detail) do
        # @return [String] one tab-separated row for STDOUT
        def to_row = [outcome, issue.reference, issue.url, detail].join("\t")
      end

      # @param tree [OpenLanes::Plans::Tree]
      # @param source [#issues]
      # @param dry_run [Boolean]
      # @param known [OpenLanes::Generate::Known]
      def initialize(tree:, source:, dry_run: false, known: Known.new(tree))
        @tree = tree
        @source = source
        @dry_run = dry_run
        @known = known
      end

      # @return [Array<OpenLanes::Generate::Generator::Result>] one per issue, in source order
      # @raise [OpenLanes::Error] when the source cannot be read
      def call = @source.issues.map { |issue| generate(issue) }

      private

      # @param issue [OpenLanes::Generate::OpenIssue]
      # @return [OpenLanes::Generate::Generator::Result]
      def generate(issue)
        return Result.new(issue:, outcome: :known, detail: nil) if @known.include?(issue)
        return Result.new(issue:, outcome: :pending, detail: nil) if @dry_run

        @known.add(issue)
        create(issue)
      end

      # @param issue [OpenLanes::Generate::OpenIssue]
      # @return [OpenLanes::Generate::Generator::Result]
      def create(issue)
        Dir.mktmpdir("openlanes-generate") do |scratch|
          seed = File.join(scratch, "issue.md")
          File.write(seed, issue.seed)
          Lifecycle.create_plan(dir: @tree.dir, from: seed, draft: false).call([]).either(
            ->(created) { Result.new(issue:, outcome: :created, detail: stamp(created, issue)) },
            ->(refusal) { Result.new(issue:, outcome: :failed, detail: refusal.message.tr("\n", " ")) }
          )
        end
      end

      # @param created [OpenLanes::Lifecycle::CreateWorkflow::Created]
      # @param issue [OpenLanes::Generate::OpenIssue]
      # @return [String] the new folder's name
      def stamp(created, issue)
        Lifecycle.brief(path: created.path, title: issue.title, root: File.dirname(created.path, 2))
                 .stamp!("issue" => issue.url)
        File.basename(created.path)
      end
    end
  end
end
