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
        # A round is concluded on what GitHub says at that moment, and on
        # nothing GitHub did not say ({Reviews::Conclusion}): a pull request
        # that could not be read stays held, one a person labelled
        # `review-rejected` goes back as under red CI, and one that got a new
        # head has its review read again, as after a person's `/restart`,
        # once CI has answered for that head.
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
          # for the pull request once ({Vcs::GitHub#standing}), and a tick
          # comes far more often than a build changes ({Vcs::CiWatch::TTL}).
          PACE = Vcs::CiWatch::TTL

          # @param desk [Desk]
          # @param approval [Approval] takes a round CI let through onward
          # @param reopening [Reopening] opens a round given on another head again
          def initialize(desk, approval:, reopening:)
            super(desk)
            @approval = approval
            @reopening = reopening
            @pace = Hash.new { |paces, ordinal| paces[ordinal] = Steps::Interval.new(PACE) }
            @notes = Notes.new(desk)
            @parked = Set.new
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
            held = runner.reviews.held(subject) or return forget(ordinal)
            return @notes.closed(ordinal, held) if held.closed?
            return if parked?(ordinal, subject)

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
            return @notes.waiting(ordinal, decision, stalled: reviews.stalled?(held)) if decision.held?

            return concluded(ordinal, subject, held, decision) unless decision.reopened?

            forget(ordinal)
            @reopening.call(ordinal, subject, decision)
          end

          def concluded(ordinal, subject, held, decision)
            note = decision.approved? ? approved(ordinal, subject, held) : sent_back(ordinal, subject, held, decision)
            return park(ordinal, decision) if note.nil?

            done(ordinal, "#{decision.note}; #{note}")
          end

          def done(ordinal, note)
            forget(ordinal)
            UI.log(note, plan: ordinal)
            wake!
          end

          # @return [String]
          def approved(ordinal, subject, held)
            outcome = @approval.settle(subject, round: held.round)
            finished_plans.delete(ordinal) if outcome.to
            outcome.note
          end

          # The round came to a rejection after all: CI came back red under
          # it, or a person labelled the pull request `review-rejected`.
          # Signed after the folder moved, never before and never on a
          # refused move: signed on the stuck path it would repeat every
          # {PACE}, and a plan that stayed 👀 would count toward the cap.
          #
          # @return [String, nil] nil when the folder may not go back
          def sent_back(ordinal, subject, held, decision)
            machine = subject.machine
            return nil unless machine.may?(:rejected)

            machine.promote!(:rejected)
            finished_plans.delete(ordinal)
            why = decision.note.split("; rejected: ", 2).last
            OpenLanes::Arbitration.send_back!(subject, round: held.round, why:)
            "sent back"
          rescue Plans::StateMachine::Refused
            nil
          end

          # The pull request says rejected and the folder cannot follow it,
          # which is a person's to put right. Said once, and GitHub is not
          # asked about the plan again until the folder may go back: asked at
          # every {PACE}, it was relabelled `review-rejected` every minute
          # for as long as the engine ran.
          def park(ordinal, decision)
            @parked << ordinal
            @notes.stuck(ordinal, decision)
          end

          # @return [Boolean] whether the plan is still where {#park} left it
          def parked?(ordinal, subject)
            return false unless @parked.include?(ordinal)
            return true unless subject.machine.may?(:rejected)

            @parked.delete(ordinal)
            false
          end

          def forget(ordinal)
            @parked.delete(ordinal)
            @pace.delete(ordinal) if @notes.forget(ordinal)
          end
        end
      end
    end
  end
end
