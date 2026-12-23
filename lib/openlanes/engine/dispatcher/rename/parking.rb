# frozen_string_literal: true

module OpenLanes
  module Engine
    class Dispatcher
      class Rename < Step
        # Rounds whose folder does not move on: a question parks the plan in
        # ⭕ or 🛑, and deploy-assessor's ruling is the engine's to act on.
        class Parking < Step
          # @return [OpenLanes::Engine::Runner::Attempt]
          def park(job, base, entry)
            subject = fresh(job.task) or return base.with(ok: false, note: "plan folder vanished")
            target = Verdicts.of(entry) == :product ? :product_blocked : :blocked
            justify(subject, entry, target)
            return stranded(job, base, subject, target) unless subject.machine.may?(target)

            asked(job, subject, target)
            subject.machine.promote!(target)
            base.with(to: target, status: "Blocked", note: "blocked; see blocked.md")
          end

          # deploy-assessor finished, or stopped without a verdict. The engine
          # labels, merges and rebases from here; the folder moves only to ✅ or 🔴.
          #
          # @param note [String, nil] the Completed note; nil leaves every pull request unassessed
          # @return [OpenLanes::Engine::Runner::Attempt]
          def assessed(job, base, note)
            task = job.task
            subject = fresh(task) or return base.with(ok: false, note: "plan folder vanished")
            remember(plan_of(job), task.agent.name, job.state, "Completed", task.round)
            settled(job, base, runner.merging.assess(subject, note))
          rescue OpenLanes::Error => e
            base.with(ok: false, status: "Completed", note: "#{base.note}; merge not settled: #{e.message}")
          end

          private

          # A Blocked signature with no `B<n>` is still a question. Writing one
          # `## B1` (issue 297) is what lets the folder into ⭕; recording
          # Blocked first stranded the plan: quota never assigned it again, the
          # folder stayed put, and `runner.blocked` was empty.
          def justify(subject, entry, target)
            return if subject.machine.may?(target)
            return unless Plans::StateMachine.edge?(subject.status.key, target)

            restore = write_question(subject, entry)
            return if subject.machine.may?(target)

            restore.call
            subject.reread!
          end

          def write_question(subject, entry)
            path = File.join(subject.feature.path, "blocked.md")
            before = File.exist?(path) ? File.read(path) : nil
            File.write(path, question_body(entry, before.to_s))
            subject.reread!
            -> { before ? File.write(path, before) : FileUtils.rm_f(path) }
          end

          def question_body(entry, existing)
            body = existing.strip.empty? ? unsigned_body(entry) : existing.strip
            "# Blocked\n\n## B1\n\n#{body}\n"
          end

          def unsigned_body(entry)
            note = entry.note.to_s.strip
            clause = note.empty? ? "" : " (#{note})"
            "#{entry.agent} signed Blocked#{clause} without a `## B<n>` question."
          end

          def asked(job, subject, target)
            ordinal = subject.feature.ordinal.to_s
            remember(ordinal, job.task.agent.name, job.state, "Blocked", job.task.round)
            feed.append(:question, plan: ordinal, agent: job.task.agent.name, note: target.to_s)
          end

          def stranded(job, base, subject, target)
            remember(plan_of(job), job.task.agent.name, job.state, "Interrupted", job.task.round)
            base.with(
              ok:     false,
              status: "Interrupted",
              note:   "ledger says Blocked but #{Plans::STATUS_BY_KEY.fetch(target).violation(subject)}"
            )
          end

          def settled(job, base, result)
            wake!
            base.with(status: "Completed", to: result.to || job.state, note: "#{base.note}; #{result.note}")
          end
        end
      end
    end
  end
end
