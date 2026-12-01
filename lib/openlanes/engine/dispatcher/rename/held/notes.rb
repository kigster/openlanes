# frozen_string_literal: true

module OpenLanes
  module Engine
    class Dispatcher
      class Rename < Step
        class Held < Step
          # What is said about a held round: once when it changes, in the
          # log, and for as long as it lasts on the run's idle line, where a
          # plan nobody is working would otherwise read as "nothing to do".
          class Notes < Step
            # @param desk [Desk]
            def initialize(desk)
              super
              @waiting = Set.new
            end

            # @param ordinal [String]
            # @param decision [OpenLanes::Engine::Reviews::Decision] held
            # @param stalled [Boolean] whether CI is past `ci_pending_hours`
            # @return [void]
            def waiting(ordinal, decision, stalled:)
              label = decision.verdict.names.join(" + ")
              reason = decision.reason
              return say(ordinal, "👀 review passed; #{reason}, so #{label} waits", level: :warn) unless reason.pending?
              return say(ordinal, "👀 review passed; waiting on CI before #{label} goes on", level: :info) unless stalled

              say(ordinal,
                "👀 review passed, and CI has been pending for more than ci_pending_hours (#{Config::FILE}); " \
                "re-run or cancel the stuck checks on GitHub, and #{label} goes on once CI settles",
                level: :warn)
            end

            # Every pull request of the plan was closed under a passing
            # review. The pull request watch discards such a plan when it
            # sees the close on GitHub; one recorded any other way stays 👀,
            # and is at least said.
            #
            # @param ordinal [String]
            # @param held [OpenLanes::Engine::Reviews::Hold::Held]
            # @return [void]
            def closed(ordinal, held)
              pulls = held.closed.map { "##{it.delete("#")}" }.join(", ")
              verb = held.closed.one? ? "is" : "are"
              say(ordinal, "👀 review passed, but #{pulls} #{verb} closed: nothing to label, and the plan stays 👀 until a pull request is open", level: :warn)
            end

            # @param ordinal [String]
            # @param decision [OpenLanes::Engine::Reviews::Decision] rejected
            # @return [void]
            def stuck(ordinal, decision) = say(ordinal, "#{decision.note}; 🔴 is not justified, so the plan stays 👀", level: :warn)

            # Only what this step put on the idle line comes off it: a plan
            # at 🧪 has a wait of its own there, which is {Rulings}'s.
            #
            # @param ordinal [String]
            # @return [Boolean] whether anything had been said
            def forget(ordinal)
              return false unless @waiting.delete?(ordinal)

              verifying.delete(ordinal)
              said_verifying.delete(ordinal)
              true
            end

            private

            def say(ordinal, note, level:)
              @waiting << ordinal
              verifying[ordinal] = note
              return if said_verifying[ordinal] == note

              said_verifying[ordinal] = note
              UI.log(note, level:, plan: ordinal)
            end
          end
        end
      end
    end
  end
end
