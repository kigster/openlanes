# frozen_string_literal: true

module OpenLanes
  module Engine
    class Reviews
      # Finds the passing round a plan is held on (issue #303), from what is
      # on disk and nothing else, so an engine started after the verdict
      # finds it as the one that counted it does.
      #
      # A round is held when every reviewer it needs has a verdict in the
      # round that is open now ({Ballots}), together they pass, and nothing
      # concluded it. Concluding either moves the folder, which starts
      # another visit, or records the approval the plan finishes 👀 with
      # ({Plans::PlanState#finished}).
      #
      # A plan whose pull requests were all closed has no reviewers any
      # more, since a reviewer is routed to a pull request it can read
      # ({Agents::Routing.reviewable?}). Its passing verdicts are found all
      # the same, by who gave them, and answered as a hold on nothing: such
      # a plan once dropped out of every list without a word.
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
        # @!attribute [r] heads
        #   @return [Array<Hash{String => String}, nil>] see {Ballots#heads}
        # @!attribute [r] closed
        #   @return [Array<String>] the pull requests, when none is open any
        #     more and none merged: there is nothing to say the verdict on
        Held = Data.define(:decision, :since, :round, :heads, :closed) do
          def initialize(heads: [], closed: [], **rest) = super

          # @return [Boolean]
          def closed? = !closed.empty?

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

          pulls = subject.pull_requests
          return orphaned(subject, pulls) if pulls.none?(&:open?)

          reviewers = @reviews.reviewers(subject)
          ballots = Ballots.new(subject, reviewers.map(&:name))
          held(ballots) if complete?(subject, reviewers, ballots.notes)
        end

        private

        # @return [Held, nil] nil unless the verdicts pass
        def held(ballots, closed: [])
          decision = Decision.of(ballots.notes)
          return nil unless decision.approved?

          Held.new(decision:, since: ballots.cast_at, round: ballots.last_round.to_i, heads: ballots.heads, closed:)
        end

        # A merged pull request is the resync's to archive, and a plan that
        # never had one was never reviewed.
        #
        # @return [Held, nil]
        def orphaned(subject, pulls)
          return nil if pulls.empty? || pulls.any?(&:merged?)

          ballots = Ballots.new(subject)
          held(ballots, closed: pulls.map { it.number.to_s }) unless ballots.notes.empty?
        end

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
