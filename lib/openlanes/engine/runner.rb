# frozen_string_literal: true

require "digest"
require "socket"

module OpenLanes
  module Engine
    # Drives specialist agents over a `.plans` tree until nothing is left to
    # dispatch.
    #
    # The loop itself is {Dispatcher}. This holds what the loop needs about
    # the run: the tree and its scope, the roster, the executor, how many run
    # at once, where each plan is checked out, and how a finished plan is
    # published. Blocked plans (⭕ 🛑 💣) are stepped around, never assigned,
    # and while a 💣 stands nothing new is assigned at all (plan 009).
    class Runner
      # What one agent did to one plan.
      Attempt = Data.define(:ordinal,
        :agent,
        :from,
        :to,
        :ok,
        :note,
        :up,
        :down,
        :subagents,
        :delegated,
        :seconds,
        :round,
        :file,
        :model,
        :status) do
        def initialize(round: 1, file: "", model: nil, status: nil, **rest) = super

        # @return [Boolean] whether the plan actually moved
        def advanced? = ok && from != to
      end

      # One unit of work: an agent, a plan, and the checkout it happens in.
      # `refresh` is what bringing the checkout up to date did, nil when
      # nothing was tried (shared isolation, a dry run, a partner already in it).
      Task = Data.define(:agent, :subject, :root, :checkout, :round, :refresh) do
        def initialize(refresh: nil, **rest) = super

        # @return [Hash] columns for the log
        def log_fields
          { plan: subject.feature.ordinal.to_s, status: subject.status.to_s,
           agent: agent.name, round: format("%02d", round) }
        end
      end

      # @param rounds [Integer, nil] `--rounds`, in place of each agent's own
      # @param state [OpenLanes::Engine::StateFile, nil]
      # @param sleeper [Proc]
      # @param on_board [Proc, nil]
      # @param claims [OpenLanes::Live::Claims, nil] plan claims shared with
      #   other machines; nil when the run is not live, and every plan is ours
      # @param stay [Boolean] idle past fixed points until a person stops
      #   the run; see {Dispatcher#done?}
      # @param rescan [Integer] ticks between rescans while idle
      # @param watch [OpenLanes::Engine::PrWatch, nil] see {Dispatcher#initialize}
      # @param ignore_bombs [Boolean] `--ignore-bombs`: a 💣 halts nothing
      # @param aging_since [Date, nil] `plans.aging_since`, the floor of every
      #   blocked plan's clock
      # @param verification [OpenLanes::Engine::Verification::Driver, nil]
      #   what a 🧪 plan is run through (plan 014); nil when the run publishes
      #   nothing, and an approved plan then finishes at 👀
      # @param journal [OpenLanes::Engine::EventJournal, nil] the progress
      #   journal each engine event is appended to; nil keeps none
      # @param events [OpenLanes::Events::Sink, OpenLanes::Events::NullSink]
      #   the durable run log (plan 020.01); {#call} scopes it to this run
      # @param merging [OpenLanes::Engine::Merging, nil] what a 🏁 plan's
      #   pull requests go through once deploy-assessor has ruled; nil when the
      #   run publishes nothing
      # @param arbitration [OpenLanes::Engine::Arbitration, nil] the
      #   arbitrator's engine step (plan 015); nil when the run publishes
      #   nothing, since every ruling lands on a pull request
      # @param upkeep [OpenLanes::Engine::Upkeep::Keeper, nil] relabels
      #   fixed pull requests and sweeps waiting ones for conflicts with
      #   `main` (U1 to U4); nil when the run publishes nothing
      # @param quality_gate [#call, nil] true while `.openlanes/config.yml` has
      #   no `desired_codebase_quality:`, which holds every new agent back
      #   (plan 035); nil runs ungated
      # @param stop_at [OpenLanes::Plans::Status, nil] `run --until`: a plan
      #   that has reached it gets no further agent (C6); nil runs on
      # @param reviews [OpenLanes::Engine::Reviews, nil] counts a review
      #   round's verdicts and labels the pull request; nil counts them with
      #   no pull request to label
      # @param memory [Boolean] whether agents are shown lessons; recorded on
      #   `run_started` so the events report can compare runs with and without
      # @param lock_ttl [#call, nil] seconds a refactor's global lock holds,
      #   asked every tick so an edited `refactor.lock_hours` applies on the
      #   next; nil keeps {Plans::GlobalLock::DEFAULT_HOURS}
      # @param cli_pause [OpenLanes::Engine::CliPause, nil] the CLIs no agent
      #   is started on, shared with the live page; nil makes one of its own
      # @param adapter_pause [OpenLanes::Execution::Throttle::AdapterPause, nil]
      #   the adapters an agent is waiting out a rate limit on (C13), shared
      #   with the executor that sets it and the live page; nil makes one of
      #   its own
      def initialize(tree:, executor:, agents: Agents::Registry.new, isolation: :shared, jobs: 1, worktree: nil,
        plans: nil, publisher: nil, dry_run: false, rounds: nil, state: nil,
        sleeper: ->(seconds) { sleep(seconds) }, on_board: nil, claims: nil, stay: false, rescan: Dispatcher::RESCAN,
        watch: nil, ignore_bombs: false, aging_since: nil, extensions: nil, verification: nil, journal: nil,
        merging: nil, arbitration: nil, upkeep: nil, quality_gate: nil, stop_at: nil, events: Events::NullSink.new,
        reviews: nil, lock_ttl: nil, memory: true, cli_pause: nil, adapter_pause: nil)
        @tree = tree
        @adapter_pause = adapter_pause || Execution::Throttle::AdapterPause.new
        @memory = memory
        @cli_pause = cli_pause || CliPause.new
        @lock_ttl = lock_ttl || -> { Plans::GlobalLock::DEFAULT_HOURS * 3600 }
        @events = events
        @executor = executor
        @agents = agents
        @isolation = isolation
        @worktree = worktree
        @plans = plans
        @publisher = publisher
        @dry_run = dry_run
        @rounds = rounds
        @state = dry_run ? nil : state
        @sleeper = sleeper
        @on_board = on_board
        @claims = claims
        @stay = stay
        @rescan = rescan
        @watch = watch
        @ignore_bombs = ignore_bombs
        @aging_since = aging_since
        @extensions = extensions
        @verification = verification
        @journal = dry_run ? nil : journal
        @merging = merging
        @arbitration = arbitration
        @upkeep = upkeep
        @quality_gate = quality_gate
        @stop_at = stop_at
        @reviews = reviews || Reviews.new(agents:)
        @would_bomb = []
        @attempts = []
        @dropped = []
        @set_aside = SetAside.new
        @breaker = Breaker.new
        @jobs = isolated? ? jobs : 1
      end

      attr_reader :jobs, :worktree, :tree, :attempts, :executor, :agents, :events

      # @return [OpenLanes::Engine::SetAside] the plans this run steps around
      #   because working them raised (issue 305)
      attr_reader :set_aside

      # @return [OpenLanes::Engine::Breaker] an engine-wide fault, pausing
      #   every start without capping the plans it hit
      attr_reader :breaker

      # @return [OpenLanes::Engine::Verification::Driver, nil]
      attr_reader :verification

      # @return [OpenLanes::Engine::CliPause]
      attr_reader :cli_pause

      # @return [OpenLanes::Execution::Throttle::AdapterPause]
      attr_reader :adapter_pause

      # @return [OpenLanes::Engine::Merging, nil]
      attr_reader :merging

      # @return [OpenLanes::Engine::Arbitration, nil]
      attr_reader :arbitration
      # @return [OpenLanes::Engine::Upkeep::Keeper, nil]
      attr_reader :upkeep

      # @return [OpenLanes::Engine::Reviews]
      attr_reader :reviews

      # A new concurrency limit, from the copilot's `/concurrency N`. Nothing
      # running is stopped: the dispatcher fills only while fewer agents run
      # than the limit, so a lower one takes effect as agents finish.
      #
      # @param count [Integer] at least 1
      # @return [void]
      # @raise [OpenLanes::Error] under `--isolation shared`, where every agent
      #   works in one checkout and a second would write over the first
      def jobs=(count)
        raise OpenLanes::Error, "concurrency must be a whole number of at least 1, not #{count.inspect}" unless count.is_a?(Integer) && count >= 1
        if !isolated? && count != 1
          raise OpenLanes::Error, "this run is --isolation shared: one checkout, one agent at a time, so concurrency stays 1"
        end

        @jobs = count
      end

      # @return [Boolean]
      def isolated? = @isolation == :worktree

      # @return [Boolean]
      def dry_run? = @dry_run

      # Whether a finished build is pushed and its pull request opened. Not
      # with `--isolation shared` or `--no-git-push`, the local-only runs, where
      # a plan can never hold the open pull request 🟢 requires.
      #
      # @return [Boolean]
      def publishes? = !@publisher.nil?

      # @return [String] the repository root
      def root = isolated? ? worktree.root : shared_root

      # A plan set aside is out of scope for as long as it is ({SetAside}):
      # asked here, so no step that walks the scope has to know that a plan
      # can be unreadable, and none of them reads the file that is.
      #
      # @param subject [OpenLanes::Plans::Subject]
      # @return [Boolean]
      def in_scope?(subject)
        ordinal = subject.feature.ordinal
        !@dropped.include?(ordinal.to_s) && (@plans.nil? || @plans.include?(ordinal)) && !@set_aside.holds?(subject)
      end

      # Take a plan out of this run, as when another machine now holds it.
      #
      # @param ordinal [#to_s]
      # @return [void]
      def drop_plan(ordinal) = @dropped |= [ordinal.to_s]

      # @param ordinal [#to_s]
      # @return [Boolean] whether {#drop_plan} took it out of this run
      def dropped?(ordinal) = @dropped.include?(ordinal.to_s)

      # Let another machine take the plan: a person stopped it here.
      #
      # @param ordinal [#to_s]
      # @return [void]
      def release(ordinal) = @claims&.release(ordinal)

      # @return [Array<OpenLanes::Plans::Subject>]
      def in_scope = tree.subjects.select { |s| in_scope?(s) }

      # Plans a person took out of the active list. No agent goes near them,
      # but the watch still reads their pull requests, so the rows are true on
      # the day one is restored (X7).
      #
      # @return [Array<OpenLanes::Plans::Subject>]
      def removed_in_scope
        tree.everything.subjects.select { Plans::REMOVED.include?(it.status.key) && in_scope?(it) }
      end

      # Widen a run scoped by `--plan` to one more plan, from the page's
      # "Choose an existing plan". An unscoped run already has every plan.
      #
      # @param ordinal [OpenLanes::Plans::Ordinal]
      # @return [Boolean] whether the scope grew
      def add_plan(ordinal)
        @dropped.delete(ordinal.to_s)
        return false if @plans.nil? || @plans.include?(ordinal)

        @plans << ordinal
        true
      end

      # Whether another machine holds the plan (W26). Such a plan is stepped
      # around, as a blocked one is.
      #
      # @param subject [OpenLanes::Plans::Subject]
      # @return [Boolean]
      def foreign?(subject)
        !@claims.nil? && @claims.foreign?(subject.feature.ordinal)
      rescue Live::Unavailable => e
        claims_unavailable(e)
        false
      end

      # Take the plan before an agent starts on it. With Redis gone nothing
      # new starts (W31): this machine cannot tell whether another one sharing
      # the Redis already took the plan, and two machines building one spec is
      # the collision the claim exists to prevent. Agents already running keep
      # going. A run with no Redis at all has no claims and works alone.
      #
      # @param subject [OpenLanes::Plans::Subject]
      # @return [Boolean] whether this machine may work it
      def claim(subject)
        claimed = @claims.nil? || @claims.claim(subject.feature.ordinal)
        @claims_down = nil
        claimed
      rescue Live::Unavailable => e
        claims_unavailable(e)
        false
      end

      # Where the plan's checkout lives when the run isolates, whether or not
      # it has been made.
      #
      # @param subject [OpenLanes::Plans::Subject]
      # @return [String, nil]
      def checkout_path(subject) = isolated? ? worktree.path_for(subject.feature) : nil

      # Run until nothing is dispatchable, or, staying, until a person stops
      # it.
      #
      # @yieldparam dispatcher [OpenLanes::Engine::Dispatcher] before it runs, so a
      #   console can attach itself and reach the running jobs
      # @return [Array<OpenLanes::Engine::Runner::Attempt>]
      def call
        @events = @events.with(run: mint_run)
        @events.record(:run_started, jobs: @jobs, isolation: @isolation.to_s, memory: @memory)
        dispatcher = nil
        dispatcher = Dispatcher.new(runner: self,
          state:    @state,
          rounds:   @rounds,
          sleeper:  @sleeper,
          on_board: @on_board,
          stay:     @stay,
          rescan:   @rescan,
          watch:      @watch,
          extensions: @extensions,
          journal:    @journal)
        yield dispatcher if block_given?
        @attempts = dispatcher.run
      rescue StandardError => e
        Dispatcher::Containment.died(e) unless dispatcher
        raise
      ensure
        @events.record(:run_finished, rounds: @attempts.map(&:round).max || 0, changed: @attempts.count(&:advanced?))
      end

      # An id for this run and nothing else: a digest of the process and the
      # moment it started. No run id existed before (the state file keeps a
      # pid and a start time), and the log needs one to group usage by run.
      #
      # @return [String] 16 hex digits
      def mint_run = Digest::SHA256.hexdigest("#{Socket.gethostname}:#{Process.pid}:#{Container["clock"].now.utc.iso8601(6)}")[0, 16]

      # Plans in scope waiting on a person: every ⭕ 🛑 💣, and every 💤 the
      # aging sweep made that still asks its questions. Leaving that 💤 out
      # dropped its questions off the page, and nothing drained it once they
      # were answered (issue 168). Read through {Plans::Tree#answerable}, as
      # `resync dirs` files that 💤 under `deferred/` on the next reconcile,
      # and the top level alone lost it again there (issue 300).
      #
      # @return [Array<OpenLanes::Plans::Subject>]
      def blocked
        note_shadowed
        tree.answerable.select { |s| in_scope?(s) && (Dispatcher::BLOCKED.include?(s.status.key) || Lifecycle.aged_out?(s)) }
      end

      # Said once per folder, not on every tick: a plan in `deferred/` whose
      # number a top level folder also wears is not shown as waiting, and a
      # person looking for its questions is owed the reason.
      #
      # @return [void]
      def note_shadowed
        @shadowed ||= []
        tree.shadowed.each do |subject|
          next if @shadowed.include?(subject.feature.dirname)

          @shadowed << subject.feature.dirname
          UI.log("deferred/#{subject.feature.dirname} is not shown as waiting: a top level folder has its number",
            level: :warn,
            plan:  subject.feature.ordinal.to_s)
        end
      end

      # Age the blocked plans in scope (plan 009): bomb the ones others wait
      # on, defer the ones nobody does. A dry run fires nothing, and
      # remembers what it would have bombed so it halts as a real run would.
      #
      # @param except [Array<String>] ordinals an agent or a drain is in
      # @param now [Time]
      # @return [OpenLanes::Lifecycle::Aging::Result]
      def age!(except: [], now: Container["clock"].now)
        subjects = in_scope.reject { except.include?(it.feature.ordinal.to_s) || foreign?(it) }
        result = Lifecycle.age(tree:, subjects:, since: @aging_since, now:, commit: !dry_run?)
        @would_bomb = result.bombed if dry_run?
        result
      end

      # Plans in scope that are 💣, or on a dry run would have become one.
      #
      # @return [Array<OpenLanes::Plans::Subject>]
      def bombs
        in_scope.select { it.status.key == :bomb || @would_bomb.include?(it.feature.ordinal.to_s) }
      end

      # The bombs that stop new work right now: none under `--ignore-bombs`,
      # and none whose halt a person lifted from the page until it lapses.
      #
      # @param now [Time]
      # @return [Array<OpenLanes::Plans::Subject>]
      def halted_by(now: Container["clock"].now)
        return [] if @ignore_bombs

        bombs.reject { Plans::PlanState.for(it.feature.path).resumed?(now:) }
      end

      # @return [Boolean] whether a 💣 keeps every new agent from starting
      def halted? = !halted_by.empty?

      # @return [Boolean] whether R4's question must be answered before any
      #   new agent starts (plan 035)
      def awaiting_quality? = @quality_gate&.call ? true : false

      # Whether `run --until` has stopped a plan in this state.
      #
      # @param state [OpenLanes::Plans::Status]
      # @return [Boolean]
      def stopped?(state) = !@stop_at.nil? && Plans::StateMachine.reached?(state.key, @stop_at.key)

      # Plans in scope the dependency gate holds back, with the reason: a
      # dependency that is not done yet, or a cycle that no order can break.
      # A plan with no `depends_on:` key is never held, nor is one already
      # parked, whose own state says more than its dependencies do.
      #
      # @param deps [OpenLanes::Plans::Dependencies] the graph to ask; the
      #   dispatcher passes the one it gated with, so both say the same thing
      # @return [Hash{String => String}] ordinal => "waiting on 034.00" or "cycle: ..."
      # @param lock [OpenLanes::Plans::GlobalLock] the refactor gate (R6),
      #   whose reasons are listed beside the graph's
      def held(deps = dependencies, lock = global_lock)
        in_scope.each_with_object({}) do |subject, out|
          next if Plans::StateMachine::SETTLED.include?(subject.status.key)

          ordinal = subject.feature.ordinal.to_s
          reasons = [deps.reason(ordinal), lock.reason(ordinal)].compact
          out[ordinal] = reasons.join("; ") unless reasons.empty?
        end
      end

      # The refactor gate (R6), judged by the same states as {#dependencies},
      # so a plan the graph lets start is never one the lock reads otherwise.
      #
      # @param except [Array<String>] see {#dependencies}
      # @return [OpenLanes::Plans::GlobalLock]
      def global_lock(except: [])
        return Plans::GlobalLock.new(tree, ttl: @lock_ttl.call) unless dry_run?

        Plans::GlobalLock.new(tree, status_of: judge(except), ttl: @lock_ttl.call)
      end

      # The dependency graph judged by the states this run acts on. A real run
      # has reconciled every folder name before it asks, so the names are the
      # states. A dry run renames nothing, so it judges each plan by the state
      # reconciliation would give it, as {Dispatcher} does when it picks an
      # agent; otherwise an In Review prerequisite whose pull requests have
      # all merged would read as done to one and open to the other.
      #
      # @param except [Array<String>] ordinals reconciliation leaves alone
      #   (an agent is in them), judged by their folder's name; plans another
      #   machine holds are always left alone
      # @return [OpenLanes::Plans::Dependencies]
      def dependencies(except: [])
        return tree.dependencies unless dry_run?

        # Every plan, archived ones included, as {Plans::Tree#dependencies}
        # does: a shipped prerequisite sits in `archive/`.
        Plans::Dependencies.new(tree.everything, status_of: judge(except))
      end

      # A dry run's state for each plan: its folder's name where nothing
      # reconciles it, otherwise what reconciliation would make it.
      #
      # @param except [Array<String>] ordinals left alone
      # @return [Proc] subject => OpenLanes::Plans::Status
      def judge(except)
        leave = except.map(&:to_s)
        lambda { |subject|
          untouched = leave.include?(subject.feature.ordinal.to_s) || foreign?(subject)
          untouched ? subject.status : effective_status(subject)
        }
      end

      # The state a plan's contents justify, which reconciliation would rename
      # its folder to: its lane's skip first, then what `resync dirs` reads.
      #
      # @param subject [OpenLanes::Plans::Subject]
      # @return [OpenLanes::Plans::Status]
      def effective_status(subject) = Lifecycle::Lanes.target(subject) || Lifecycle::Resync::Dirs.target(subject)

      # True when every in-scope plan is done or parked. A plan set aside, or
      # an engine-wide fault, is neither: the run is not a success. {#in_scope}
      # is asked first so an unreadable file this has not yet looked at is
      # found before the empty-entries check.
      #
      # @return [Boolean]
      def settled?
        present = in_scope
        return false unless @set_aside.entries.empty? && !@breaker.open?

        present.all? { |s| Plans::StateMachine::SETTLED.include?(s.status.key) }
      end

      # A dry run gets the shared root whatever the isolation says: nothing
      # runs in the checkout, and `git worktree add` is a side effect a
      # preview must not have. It also fails outright when the plan's branch
      # is the one checked out where the run was typed, which is where a dry
      # run of that plan is typed.
      #
      # A worktree is brought up to date with the default branch first (see
      # {Vcs::Refresh}), here rather than on the agent's thread, so no partner
      # can start in the same checkout while git is rewriting it.
      #
      # @param refresh [Boolean] false when another agent is already working
      #   in the plan's checkout, which must not move under it
      # @param follow [Boolean] bring the checkout to its branch as the
      #   remote has it, pushing nothing; for a reviewer joining an open round
      # @param hold [String, nil] see {Vcs::Refresh#call}
      # @return [OpenLanes::Engine::Runner::Task]
      def prepare(agent, subject, round, refresh: true, follow: false, hold: nil)
        return Task.new(agent:, subject:, root: shared_root, checkout: nil, round:) if !isolated? || dry_run?

        checkout = worktree.checkout_for(subject.feature)
        outcome = worktree.refresh(checkout, hold:) if refresh
        worktree.follow(checkout) if follow && !refresh
        catch_up(checkout, subject) if outcome&.done?
        Task.new(agent:, subject:, root: checkout.path, checkout:, round:, refresh: outcome)
      end

      # Push a finished build and record the pull request it opened in the
      # plan's `pull-requests.md`, the row 🟢 is judged by. A push to a pull
      # request the plan already had records nothing: the row is there, and a
      # second copy of it would read as a second pull request.
      #
      # @param task [OpenLanes::Engine::Runner::Task]
      # @param subject [OpenLanes::Plans::Subject] the plan in the main tree
      # @return [OpenLanes::Vcs::Publisher::Publication, nil] nil when the run
      #   publishes nothing or the checkout holds no change
      def publish(task, subject)
        return nil unless @publisher && task.checkout&.dirty?

        publication = @publisher.publish(checkout: task.checkout, subject:)
        record_pull_request(subject.feature.path, publication) if publication.published? && !publication.updated
        publication
      end

      private

      # The pull request follows the branch the harness just brought up to
      # date ({Vcs::Publisher#catch_up}). A push that fails is said and the
      # round goes on: the agent works on the rebased checkout either way,
      # and the next round tries the push again.
      #
      # @return [void]
      def catch_up(checkout, subject)
        return unless @publisher&.catch_up(checkout:, subject:)

        UI.log("worktree: pushed the rebased branch to its pull request", plan: subject.feature.ordinal.to_s)
      rescue OpenLanes::Error => e
        UI.log("worktree: #{e.message.lines.first.to_s.strip}", level: :warn, plan: subject.feature.ordinal.to_s)
      end

      # @return [String]
      def shared_root = File.dirname(tree.dir)

      # @param error [OpenLanes::Live::Unavailable]
      # @return [void]
      # Said once per outage: every plan asks on every tick, and the same
      # line a hundred times buries the moment Redis went away.
      def claims_unavailable(error)
        return if @claims_down == error.message

        @claims_down = error.message
        UI.log("claims unchecked, starting nothing new until Redis answers: #{error.message}", level: :warn)
      end

      # @return [void]
      def record_pull_request(path, publication)
        number = publication.url.to_s[%r{/pull/(\d+)}, 1]
        rows = Plans::PullRequests.new(dir: path).all.map { |pr|
          { number: pr.number, title: pr.title, url: pr.url, state: pr.state, body: "" }
        }
        rows << { number:, title: publication.title, url: publication.url, state: "Open 🟡", body: "" }
        Plans::PullRequests.upsert(File.join(path, Plans::PullRequests::FILENAME), rows)
      end
    end
  end
end
