# frozen_string_literal: true

module OpenLanes
  module Engine
    class Dispatcher
      class Start < Step
        # A plan made ready for a round once it is held: a review round opened,
        # the plan no longer finished, its checkout prepared, and the job built.
        class Launch < Step
          # @param desk [Desk]
          # @param jobs [Jobs]
          # @param settle [Settle] ends a review round's replacements
          def initialize(desk, jobs:, settle:)
            super(desk)
            @jobs = jobs
            @settle = settle
          end

          # Once a round, by whichever reviewer opens it: the rest start at 👀.
          #
          # @param from [Symbol] the state the plan was dispatched in
          # @return [void]
          def open(agent, subject, from)
            mark(agent, subject, from) if agent.phase.to_s == REVIEW_PHASE && !runner.dry_run?
            finishes.unfinish(subject)
          end

          # @param subject [OpenLanes::Plans::Subject] the plan as it is named
          #   now, after any rename on start: its state is the one the round
          #   works in and is counted among
          # @param from [Symbol] the state the plan was dispatched in
          # @param round [Integer] the round to tell the agent ({Desk#next_round})
          # @return [OpenLanes::Engine::Dispatcher::Job]
          def job(agent, subject, from:, round:)
            ordinal = subject.feature.ordinal.to_s
            task = prepare(agent, subject, round, from)
            pending(@jobs.build(task,
              timed_handle(ordinal, agent, round, subject),
              from:,
              state: subject.status.key,
              rounds: rounds_allowed(agent, subject)))
          end

          private

          # The pull request marked as being read: by the reviewer that opens
          # the round, and again by each later group.
          def mark(agent, subject, from)
            if from == :ready_for_review
              runner.reviews.started(subject)
              @settle.end_replacements(subject.feature.ordinal.to_s)
            elsif agent.review_stage > 1
              # The first group's verdict took `review-in-progress` off; a
              # later group reading the pull request puts it back.
              runner.reviews.started(subject)
            end
          end

          # A rebase still to run shows what it will do.
          def pending(job)
            refresh = job.task.refresh
            job.message = refresh.summary if refresh&.kind == :pending
            job
          end

          # A checkout another agent is working in is never moved under it.
          def prepare(agent, subject, round, from)
            ordinal = subject.feature.ordinal.to_s
            idle = running.none? { plan_of(it) == ordinal }
            joining = mid_review?(agent, from)
            runner.prepare(agent, subject, round, refresh: idle && !joining, follow: idle && joining, hold: rebases.hold(ordinal))
          end

          # A reviewer joining a round that is already open. The rebase a
          # refresh makes is pushed to the pull request, which starts CI
          # again, and the verdicts already given were given on the head CI
          # had passed: a push under the last group of reviewers had their
          # pass refused over CI the harness itself had just restarted
          # (#303). So the branch is brought up to date once, by the reviewer
          # that opens the round from 🟢, where every verdict is still to
          # come and a later group waits for green CI anyway
          # ({Reviews#due?}). After the round it is the next agent's start
          # that refreshes it, or the conflict sweep before a merge.
          #
          # A reviewer that joins still has to read the head the pull
          # request has, which may be newer than the checkout: a round
          # reopened over a new head once read the old tree. So its checkout
          # follows the pull request's branch, fetched and fast-forwarded,
          # with nothing pushed ({Vcs::Worktree#follow}).
          def mid_review?(agent, from) = agent.phase.to_s == REVIEW_PHASE && from != :ready_for_review

          # A round a person gave more time to (E1) starts with it.
          def timed_handle(ordinal, agent, round, subject)
            handle = @jobs.handle(ordinal, agent, round)
            bonus = runner.dry_run? ? 0 : extensions.take_seconds(subject.feature.path, agent.name, subject.status.key)
            handle.extend!(bonus) if bonus.positive?
            handle
          end
        end
      end
    end
  end
end
