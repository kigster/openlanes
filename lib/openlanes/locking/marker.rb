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

      # Told nothing, by default.
      SILENT = ->(_) {}

      # @param root [String] anywhere inside the checkout
      # @param url [String, nil] the Redis to move to; nil only asks
      # @param keep [#call] given, before the file store is emptied, one
      #   line per lock in it that carries progress notes, the notes in it
      def initialize(root, url: nil, keep: SILENT)
        @tree = Agent::Lock::Tree.for(root)
        @url = url
        @keep = keep
      end

      # Why a Redis facade may not lock here, if anything. A checkout with
      # no marker at all is fine: the first lock taken writes `redis`.
      #
      # An empty marker is a fault, not "nothing yet": agent-lock refuses
      # every lock under one, so a run that took it for unclaimed started,
      # locked no plan, and ended saying it had succeeded.
      #
      # @return [Fault, nil]
      # @raise [Agent::Lock::Error] when `git` cannot name the checkout
      def fault
        case (name = recorded)
        when "redis" then nil
        when "file" then Fault.new(message: "this checkout's alock locks live in the file store, and the engine locks in Redis alone")
        when nil then (Fault.new(message: "#{path} is empty, so it names no lock store") if File.exist?(path))
        else Fault.new(message: "#{path} names #{name.inspect}, which is no lock store")
        end
      rescue Agent::Lock::Store::Mismatch => e
        # The only mismatch reading a marker raises: it is there, and
        # unreadable. Its cause carries the reason, with no text to cut.
        Fault.new(message: ["cannot read #{path}", e.cause&.message].compact.join(": "), mend: "fix its permissions or delete it")
      end

      # @return [Outcome] `:done` once the checkout is bound to Redis, with a
      #   message when this call moved it, and a line per lock it discarded
      # @raise [Agent::Lock::Error] when the marker cannot be read, or Redis
      #   does not answer: nothing was moved, and nothing discarded
      def move
        name = recorded
        return Outcome.new(status: :done) if name == "redis" || (name.nil? && !File.exist?(path))

        # Connected first, so a Redis that is down is found out before the
        # checkout is bound to it.
        target = Agent::Lock::Store.build("redis", @tree, redis_url: @url)
        name == "file" ? leave_file_store(target) : rebind(name)
      end

      private

      # @return [String, nil] what the marker says; nil when it is missing or empty
      # @raise [Agent::Lock::Store::Mismatch] when it is there and cannot be read
      def recorded = Agent::Lock::Store.recorded(@tree)

      # @return [String] where the marker is
      def path = Agent::Lock::Store.marker_path(@tree)

      # @param target [Agent::Lock::Store::RedisStore] connected
      # @return [Outcome]
      def leave_file_store(target)
        files = Agent::Lock::Store.build("file", @tree)
        files.all.select(&:notes?).each { @keep.call(noted(it)) }
        records = Agent::Lock::Manager.new(tree: @tree, store: files).switch_backend(target, discard: true).records
        message = "moved this checkout's alock locks from the file store to Redis"
        message += ", discarding #{records.size} file-store lock#{"s" unless records.size == 1}" if records.any?
        Outcome.new(status: :done, message:, discarded: records.map { discarded(it) })
      end

      # A marker that names no backend, or nothing, was refused by every
      # command since it was written, so no lock was ever taken under it and
      # no store needs emptying: `alock switch-backend` rebinds such a
      # checkout the same way.
      #
      # @param left [String, nil] what the marker named; nil when it was empty
      # @return [Outcome]
      def rebind(left)
        Agent::Lock::Store.rebind(@tree, "redis")
        was = left ? "its marker named #{left.inspect}, which is no store" : "its marker was empty"
        Outcome.new(status: :done, message: "bound this checkout's alock locks to Redis; #{was}")
      end

      # Notes are what a holder wrote down for whoever resumes the work
      # ("halfway: moved Invoice, Payment left"). The discard deletes the
      # only file they are in, so they are handed over first, whole: a line
      # naming a path that no longer exists would keep nothing.
      #
      # @param record [Agent::Lock::Record] a lock about to be discarded
      # @return [String] one line: the record's file, scope, holder, intent and notes
      def noted(record)
        said = record.intent.strip.gsub(/\s*\n\s*/, " | ")
        "file-store lock #{record.path || record.id} (#{record.scope} held by #{record.agent_id}) is about to be discarded; it says: #{said}"
      end

      # @param record [Agent::Lock::Record] a lock deleted from the file store
      # @return [String] the record's file, what it locked and who held it
      def discarded(record)
        "discarded file-store lock #{record.path || record.id}: #{record.scope} held by #{record.agent_id}"
      end
    end
  end
end
