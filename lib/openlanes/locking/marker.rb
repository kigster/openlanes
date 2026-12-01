# frozen_string_literal: true

require "agent/lock"

module OpenLanes
  module Locking
    # One checkout's backend marker, and the move to Redis.
    #
    # agent-lock binds a checkout to the store it used first, in
    # `<git-common-dir>/agent-locks/backend`, and refuses every caller that
    # asks for the other one: two stores in one checkout would each hand out
    # the same scope. One `alock` run while Redis was not answering leaves
    # `file` there, and the engine, which locks on Redis alone, was then
    # refused every plan on every rescan with nothing saying why.
    #
    # Redis is the only store openlanes locks in, so a `file` marker is not
    # honoured: the checkout is moved, and what the file store held is
    # discarded. Those locks were written by an `alock` that has since
    # changed its records, and nobody reads the file store once the marker
    # moves, so one kept there would block nobody while telling its holder
    # it held something. Each one discarded is named in the answer.
    #
    # The move is agent-lock's own `switch-backend --discard-locks`, asked
    # in process: it runs under the file store's mutex, deletes that store's
    # lock records and thaws what they froze, and touches nothing else.
    class Marker
      # The command that moves a checkout by hand, said wherever a mismatch is.
      SWITCH = "alock switch-backend redis"

      # How many of the locks discarded an answer names.
      NAMED = 3

      # @param root [String] anywhere inside the checkout
      # @param url [String] the Redis to move to
      def initialize(root, url:)
        @tree = Agent::Lock::Tree.for(root)
        @url = url
      end

      # @return [Boolean] whether a Redis facade may lock here: the marker
      #   says redis, or nothing yet, and the first lock taken writes it
      # @raise [Agent::Lock::Error] when the marker cannot be read
      def redis? = [nil, "redis"].include?(recorded)

      # @return [Outcome] `:done` once the checkout is bound to Redis, with a
      #   message when this call moved it, naming the locks it discarded
      # @raise [Agent::Lock::Error] when the marker cannot be read, or Redis
      #   does not answer: nothing was moved, and nothing discarded
      def move
        return Outcome.new(status: :done) if redis?

        # Connected first, so a Redis that is down is found out before the
        # checkout is bound to it.
        target = Agent::Lock::Store.build("redis", @tree, redis_url: @url)
        recorded == "file" ? leave_file_store(target) : rebind
      end

      private

      # @return [String, nil] what the marker says
      def recorded = Agent::Lock::Store.recorded(@tree)

      # @param target [Agent::Lock::Store::RedisStore] connected
      # @return [Outcome]
      def leave_file_store(target)
        files = Agent::Lock::Store.build("file", @tree)
        result = Agent::Lock::Manager.new(tree: @tree, store: files).switch_backend(target, discard: true)
        Outcome.new(status: :done, message: "moved this checkout's alock locks from the file store to Redis#{discarded(result.records)}")
      end

      # A marker that names no backend was refused by every command since it
      # was written, so no lock was ever taken under it and no store needs
      # emptying: `alock switch-backend` rebinds such a checkout the same way.
      #
      # @return [Outcome]
      def rebind
        left = recorded
        Agent::Lock::Store.rebind(@tree, "redis")
        Outcome.new(status: :done, message: "bound this checkout's alock locks to Redis; its marker named #{left.inspect}, which is no store")
      end

      # @param records [Array<Agent::Lock::Record>] the locks deleted from the file store
      # @return [String] "" when there were none
      def discarded(records)
        return "" if records.empty?

        named = records.first(NAMED).map { "#{it.scope} held by #{it.agent_id}" }
        named << "and #{records.size - NAMED} more" if records.size > NAMED
        ", discarding #{records.size} file-store lock#{"s" unless records.size == 1} (#{named.join(", ")})"
      end
    end
  end
end
