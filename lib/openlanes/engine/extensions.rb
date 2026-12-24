# frozen_string_literal: true

require "time"

module OpenLanes
  module Engine
    # An agent that runs out of time or rounds asks for more instead of
    # simply ending (E1). The harness, not the agent, asks: a question on the
    # plan, `X<n>`, with three fixed choices, kept in the plan's `state.json`
    # so it survives a restart and can be answered from any control room.
    #
    # - Time: a running agent whose clock is low is first given more without
    #   any person ({Ladder}, E2): by the engine, then on its own estimate,
    #   then by the arbitrator. Only what none of them settles is asked here,
    #   {#ask_time}, {ASK_AT} seconds before the clock's zero or as soon as
    #   the ladder gives up. A time choice answered while the agent still
    #   runs moves the live deadline, and it carries on in the same session.
    # - Rounds: asked once the agent has used every round it had on the plan's
    #   state without finishing. Every choice gives it one more round; the
    #   time choices also lengthen that round's clock.
    #
    # Nobody may be watching, so a rounds request is granted once without an
    # answer: one more round at once on a run with no control room, or
    # {AUTO_AFTER} seconds after asking on one that has one. After that the
    # request waits for a person, and the limit applies as it always did:
    # STOP at zero, no round past the last.
    #
    # Nothing here starts, stops or renames anything; the dispatcher asks and
    # acts on the answers.
    class Extensions
      # Seconds left on a clock when the time request is asked: the same
      # moment the agent itself is told "5 minutes left".
      ASK_AT = 300

      # Seconds a rounds request waits for a person on a staying run before
      # it is granted on its own.
      AUTO_AFTER = 300

      # Who answered a request nobody else did.
      AUTO = "auto"

      # The `cause` of a rounds request raised for failed starts ({#stalled}).
      FAILED_STARTS = "failed_starts"

      # Why a request was closed when the plan left the visit it asked in.
      MOVED = "the plan moved on"

      # One of the three choices every request offers.
      #
      # @!attribute [r] letter
      #   @return [String]
      # @!attribute [r] label
      #   @return [String]
      # @!attribute [r] seconds
      #   @return [Integer] extra seconds on the clock, 0 for a round alone
      Choice = Data.define(:letter, :label, :seconds)

      # The three choices, by what ran out, each label saying what it
      # grants. Every choice on a rounds request is a round, so its labels
      # say so; on a time request only a) is a round, and b) and c) move the
      # running clock. Answers are read by letter alone, so a page showing
      # the labels an older release wrote is still understood.
      #
      # @return [Hash{String => Array<Choice>}]
      CHOICES = {
        "rounds" => [
          Choice.new(letter: "a", label: "One more round", seconds: 0),
          Choice.new(letter: "b", label: "One more round with 10 extra minutes", seconds: 600),
          Choice.new(letter: "c", label: "One more round with 20 extra minutes", seconds: 1200)
        ].freeze,
        "time"   => [
          Choice.new(letter: "a", label: "One more round, starting again from its resume note", seconds: 0),
          Choice.new(letter: "b", label: "10 more minutes on this round", seconds: 600),
          Choice.new(letter: "c", label: "20 more minutes on this round", seconds: 1200)
        ].freeze
      }.freeze

      # The choice the page recommends, by what ran out; a rounds request
      # nobody answers is granted its one.
      DEFAULTS = { "time" => "b", "rounds" => "a" }.freeze

      # A time request's stages before it is a person's (E2): the page shows
      # no card for them, since the agent or the arbitrator is answering.
      UNASKED = [Ladder::ESTIMATE, Ladder::ARBITRATION].freeze

      # @param stay [Boolean] whether a control room can answer at all
      # @param auto [Boolean] false to ask and never grant on its own
      # @param now [Proc] the wall clock
      def initialize(stay:, auto: true, now: -> { Container["clock"].now })
        @stay = stay
        @auto = auto
        @now = now
      end

      # @return [Boolean] whether anything is granted without an answer; a
      #   run built with `auto: false` asks a person and nothing else
      def automatic? = @auto

      # @return [Time] the wall clock every request here is stamped with
      def now = @now.call

      # The person's card for a round short of time (E1): asked once per
      # round, and again after an answer that put time on the running clock,
      # so a person can add to what was granted.
      #
      # @param path [String] the plan folder as it is named now
      # @param agent [String]
      # @param state [#to_s] the status key
      # @param round [Integer]
      # @return [Hash, nil] the open request, when there is one
      def ask_time(path, agent:, state:, round:)
        plan = Plans::PlanState.for(path)
        visit = Visit.of(plan, agent, state)
        all = plan.extensions
        visit.pending(all) ||
          (plan.ask_extension!(agent:, state: visit.state, round:, limit: "time", at: @now.call) unless visit.asked?(all, round, "time"))
      end

      # An agent with no rounds left on the plan's state: ask once per
      # exhaustion, and grant a round on its own once per agent and visit.
      #
      # @param path [String]
      # @param agent [String]
      # @param state [#to_s] the status key
      # @param round [Integer] the last round it ran
      # @return [Hash, nil] the request, when there is one
      def exhausted(path, agent, state, round)
        plan = Plans::PlanState.for(path)
        visit = Visit.of(plan, agent, state)
        all = plan.extensions
        request = visit.pending(all) ||
                  unless visit.asked?(all, round, "rounds")
                    plan.ask_extension!(agent:, state: visit.state, round:, limit: "rounds", at: @now.call)
                  end
        return request unless @auto && request && !visit.auto?(all, "round") && waited?(request)

        answer!(path, request["number"], DEFAULTS.fetch("rounds"), by: AUTO)
      end

      # Settle a request with a choice. A time choice reaches a clock still
      # running when +live+ is given; anything else is one more round, with
      # the choice's seconds added to that round's clock.
      #
      # @param path [String]
      # @param number [Integer]
      # @param letter [String] "a", "b" or "c"
      # @param by [String]
      # @param live [OpenLanes::Execution::Executor::Handle, nil] the asking agent's, while it runs
      # @return [Hash, nil] the request as settled; nil when it was settled
      #   already, or asked for a round on a visit the plan has since left
      # @raise [ArgumentError] on a letter that is not one of {CHOICES}
      def answer!(path, number, letter, by:, live: nil)
        plan = Plans::PlanState.for(path)
        request = plan.extensions.find { it["number"] == Integer(number) }
        choices = self.class.choices(request)
        choice = choices.find { it.letter == letter.to_s.downcase } or
          raise ArgumentError, "#{letter} is not one of #{choices.map { "#{it.letter})" }.join(", ")}"
        return nil if request.nil? || request.key?("settled_at")

        # Only a time request moves a running clock: every choice on a
        # rounds request is a round, even while the agent was resumed.
        grant = live && request["limit"] == "time" && choice.seconds.positive? ? "live" : "round"
        # A round belongs to the visit it was asked in. Granted after the
        # plan left, it counted for nothing while the log said "one more
        # round", so the request is closed instead.
        return expire(plan, number) if grant == "round" && Visit.of(plan, request["agent"], request["state"]).elsewhere?(request)

        settled = plan.settle_extension!(number, answer: choice.letter, by:, grant:, seconds: choice.seconds, at: @now.call)
        # Someone else settled it between the read above and this write.
        return nil unless settled

        # The clock told the agent STOP, or stopped, before the time got
        # there: the time comes with a round instead of going nowhere.
        settled = plan.amend_extension!(number, grant: "round") if grant == "live" && !live.extend!(choice.seconds)
        UI.log("#{by == AUTO ? "auto-extended" : "extended by #{by}"}: #{request["agent"]} #{choice.label.downcase}",
          plan: File.basename(path)[/\A\d{3}\.\d{2}/])
        settled
      end

      # The rounds a person or this class has added to an agent's own on
      # the plan's current visit to +state+. Read from `state.json` alone,
      # as the rounds used are ({Plans::Rounds}), so a restart neither drops
      # a grant nor hands one back twice; a grant expires when the plan
      # moves. One settled before grants named their visit has expired: the
      # engine that granted it counted it only until it stopped, and counting
      # it now would hand it back on every return to the state.
      #
      # @param path [String]
      # @param agent [String]
      # @param state [#to_s]
      # @return [Integer]
      def rounds(path, agent, state)
        plan = Plans::PlanState.for(path)
        Visit.of(plan, agent, state).granted(plan.extensions).size
      end

      # When the latest round granted to +agent+ on the plan's current visit
      # to +state+ was settled. A grant answers a request raised after
      # repeated failed starts, so the count of those starts again from here.
      #
      # @param path [String]
      # @param agent [String]
      # @param state [#to_s]
      # @return [Time, nil]
      def lifted_at(path, agent, state)
        plan = Plans::PlanState.for(path)
        Visit.of(plan, agent, state).granted(plan.extensions).filter_map { settled_time(it) }.max
      end

      # A request for an agent whose starts keep failing: asked once per run
      # of failures, so a person sees the agent is stuck and why: the request
      # carries {FAILED_STARTS} as its `cause`, which the card reads. Granting
      # it a round lifts the cap ({#lifted_at}); closing it leaves the agent
      # parked without asking again until it fails anew.
      #
      # @param path [String]
      # @param agent [String]
      # @param state [#to_s]
      # @param round [Integer] the round the agent would be told
      # @param after [Time] when the latest failed start ended
      # @return [Hash, nil] the open request
      def stalled(path, agent, state, round, after:)
        plan = Plans::PlanState.for(path)
        visit = Visit.of(plan, agent, state)
        all = plan.extensions
        open = visit.pending(all)
        return open if open
        return nil if all.any? { it["agent"] == agent && it["state"] == visit.state && settled_after?(it, after) }

        plan.ask_extension!(agent:, state: visit.state, round:, limit: "rounds", at: @now.call, cause: FAILED_STARTS)
      end

      # The extra seconds a round granted on this visit runs on, handed out once.
      #
      # @param path [String]
      # @param agent [String]
      # @param state [#to_s]
      # @return [Integer] 0 when the round has none
      def take_seconds(path, agent, state)
        plan = Plans::PlanState.for(path)
        grant = Visit.of(plan, agent, state).granted(plan.extensions).find { it["seconds"].to_i.positive? && !it["spent"] }
        return 0 unless grant

        plan.spend_extension!(grant["number"])
        grant["seconds"]
      end

      # A request nobody needs any more: the agent's round ended, however it
      # ended. A time card left open would say "running out of time" about an
      # agent no longer running, and stand in for the next round's own ask.
      #
      # @param path [String]
      # @param agent [String]
      # @param state [#to_s]
      # @return [void]
      def close!(path, agent, state, why: "finished")
        plan = Plans::PlanState.for(path)
        request = Visit.of(plan, agent, state).pending(plan.extensions) or return
        plan.settle_extension!(request["number"], closed: why, at: @now.call)
      end

      class << self
        # @param request [Hash, nil]
        # @return [Array<Choice>] the choices a request offers, by what ran out
        def choices(request) = CHOICES.fetch(request&.fetch("limit", nil), CHOICES.fetch("rounds"))

        # The requests a plan still has open for its visit to its state, as
        # the page's `Question`s, beside the ones `blocked.md` asks. One left
        # open by an earlier visit is not shown: its rounds are that visit's.
        #
        # @param subject [OpenLanes::Plans::Subject]
        # @param plan [OpenLanes::Plans::PlanState]
        # @return [Array<Hash>]
        def questions(subject, plan)
          state = subject.status.key.to_s
          moves = plan.moves
          plan.extensions.select { it["state"] == state && shown?(it, moves) }.map { question(subject, it, last_failure(plan, it)) }
        end

        private

        # @return [Boolean] whether a request is a person's to answer now:
        #   open, past the stages the agent or the arbitrator answers (E2),
        #   and asked on this visit or before requests named theirs
        def shown?(request, moves)
          return false if request.key?("settled_at") || UNASKED.include?(request["stage"])

          !request.key?("moves") || request["moves"] == moves
        end

        # What the agent's latest failed start said, for a request raised
        # by failed starts: the card names it, so a person reads "could not
        # create a worktree" rather than being told to check a CLI that is
        # fine (issue 305).
        #
        # @return [String, nil]
        def last_failure(plan, request)
          return nil unless request["cause"] == FAILED_STARTS

          plan.stages.rfind { it["agent"] == request["agent"] && it["status"] == Plans::PlanState::FAILED_START }&.fetch("note", nil)
        end

        # @return [Hash]
        def question(subject, request, failure = nil)
          card = Card.new(subject:, request:, failure:)
          recommended = DEFAULTS.fetch(request["limit"])
          { id:       "#{subject.feature.ordinal}/X#{request["number"]}",
            number:   request["number"],
            kind:     "extension",
            heading:  card.heading,
            body:     card.body,
            agent:    request["agent"],
            owner:    "technical",
            options:  choices(request).map do |choice|
              { letter:      choice.letter,
                label:       choice.label,
                recommended: choice.letter == recommended,
                answer:      "#{choice.letter}) #{choice.label}" }
            end,
            held:     false,
            asked_at: request["asked_at"] }
        end
      end

      private

      # @return [nil] always: a request closed this way grants nothing
      def expire(plan, number)
        plan.settle_extension!(number, closed: MOVED, at: @now.call)
        nil
      end

      # @return [Boolean] whether the request was settled at or after +time+
      def settled_after?(request, time) = (at = settled_time(request)) ? at >= time : false

      # @return [Time, nil] nil for an open request or a malformed time
      def settled_time(request)
        request.key?("settled_at") ? Time.iso8601(request["settled_at"].to_s) : nil
      rescue ArgumentError
        nil
      end

      # @return [Boolean] whether a rounds request has waited long enough for a person
      def waited?(request)
        return true unless @stay

        @now.call - Time.iso8601(request["asked_at"]) >= AUTO_AFTER
      end
    end
  end
end
