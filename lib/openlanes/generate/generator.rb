# frozen_string_literal: true

require "tmpdir"

module OpenLanes
  module Generate
    # Appends one plan per open issue that no plan stands for yet.
    #
    # Each plan is made the way `openlanes create --from FILE --no-draft`
    # makes one, so it takes the next free number after every plan already
    # here (the inactive subfolders included), and its spec.md opens with the
    # issue's own words. The issue is then claimed in the frontmatter, as
    # `issue:` (its url) and `issue-key:` (its reference, which survives a
    # rename that changes the url), and the claim is read back: a plan that
    # cannot show its claim would be appended again by the next run, so it is
    # reported as failed, naming the folder to fix.
    #
    # One issue failing never stops the others. Nothing is drafted by an
    # agent: generating thirty plans should not start thirty `claude`
    # sessions. The researcher picks them up from ⚪.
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
      # @param dry_run [Boolean]
      # @param known [OpenLanes::Generate::Known]
      def initialize(tree:, dry_run: false, known: Known.new(tree))
        @tree = tree
        @dry_run = dry_run
        @known = known
      end

      # @param issues [Array<OpenLanes::Generate::OpenIssue>] as a source read them
      # @return [Array<OpenLanes::Generate::Generator::Result>] one per issue, in the same order
      def call(issues) = issues.map { |issue| generate(issue) }

      private

      # @param issue [OpenLanes::Generate::OpenIssue]
      # @return [OpenLanes::Generate::Generator::Result]
      def generate(issue)
        return failed(issue, "the tracker gave no url, so no plan could claim it") if issue.url.strip.empty?
        return Result.new(issue:, outcome: :known, detail: nil) if @known.include?(issue)
        return Result.new(issue:, outcome: :pending, detail: nil) if @dry_run

        create(issue).tap { @known.add(issue) if it.outcome == :created }
      rescue StandardError => e
        failed(issue, "#{e.class}: #{e.message}")
      end

      # @param issue [OpenLanes::Generate::OpenIssue]
      # @return [OpenLanes::Generate::Generator::Result]
      def create(issue)
        Dir.mktmpdir("openlanes-generate") do |scratch|
          seed = File.join(scratch, "issue.md")
          File.write(seed, issue.seed)
          Lifecycle.create_plan(dir: @tree.dir, from: seed, draft: false).call([]).either(
            ->(created) { claim(created.path, issue) },
            ->(refusal) { failed(issue, refusal.message) }
          )
        end
      end

      # @param path [String] the new plan folder
      # @param issue [OpenLanes::Generate::OpenIssue]
      # @return [OpenLanes::Generate::Generator::Result]
      def claim(path, issue)
        folder = File.basename(path)
        Lifecycle.brief(path:, title: issue.title, root: File.dirname(path, 2))
                 .stamp!(Known::URL_KEY => issue.url, Known::REFERENCE_KEY => issue.reference)
        return Result.new(issue:, outcome: :created, detail: folder) if Known.claimed_by?(path, issue)

        failed(issue,
          "created #{folder}, but could not record the issue in its spec.md; " \
          "add `#{Known::URL_KEY}: #{issue.url}` to its frontmatter, or the next run appends it again")
      end

      # @param issue [OpenLanes::Generate::OpenIssue]
      # @param why [String]
      # @return [OpenLanes::Generate::Generator::Result]
      def failed(issue, why) = Result.new(issue:, outcome: :failed, detail: why.tr("\n", " ").squeeze(" ").strip)
    end
  end
end
