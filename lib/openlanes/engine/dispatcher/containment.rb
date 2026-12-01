# frozen_string_literal: true

require "json"
require "psych"

module OpenLanes
  module Engine
    class Dispatcher
      # The loop's one exception barrier (issue 305). `Dispatcher#run` and
      # `#tick` had none, so one plan that raised ended the engine; the
      # supervisor started it again into the same raise, gave up on the third
      # crash, and the page stayed up with no engine behind it.
      #
      # Every rescue the loop has is here, and each stretch of work that is
      # about one plan runs inside {#plan}: recovery at engine start, the pick
      # of an agent for it, and its start. What is raised there is that
      # plan's: it is logged with where it came from, the plan is set aside
      # ({SetAside}), and the caller gets nil and goes on to the next plan.
      #
      # Only what a plan's files, checkout or locks can do wrong is contained
      # ({CONTAINED}). A `NoMethodError` or a `TypeError` is the engine's own
      # mistake, true of every plan at once, and setting plans aside one by
      # one would hide it behind a run that looks merely idle. Those still
      # end the loop, and {#died} writes the backtrace first.
      class Containment
        # What one plan can do wrong without the engine being wrong: a file
        # that does not parse, a checkout git will not make, a path that
        # cannot be read or written.
        CONTAINED = [OpenLanes::Error, SystemCallError, IOError, JSON::ParserError, Psych::SyntaxError].freeze

        # About the whole run, not one plan, and each has a handler of its
        # own above the loop: Redis gone (W32) pauses every start.
        NOT_A_PLANS = [Live::Unavailable].freeze

        # How much of a backtrace goes in the log with a contained error.
        FRAMES = 12

        # @param desk [Desk]
        def initialize(desk)
          @desk = desk
          @said = {}
        end

        # Work that is about one plan. A plan already set aside is not
        # worked; one that raises is set aside.
        #
        # @param subject [OpenLanes::Plans::Subject] as the tree has it now
        # @param during [String] what was being done, for the log
        # @param agent [OpenLanes::Agents::Agent, nil] the agent being
        #   started, when there is one: its start is then written as a failed
        #   start, so the cap of three and the page's card apply to it
        # @param hold [Boolean] false when the caller has its own way on for
        #   a plan that failed, and it should stay in play
        # @return [Object, nil] the block's value; nil when the plan is set
        #   aside or the block raised
        def plan(subject, during:, agent: nil, hold: true)
          return nil if set_aside.holds?(subject)

          yield
        rescue *NOT_A_PLANS
          raise
        rescue *CONTAINED => e
          contained(subject, e, { during:, agent:, hold: })
          nil
        end

        # One part of a tick. A step that reads a plan between the moment its
        # `state.json` went bad and the next look at it meets
        # {Plans::PlanState::Unreadable}, which names its plan: the rest of
        # that part waits for the next tick, when the plan is out of scope.
        # Anything else a part raises is not known to be one plan's, and
        # ends the loop as it always did.
        #
        # @param name [Symbol] the part, for the log
        # @return [void]
        def step(name)
          yield
        rescue Plans::PlanState::Unreadable => e
          raise unless set_aside.unreadable?(e.dir)

          cut_short(name, e)
        end

        # @param job [Job]
        # @return [Boolean] whether the job's plan is set aside, read fresh:
        #   the job's own copy may name a folder renamed since
        def aside?(job)
          subject = @desk.fresh(job.task)
          !subject.nil? && set_aside.holds?(subject)
        end

        # The loop is ending on an error nothing contained. Written before
        # the raise goes on up, because the process that prints it may be a
        # supervised child whose standard error nobody reads.
        #
        # @param error [StandardError]
        # @return [void]
        def died(error)
          UI.log("engine loop died: #{error.class}: #{brief(error)}", level: :fatal, backtrace: error.backtrace)
        end

        private

        def set_aside = @desk.runner.set_aside

        # @param about [Hash] what {#plan} was told: `during`, `agent`, `hold`
        def contained(subject, error, about)
          ordinal = subject.feature.ordinal.to_s
          reason = "#{about[:during]} failed: #{brief(error)}"
          entry = set_aside.hold(subject, reason) if about[:hold]
          failed_start(subject, about[:agent], error) if about[:agent]
          UI.log(told(reason, entry), **fields(ordinal, about[:agent], error))
          # This pass is over for the plan, whatever the register says.
          @desk.refusals << ordinal
        end

        # @param entry [SetAside::Entry, nil] nil for a plan left in play
        def told(reason, entry)
          entry ? "set aside after an error: #{reason}; #{entry.remedy}" : "left in play after an error: #{reason}"
        end

        def fields(ordinal, agent, error)
          { level: :error, plan: ordinal, agent: agent&.name, error: error.class.name, backtrace: error.backtrace&.first(FRAMES) }
        end

        # The start that raised, written as the failed start it was (plan
        # 065.00): {Desk::FailedStarts} counts it towards the cap of three,
        # and at the cap a person is asked on the page. It spent nothing, so
        # it takes no round.
        #
        # A plan whose `state.json` cannot take the line is still set aside
        # in memory; that the line is missing is said, not raised.
        def failed_start(subject, agent, error)
          return if @desk.runner.dry_run?

          fresh = @desk.fresh_by(subject.feature.ordinal) || subject
          @desk.stage!(fresh, agent, @desk.next_round(fresh, agent), **failure(subject, fresh, error))
        rescue *CONTAINED => e
          UI.log("failed start not written: #{brief(e)}", level: :warn, plan: subject.feature.ordinal.to_s, agent: agent.name)
        end

        def failure(subject, fresh, error)
          now = @desk.clock.now.iso8601
          { reset: true, status: Plans::PlanState::FAILED_START, note: "failed start: #{brief(error)}",
            from: subject.status.key.to_s, state: fresh.status.key.to_s, started_at: now, finished_at: now }
        end

        # Said once per part and plan, not twice a second for as long as the
        # file stays as it is.
        def cut_short(name, error)
          return if @said[name] == error.dir

          @said[name] = error.dir
          UI.log("#{name} cut short this tick: #{error.reason}", level: :warn, plan: Plans::Feature.parse(error.dir)&.ordinal&.to_s)
        end

        def brief(error) = error.message.to_s.lines.first.to_s.strip
      end
    end
  end
end
