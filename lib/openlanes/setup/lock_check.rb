# frozen_string_literal: true

module OpenLanes
  module Setup
    # Where one project's alock locks live (issue 296), as a {Check}.
    #
    # {Machine#call} has already moved them to Redis if it could, and the ✓
    # says so when it did: the locks that move discarded were named on
    # STDERR as they went. A ✗ gives the fix for what is actually wrong. A
    # marker that cannot be read is not mended by running setup again, and
    # a dry run with Redis answering was once told to wait for Redis.
    class LockCheck
      # @param root [String] the project
      # @param locks [#fault] the alock register, see {Locking}
      # @param bound [Locking::Outcome, nil] what the move came to; nil when
      #   none was tried, on a dry run or a bare check
      # @param reachable [#call] whether Redis answers, asked only for the fix
      def initialize(root:, locks:, bound:, reachable:)
        @root = root
        @locks = locks
        @bound = bound
        @reachable = reachable
      end

      # @return [Check]
      def call
        fault = @locks.fault(@root)
        return Check.new(name: "locks", ok: true, detail: moved || "this checkout's alock locks live in Redis", fix: nil) unless fault

        Check.new(name: "locks",
          ok: false,
          detail: [fault.message, (@bound.message if @bound&.failed?)].compact.join(": "),
          fix: fault.mend || fix)
      end

      private

      # @return [String, nil] what the move did, in its own words
      def moved = @bound&.message.to_s.then { it unless it.empty? }

      # Nothing was tried and Redis answers: this was a dry run, or a bare
      # check, and the real run is the fix. Otherwise the move needs Redis.
      #
      # @return [String]
      def fix
        return "openlanes setup, once Redis answers" unless @bound.nil? && @reachable.call

        "openlanes setup without -n, which moves this checkout's locks to Redis and discards the file store's"
      end
    end
  end
end
