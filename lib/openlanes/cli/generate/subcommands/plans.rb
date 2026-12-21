# frozen_string_literal: true

module OpenLanes
  module CLI
    # `openlanes generate …`
    module Generate
      # `generate plans` — append a plan for every open issue that has none.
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
          desc:    "Read at most this many open issues; past it, the newest are read"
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
          results = read(tree, source, options)

          results.each { puts it.to_row }
          report(results, source, options) unless quiet?(options)
          refuse("#{failures(results)} of the plans could not be created; see above.", 65) if failures(results).positive?
        end

        private

        # @param options [Hash]
        # @return [#issues, #label]
        def build_source(options)
          OpenLanes::Generate.source(options.fetch(:source), team: options[:team], limit: Integer(options[:limit]))
        rescue OpenLanes::Error => e
          refuse(e.message, 64)
        end

        # @param tree [OpenLanes::Plans::Tree]
        # @param source [#issues, #label]
        # @param options [Hash]
        # @return [Array<OpenLanes::Generate::Generator::Result>]
        def read(tree, source, options)
          OpenLanes::Generate.plans(tree:, source:, dry_run: dry_run?(options)).call
        rescue OpenLanes::Error => e
          refuse("Could not read #{source.label}:\n#{e.message}", 69)
        end

        # @param results [Array<OpenLanes::Generate::Generator::Result>]
        # @param source [#label]
        # @param options [Hash]
        # @return [void]
        def report(results, source, options)
          results.each { say(line(it)) }
          fresh = results.count { %i[created pending].include?(it.outcome) }
          if fresh.zero?
            success("Every open issue in #{source.label} already has a plan.")
          elsif dry_run?(options)
            dry_run_footer(fresh, "plan#{"s" unless fresh == 1}")
          else
            success("Appended #{fresh} plan#{"s" unless fresh == 1} from #{source.label}.\n" \
                    "Next: read each spec.md, then hand off to #{OpenLanes::Agents::Names::RESEARCHER}.")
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

        # @param results [Array<OpenLanes::Generate::Generator::Result>]
        # @return [Integer]
        def failures(results) = results.count { it.outcome == :failed }
      end
    end
  end
end
