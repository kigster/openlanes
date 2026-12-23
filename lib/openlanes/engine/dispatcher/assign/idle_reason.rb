# frozen_string_literal: true

module OpenLanes
  module Engine
    class Dispatcher
      class Assign < Step
        # What an idle run is waiting for, in one line.
        class IdleReason < Step
          # Said when nothing is left to do in scope.
          ALL_FINISHED = "idle: every plan is finished; create the next one from the page"

          # @param desk [Desk]
          # @param stalls [Stalls] names the agents held by failed starts
          def initialize(desk, stalls: Stalls.new(desk))
            super(desk)
            @stalls = stalls
          end

          # @param subjects [Array<OpenLanes::Plans::Subject>] the plans in scope
          # @return [String]
          def call(subjects)
            (set_aside_reasons.empty? && !runner.breaker.open? && settled(subjects)) || halted || listed(reasons(subjects))
          end

          private

          # Nothing left to do, unless a plan is waiting on a person. One the
          # aging sweep deferred sits in `deferred/`, outside the scope read
          # here, so an otherwise empty or finished top level said "every
          # plan is finished" over its open questions (issue 300).
          def settled(subjects) = waiting.empty? ? empty_scope(subjects) || finished(subjects) : nil

          # Finished plans move into archive/ (N3), so an empty top level
          # after a run that shipped everything is "finished", not "no plans
          # yet". An empty *scope* with work still sitting elsewhere is not
          # that, and under R4 it is the quality gate; otherwise it falls
          # through to {#finished}, since `[].all?` is true.
          def empty_scope(subjects)
            return nil unless subjects.empty?

            all = runner.tree.everything.reload.subjects
            return "idle: no plans yet; create one from the page or with openlanes create" if all.empty?
            return ALL_FINISHED if all.all? { FINISHED.include?(it.status.key) }

            no_quality if runner.awaiting_quality?
          end

          def no_quality
            "idle: desired_codebase_quality is not set in #{Config::FILE}; " \
              "no plan in scope to ask #{QualityQuestion::NAME} on"
          end

          def finished(subjects) = (ALL_FINISHED if subjects.all? { FINISHED.include?(it.status.key) })

          def halted
            bombs = runner.halted_by.map { it.feature.ordinal.to_s }
            "idle: halted by 💣 #{bombs.join(", ")}; answer, or resume anyway from the page" unless bombs.empty?
          end

          # Every reason, not the first: a run idle on answers and on a held
          # plan named only the answers, and the held plan looked forgotten.
          def reasons(subjects)
            waiting_reasons + verifying.map { |plan, note| "#{plan} #{note}" } + start_reasons(subjects) +
              hold_reasons + unfounded_reasons(subjects) + set_aside_reasons + breaker_reasons
          end

          # Plans out of scope because working them raised (issue 305), each
          # with what brings it back. They are not among `subjects`, so
          # without this a run whose only open plan is unreadable said every
          # plan was finished.
          def set_aside_reasons
            aside = runner.set_aside.entries
            aside.empty? ? [] : ["set aside: #{aside.join("; ")}"]
          end

          def breaker_reasons
            reason = runner.breaker.reason
            reason ? [reason] : []
          end

          # Plans {Candidates} will not start because their state's required
          # files are missing. Named, or the run would sit idle on "nothing
          # to do" beside a plan that looks perfectly workable in the listing.
          def unfounded_reasons(subjects)
            held = subjects.filter_map do |subject|
              state = subject.status
              missing = state.missing(subject)
              next if missing.empty? || Plans::StateMachine::SETTLED.include?(state.key)

              "#{subject.feature.ordinal} (#{state.label} needs #{missing.join(", ")})"
            end
            held.empty? ? [] : ["missing files: #{held.join("; ")}"]
          end

          # A CLI that cannot log in or is rate limited, and agents whose
          # starts keep failing.
          def start_reasons(subjects) = [cli_pause.reason, adapter_pause.reason, @stalls.reason(subjects)].compact

          def waiting_reasons
            failures = unblocking.respond_to?(:failures) ? unblocking.failures : {}
            failed = failures.keys
            blocked = waiting - failed
            [("waiting for answers on #{blocked.join(", ")}" unless blocked.empty?),
             (unless failed.empty?
                retrying = failed.select { waiting.include?(it) }
                left = failed - retrying
                [failed_line(retrying, failures, hint: true), failed_line(left, failures, hint: false)].compact.join("; ")
              end)].compact
          end

          def failed_line(ordinals, failures, hint:)
            return if ordinals.empty?

            named = ordinals.map { "#{it} (#{failures[it]})" }.join(", ")
            hint ? "unblock failed on #{named}; edit blocked.md to try again" : "unblock failed on #{named}"
          end

          def hold_reasons
            held = runner.held(runner.dependencies(except: untouchable), runner.global_lock(except: untouchable))
            over = budget_holds
            [("held by dependencies: #{pairs(held)}" unless held.empty?), ("held by budget: #{pairs(over)}" unless over.empty?)].compact
          end

          def pairs(map) = map.map { |o, why| "#{o} #{why}" }.join("; ")

          def listed(found) = found.empty? ? "idle: nothing to do" : "idle: #{found.join("; ")}"
        end
      end
    end
  end
end
