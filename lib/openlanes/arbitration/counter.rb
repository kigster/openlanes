# frozen_string_literal: true

module OpenLanes
  module Arbitration
    # How many times a plan has been rejected toward `merge.max_rejections`
    # (M6): staff-reviewer's and verifier's `rejected` signatures, every
    # send-back the harness made itself ({SENT_BACK}), plus every
    # `passed_check/too_lenient` ruling (a pass the arbitrator turned into a
    # rejection), counted since the last `cap` ruling, so a plan sent back
    # after `go` starts a fresh count.
    #
    # Reviewers rejecting in one review round are one rejection (plan 031,
    # D10a): three reviewers on one pull request would otherwise spend the
    # whole cap in a single round.
    #
    # A review round is read from the reviewers' stages, not from their
    # ledger lines ({#judged}).
    #
    # A rejection is skipped when an `appeal` ruling after it struck its
    # findings and left none critical: a rejection with nothing left in it
    # is not one. Derived every time, never stored: a count kept beside the
    # ledger is a second answer to one question.
    class Counter
      # A judge's note that means a rejection: `rejected`, `rejected 1/2`
      # (staff-reviewer) or `rejected: …` (the harness signing for verifier). Anchored:
      # an approving note that says "nothing to reject" is not a rejection.
      REJECTION = %r{\Arejected(?=\z|[\s:/])}i

      # A send-back no judge signed: the harness returned the plan to its
      # builders itself (a passing review refused while CI is red, red CI or
      # a conflict after a rebase, a setup gap verification found). It
      # counts whoever's round it is signed on. Uncounted, such a send-back
      # had no limit: builder and reviewer took turns for as long as the
      # cause stood, and the arbitrator was never asked.
      SENT_BACK = /\Asent back:.*signed by harness\z/im

      # Who signs a send-back that is nobody's round: the name the harness
      # sends its mail under.
      HARNESS = "openlanes"

      # @param why [String] what sent the plan back; its first line is kept
      # @return [String] the note the harness signs a send-back with
      def self.sent_back(why) = "sent back: #{why.lines.first.to_s.strip.sub(/[.:]\z/, "")}; signed by harness"

      # @param agents [OpenLanes::Agents::Registry] the judges are the
      #   agents in the `review` and `verification` phases
      def initialize(agents:)
        @agents = agents
      end

      # One rejection that counts.
      #
      # @!attribute [r] at
      #   @return [Time]
      # @!attribute [r] by
      #   @return [String] who signed it: the reviewers of a review round,
      #     verifier, or the harness
      # @!attribute [r] note
      #   @return [String] what was signed
      Rejection = Data.define(:at, :by, :note)

      # @param plan [OpenLanes::Plans::Subject]
      # @return [Integer]
      def call(plan)
        _, current = since_cap(plan)
        rejections(plan).size + current.count { it["kind"] == "passed_check" && it["outcome"] == "too_lenient" }
      end

      # What {#call} counted, less the rulings: each rejection since the
      # last `cap` ruling that no appeal voided. The arbitrator is shown
      # these, and so is the person a capped plan is blocked for.
      #
      # @param plan [OpenLanes::Plans::Subject]
      # @return [Array<Rejection>] oldest first
      def rejections(plan)
        since, current = since_cap(plan)
        counted = judged(plan).select { since.nil? || it.at > since }
        voided = voids(current, counted)
        counted.reject.with_index { |_, index| voided.include?(index) }
      end

      private

      # @return [Array(Time, Array<Hash>)] when the last `cap` ruling was
      #   made, nil when none was, and the rulings since
      def since_cap(plan)
        rulings = Plans::PlanState.for(plan.feature.path).rulings
        since = rulings.select { it["kind"] == "cap" }.map { time(it) }.max
        [since, rulings.select { since.nil? || time(it) > since }]
      end

      # A review round that rejected is one rejection, read from the
      # reviewers' stages in `state.json`: the engine writes a verdict there
      # as it settles the round, whatever the ledger looks like. Counted
      # from ledger lines, a reviewer that rewrote its one line on every
      # visit was one rejection for ever, and the cap was never reached.
      # A ledger line saying what a stage already says is that stage's
      # line. Every other line that counts (verifier's, the harness's own,
      # one from before verdicts were recorded) is a rejection by itself.
      #
      # A pre-upgrade line with the same agent, round and note as a later
      # staged round is dropped with that stage: telling them apart by time
      # double-counted every round whose ledger was signed with a clock
      # behind `started_at`. Left as is; it only undercounts plans that
      # span the upgrade.
      #
      # @param plan [OpenLanes::Plans::Subject]
      # @return [Array<Rejection>] oldest first
      def judged(plan)
        lines = lines_of(plan)
        stages = Plans::PlanState.for(plan.feature.path).stages.select { it["review"] && it["verdict"].to_s.strip.match?(REJECTION) }
        staged = stages.to_set { key_of(it) }
        loose = lines.reject { staged.include?([it.agent, it.round, it.note]) }.uniq { occasion(it) }
        (reviews(stages, lines) + loose.map { Rejection.new(at: it.at, by: it.agent, note: it.note.to_s) }).sort_by(&:at)
      end

      # @return [Array<OpenLanes::Plans::Ledger::Entry>] the lines that count, oldest first
      def lines_of(plan)
        judges = @agents.all.select { %w[review verification].include?(it.phase.to_s) }
        names = judges.map(&:name)
        Plans::Ledger.read(plan.feature.path, judges.flat_map(&:ledger).uniq).entries
                     .select { it.completed? && counts?(it, names) }
                     .sort_by(&:at)
      end

      # Reviewers rejecting in one review round are one rejection.
      #
      # @param stages [Array<Hash>] the stages whose verdict is a rejection
      # @param lines [Array<OpenLanes::Plans::Ledger::Entry>]
      # @return [Array<Rejection>]
      def reviews(stages, lines)
        signed = lines.group_by { [it.agent, it.round, it.note] }
        stages.group_by { it["review"] }.values.map do |round|
          Rejection.new(at:   round.map { settled_at(it, signed) }.min,
            by:   round.map { it["agent"] }.uniq.join(", "),
            note: round.map { it["verdict"].to_s.strip }.uniq.join("; "))
        end
      end

      # When a stage's round ran. A stage written without its times (by an
      # older release, or by hand) is dated by its ledger line: the first
      # such stage by the first such line, and so on.
      #
      # @return [Time]
      def settled_at(stage, signed)
        at = stage["finished_at"] || stage["started_at"]
        return Time.iso8601(at) if at

        lines = signed[key_of(stage)].to_a
        (lines.size > 1 ? lines.shift : lines.first)&.at || Time.at(0)
      end

      # @return [Array] what a stage and its ledger line have in common
      def key_of(stage) = [stage["agent"], stage["round"], stage["verdict"]]

      # What makes a rejection outside a review round one rejection. A
      # judge's is folded with the same note signed within the minute. The
      # harness's send-backs each stand alone: every one carries the same
      # note, and two in a minute, folded, kept the count below the cap.
      def occasion(entry)
        return [entry.file, entry.line] if entry.note.to_s.strip.match?(SENT_BACK)

        [entry.agent, entry.note, entry.at.to_i / 60]
      end

      # @return [Boolean] a judge's rejection, or the harness's own send-back
      def counts?(entry, judges)
        note = entry.note.to_s.strip
        note.match?(SENT_BACK) || (judges.include?(entry.agent) && note.match?(REJECTION))
      end

      # Each fully struck appeal voids the latest rejection before it that
      # no earlier appeal voided.
      #
      # @param rulings [Array<Hash>]
      # @param rejections [Array<Rejection>]
      # @return [Array<Integer>] the indexes of the voided
      def voids(rulings, rejections)
        void = []
        rulings.select { it["kind"] == "appeal" && it["outcome"] == "struck" && Array(it.dig("findings", "critical")).empty? }
               .each do |ruling|
                 at = time(ruling)
                 hit = rejections.each_index.select { rejections[it].at <= at && !void.include?(it) }.last
                 void << hit if hit
               end
        void
      end

      # @param ruling [Hash]
      # @return [Time]
      def time(ruling) = Time.iso8601(ruling["at"])
    end
  end
end
