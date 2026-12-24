# frozen_string_literal: true

module OpenLanes
  module Engine
    class Dispatcher
      class Settle < Step
        # Close a round that ended while its plan was unreadable, once the
        # file can take the line, so a Started stage does not linger.
        class Shelved < Step
          # @param job [Job]
          # @return [void]
          def remember(job)
            return if runner.dry_run?

            subject = fresh(job.task) or return
            # {Recovery::Records#stage!} swallows {Plans::PlanState::Unreadable},
            # so a write that cannot happen must be remembered here, not after.
            stash(job) if unwritable?(subject) || !interrupt(subject, job)
          end

          # @return [void]
          def close_ready
            runner.tree.subjects.each { close_of(it) }
          end

          private

          def close_of(subject)
            return if runner.set_aside.holds?(subject)

            runner.set_aside.take_shelves(subject.feature.ordinal).each { close_one(subject, it) }
          end

          def close_one(subject, shelf)
            close_started(subject, runner.agents.find(shelf[:agent]), shelf[:round])
          rescue *Containment::CONTAINED
            runner.set_aside.remember_shelf(shelf[:ordinal], shelf[:agent], shelf[:round])
          end

          def unwritable?(subject) = runner.set_aside.unreadable?(subject.feature.path)

          def stash(job)
            runner.set_aside.remember_shelf(job.task.subject.feature.ordinal, job.task.agent.name, job.task.round)
          end

          def interrupt(subject, job)
            close_started(subject, job.task.agent, job.task.round)
            true
          rescue *Containment::CONTAINED
            false
          end

          def close_started(subject, agent, round)
            return unless agent

            stage!(
              subject,
              agent,
              round,
              status:      "Interrupted",
              handed_back: true,
              finished_at: clock.now.iso8601,
              note:        "not settled: the plan was set aside while its agent ran"
            )
          end
        end
      end
    end
  end
end
