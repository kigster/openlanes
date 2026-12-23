# frozen_string_literal: true

module OpenLanes
  module Engine
    module Unblocking
      # A block is a question, not the agent running out of turns. The ok
      # in-engine drain already hands the rounds back ({Settler}). Any other
      # route that leaves the folder — `openlanes unblock` from another
      # terminal, a person deleting `blocked.md`, a drain that retired the
      # file and then came back not-ok — used to leave history ending in
      # Blocked, so the asker was never offered again until the engine
      # restarted (issue 301). After the tree's names are honest, a plan that
      # is no longer ⭕/🛑/💣 gets those rounds back the same way.
      class Forgiver
        # @param desk [Dispatcher::Desk]
        def initialize(desk)
          @desk = desk
        end

        # @return [void]
        def call
          each_candidate { |ordinal| release(ordinal) }
        end

        private

        def each_candidate
          seen = {}
          blocked_in_history.each { seen[it] = true }
          failures.each { seen[it] = true }
          seen.each_key { |ordinal| yield ordinal unless still_blocked?(ordinal) }
        end

        def still_blocked?(ordinal)
          subject = @desk.runner.tree.locate(ordinal)
          subject && Dispatcher::BLOCKED.include?(subject.status.key)
        end

        def blocked_in_history
          @desk.mutex.synchronize do
            @desk.history.filter_map { |(plan, _), entries| plan if entries.any? { it[:status] == "Blocked" } }
          end
        end

        def failures
          drain = @desk.unblocking
          drain.respond_to?(:failures) ? drain.failures.keys : []
        end

        def release(ordinal)
          @desk.forget_blocked(ordinal)
          drain = @desk.unblocking
          drain.forget(ordinal) if drain.respond_to?(:forget)
          @desk.wake!
        end
      end
    end
  end
end
