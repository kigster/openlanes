# frozen_string_literal: true

require "socket"

module OpenLanes
  # The alock register (the agent-lock gem), behind one adapter. Every call
  # openlanes makes to alock goes through {.adapter}; nothing else runs it.
  #
  # It sits below both {Engine} and {Execution}. The engine takes the plan
  # folder claims; the executor tells each agent whose child it is. When the
  # holder id lived in `Engine`, `Execution::Launcher` had to call up into
  # `Engine`, which already depends on `Execution`, and the two namespaces
  # formed a cycle. Both now depend on this one instead.
  #
  # {Distributed} asks agent-lock's Ruby API in this process, on Redis and
  # nowhere else. The specs put a double in its place through {.adapter=},
  # with no caller changing.
  module Locking
    # The environment variable alock reads a holder's parent from.
    PARENT_VARIABLE = "AGENT_PARENT_ID"

    # The environment variable that pins `alock` to one backend. Agents get
    # it set to Redis, the store {Distributed} uses: left to choose, `alock`
    # takes the file store when Redis does not answer, and a lock on one
    # machine's disk is invisible to the engine and to every other machine.
    BACKEND_VARIABLE = "AGENT_LOCK_BACKEND"

    # The environment variable that names the one Redis `alock` may use,
    # with no fallback. Agents get the engine's own ({.redis_url}). Not
    # `REDIS_URL`: the project an agent is building may read that for a
    # Redis of its own, and a shell profile may export it again.
    REDIS_URL_VARIABLE = "AGENT_LOCK_REDIS_URL"

    @mutex = Mutex.new
    @adapter = nil
    @redis_url = nil

    class << self
      # The agent id this openlanes process signs its claims with. Agents it
      # starts get it as {PARENT_VARIABLE}, so alock reads their claims inside
      # a plan folder the engine holds as a child's, not as a stranger's.
      #
      # @return [String] `openlanes@<host>:<pid>`
      def holder = "openlanes@#{Socket.gethostname}:#{Process.pid}"

      # The dispatcher is not the only locker: each agent it starts claims
      # files with the `alock` command, in shells of its own. These three
      # put those claims in the engine's store, as the engine's children.
      #
      # @return [Hash{String => String}] what an agent's process needs added
      #   to its environment
      def child_environment
        { PARENT_VARIABLE => holder, BACKEND_VARIABLE => "redis", REDIS_URL_VARIABLE => redis_url }
      end

      # The Redis every lock lives in: the engine's own. A run that resolved
      # its URL from `--redis-url` says so through {.redis_url=}; anything
      # else reads the config file and `$REDIS_URL`, as the engine does.
      #
      # @return [String]
      def redis_url = @mutex.synchronize { @redis_url } || Live.redis_url

      # @param url [String, nil] nil goes back to {Live.redis_url}
      # @return [void]
      def redis_url=(url)
        @mutex.synchronize { @redis_url = url }
      end

      # Bind a checkout's locks to Redis: see {Adapter#bind}.
      #
      # @param root [String] anywhere inside the checkout
      # @return [Outcome]
      def bind(root) = adapter.bind(root)

      # @param root [String] anywhere inside the checkout
      # @return [Boolean] see {Adapter#bound?}
      def bound?(root) = adapter.bound?(root)

      # The process-wide adapter, made on first use.
      #
      # @return [#bind, #bound?, #list, #acquire, #release] see {Adapter}
      def adapter = @mutex.synchronize { @adapter ||= Distributed.new }

      # @param adapter [#bind, #bound?, #list, #acquire, #release, nil] nil goes back to {Distributed}
      # @return [void]
      def adapter=(adapter)
        @mutex.synchronize { @adapter = adapter }
      end
    end
  end
end
