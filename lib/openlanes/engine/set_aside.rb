# frozen_string_literal: true

module OpenLanes
  module Engine
    # The plans a run steps around because working them raised (issue 305),
    # and what brings each one back. {Runner#in_scope?} asks it, so every
    # step that walks the plans in scope leaves a plan here alone without
    # knowing why.
    #
    # Two things put a plan here:
    #
    # - Its `state.json` cannot be read. Nearly every step reads that file,
    #   so the plan is found by looking ({#holds?} parses the file once per
    #   change to it) rather than by waiting for whichever step trips first.
    #   It comes back the moment the file reads again. Nothing here writes,
    #   moves or deletes the file: what is in it is a person's to repair.
    # - Something else about it raised ({#hold}, called by
    #   {Dispatcher::Containment}). It comes back after a wait that doubles
    #   with each failure in a row, since most such failures (a branch
    #   checked out elsewhere, a full disk) are put right without a word to
    #   the engine.
    #
    # Kept in memory: an engine that restarts looks at every plan again, and
    # an unreadable file is found again on its first pass.
    class SetAside
      # What the idle line and the log say a person should do about a
      # `state.json` that cannot be read.
      REPAIR = "repair the file (resolve the conflict markers, or restore it from git) and the plan is picked up again, with no restart"

      # One plan set aside.
      #
      # @!attribute [r] ordinal
      #   @return [String]
      # @!attribute [r] reason
      #   @return [String] what raised
      # @!attribute [r] remedy
      #   @return [String] what brings the plan back
      # @!attribute [r] retry_at
      #   @return [Time, nil] when it is tried again; nil when only a repair
      #     brings it back
      Entry = Data.define(:ordinal, :reason, :remedy, :retry_at) do
        # @return [String] the plan, why it is set aside and what to do
        def to_s = "#{ordinal} (#{reason}; #{remedy})"
      end

      include Tables

      # @param clock [#now]
      def initialize(clock: Container["clock"])
        @clock = clock
        @mutex = Mutex.new
        @unreadable = {}
        @held = {}
        @tries = Hash.new(0)
        @memo = nil
        @shelves = Shelves.new
      end

      # Drop entries whose folders are gone, and start this tick's `holds?`
      # memo. A stale pre-rename path is not gone: {#keep} keys by ordinal.
      #
      # @param subjects [Array<OpenLanes::Plans::Subject>] the tree's plans
      #   right now, including those this register holds
      # @return [void]
      def begin_tick(subjects)
        live = subjects.map { it.feature.ordinal.to_s }
        @mutex.synchronize do
          @memo = {}
          keep(live)
        end
      end

      # Whether the plan is stepped around right now. `@memo` lives under
      # `@mutex` with the rest of this register (`docs/thread-safety.md`).
      #
      # @param subject [OpenLanes::Plans::Subject] as the tree has it now: a
      #   copy from before a rename names a folder that is gone
      # @return [Boolean]
      def holds?(subject)
        news = nil
        ordinal = subject.feature.ordinal.to_s
        held = @mutex.synchronize { cached(ordinal) { news = look(ordinal, subject.feature.path.to_s); judged(ordinal) } }
        say(ordinal, news)
        held
      end

      # @param dir [String] a plan folder
      # @return [Boolean] whether that folder's `state.json` is why its plan
      #   is set aside; false for a path that is no plan folder
      def unreadable?(dir)
        ordinal = Plans::Feature.parse(dir)&.ordinal&.to_s or return false
        check(ordinal, dir.to_s)
        @mutex.synchronize { !@unreadable.dig(ordinal, :entry).nil? }
      end

      # Set a plan aside for a while. Each failure in a row doubles the wait,
      # up to the cap a failed start has ({Dispatcher::Desk::FailedStarts}),
      # and from there it is tried at that longest interval: the cause may
      # lie outside the plan, and nobody would think to tell the engine.
      #
      # @param subject [OpenLanes::Plans::Subject]
      # @param reason [String]
      # @return [Entry]
      def hold(subject, reason)
        ordinal = subject.feature.ordinal.to_s
        @mutex.synchronize do
          tries = [@tries[ordinal] += 1, Dispatcher::Desk::FailedStarts::CAP].min
          wait = Dispatcher::Desk::FailedStarts::BACKOFF * (2**(tries - 1))
          entry = Entry.new(ordinal:, reason:, remedy: "tried again in #{wait}s", retry_at: @clock.now + wait)
          @held[ordinal] = entry
          @memo&.delete(ordinal)
          entry
        end
      end

      # The plan started, so its next failure is a first one again.
      #
      # @param ordinal [#to_s]
      # @return [void]
      def forget(ordinal)
        @mutex.synchronize do
          key = ordinal.to_s
          @tries.delete(key)
          @held.delete(key)
          @memo&.delete(key)
        end
      end

      # @return [Array<Entry>] every plan set aside now, lowest ordinal first
      def entries
        @mutex.synchronize do
          now = @clock.now
          @held.delete_if { |_, entry| now >= entry.retry_at }
          (@unreadable.values.filter_map { it[:entry] } + @held.values).uniq(&:ordinal).sort_by(&:ordinal)
        end
      end

      # @return [Array<String>] ordinals currently set aside
      def ordinals = entries.map(&:ordinal)

      # A round that ended while the plan was unreadable, to close once the
      # file reads again: {Dispatcher::Settle#shelve} cannot write
      # `handed_back` into a file it cannot parse.
      #
      # @param ordinal [#to_s]
      # @param agent [String]
      # @param round [Integer]
      # @return [void]
      def remember_shelf(ordinal, agent, round)
        @mutex.synchronize { @shelves.remember(ordinal, agent, round) }
      end

      # @param ordinal [#to_s]
      # @return [Array<Hash>] shelves for a plan that is readable again
      def take_shelves(ordinal)
        @mutex.synchronize { @shelves.take(ordinal) }
      end
    end
  end
end
