# frozen_string_literal: true

module OpenLanes
  module Locking
    # The contract every locking adapter keeps. {Distributed}, over
    # agent-lock's Ruby API on Redis, is the only one openlanes runs; the
    # specs put doubles in its place. Callers depend on these five methods
    # and nothing else.
    #
    # Rules an adapter must keep, because callers rely on them:
    #
    # - Thread safety. One adapter is shared by every thread of the process,
    #   so each method must be safe to call from several at once, and must
    #   return in bounded time: callers hold their own mutex around {#list}.
    # - Lifetime. A lock lives no longer than this process. An in-process
    #   adapter must name this process as the session, not its parent
    #   (agent-lock's `Identity` starts from `Process.ppid`), or the engine's
    #   locks outlive the engine.
    # - Redis only. A lock in agent-lock's file store is invisible to every
    #   other machine, so no adapter falls back to it.
    # - A passing fault is not permanent. Redis not answering, or a timeout,
    #   is {Unreadable} from {#list} and a `:failed` {Outcome} from
    #   {#acquire} and {#release}; callers ask again on the next call.
    # - A mismatch is told apart. A checkout whose locks live in another
    #   store is {Mismatch} from {#list} and a `:mismatch` {Outcome} from
    #   the rest: asking again changes nothing, so the message says what
    #   does. Reported as a passing fault, it kept every plan from starting
    #   for good, under a log line that named a holder nobody was.
    module Adapter
      # Bind the checkout's locks to Redis. Redis is the only store, so a
      # checkout bound to another is moved, and the locks that store held
      # are discarded: nobody reads them once it moves. Asked once, as a
      # run starts, so a mismatch is settled before any plan is tried.
      #
      # Each lock discarded is written to the log at warn and to STDERR as
      # it goes, by the adapter: the caller may be quiet, or may refuse the
      # run for another reason before it prints anything.
      #
      # @param root [String] anywhere inside the checkout
      # @return [Outcome] `:done`, with a message when something was moved
      #   and a line per lock discarded;
      #   `:mismatch` when the checkout's marker cannot be read, which is
      #   the one thing that makes moving it unsafe; `:failed` when Redis
      #   did not answer, and nothing was moved
      def bind(root) = raise(NotImplementedError)

      # Asks, and changes nothing.
      #
      # @param root [String] anywhere inside the checkout
      # @return [Fault, nil] why its locks are not in Redis; nil when they
      #   are, or live nowhere yet
      def fault(root) = raise(NotImplementedError)

      # @param root [String] the checkout whose register is read
      # @return [Array<Lock>] every active lock
      # @raise [Unreadable] when it could not be read this time
      def list(root) = raise(NotImplementedError)

      # @param scope [String] a path or glob, relative to +dir+
      # @param intent [String]
      # @param dir [String] where the scope is read from
      # @param as [String] the holder's agent id
      # @return [Outcome]
      def acquire(scope, intent, dir:, as:) = raise(NotImplementedError)

      # @param scope [String]
      # @param dir [String]
      # @param as [String]
      # @return [Outcome]
      def release(scope, dir:, as:) = raise(NotImplementedError)
    end
  end
end
