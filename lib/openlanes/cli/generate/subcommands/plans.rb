# frozen_string_literal: true

module OpenLanes
  module CLI
    # `openlanes generate …`
    module Generate
      # `generate plans` — append a plan for every open issue that has none.
      #
      # Reading the tracker and writing the plans fail differently, so they
      # are told apart: a tracker that cannot be read stops the run with 69
      # before anything is written; a plan that cannot be written is one
      # failed row, the rest are still made, and the run ends with 65.
      class Plans < Base
        desc "Append a plan for each open GitHub issue or Linear issue that no plan stands for yet"

        option :source,
          aliases:  ["-s"],
          required: true,
          values:   OpenLanes::Generate::Sources::NAMES,
          desc:     "Where the issues come from"
        option :team,
          aliases: ["-t"],
          desc:    "With --source linear: the team key that prefixes its issues, e.g. TAX"
        option :limit,
          type:    :integer,
          default: OpenLanes::Generate::Sources::LIMIT,
          desc:    "Read at most this many open issues; which ones past it depends on the tracker"
        dry_run_option "Create nothing; list the plans that would be appended"

        example [
          "--source github-issues        # a plan for each open issue in this repository",
          "--source linear --team TAX    # a plan for each open top-level TAX issue",
          "-s github-issues -n           # list what would be appended"
        ]

        # @param options [Hash]
        # @return [void]
        def call(**options)
          tree = tree_for(options)
          source = build_source(options)
          issues = read(source)
          results = OpenLanes::Generate.plans(tree:, dry_run: dry_run?(options)).call(issues)

          results.each { puts it.to_row }
          report(results, source, options) unless quiet?(options)
          failed = results.count { it.outcome == :failed }
          refuse("#{failed} of #{results.size} issues got no plan; see the rows marked failed.", 65) if failed.positive?
        end

        private

        # @param options [Hash]
        # @return [#issues, #label]
        def build_source(options)
          name = options.fetch(:source)
          refuse("--team names a Linear team; --source #{name} does not take one.", 64) if options[:team] && name != "linear"

          OpenLanes::Generate.source(name, team: options[:team], limit: limit(options))
        rescue OpenLanes::Error => e
          refuse(e.message, 64)
        end

        # @param options [Hash]
        # @return [Integer]
        def limit(options)
          value = Integer(options.fetch(:limit, OpenLanes::Generate::Sources::LIMIT), exception: false)
          return value if value&.positive?

          refuse("--limit must be a whole number above zero, not #{options[:limit].inspect}.", 64)
        end

        # @param source [#issues, #label]
        # @return [Array<OpenLanes::Generate::OpenIssue>]
        def read(source)
          source.issues
        rescue OpenLanes::Error => e
          refuse("Could not read #{source.label}:\n#{e.message}", 69)
        end

        # @param results [Array<OpenLanes::Generate::Generator::Result>]
        # @param source [#label]
        # @param options [Hash]
        # @return [void]
        def report(results, source, options)
          results.each { say(line(it)) }
          summarize(results.map(&:outcome).tally, source, options)
        end

        # A run where nothing was made and something failed gets no summary
        # line: the failure the command exits with is the summary.
        #
        # @param counts [Hash{Symbol => Integer}] results by outcome
        # @param source [#label]
        # @param options [Hash]
        # @return [void]
        def summarize(counts, source, options)
          fresh = counts.fetch(:created, 0) + counts.fetch(:pending, 0)
          if dry_run?(options)
            dry_run_footer(fresh, "plan#{"s" unless fresh == 1}")
          elsif fresh.positive?
            success("Appended #{fresh} plan#{"s" unless fresh == 1} from #{source.label}.\n" \
                    "Next: read each spec.md, then hand off to #{OpenLanes::Agents::Names::RESEARCHER}.")
          elsif counts.empty? || counts.keys == [:known]
            success("Every open issue in #{source.label} already has a plan.")
          end
        end

        # @param result [OpenLanes::Generate::Generator::Result]
        # @return [String]
        def line(result)
          case result.outcome
          when :created then "#{result.issue} → #{result.detail}"
          when :pending then "#{result.issue} → #{paint("would be appended", :yellow)}"
          when :known then paint("#{result.issue}: already has a plan", :bright_black)
          else "#{result.issue}: #{paint(result.detail.to_s, :red)}"
          end
        end
      end
    end
  end
end
