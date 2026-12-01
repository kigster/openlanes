# frozen_string_literal: true

module OpenLanes
  module Engine
    class Reviews
      # The verdicts a plan's reviewers have given in its current review
      # round, as `state.json` holds them. A round is one visit to 👀: a
      # verdict counts when its `review` is the plan's `moves` now, since
      # every way out of review moves the folder.
      class Ballots
        # @param subject [Plans::Subject]
        # @param names [Array<String>] the plan's reviewers
        def initialize(subject, names)
          data = Plans::PlanState.for(subject.feature.path).read
          moves = data["moves"].to_i
          @stages = data["stages"].select { names.include?(it["agent"]) && it["verdict"] && it["review"] == moves }
        end

        # @return [Hash{String => String}] each reviewer's last verdict, by name
        def notes = @stages.to_h { [it["agent"], it["verdict"]] }

        # @return [Integer, nil] the own round of the reviewer that spoke last
        def last_round = @stages.last&.fetch("round", nil)

        # @return [Time, nil] when the last of them was at work; nil when no
        #   stage says
        def cast_at
          @stages.filter_map { it["finished_at"] || it["started_at"] }.map { Time.iso8601(it) }.max
        rescue ArgumentError
          nil
        end
      end
    end
  end
end
