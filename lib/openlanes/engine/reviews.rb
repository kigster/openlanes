# frozen_string_literal: true

module OpenLanes
  module Engine
    # One review round of a plan's pull request: who reviews it, what each
    # reviewer said, and what that adds up to once the last one has spoken
    # (decisions V2, V4 and V5 in
    # docs/decisions/decisions-on-agent-names-models-and-reviewers.md).
    #
    # Each reviewer's verdict is written on its own stage in `state.json`,
    # so the round survives a restart: a reviewer that finished before the
    # engine stopped still counts after it starts again. A round is named by
    # the plan's `moves` when its verdicts were given, written beside each
    # one as `review`: every way out of review moves the folder, so the next
    # round starts with a count of its own. The stage's own `moves` will not
    # do, since it is written as the stage settles, after the last reviewer
    # has already moved the folder.
    #
    # Only this class labels the pull request for a verdict. A reviewer
    # reports, never labels, so three reviewers cannot race each other's
    # labels, and the label always says what the round said.
    #
    # A passing round whose pull request has CI still running is held, not
    # refused: the plan stays 👀 and {#held} finds the round again on every
    # later look, in this engine or the next, until CI answers (issue #303).
    class Reviews
      # An agent with this `phase:` is a reviewer.
      PHASE = "review"

      # The state every reviewer works the pull request in.
      STATE = :in_review

      # @param agents [Agents::Registry]
      # @param review [Vcs::Review, nil] labels the pull request; nil in a run
      #   that publishes nothing, which has no pull request to label
      # @param builds [#call, nil] receives a subject and answers
      #   {Vcs::CiGate.verdict} for its open pull requests; nil in a run
      #   that publishes nothing, where there is no CI to wait for
      # @param changes [#call] `(subject) -> Array<String>, nil`, the files the
      #   plan's diff touches; nil means unknown, which every reviewer watches
      # @param ci_pending_limit [Numeric, #call] seconds a held round waits
      #   for CI before it is said to a person, see {Config#ci_pending_limit}:
      #   the one ceiling verification's own wait for CI has
      def initialize(agents:, review: nil, builds: nil, changes: ->(_) {}, # rubocop:disable Metrics/ParameterLists -- one seam each, wired by the run or replaced by a spec
        ci_pending_limit: Config::DEFAULT_CI_PENDING_HOURS * 3600.0)
        @agents = agents
        @labels = Labels.new(review)
        @conclusion = Conclusion.new(@labels, mail: ->(subject, number, comments) { RejectionMail.new(agents:).call(subject, number:, comments:) })
        @build = Build.new(builds)
        @changes = changes
        @pending_limit = ci_pending_limit
      end

      # Whether +agent+ may start on +subject+ now. A review round runs in
      # passes: staff-reviewer reads the pull request first, and the
      # reviewers of a later `review_stage:` start only once every earlier
      # one has passed it and CI is green. Started together, three reviewers
      # read a diff the first of them was about to send back, and a red
      # build was reviewed three times before anybody fixed it. A later
      # reviewer is also skipped when the diff touches nothing it `watches:`
      # (plan 061, B5).
      #
      # @param subject [Plans::Subject]
      # @param agent [Agents::Agent]
      # @return [Boolean]
      def due?(subject, agent)
        return true unless reviewer?(agent)

        earlier = reviewers(subject).select { it.review_stage < agent.review_stage }
        return true if earlier.empty?

        notes = round(subject)
        return false unless earlier.all? { passed?(it.name, notes[it.name]) } && stage_two(subject, notes).include?(agent)

        @build.green?(subject)
      end

      # The stage-2 reviewers this round still needs: none until stage 1 has
      # passed, then those watching the diff.
      #
      # @param subject [Plans::Subject]
      # @param notes [Hash{String => String}] verdicts so far, by name
      # @return [Array<Agents::Agent>]
      def stage_two(subject, notes)
        first = stage(subject, 1)
        return [] unless first.all? { notes.key?(it.name) } && votes(notes.slice(*first.map(&:name))).passing?

        files = @changes.call(subject)
        reviewers(subject).select { it.review_stage > 1 && (files.nil? || it.watching?(files)) }
      end

      # @param agent [Agents::Agent]
      # @return [Boolean]
      def reviewer?(agent) = agent.phase.to_s == PHASE

      # The reviewers this plan gets: every reviewer whose `starts:` serves
      # the plan's (V5), so a `starts: building` plan gets one.
      #
      # @param subject [Plans::Subject]
      # @return [Array<Agents::Agent>]
      def reviewers(subject)
        Agents::Routing.filter(@agents.for_status(Plans::STATUS_BY_KEY.fetch(STATE)), subject).select { reviewer?(it) }
      end

      # Counts +note+ as +agent+'s verdict, beside the round's others.
      #
      # @param subject [Plans::Subject]
      # @param agent [Agents::Agent]
      # @param note [String] the closing ledger note
      # @param running [Array<String>] the reviewers at work on the plan now
      # @return [Decision, nil] nil when the note reports no verdict
      def decide(subject, agent, note, running: [])
        vote = Plans::Verdict.vote(agent: agent.name, note:) or return

        notes = round(subject).merge(agent.name => note)
        early = refused_early(subject, notes) and return early

        pending = (stage(subject, 1) + stage_two(subject, notes)).map(&:name) - notes.keys
        return decided(notes) if pending.empty? || settled?(notes, pending, running)

        Decision.new(verdict: nil, pending:, target: nil, note: "#{vote.word}; waiting for #{pending.join(", ")}")
      end

      # The head of each open pull request of +subject+, as GitHub has it
      # now: the source the merge gate pins a merge to. A reviewer's start
      # records it ({Dispatcher::Start::Record}), before the packet it will
      # read is built, so what a verdict is recorded for is what the
      # reviewer was given. Read as the verdict was signed, a commit pushed
      # while the reviewer read had its head recorded under a review of the
      # one before it.
      #
      # @param subject [Plans::Subject]
      # @return [Hash{String => String}, nil] by number; nil when there is
      #   none, or GitHub did not say
      def heads(subject) = @labels.heads(subject)

      # Writes +note+ on +agent+'s stage as its verdict in the plan's
      # current review round, before anything is decided from it. A stage
      # whose start could not read the head ({#heads}) is given it now,
      # the earliest GitHub answers.
      #
      # @param subject [Plans::Subject]
      # @param agent [Agents::Agent]
      # @param round [Integer] the agent's own round
      # @param note [String]
      # @return [void]
      def vote!(subject, agent, round, note)
        state = Plans::PlanState.for(subject.feature.path)
        known = state.stages.rfind { it["agent"] == agent.name && it["round"] == round }&.fetch("heads", nil)
        state.stage!(agent: agent.name, round:, verdict: note, review: state.read["moves"].to_i, heads: known ? nil : heads(subject))
        nil
      end

      # @param subject [Plans::Subject]
      # @param labels [Array<Plans::ReviewLabel>]
      # @return [Labels::Refusal, Labels::Unasked, nil] why a label did not go on
      def label(subject, labels) = @labels.put(subject, labels)

      # Says a decided round on the pull request, once GitHub has had its
      # say ({Conclusion}). A passing round is not always applied: red CI or
      # a person's `review-rejected` turns it into a rejection; while CI is
      # pending, or GitHub cannot be asked, it is held; and one whose
      # verdicts were given on another head is reopened. Nothing is
      # labelled when it is held, the plan stays 👀, and the round is
      # concluded again later ({#held}). Pending once rejected too, and a
      # push made as the last reviewers started sent a unanimous pass back
      # to builders with nothing to fix (#303).
      #
      # @param subject [Plans::Subject]
      # @param decision [Decision] decided, not pending
      # @return [Decision] the one the pull request now carries, or a held
      #   or reopened one
      def conclude(subject, decision) = @conclusion.call(subject, decision, Ballots.new(subject, reviewers(subject).map(&:name)))

      # Takes back every verdict of this visit to 👀: each reviewer's round
      # is handed back, so the verdicts no longer count ({Ballots}) and the
      # reviewers may start again, in this engine or the next
      # ({Plans::Rounds} does not count such a round as spent). A later
      # group then waits for the first one's new verdict ({#due?}); left
      # counting, the old one started both groups in the same tick.
      #
      # @param subject [Plans::Subject]
      # @return [void]
      def hand_back!(subject)
        names = @agents.for_status(Plans::STATUS_BY_KEY.fetch(STATE)).select { reviewer?(it) }.map(&:name)
        Plans::PlanState.for(subject.feature.path).update do |data|
          data["stages"].each { it["handed_back"] = true if names.include?(it["agent"]) && it["review"] == data["moves"].to_i }
        end
        nil
      end

      # A round turned out to have been given on another head than the
      # pull request has: its verdicts are taken back ({#hand_back!}), and
      # the pull request says it is being read again.
      #
      # @param subject [Plans::Subject]
      # @return [void]
      def reopen!(subject)
        hand_back!(subject)
        started(subject)
      end

      # The passing round +subject+ is held on, read off what is on disk.
      #
      # @param subject [Plans::Subject]
      # @return [Hold::Held, nil] nil when the plan waits on nothing of the kind
      def held(subject) = Hold.new(self).call(subject)

      # @param held [Hold::Held]
      # @param now [Time]
      # @return [Boolean] whether CI has kept the round waiting past
      #   `ci_pending_hours`; it is waited on all the same
      def stalled?(held, now: Time.now)
        limit = @pending_limit
        held.stalled?(now, limit.respond_to?(:call) ? limit.call : limit)
      end

      # The first group of reviewers has passed the pull request and a later
      # group is still to read it: the pull request says what the first
      # group said, and `review-in-progress` comes off until the next group
      # starts ({#started} puts it back beside that verdict). Left on, it
      # sat there through every wait for CI, and on a pull request merged
      # by hand in the meantime it sat there for good. A verdict refused
      # while CI is red or pending still takes the label off.
      #
      # @param subject [Plans::Subject]
      # @param decision [Decision] pending
      # @return [Decision] the same one
      def paused(subject, decision)
        notes = round(subject)
        first = stage(subject, 1).map(&:name)
        return decision unless notes.keys.sort == first.sort && votes(notes).passing?

        @labels.finish(subject) if label(subject, votes(notes).labels)
        decision
      end

      # @param subject [Plans::Subject]
      # @return [void] `review-in-progress` on every open pull request
      def started(subject)
        label(subject, [Plans::ReviewLabel::IN_PROGRESS])
        nil
      end

      private

      # @param name [String]
      # @param note [String, nil] the reviewer's verdict in this round
      # @return [Boolean] whether it reported, and did not reject
      def passed?(name, note)
        vote = note && Plans::Verdict.vote(agent: name, note:)
        !vote.nil? && !vote.rejected?
      end

      # A rejection decides the round whatever the others would say, so it
      # waits only for a reviewer that is reading the pull request right now.
      # One that has not reported and is not running may never report: it ran
      # out of rounds, or keeps signing a note nobody can read, and a round
      # that waited for it kept two rejections from the builder (plan 057).
      #
      # @return [Boolean]
      def settled?(notes, pending, running)
        rejected = notes.any? { |name, said| Plans::Verdict.vote(agent: name, note: said)&.rejected? }
        rejected && !pending.intersect?(running)
      end

      # Each reviewer's last verdict in this round, by name.
      #
      # @param subject [Plans::Subject]
      # @return [Hash{String => String}]
      def round(subject) = Ballots.new(subject, reviewers(subject).map(&:name)).notes

      # A stage-1 rejection or slop decides the round at once: no stage-2
      # reviewer is started on code that is going back anyway.
      #
      # @return [Decision, nil]
      def refused_early(subject, notes)
        first = notes.slice(*stage(subject, 1).map(&:name))
        decided(first) if first.size == stage(subject, 1).size && !votes(first).passing?
      end

      # @param subject [Plans::Subject]
      # @param number [Integer]
      # @return [Array<Agents::Agent>] this plan's reviewers in that stage
      def stage(subject, number) = reviewers(subject).select { it.review_stage == number }

      # @param notes [Hash{String => String}]
      # @return [Plans::Verdict]
      def votes(notes) = Decision.votes(notes)

      # @param notes [Hash{String => String}] every reviewer's note, by name
      # @return [Decision]
      def decided(notes) = Decision.of(notes)
    end
  end
end
