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

      # @param clock [#now]
      def initialize(clock: Container["clock"])
        @clock = clock
        @mutex = Mutex.new
        @unreadable = {}
        @held = {}
        @tries = Hash.new(0)
      end

      # Whether the plan is stepped around right now. Looks at the plan's
      # `state.json` first, which costs one `stat` unless the file changed
      # since the last look, and says so once when the answer changes.
      #
      # @param subject [OpenLanes::Plans::Subject] as the tree has it now: a
      #   copy from before a rename names a folder that is gone
      # @return [Boolean]
      def holds?(subject) = check(subject.feature.ordinal.to_s, subject.feature.path.to_s)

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
          @held[ordinal] = Entry.new(ordinal:, reason:, remedy: "tried again in #{wait}s", retry_at: @clock.now + wait)
        end
      end

      # The plan started, so its next failure is a first one again.
      #
      # @param ordinal [#to_s]
      # @return [void]
      def forget(ordinal)
        @mutex.synchronize do
          @tries.delete(ordinal.to_s)
          @held.delete(ordinal.to_s)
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

      private

      def check(ordinal, dir)
        news = nil
        held = @mutex.synchronize do
          news = look(ordinal, dir)
          @held.delete(ordinal) if @held[ordinal] && @clock.now >= @held[ordinal].retry_at
          !@unreadable.dig(ordinal, :entry).nil? || @held.key?(ordinal)
        end
        say(ordinal, news)
        held
      end

      # The file is parsed only when it changed since the last look, and a
      # folder that is gone (a copy of the plan from before a rename) is not
      # looked at: read as "no file, so nothing wrong", it would put a plan
      # whose real folder is unreadable back in play for a tick.
      #
      # @return [Entry, Symbol, nil] what changed: the new entry, `:repaired`, or nothing
      def look(ordinal, dir)
        return nil unless File.directory?(dir)

        print = fingerprint(dir)
        seen = @unreadable[ordinal]
        return nil if seen && seen[:print] == print

        entry = verdict(ordinal, dir)
        @unreadable[ordinal] = { print:, entry: }
        entry || (:repaired if seen && seen[:entry])
      end

      # @return [Entry, nil] nil for a file that reads
      def verdict(ordinal, dir)
        Plans::PlanState.for(dir).read
        nil
      rescue Plans::PlanState::Unreadable => e
        Entry.new(ordinal:, reason: e.reason, remedy: REPAIR, retry_at: nil)
      end

      # What changes whenever the file does: {Plans::PlanState::Document}
      # renames a new file over the old one, and an editor or `git checkout`
      # moves its time or its size.
      #
      # @return [Array, nil] nil when there is no file to stat
      def fingerprint(dir)
        stat = File.stat(File.join(dir, Plans::PlanState::FILENAME))
        [stat.ino, stat.size, stat.mtime.to_r]
      rescue SystemCallError
        nil
      end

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
