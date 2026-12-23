# frozen_string_literal: true

module OpenLanes
  module Engine
    # An engine-wide fault, as opposed to one plan's (issue 305, the review
    # of PR 316). {Dispatcher::Containment} trips it when the same contained
    # error hits several plans in one pass, or when the error is one no plan
    # can put right (a full disk). Starts pause globally; no plan is capped
    # and no card is asked. A staying run retries with backoff and lets go
    # once a start succeeds.
    class Breaker
      # Seconds to the first retry, doubled after each trip up to {CEILING}.
      # Same interval a failed start waits ({Dispatcher::Desk::FailedStarts::BACKOFF}),
      # kept as a literal so loading this file does not load the dispatcher.
      FIRST = 30

      # @return [Integer]
      CEILING = 120

      # Errnos that are the machine's, even when they surface on one plan.
      WIDE = [Errno::ENOSPC, Errno::EDQUOT, Errno::ENOMEM, Errno::EROFS].freeze

      # One trip, as the live snapshot sends it.
      #
      # @!attribute [r] reason
      #   @return [String]
      # @!attribute [r] retry_at
      #   @return [Time]
      # @!attribute [r] ordinals
      #   @return [Array<String>] the plans the pass hit, for the log
      Entry = Data.define(:reason, :retry_at, :ordinals) do
        # @return [Hash]
        def to_h = { reason:, retry_at: retry_at.iso8601, ordinals: }
      end

      # @param clock [#now]
      def initialize(clock: Container["clock"])
        @clock = clock
        @mutex = Mutex.new
        @open = nil
        @tries = 0
        @key = nil
      end

      # @param error [Exception]
      # @return [Boolean] whether this error is the machine's even on one plan
      def self.wide?(error) = WIDE.any? { error.is_a?(it) }

      # A key two errors share when they are the same fault, not two plans'
      # coincidences. Paths and plan numbers are stripped, so two worktree
      # failures that name different folders still match.
      #
      # @param error [Exception]
      # @return [Array]
      def self.key(error)
        if error.is_a?(SystemCallError)
          [error.class, error.errno]
        else
          [error.class, error.message.to_s.gsub(%r{\d{3}\.\d{2}|/\S+}, "*").lines.first.to_s.strip]
        end
      end

      # @param error [Exception]
      # @param ordinals [Array<String>]
      # @return [Entry]
      def trip(error, ordinals)
        entry = record(error, ordinals)
        UI.log("engine-wide fault: #{error.class}: #{entry.reason}; starts paused until #{entry.retry_at.utc.iso8601}; " \
               "no plan was capped",
          level: :error,
          error: error.class.name,
          plans: entry.ordinals.join(","))
        entry
      end

      # A start succeeded: the fault is gone.
      #
      # @return [void]
      def clear
        said = @mutex.synchronize do
          next false unless @open

          @open = nil
          @tries = 0
          @key = nil
          true
        end
        UI.log("engine-wide fault cleared: starts resume") if said
      end

      # @return [Boolean] whether starts must wait: true until {Entry#retry_at}
      def paused?
        @mutex.synchronize { !@open.nil? && @clock.now < @open.retry_at }
      end

      # @return [Boolean] whether a fault is held, including the half-open window
      def open? = @mutex.synchronize { !@open.nil? }

      # @return [Entry, nil]
      def entry = @mutex.synchronize { @open }

      # @return [String, nil] the idle line's clause
      def reason
        held = entry or return nil
        wait = [(held.retry_at - @clock.now).ceil, 0].max
        "starts paused: #{held.reason}; retried in #{wait}s"
      end

      private

      def record(error, ordinals)
        @mutex.synchronize do
          key = self.class.key(error)
          @tries = @key == key ? @tries + 1 : 1
          @key = key
          wait = [FIRST * (2**(@tries - 1)), CEILING].min
          @open = Entry.new(reason: brief(error), retry_at: @clock.now + wait, ordinals: ordinals.map(&:to_s))
        end
      end

      def brief(error) = error.message.to_s.lines.first.to_s.strip
    end
  end
end
