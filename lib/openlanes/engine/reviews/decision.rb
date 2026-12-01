# frozen_string_literal: true

module OpenLanes
  module Engine
    class Reviews
      # What a round came to.
      #
      # @!attribute [r] verdict
      #   @return [Plans::Verdict, nil] nil while reviewers are still to report
      # @!attribute [r] pending
      #   @return [Array<String>] the reviewers still to report
      # @!attribute [r] target
      #   @return [Symbol, nil] `:approved`, `:rejected` or `:slop`; `:held`
      #     once {Reviews#conclude} found CI pending under a passing verdict;
      #     nil while pending
      # @!attribute [r] note
      #   @return [String] one line for the attempt
      Decision = Data.define(:verdict, :pending, :target, :note) do
        # The round every reviewer in +notes+ has spoken in.
        #
        # @param notes [Hash{String => String}] every reviewer's note, by name
        # @return [Decision]
        def self.of(notes)
          verdict = votes(notes)
          new(verdict:, pending: [], target: target_of(verdict, notes.values), note: "review #{verdict.names.join(" + ")}")
        end

        # @param verdict [Plans::Verdict]
        # @param notes [Array<String>]
        # @return [Symbol]
        def self.target_of(verdict, notes)
          return :approved if verdict.passing?

          notes.any? { it.match?(Decision::SLOP) } ? :slop : :rejected
        end

        # @param notes [Hash{String => String}]
        # @return [Plans::Verdict]
        def self.votes(notes) = Plans.verdict(notes.map { |name, said| Plans::Verdict.vote(agent: name, note: said) })

        # @return [Boolean]
        def pending? = !pending.empty?

        # @return [Boolean] every reviewer passed it, and CI has not answered
        def held? = target == :held

        # @param refused [Labels::Refusal] the passing label CI is not ready for
        # @return [Decision] this one, waiting for CI
        def held(refused) = with(target: :held, note: "#{note}; held: #{refused}")
      end

      # A note that sends the plan to be rewritten, not back to its builders.
      Decision::SLOP = /\A\W*slop\b/i
    end
  end
end
