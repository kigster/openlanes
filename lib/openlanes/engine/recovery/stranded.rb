# frozen_string_literal: true

module OpenLanes
  module Engine
    module Recovery
      # Started stages a dead run left behind get the harness's own line, and
      # the agent starts again from its resume note without spending a round:
      # the harness died, not the agent. Asking a person to keep or discard
      # the work got the same answer every time, so nobody is asked.
      #
      # The stage is written `handed_back`, which {Plans::Rounds} does not
      # count. Written as a plain Interrupted it was a round spent: an agent
      # with one round was left with none, a request for more was raised for
      # work it never got to do, and the run sat idle.
      #
      # Three records can say a stage was stranded: the run's own state file,
      # which holds the pid and host of every stage it started; the plan's
      # `state.json`, whose stages carry a `run` only when an older release
      # wrote them; and a stage of the plan's current visit still Started
      # that neither of those names ({Orphans}). The pid and host are about
      # one machine, so new stages no longer put them in a committed file;
      # the second check stays so a crash under the old layout still resumes.
      # A stage any of them names is resumed once.
      class Stranded
        # @param runner [Runner]
        # @param state [StateFile, nil] nil under a dry run
        # @param records [Records]
        # @param clock [#now]
        def initialize(runner:, state:, records:, clock:)
          @runner = runner
          @state = state
          @records = records
          @clock = clock
          @guard = ->(_subject, &work) { work.call }
          @orphans = Orphans.new
        end

        # @param guard [#call] runs one plan's recovery, `(subject, &work)`,
        #   and answers nil for a plan that raised: the dispatcher's
        #   {Dispatcher::Containment#plan}, so one plan's unreadable records
        #   do not end the engine before its first tick (issue 305)
        # @return [self]
        def guarded_by(guard) = tap { @guard = guard }

        # @param skip [Array<Array(String, String, Integer)>] stages taken
        #   back by {Reattach}, which are not stranded
        # @return [void]
        def call(skip: [])
          resumed = from_state_file(skip) + skip
          from_plan_states(resumed) unless @runner.dry_run?
          @state&.begin_run!(root: @runner.root)
        end

        private

        # @param skip [Array<Array(String, String, Integer)>]
        # @return [Array<Array(String, String, Integer)>] what was resumed
        def from_state_file(skip)
          return [] unless @state

          @state.load
          @state.stranded.filter_map do |ordinal, stage|
            next if skip.include?([ordinal, stage["agent"], stage["round"]])

            subject = @runner.tree.reload.find(Plans::Ordinal.parse(ordinal)) or next
            next if @runner.foreign?(subject)

            @guard.call(subject) { interrupt(subject, stage["agent"], stage["round"]) }
          end
        end

        # @param resumed [Array] what the state file already resumed, added to
        # @return [void]
        def from_plan_states(resumed)
          @runner.in_scope.reject { @runner.foreign?(it) }.each do |subject|
            @guard.call(subject) do
              left_started(subject).each do |stage|
                next if resumed.include?([subject.feature.ordinal.to_s, stage["agent"], stage["round"]])

                resumed << interrupt(subject, stage["agent"], stage["round"])
              end
            end
          end
        end

        # @return [Array<Hash>] stages of the plan's `state.json` nobody is working
        def left_started(subject) = Plans::PlanState.for(subject.feature.path).stranded + @orphans.call(subject)

        # @return [Array(String, String, Integer), nil] what was resumed
        def interrupt(subject, name, number)
          agent = @runner.agents.find(name) or return nil
          round = Round.new(subject:, agent:, round: number)
          @records.resume(round, DIED)
          @records.interrupted(round, DIED)
          tell(round)
          @state&.record(subject.feature.ordinal.to_s, agent: agent.name, round: number, status: "Interrupted", exit: DIED)
          @records.stage!(round, status: "Interrupted", note: DIED, finished_at: @clock.now.iso8601, handed_back: true)
          [subject.feature.ordinal.to_s, agent.name, number]
        end

        # @return [void]
        def tell(round)
          Plans::Mailbox.new(dir: round.subject.feature.path).append(from: HARNESS,
            to: round.agent.name,
            body: "RESUME: the harness died during your round #{round.round}; carry on from your last resume note")
        end
      end
    end
  end
end
