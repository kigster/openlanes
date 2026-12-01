# frozen_string_literal: true

module OpenLanes
  module Engine
    class Dispatcher
      class Rename < Step
        # Review rounds every reviewer passed while CI was still running on
        # the pull request (issue #303). Such a round is not refused: the plan
        # stays 👀, and on each later tick this asks again, until CI is green
        # and the passing label goes on, or red and the plan goes back.
        #
        # Nothing about a held round is kept here. {Reviews#held} reads it
        # off `state.json`, so an engine started while CI was still running
        # concludes the round the engine before it counted. What is kept is
        # only what was last said, and when GitHub was last asked.
        #
        # The wait has the one ceiling a wait for CI has anywhere in the
        # engine, `ci_pending_hours`, and past it does what verification
        # does: says so once, as a warning, and goes on waiting. Nothing
        # sensible follows from giving up, since a rebuild would throw away a
        # review that passed over a check somebody has to re-run or cancel.
        class Held < Step
          # Seconds between two tries at one round. Concluding asks GitHub
          # for the pull request's labels and checks, and a tick comes far
          # more often than a build changes ({Vcs::CiWatch::TTL}).
          PACE = Vcs::CiWatch::TTL

          # @param desk [Desk]
          # @param approval [Approval] takes a round CI let through onward
          def initialize(desk, approval:)
            super(desk)
            @approval = approval
            @pace = Hash.new { |paces, ordinal| paces[ordinal] = Steps::Interval.new(PACE) }
            @waiting = Set.new
          end

          # One pass over the plans nothing else is touching.
          #
          # @return [void]
          def call
            return if runner.dry_run?

            busy = untouchable
            runner.in_scope.each do |subject|
              ordinal = subject.feature.ordinal.to_s
              look(ordinal, subject) unless busy.include?(ordinal)
            end
          end

          private

          # The tree the run holds answers whether there is anything to ask,
          # every tick; GitHub is asked at {PACE}.
          def look(ordinal, subject)
            return forget(ordinal) unless runner.reviews.held(subject)

            conclude(ordinal) if @pace[ordinal].due?
          rescue OpenLanes::Error => e
            UI.log("review not concluded: #{e.message.lines.first.to_s.strip}", level: :warn, plan: ordinal)
          end

          # On the plan read fresh, since a rename is about to follow from it.
          def conclude(ordinal)
            reviews = runner.reviews
            subject = fresh_by(ordinal)
            held = subject && reviews.held(subject) or return forget(ordinal)
            decision = reviews.conclude(subject, held.decision)
            decision.held? ? waits(ordinal, held, decision) : concluded(ordinal, subject, held, decision)
          end

          def concluded(ordinal, subject, held, decision)
            note = decision.target == :approved ? approved(ordinal, subject, held) : sent_back(ordinal, subject)
            return stuck(ordinal, decision.note) if note.nil?

            forget(ordinal)
            UI.log("#{decision.note}; #{note}", plan: ordinal)
            wake!
          end

          # @return [String]
          def approved(ordinal, subject, held)
            outcome = @approval.settle(subject, round: held.round)
            finished_plans.delete(ordinal) if outcome.to
            outcome.note
          end

          # CI came back red under a passing review: the reviewers judged
          # code CI has failed, and {Reviews#conclude} has labelled it so.
          #
          # @return [String, nil] nil when the folder may not go back
          def sent_back(ordinal, subject)
            machine = subject.machine
            return nil unless machine.may?(:rejected)

            machine.promote!(:rejected)
            finished_plans.delete(ordinal)
            "sent back"
          end

          # Said when it changes, and kept on the run's idle line while it lasts.
          def waits(ordinal, held, decision)
            stalled = runner.reviews.stalled?(held)
            label = decision.verdict.names.join(" + ")
            note = "👀 review passed; waiting on CI before #{label} goes on"
            if stalled
              note = "👀 review passed, and CI has been pending for more than ci_pending_hours (#{Config::FILE}); " \
                     "re-run or cancel the stuck checks on GitHub, and #{label} goes on once CI settles"
            end
            say(ordinal, note, level: stalled ? :warn : :info)
          end

          # The pull request says rejected and the folder cannot follow it:
          # a person's to put right, and asked again at the next try.
          def stuck(ordinal, note) = say(ordinal, "#{note}; 🔴 is not justified, so the plan stays 👀", level: :warn)

          def say(ordinal, note, level:)
            @waiting << ordinal
            verifying[ordinal] = note
            return if said_verifying[ordinal] == note

            said_verifying[ordinal] = note
            UI.log(note, level:, plan: ordinal)
          end

          # Only what this step put on the idle line comes off it: a plan at
          # 🧪 has a wait of its own there, which is {Rulings}'s.
          def forget(ordinal)
            return unless @waiting.delete?(ordinal)

            @pace.delete(ordinal)
            verifying.delete(ordinal)
            said_verifying.delete(ordinal)
          end
        end
      end
    end
  end
end
