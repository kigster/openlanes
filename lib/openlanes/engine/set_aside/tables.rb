# frozen_string_literal: true

module OpenLanes
  module Engine
    class SetAside
      # The maps {SetAside} holds, and the per-tick memo of {#holds?}. Mixed
      # in so the public class stays under the metrics cap.
      module Tables
        private

        # @param live [Array<String>] ordinals still in the tree
        def keep(live)
          present = live.to_h { [it, true] }
          gone = (@unreadable.keys + @held.keys + @tries.keys + @shelves.ordinals).uniq.reject { present.key?(it) }
          gone.each do |ordinal|
            @unreadable.delete(ordinal)
            @held.delete(ordinal)
            @tries.delete(ordinal)
            @memo&.delete(ordinal)
          end
          @shelves.prune(present)
        end

        def check(ordinal, dir)
          news = nil
          held = @mutex.synchronize do
            news = look(ordinal, dir)
            @memo&.delete(ordinal)
            judged(ordinal)
          end
          say(ordinal, news)
          held
        end

        def cached(ordinal)
          return @memo[ordinal] if @memo&.key?(ordinal)

          held = yield
          @memo[ordinal] = held if @memo
          held
        end

        def judged(ordinal)
          @held.delete(ordinal) if @held[ordinal] && @clock.now >= @held[ordinal].retry_at
          !@unreadable.dig(ordinal, :entry).nil? || @held.key?(ordinal)
        end

        # The file is parsed only when it changed since the last look, and a
        # folder that is gone (a copy of the plan from before a rename) is
        # not looked at: read as "no file, so nothing wrong", it would put a
        # plan whose real folder is unreadable back in play for a tick.
        #
        # @return [Entry, Symbol, nil] what changed: the new entry, `:repaired`, or nothing
        def look(ordinal, dir) = Watch.look(@unreadable, ordinal, dir)

        # Outside the lock, since a log tap may itself ask what is in scope.
        def say(ordinal, news)
          case news
          when Entry then UI.log("set aside after an error: #{news.reason}; #{news.remedy}", level: :error, plan: ordinal)
          when :repaired then UI.log("back in play: its #{Plans::PlanState::FILENAME} reads again", plan: ordinal)
          end
        end
      end
    end
  end
end
