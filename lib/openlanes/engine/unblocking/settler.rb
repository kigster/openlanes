# frozen_string_literal: true

module OpenLanes
  module Engine
    module Unblocking
      # A drained plan's agents get their rounds back: a block is a question,
      # not the agent running out of turns. A failed drain is remembered with
      # its reason, which the idle line names until `blocked.md` changes.
      class Settler
        # @param context [Steps::Context]
        # @param history [#call] see {Unblocking.drainer}
        # @param reopener [Reopener]
        def initialize(context, history:, reopener:)
          @context = context
          @history = history
          @reopener = reopener
          @failed = {}
        end

        # @return [Hash{String => String}] each failed plan's reason
        def failures = @failed

        # A new answer set is about to be tried; the old failure no longer says anything.
        #
        # @param ordinal [String]
        # @return [void]
        def forget(ordinal) = @failed.delete(ordinal)

        # @param drain [Drain]
        # @return [void]
        def call(drain)
          outcome = drain.outcome
          return settle_failure(drain, outcome) if outcome.is_a?(Exception) || !outcome.ok

          @failed.delete(drain.ordinal)
          @reopener.call(drain, outcome) unless outcome.waiting.empty?
          drained(drain.ordinal)
          UI.log(outcome.cleared? ? "unblocked: blocked.md retired" : "unblock folded #{outcome.folded.size}",
            plan: drain.ordinal)
        end

        private

        # The broker may already have retired blocked.md. History still
        # ending in Blocked would hide both the failure and the asker
        # (issue 301); the idle line keeps the reason until the folder
        # leaves ⭕/🛑/💣 and {Forgiver} forgets it.
        #
        # @return [void]
        def settle_failure(drain, outcome)
          failed(drain, outcome)
          drained(drain.ordinal) if retired?(drain)
        end

        # @return [void]
        def drained(ordinal)
          @history.call(ordinal)
          @context.reopen.call(ordinal)
          @context.wake.call
        end

        # @return [void]
        def failed(drain, outcome)
          note = outcome.is_a?(Exception) ? outcome.message : outcome.note
          @failed[drain.ordinal] = note
          UI.log("unblock failed: #{note}", level: :warn, plan: drain.ordinal)
        end

        # @return [Boolean] blocked.md is gone, so the plan has left the block
        def retired?(drain)
          outcome = drain.outcome
          return outcome.cleared? if outcome.respond_to?(:cleared?)

          subject = @context.runner&.tree&.locate(drain.ordinal)
          subject && !subject.file?("blocked.md")
        end
      end
    end
  end
end
