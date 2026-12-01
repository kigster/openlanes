# frozen_string_literal: true

require "agent/lock"

module OpenLanes
  module Locking
    # {Adapter} over agent-lock's Ruby API, in this process: no fork and exec
    # of `alock` per call. Every lock lives in Redis, the engine's own
    # ({Locking.redis_url}), so it reaches across machines.
    #
    # Redis only, never the file store: a lock on one machine's disk is
    # invisible to an engine on another, which is the collision the register
    # exists to prevent. A Redis that does not answer is a passing fault, a
    # `:failed` {Outcome} or {Unreadable}, and the engine leaves plans alone
    # until it answers. agent-lock keeps no facade whose build failed, so
    # each call asks Redis again.
    #
    # Which Redis: the one the engine runs on, named on every call, not
    # whatever `$REDIS_URL` says. An engine given `--redis-url` or a
    # `redis_url:` in its config once locked on another Redis than the one
    # its board and plan claims live in. agent-lock keeps one facade per URL.
    #
    # Thread safety: a facade is frozen and builds a fresh manager per call,
    # and `Agent::Lock.distributed` is memoized thread-safely, so calls run
    # side by side with no mutex here.
    #
    # Lifetime: a facade ties a lock to the Ruby process that took it
    # (agent-lock's `holder: :process`, its default), read on every call, so
    # every lock ends with openlanes, and a fork holds its own.
    #
    # Parent: none. The engine is a top-level service, but agent-lock infers
    # a parent for any named holder: whatever session launched the process.
    # A lock that session held then did not block the engine, so each call
    # says there is no parent.
    class Distributed
      include Adapter

      # The Redis-only facade on one URL, kept by agent-lock; raises
      # RedisUnavailableError when that Redis does not answer.
      FACADE = ->(url) { Agent::Lock.distributed(redis_url: url) }

      # What can go wrong in one call that may go right in the next: Redis
      # not answering or dropping, a scope outside the checkout, `git` or
      # `ps` failing underneath.
      PASSING = [Agent::Lock::Error, Agent::Lock::RedisUnavailableError, ::Redis::BaseError, SystemCallError].freeze

      # The checkout's backend marker names another store than Redis. A
      # child of `Agent::Lock::Error`, so it is rescued ahead of {PASSING}:
      # the next call gets the same answer, and only a switch changes it.
      MISMATCH = Agent::Lock::Store::Mismatch

      # @param facade [#call] see {FACADE}
      # @param url [#call] the Redis to lock on, asked on every call so a
      #   URL the run settles after this adapter was made still reaches it
      def initialize(facade: FACADE, url: -> { Locking.redis_url })
        @facade = facade
        @url = url
      end

      # What a move discarded is said here, as it happens, and not left to
      # the caller: a run that bound the checkout and was then refused for
      # another reason, or was run with `--quiet`, once deleted a live
      # holder's lock with nothing on the terminal or in the log. A lock's
      # progress notes go to the log before the move deletes their file.
      #
      # @param root [String]
      # @return [Outcome]
      def bind(root)
        Marker.new(root, url: @url.call, keep: ->(line) { UI.log(line, level: :warn) }).move.tap { announce(it) }
      rescue MISMATCH => e
        # A marker that cannot be read: agent-lock's line says how to mend it.
        Outcome.new(status: :mismatch, message: first_line(e))
      rescue *PASSING => e
        Outcome.new(status: :failed, message: first_line(e))
      end

      # @param root [String]
      # @return [Fault, nil]
      def fault(root)
        Marker.new(root).fault
      rescue *PASSING => e
        Fault.new(message: first_line(e))
      end

      # @param root [String]
      # @return [Array<Lock>]
      # @raise [Unreadable]
      def list(root)
        facade.list(dir: root).records.filter_map do |record|
          lock_of(record) if record.status == Agent::Lock::Record::ACTIVE
        end
      rescue MISMATCH => e
        raise Mismatch, way_out(e, root)
      rescue *PASSING => e
        raise Unreadable, first_line(e)
      end

      # @return [Outcome] `:done` for `:acquired` and `:already_mine`;
      #   `:refused` names the holder in the way
      def acquire(scope, intent, dir:, as:) = change(dir) { facade.acquire(scope, intent, dir:, agent_id: as, parent_id: false) }

      # @return [Outcome] `:done` for `:released`, `:refused` for `:not_found`
      def release(scope, dir:, as:)
        change(dir) do
          result = facade.release(scope, dir:, agent_id: as, parent_id: false)
          next Outcome.new(status: :refused, message: "NOT LOCKED #{scope}") if result.status == :not_found

          result
        end
      end

      private

      # A warn-level log line and a STDERR line per lock, whatever the
      # caller prints or does next.
      #
      # @param outcome [Outcome]
      # @return [void]
      def announce(outcome)
        UI.log(outcome.message, level: :warn) unless outcome.message.empty?
        outcome.discarded.each do |line|
          UI.log(line, level: :warn)
          UI.line(line, bullet: "!")
        end
      end

      # @param dir [String] inside the checkout asked about
      # @yieldreturn [Agent::Lock::Manager::Result, Outcome]
      # @return [Outcome]
      def change(dir)
        answer = yield
        answer.is_a?(Outcome) ? answer : Outcome.new(status: :done, message: answer.message.to_s)
      rescue Agent::Lock::Refused => e
        Outcome.new(status: :refused, message: first_line(e), holder: e.result&.record&.then { lock_of(it).to_s })
      rescue MISMATCH => e
        Outcome.new(status: :mismatch, message: way_out(e, dir))
      rescue *PASSING => e
        Outcome.new(status: :failed, message: first_line(e))
      end

      # @return [Agent::Lock::Facade] the one for the current URL
      # @raise [Agent::Lock::RedisUnavailableError]
      def facade = @facade.call(@url.call)

      # agent-lock names the Redis it could not reach by its whole URL, and
      # this line goes to the log, so a password in that URL would too.
      #
      # @param error [Exception]
      # @return [String] its first line, any URL's credentials masked
      def first_line(error) = error.message.lines.first.to_s.strip.gsub(%r{\S+://\S+}) { Live.redact(it) }

      # agent-lock's own advice ends "build it with strategies: %w[file]",
      # which is for whoever wrote the facade. Whoever reads the log needs
      # what mends this checkout, so the marker is asked what is wrong with
      # it: a switch moves one that names another store, and does nothing
      # for one that cannot be read.
      #
      # @param error [Agent::Lock::Store::Mismatch]
      # @param dir [String] inside the checkout that refused
      # @return [String] what is wrong, then what mends it
      def way_out(error, dir)
        fault = Marker.new(dir).fault or return first_line(error)
        "#{fault.message}; #{fault.mend || "run: #{Marker::SWITCH}"}"
      rescue *PASSING
        first_line(error)
      end

      # @param record [Agent::Lock::Record]
      # @return [Lock]
      def lock_of(record)
        Lock.new(agent: record.agent_id.to_s, scope: record.scope.to_s, tree: record.tree.to_s, intent: presence(record.intent))
      end

      # @param text [String, nil]
      # @return [String, nil]
      def presence(text) = text.to_s.strip.empty? ? nil : text.strip
    end
  end
end
