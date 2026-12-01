# frozen_string_literal: true

module OpenLanes
  module Engine
    class Dispatcher
      class Rename < Step
        # staff-reviewer approved. Into 🧪 when the run verifies and the pull
        # request carries a verdict that goes on to verification; otherwise the
        # plan is finished at 👀, as it was before verifier existed. A 🔴 or,
        # under `standard`, a 🟡 after the hand-off is the hand-off's own
        # send-back, signed as one so the ledger does not call a return to 🟡
        # "approved".
        class Approval < Step
          # What an approval did to the plan.
          #
          # @!attribute [r] to
          #   @return [Symbol, nil] the state the hand-off moved it to; nil
          #     when it finished at 👀
          # @!attribute [r] note
          #   @return [String] what happened, for the attempt or the log
          Outcome = Data.define(:to, :note)

          # @param round [Completed]
          # @return [OpenLanes::Engine::Runner::Attempt]
          def call(round)
            outcome = settle(round.subject, round: round.job.task.round)
            attempt = round.base.with(status: "Completed", note: "#{round.base.note}; #{outcome.note}")
            outcome.to ? attempt.with(to: outcome.to) : attempt
          end

          # The approval itself, with no round to hang it on: a verdict held
          # for CI is applied ticks, or an engine, after the reviewer that
          # completed it has gone ({Held}).
          #
          # @param subject [OpenLanes::Plans::Subject] read fresh
          # @param round [Integer] the approving reviewer's own round
          # @return [Outcome]
          def settle(subject, round:)
            ordinal = subject.feature.ordinal.to_s
            record(subject, ordinal, round)
            said = runner.verification&.hand_off(subject)
            now = fresh_by(ordinal)&.status&.key
            return Outcome.new(to: now, note: "#{now == :verifying ? "approved" : "sent back"}, #{said}") if %i[verifying rejected building].include?(now)

            finished_plans << ordinal
            finish(subject, "approved")
            Outcome.new(to: nil, note: "approved, awaiting merge#{"; #{said}" if said}")
          end

          private

          # The approval goes into the event log as the `pr_reviewed` a
          # person's rejection is recorded as, or the report would count
          # reviews from rejections alone. Keyed by the round, so a PR approved
          # again after a fix cycle is a second review, and a restarted round
          # noticing the same signing is not. A plan with no open pull request
          # has nothing to count it against.
          def record(subject, ordinal, round)
            pull = subject.pull_requests.find(&:open?) or return
            number = pull.number.to_s.delete("#").to_i
            runner.events.record(:pr_reviewed,
              plan:    ordinal,
              seq:     [number, "approved", round],
              once:    true,
              number:,
              verdict: "approved")
          end
        end
      end
    end
  end
end
