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

      # @param plan [OpenLanes::Plans::Subject]
      # @return [Integer]
      def call(plan)
        rulings = Plans::PlanState.for(plan.feature.path).rulings
        since = rulings.select { it["kind"] == "cap" }.map { time(it) }.max
        current = rulings.select { since.nil? || time(it) > since }
        rejections = judged(plan).select { since.nil? || it.at > since }
        voided = voids(current, rejections)
        (rejections.size - voided) + current.count { it["kind"] == "passed_check" && it["outcome"] == "too_lenient" }
      end

      private

      # @param plan [OpenLanes::Plans::Subject]
      # @return [Array<OpenLanes::Plans::Ledger::Entry>] rejections, oldest first
      def judged(plan)
        judges = @agents.all.select { %w[review verification].include?(it.phase.to_s) }
        files = judges.flat_map(&:ledger).uniq
        names = judges.map(&:name)
        rounds = review_rounds(plan)
        Plans::Ledger.read(plan.feature.path, files).entries
                     .select { it.completed? && counts?(it, names) }
                     .sort_by(&:at)
                     .uniq { |entry| review_of(rounds, entry) || occasion(entry) }
      end

      # The review round an entry was signed in: the agent's first line with
      # a round number and note belongs to its first such verdict, the
      # second to the second. Rounds are numbered from 1 on each visit of a
      # plan to a state, so number and note alone repeat: a reviewer saying
      # `rejected 1/2` after every fix was read as one review round, and the
      # count never reached the cap.
      #
      # @param rounds [Hash{Array => Array}] from {#review_rounds}; each
      #   list is consumed as its entries are placed
      # @return [Array, nil] nil for a rejection outside any review round
      def review_of(rounds, entry)
        reviews = rounds[[entry.agent, entry.round, entry.note]] or return nil
        [:review, reviews.size > 1 ? reviews.shift : reviews.first]
      end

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

      # The review round of each reviewer's verdict, from its stage in
      # `state.json`. A rejection with no such stage (verifier's, or one
      # signed before verdicts were recorded) is its own round.
      #
      # @param plan [OpenLanes::Plans::Subject]
      # @return [Hash{Array => Array<Integer>}] [agent, round, note] to the
      #   moves counts of the review rounds it was said in, oldest first
      def review_rounds(plan)
        Plans::PlanState.for(plan.feature.path).stages
                        .select { it["verdict"] && it["review"] }
                        .group_by { [it["agent"], it["round"], it["verdict"]] }
                        .transform_values { |stages| stages.map { it["review"] } }
      end

      # Each fully struck appeal voids the latest rejection before it that
      # no earlier appeal voided.
      #
      # @param rulings [Array<Hash>]
      # @param rejections [Array<OpenLanes::Plans::Ledger::Entry>]
      # @return [Integer]
      def voids(rulings, rejections)
        void = []
        rulings.select { it["kind"] == "appeal" && it["outcome"] == "struck" && Array(it.dig("findings", "critical")).empty? }
               .each do |ruling|
                 at = time(ruling)
                 hit = rejections.each_index.select { rejections[it].at <= at && !void.include?(it) }.last
                 void << hit if hit
               end
        void.size
      end

      # @param ruling [Hash]
      # @return [Time]
      def time(ruling) = Time.iso8601(ruling["at"])
    end
  end
end
