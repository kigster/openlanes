# frozen_string_literal: true

module OpenLanes
  module Engine
    class Dispatcher
      class Desk
        # Each agent's rounds on a plan's current state, as `state.json` has
        # them ({Plans::Rounds}, plan 065.00). The first time this process
        # asks, the {Registers}' history is seeded from disk, so a restarted
        # engine carries on at the round the last one reached instead of
        # telling the agent round 1 again and then finding no closing ledger
        # line for the round it counted. Handbacks made later in the run
        # (resume, requeue) still edit the in-memory history.
        #
        # The history is one visit's, as the seed is: a visit is named by the
        # plan's `moves` ({Plans::Rounds}), and when that count has changed
        # since this process last looked at the state, what it remembers of
        # the state is an earlier visit's. It is dropped and seeded again
        # from the stages of the visit the plan is in now. Kept by state
        # alone, a round signed Completed stood for every later visit (issue
        # 298): a stage-2 reviewer was never asked again after the builder's
        # fix, nor a builder sent back a second time, and only a restart,
        # which seeds from the current visit, set the plan going again.
        class RoundLedger
          # @param registers [Registers]
          # @param runner [OpenLanes::Engine::Runner]
          def initialize(registers:, runner:)
            @registers = registers
            @runner = runner
            @visits = {}
            @floors = Hash.new(0)
          end

          # @param subject [OpenLanes::Plans::Subject]
          # @param agent [OpenLanes::Agents::Agent]
          # @return [Array<Hash>] `{state:, status:, round:}`, oldest first:
          #   the agent's rounds on the plan's current visit to its state
          def past_rounds(subject, agent)
            key = [subject.feature.ordinal.to_s, agent.name]
            state = subject.status.key
            moves = moves_of(subject)
            @registers.mutex.synchronize do
              entries = @registers.history[key]
              enter(entries, [*key, state], subject) unless current?([*key, state], moves)
              entries.select { |h| h[:state] == state }
            end
          end

          # @param subject [OpenLanes::Plans::Subject]
          # @param agent [OpenLanes::Agents::Agent]
          # @return [Integer] the round to tell the agent: one past what this
          #   process counted, and never below what `state.json` had spent or
          #   signed when this process first looked. A round handed back later
          #   in the run keeps its number, since it was never spent.
          def next_round(subject, agent)
            counted = past_rounds(subject, agent).size + 1
            [counted, @floors[[subject.feature.ordinal.to_s, agent.name, subject.status.key]]].max
          end

          # @param subject [OpenLanes::Plans::Subject]
          # @return [Array(Plans::Rounds, Integer), nil] the plan's rounds and
          #   its moves count; nil on a dry run or for a plan folder not on disk
          def ledger_for(subject)
            state = state_of(subject) or return nil
            [Plans::Rounds.from(state), state.moves]
          end

          private

          # @return [Integer, nil] the plan's moves count, which names its
          #   visit; nil where {#ledger_for} has nothing to read
          def moves_of(subject) = state_of(subject)&.moves

          # @return [Plans::PlanState, nil] nil on a dry run, which reads no
          #   ledger, and for a plan folder not on disk
          def state_of(subject)
            return nil if @runner.dry_run? || !File.directory?(subject.feature.path.to_s)

            Plans::PlanState.for(subject.feature.path)
          end

          # Whether what is remembered under +key+ (plan, agent, state) is
          # already the visit +moves+ names. A plan with no ledger to ask (a
          # dry run, a folder not on disk) names no visit, so once looked at
          # it stays as it is.
          def current?(key, moves) = @visits.key?(key) && (moves.nil? || @visits[key] == moves)

          # Brings what is remembered under +key+ to the plan's visit: the
          # first time it is asked, and each time the plan has moved since.
          # An earlier visit's rounds on the state go, and the stages of the
          # visit the plan is in now are seeded in their place.
          def enter(entries, key, subject)
            rounds, moves = ledger_for(subject)
            state = key.last
            entries.reject! { |h| h[:state] == state } if rounds && @visits[key]
            @visits[key] = moves
            seed(entries, key, rounds, moves) if rounds
          end

          def seed(entries, key, rounds, moves)
            _, name, state = key
            @floors[key] = rounds.next(name, state, moves:)
            rounds.visit(name, state, moves:).each { |stage| record(entries, state, stage) }
          end

          # One entry a round: a stage this process already remembers is left as it is.
          def record(entries, state, stage)
            round = stage["round"].to_i
            return if entries.any? { |h| h[:state] == state && h[:round] == round }

            entries << { state:, status: stage["status"].to_s, round: }
          end
        end
      end
    end
  end
end
