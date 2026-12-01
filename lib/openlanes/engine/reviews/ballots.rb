# frozen_string_literal: true

module OpenLanes
  module Engine
    class Reviews
      # The verdicts a plan's reviewers have given in the review round that
      # is open now, as `state.json` holds them.
      #
      # A round belongs to one visit to 👀: a verdict counts when its
      # `review` is the plan's `moves` now, since every way out of review
      # moves the folder. Within a visit a round can be opened again, by a
      # person's `/restart` or by a new head under a held verdict
      # ({Dispatcher::Rename::Held}), and nothing moves the folder then. The
      # stages say so themselves: they are kept in dispatch order, so a
      # reviewer dispatched again after its own verdict is reading the pull
      # request a second time, and the verdicts from before that dispatch
      # were given in a round that is over. They once still counted, and a
      # reviewer that died in the second reading left a plan to be concluded
      # on the first.
      #
      # A stage the harness took back (`handed_back`) holds no verdict.
      class Ballots
        # @param subject [Plans::Subject]
        # @param names [Array<String>, nil] the plan's reviewers; nil takes
        #   everybody who gave a verdict in this visit, for a plan whose
        #   reviewers cannot be routed any more
        def initialize(subject, names = nil)
          data = Plans::PlanState.for(subject.feature.path).read
          @moves = data["moves"].to_i
          stages = data["stages"]
          first = stages.index { cast?(it) }
          names ||= stages.select { cast?(it) }.map { it["agent"] }
          @stages = first ? open_round(stages[first..].select { names.include?(it["agent"]) }) : []
        end

        # @return [Hash{String => String}] each reviewer's verdict, by name
        def notes = @stages.to_h { [it["agent"], it["verdict"]] }

        # @return [Integer, nil] the own round of the reviewer dispatched last
        def last_round = @stages.last&.fetch("round", nil)

        # @return [Array<Hash{String => String}, nil>] the head of each open
        #   pull request, by number, as each verdict was given; nil for one
        #   whose head could not be read then
        def heads = @stages.map { it["heads"] }

        # @return [Time, nil] when the last of them was at work; nil when no
        #   stage says
        def cast_at
          @stages.filter_map { it["finished_at"] || it["started_at"] }.map { Time.iso8601(it) }.max
        rescue ArgumentError
          nil
        end

        private

        # @return [Boolean] whether the stage holds a verdict of this visit
        def cast?(stage) = !stage["verdict"].nil? && stage["review"] == @moves && !stage["handed_back"]

        # @param stages [Array<Hash>] the reviewers' stages since the visit's
        #   first verdict, in dispatch order
        # @return [Array<Hash>] the verdicts given since the round was last opened
        def open_round(stages)
          stages.each_with_object([]) do |stage, round|
            round.clear if round.any? { it["agent"] == stage["agent"] }
            round << stage if cast?(stage)
          end
        end
      end
    end
  end
end
