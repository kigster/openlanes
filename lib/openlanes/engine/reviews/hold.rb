# frozen_string_literal: true

module OpenLanes
  module Engine
    class Reviews
      # Finds the passing round a plan is held on (issue #303), from what is
      # on disk and nothing else, so an engine started after the verdict
      # finds it as the one that counted it does.
      #
      # A round is held when every reviewer it needs has a verdict in this
      # visit to 👀, together they pass, and nothing concluded it. Concluding
      # either moves the folder, which starts another visit, or records the
      # approval the plan finishes 👀 with ({Plans::PlanState#finished}).
      class Hold
        # A passing round nobody has concluded yet.
        #
        # @!attribute [r] decision
        #   @return [Decision] passing, as {Reviews#decide} gave it
        # @!attribute [r] since
        #   @return [Time, nil] when its last reviewer was at work, which is
        #     when the wait began; nil when no stage says
        # @!attribute [r] round
        #   @return [Integer] the last reviewer's own round
        Held = Data.define(:decision, :since, :round) do
          # @param now [Time]
          # @param limit [Numeric] seconds, see {Config#ci_pending_limit}
          # @return [Boolean] whether CI has kept it waiting longer than that
          def stalled?(now, limit) = !since.nil? && now - since > limit
        end

        # @param reviews [Reviews] asked who reviews the plan, and in which pass
        def initialize(reviews)
          @reviews = reviews
        end

        # @param subject [Plans::Subject]
        # @return [Held, nil] nil when the plan waits on nothing of the kind
        def call(subject)
          return nil unless subject.status.key == STATE && Plans::PlanState.for(subject.feature.path).finished.nil?

          reviewers = @reviews.reviewers(subject)
          ballots = Ballots.new(subject, reviewers.map(&:name))
          notes = ballots.notes
          return nil unless complete?(subject, reviewers, notes)

          decision = Decision.of(notes)
          Held.new(decision:, since: ballots.cast_at, round: ballots.last_round.to_i) if decision.target == :approved
        end

        private

        # The first pass in full, then whoever of the later ones the round
        # needs ({Reviews#stage_two}), which is nobody until the first passed.
        #
        # @return [Boolean]
        def complete?(subject, reviewers, notes)
          first = reviewers.select { it.review_stage == 1 }.map(&:name)
          return false if notes.empty? || !(first - notes.keys).empty?

          (@reviews.stage_two(subject, notes).map(&:name) - notes.keys).empty?
        end
      end
    end
  end
end
