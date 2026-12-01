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
      #     once {Reviews#conclude} could not apply a passing verdict yet;
      #     `:reopened` when a held one was given on another head; nil while
      #     pending
      # @!attribute [r] note
      #   @return [String] one line for the attempt
      # @!attribute [r] reason
      #   @return [#to_s, nil] what a held verdict waits for: a
      #     {Labels::Refusal}, a {Labels::Unasked} or a {Labels::Gone}
      Decision = Data.define(:verdict, :pending, :target, :note, :reason) do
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

        def initialize(reason: nil, **rest) = super

        # @return [Boolean]
        def pending? = !pending.empty?

        # @return [Boolean] every reviewer passed it
        def approved? = target == :approved

        # @return [Boolean] every reviewer passed it, and it cannot be said
        #   on the pull request yet
        def held? = target == :held

        # @return [Boolean] every reviewer passed another head than the pull
        #   request has now
        def reopened? = target == :reopened

        # @param reason [#to_s] what keeps the passing label off for now
        # @return [Decision] this one, waiting for it
        def held(reason) = with(target: :held, note: "#{note}; held: #{reason}", reason:)

        # @param why [#to_s] what overruled the reviewers
        # @return [Decision] this one, as a rejection
        def rejected(why) = with(target: :rejected, note: "#{note}; rejected: #{why}")

        # @param why [#to_s]
        # @return [Decision] this one, to be reviewed again
        def reopened(why) = with(target: :reopened, note: "#{note}; #{why}")
      end

      # A note that sends the plan to be rewritten, not back to its builders.
      Decision::SLOP = /\A\W*slop\b/i
    end
  end
end
