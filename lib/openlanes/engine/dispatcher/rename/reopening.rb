# frozen_string_literal: true

module OpenLanes
  module Engine
    class Dispatcher
      class Rename < Step
        # A review round whose verdicts were given on another head than the
        # pull request has now, opened again: nobody's round counts any
        # more, on disk or in this run, and the reviewers start over on the
        # new head ({Reviews#reopen!}). It costs a whole round of reviewers,
        # so it is said as a warning.
        class Reopening < Step
          # @param ordinal [String]
          # @param subject [OpenLanes::Plans::Subject]
          # @param decision [OpenLanes::Engine::Reviews::Decision] reopened
          # @return [String] what was logged
          def call(ordinal, subject, decision)
            runner.reviews.reopen!(subject)
            forget_plan(ordinal)
            note = "#{decision.note}; reviewed again"
            UI.log(note, level: :warn, plan: ordinal)
            wake!
            note
          end
        end
      end
    end
  end
end
