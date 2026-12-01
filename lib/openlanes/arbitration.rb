# frozen_string_literal: true

module OpenLanes
  # `arbitrator` (M7, M8, M9): a read-only agent that rules on
  # the rejection cap, appeals, backend-coder-versus-frontend-coder disputes and
  # `review-passed` verdicts at `mvp`. The agent only answers with a
  # `ruling` block; reading that block, counting rejections and acting on a
  # ruling live here, so the agent never needs a write tool.
  module Arbitration
    # The agent's name, as `agents/arbitrator.md` spells it.
    AGENT = Agents::Names::ARBITRATOR

    module_function

    # @param text [String] the adapter's final text
    # @return [OpenLanes::Arbitration::Ruling]
    def ruling(text) = Ruling.parse(text)

    # @param text [String] the adapter's final text
    # @return [OpenLanes::Arbitration::TimeRuling] its answer to a request for more time
    def time_ruling(text) = TimeRuling.parse(text)

    # @param agents [OpenLanes::Agents::Registry] whose rejections count
    # @return [OpenLanes::Arbitration::Counter]
    def counter(agents:) = Counter.new(agents:)

    # Signs a send-back the harness made itself, so it counts toward
    # `merge.max_rejections` as a judge's rejection does
    # ({Counter::SENT_BACK}). Written to `state.json`, so a restarted engine
    # counts it too.
    #
    # Called once the plan has moved, never before: signed ahead of the
    # GitHub calls that send a plan back, one red CI was signed again on
    # every poll that failed, and reached the cap with the plan where it
    # was. The folder is looked up again for that reason: the move renamed it.
    #
    # Under the harness's own name unless +agent+ says whose round it was,
    # as verification's is verifier's. Signed as a reviewer, the line became
    # that reviewer's last, and its next round was read against a note that
    # is no verdict.
    #
    # @param plan [OpenLanes::Plans::Subject] as read before or after the move
    # @param why [String]
    # @param round [Integer] the round the send-back ended
    # @param agent [String]
    # @return [void]
    def send_back!(plan, why:, round: 1, agent: Counter::HARNESS)
      path = plan.feature.path
      moved = Plans::Tree.new(dir: File.dirname(path)).find(plan.feature.ordinal.to_s)
      Plans::PlanState.for(moved ? moved.feature.path : path).sign!(agent:, round:, status: "Completed", note: Counter.sent_back(why))
      nil
    end

    # Send a plan to ⭕️ with +markdown+ as its `blocked.md`. ⭕️'s invariant
    # asks for the open question before the machine lets the plan in, so the
    # file is written first; but only where the topology has the edge, and
    # it is taken back when the move is refused, so a refusal never leaves a
    # stray `blocked.md` on a plan that is not blocked.
    #
    # @param subject [OpenLanes::Plans::Subject] the plan as it stands now
    # @param markdown [String]
    # @return [Boolean] whether the plan reached ⭕️
    def block(subject, markdown)
      return false unless Plans::StateMachine.edge?(subject.status.key, :blocked)

      path = File.join(subject.feature.path, "blocked.md")
      before = File.exist?(path) ? File.read(path) : nil
      File.write(path, markdown)
      begin
        subject.machine.promote!(:blocked)
        true
      rescue Plans::StateMachine::Refused
        before ? File.write(path, before) : FileUtils.rm_f(path)
        false
      end
    end
  end
end
