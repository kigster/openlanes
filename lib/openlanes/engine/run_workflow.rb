# frozen_string_literal: true

require "tty-prompt"

module OpenLanes
  module Engine
    # `openlanes run` without the command: narrow the roster and the plans,
    # check the pairing makes sense, set the run up (isolation, log,
    # state file, live board, control room), build the {Runner}, run it to a
    # fixed point, and report what it did.
    #
    # Progress, the startup box and the closing report draw on STDERR and the
    # attempts list prints on STDOUT, as the run happens. The answer is the
    # exit status the command ends with.
    class RunWorkflow
      include UI
      include Dry::Monads[:result]
      include Dry::Monads::Do.for(:call)

      # Exit status when Redis, or what a run needs from it, is not there.
      UNAVAILABLE = 69

      # `--prompt` shorter than this that names an existing file is read.
      PROMPT_PATH_LIMIT = 80

      # @param tree [OpenLanes::Plans::Tree]
      # @param origin [String] the directory the command was typed in, which
      #   a path typed into `--prompt` is relative to
      # @param options [Hash] the `run` flags as dry-cli parsed them, over
      #   `.openlanes/config.yml`
      def initialize(tree:, origin: Dir.pwd, **options)
        @tree = tree
        @origin = origin
        @options = options
        @root = options[:root] || File.dirname(tree.dir)
        @dry_run = options.fetch(:dry_run, false)
        @quiet = options.fetch(:quiet, false)
        @startup = []
      end

      # Option precedence, quietest to loudest: the built-in default, then
      # `.openlanes/config.yml` (`jobs`, and the `commands.run` section), then the
      # flag actually typed. {CLI::Base.default_params} folded the file in.
      #
      # @return [Dry::Monads::Result] Success(Integer) the exit status, or
      #   Failure({Refusal}) for flags that contradict each other or the tree
      def call
        yield prompt_needs_agent
        agents = yield roster
        plans  = yield scope
        yield stopping
        yield assignable(agents, plans) if @options[:agent]
        yield isolatable
        yield countable
        yield logging
        migrated = yield labels_migrated

        prepare(plans, migrated)
        live = yield live_for(agents)
        yield lockable(live)
        yield held(plans, live)
        web = yield web_for(live)
        runner = runner_for(agents, plans, live, web)
        startup_box

        started  = UI.monotonic
        ended    = curator_snapshot
        attempts = run(runner, live, web)
        curate(ended)
        promote_memory
        mirror_memory
        Success(finish(runner, attempts, seconds: UI.monotonic - started))
      end

      private

      # @return [Set<Array(String, Symbol)>]
      def curator_snapshot
        Curating.snapshot(Plans::Tree.new(dir: @tree.dir, all: true).subjects)
      rescue StandardError => e
        Dispatcher::Containment.died(e)
        raise
      end

      # @param message [String]
      # @param status [Integer]
      # @return [Dry::Monads::Result::Failure]
      def refusal(message, status) = Failure(Refusal.new(message:, status:))

      # @return [Dry::Monads::Result]
      def prompt_needs_agent
        return Success(nil) unless @options[:prompt] && !@options[:agent]

        refusal("--prompt only works with --agent: it speaks to one agent, and without " \
                "that restriction every agent in the round would hear it.",
          64)
      end

      # `--agent` restricts the roster for assignments, not just chaining, or a
      # flag like `--prompt` aimed at one agent leaks to the whole round.
      # Each `--skip` name is checked against the full roster, so a misspelled
      # one is a refusal rather than a silent no-op — the same reasoning
      # `--plan` applies to numbers.
      #
      # @return [Dry::Monads::Result] Success(OpenLanes::Agents::Registry)
      def roster
        all = OpenLanes::Agents.registry
        only = @options[:agent]
        skips = @options[:skip].to_s.split(",").map(&:strip).reject(&:empty?)

        ([only].compact + skips).each { |name| all.find(name) or return refusal(unknown_agent(all, name), 65) }
        if only && skips.include?(only)
          return refusal("--agent #{only} and --skip #{only} contradict each other: " \
                         "one asks for only this agent, the other for anything but.",
            64)
        end

        agents = only ? all.only(only) : all
        Success(skips.empty? ? agents : agents.without(*skips))
      end

      # @param all [OpenLanes::Agents::Registry]
      # @param name [String]
      # @return [String]
      def unknown_agent(all, name) = "No agent called #{name}.\n\nKnown: #{all.all.map(&:name).join(", ")}"

      # `--plan` names the whole point of scoping: a skill that just minted
      # N folders hands off exactly those, not the tree. A typo'd or already-
      # settled number silently running the whole tree instead is the failure
      # this exists to prevent, so an unknown one is refused rather than
      # dropped.
      #
      # `run` works only the plans it is given (C4): a headless engine over
      # the whole tree is the factory's job, and `start` is that.
      #
      # @return [Dry::Monads::Result] Success(Array<OpenLanes::Plans::Ordinal>), or Success(nil) for all
      def scope
        tokens = @options[:plan].to_s.split(",").map(&:strip).reject(&:empty?)
        return unscoped if tokens.empty?

        # {Plans::Tree#answerable}: a blocked plan that aged out lies in
        # `deferred/`, and a run scoped to it is how its answer is drained.
        known = @tree.answerable.map { |s| s.feature.ordinal }
        ordinals = tokens.map do |token|
          ordinal = Plans::Ordinal.parse(token)
          unless ordinal && known.include?(ordinal)
            return refusal("No plan #{token} in #{@tree.dir}.\n\nKnown: #{known.join(", ")}", 66)
          end

          ordinal
        end
        Success(ordinals)
      end

      # @return [Dry::Monads::Result::Failure] `run` with no plans named
      def unscoped
        refusal("openlanes run works the plans it is given: openlanes run 005,006. " \
                "openlanes start runs the whole tree.",
          64)
      end

      # `--until`: the state a run stops its plans at (C6), by key or emoji,
      # and by nothing else: a status has no synonyms.
      #
      # @return [OpenLanes::Plans::Status, nil] nil when not asked, or not a state
      def stop_at = Plans.status(@options[:until])

      # @return [Dry::Monads::Result] Success(nil), or a refusal naming the states `--until` takes
      def stopping
        return Success(nil) if @options[:until].to_s.strip.empty? || stop_at

        refusal("--until #{@options[:until]} names no state. Known: #{Plans::STATUSES.map(&:key).join(", ")}", 64)
      end

      # The checkout's alock locks, bound to Redis before any plan is tried
      # (issue 296). agent-lock keeps a checkout in the store it used first,
      # and one whose marker says `file` refused the engine every plan on
      # every rescan, for good. Redis is the only store, so it is settled
      # once, here: the checkout is moved, what the file store held is
      # discarded, and a run that cannot be bound ends now, saying why,
      # where it used to start and then refuse each plan.
      #
      # The register names each lock it discards itself, on STDERR and in
      # the log, as it goes. The startup box only repeats the summary: it is
      # drawn after the plans are claimed and not at all under `--quiet`, so
      # a run refused in between once deleted a lock and said nothing.
      #
      # Not on a dry run, which moves nothing and has no live board.
      #
      # @param live [OpenLanes::Live::Session, nil]
      # @return [Dry::Monads::Result] Success(nil)
      def lockable(live)
        locks = (Engine.agent_locks(@tree.dir) if live) or return Success(nil)
        outcome = locks.bind
        # In words, so the box wraps the line between them and not inside one.
        return Success(outcome.message.empty? ? nil : startup("Locks", outcome.message.split)) if outcome.done?

        live.close
        return refusal("No plan can be locked in this checkout: #{outcome.message}", 78) if outcome.mismatch?

        refusal("alock did not answer, and every lock lives there, so no plan could start: #{outcome.message}", UNAVAILABLE)
      end

      # Every plan this run was given, claimed before any agent starts and
      # held until it ends (O1), or none of them (O2): a plan the factory or
      # another run already holds refuses the whole command, naming who
      # holds it. Without Redis there is no claim to take, and so nothing
      # shared to collide over: the per-plan lock still keeps two agents out
      # of one folder.
      #
      # @param plans [Array<OpenLanes::Plans::Ordinal>, nil]
      # @param live [OpenLanes::Live::Session, nil]
      # @return [Dry::Monads::Result] Success(nil)
      def held(plans, live)
        return Success(nil) if live.nil? || plans.nil?

        taken = live.claims.hold(plans)
        return Success(startup("Holding", plans.join(", "))) if taken.empty?

        live.close
        lines = taken.map { "  #{it.ordinal}: held by #{held_by(it.holder, live.node)}" }
        refusal("These plans are already being worked, so nothing was claimed:\n#{lines.join("\n")}\n\n" \
                "Stop that run first, or leave these plans out.",
          75)
      end

      # @param name [String, nil] the holding node's name, nil once its claim lapsed
      # @param node [OpenLanes::Live::Node] this run's node
      # @return [String]
      def held_by(name, node)
        name ? Live::Holder.parse(name).describe(from: node) : "nobody any more (its claim lapsed); try again"
      end

      # `--agent` narrowing the round to nobody used to exit 0 in silence —
      # "0 plans addressed", green box, no hint that the agent named simply
      # does not handle any in-scope plan's state. Someone who typed both an
      # agent and a plan meant them to meet, so a pairing that cannot happen
      # is refused up front with the agent that would actually take each plan.
      #
      # @param agents [OpenLanes::Agents::Registry] already narrowed to the one agent
      # @param plans [Array<OpenLanes::Plans::Ordinal>, nil]
      # @return [Dry::Monads::Result]
      def assignable(agents, plans)
        name   = @options[:agent]
        agent  = agents.find(name)
        active = @tree.subjects.select do |s|
          (plans.nil? || plans.include?(s.feature.ordinal)) && !Plans::StateMachine::SETTLED.include?(s.status.key)
        end
        return Success(nil) if active.empty? || active.any? { |s| agent.handles?(s.status) || agent.covers?(s.status) }

        refusal("#{name} handles #{handled(agent).join(", ")}, and no plan in scope is there:\n\n" \
                "#{takers(active).join("\n")}\n\nName the agent that takes these states, or drop --agent.",
          65)
      end

      # @param agent [OpenLanes::Agents::Agent]
      # @return [Array<String>] the states it handles, as a person reads them
      def handled(agent)
        agent.handles.map { |k| OpenLanes::Plans::STATUS_BY_KEY[k]&.then { |st| "#{st.emoji} #{st.label}" } || k }
      end

      # @param active [Array<OpenLanes::Plans::Subject>]
      # @return [Array<String>] each plan's state, and who would take it
      def takers(active)
        roster = OpenLanes::Agents.registry
        active.map do |s|
          names = OpenLanes::Agents::Routing.offer(roster, s.status, s).map(&:name)
          verb  = names.size == 1 ? "takes" : "take"
          "  #{s.feature.ordinal} is #{s.status.emoji} #{s.status.label}" \
            "#{" - #{names.join(" and ")} #{verb} it" unless names.empty?}"
        end
      end

      # @return [Symbol] :worktree or :shared
      def isolation = @options.fetch(:isolation, "worktree").to_sym

      # @return [Dry::Monads::Result]
      def isolatable
        return Success(nil) unless isolation == :worktree && !OpenLanes::Vcs.worktree(root: @root).repository?

        refusal("#{@root} is not a git repository, so plans cannot be isolated.\n\n" \
                "Run with --isolation shared to work in one tree, serially.",
          66)
      end

      # A dollar cap with the event log off is refused (C11): spend is read
      # back from that log, so the cap would never hold a plan. A dry run
      # spends nothing, and its sink is null on purpose, so it passes.
      #
      # @return [Dry::Monads::Result]
      def countable
        return Success(nil) if @dry_run

        why = Budget::Guard.new(cap: Events::PlanSpend.cap_for(Config.current), events:).refusal
        why ? refusal(why, 78) : Success(nil)
      end

      # Opens the log every event of the run is written to, the one the
      # control room's server will write to as well (it is handed the same
      # settings through {Web::Launcher#env}). Logged as `engine`, so its
      # lines and the server's tell themselves apart.
      #
      # The project root rather than `--root`: `--root` is where agents
      # work, and the log belongs with the `.plans` it reports on.
      #
      # @return [Dry::Monads::Result]
      def logging
        settings = Log.setup(Log::Settings.from(@options, root: File.dirname(@tree.dir)), name: "engine")
        Log.logger.info("run starting", root: @root, dry_run: @dry_run)
        Success(settings)
      rescue Log::Invalid => e
        refusal(e.message, 64)
      end

      # R4's question on the terminal, before any agent starts (plan 035),
      # when `.openlanes/config.yml` has no `desired_codebase_quality:` and a person
      # is there to answer. Without a terminal the dispatcher holds every
      # plan and the page asks instead ({Dispatcher#quality_awaited?}).
      #
      # @return [Symbol, nil] the quality chosen
      def ask_quality
        return if @dry_run || !Config.current.quality_unset? || !($stdin.tty? && $stderr.tty?)

        quality = TTY::Prompt.new(output: $stderr)
                             .select("#{QualityQuestion::HEADING}. #{QualityQuestion::BODY}",
                               QualityQuestion::CHOICES.to_h { [it.label, it.quality] })
        QualityQuestion.settle!(root: @root, plans_dir: @tree.dir, quality:, by: "openlanes run")
      end

      # The warnings that must land before the first agent,
      # the state file, and a clean control file.
      #
      # @param plans [Array<OpenLanes::Plans::Ordinal>, nil]
      # @param migrated [OpenLanes::Vcs::LabelMigration::Outcome, nil] what
      #   {#labels_migrated} did, reported beside the sync
      # @return [void]
      def prepare(plans, migrated = nil)
        startup("Log", UI.log_path)
        startup("Models", models_note)
        credentials unless @dry_run || @quiet
        spec_warning(plans) unless @quiet
        ask_quality
        sync_labels(migrated) if publishing?

        # The state file and the locks live in the runtime state directory,
        # outside the repository; what is left to ignore is the temp siblings
        # plan documents are written to and renamed over. Editing somebody's
        # .gitignore is announced, the once it happens.
        if !@dry_run && StateFile.ensure_ignored!(@root) && !@quiet
          info("Added #{StateFile::IGNORE.join(" and ")} to .gitignore: plan documents are written through these.")
        end

        # Control files from a previous run would otherwise be read as orders
        # to this one.
        Execution::Control.reset!
      end

      # M3's review labels moved onto R3's (R3), before anything else of the
      # run: verifier's verification reads `ready-to-merge` as verified and
      # skips CI and coverage, so a run that started with the migration still
      # owed would trust an M3 approval as a verification, and could put a
      # real `ready-to-merge` on that the next start's migration takes back
      # off. So a publishing run that cannot migrate does not start. A dry
      # run labels nothing and only warns.
      #
      # @return [Dry::Monads::Result] Success(Outcome or nil), or a refusal
      def labels_migrated
        return Success(nil) unless publishing?

        Success(Vcs.label_migration(root: @root).call(dry_run: @dry_run))
      rescue OpenLanes::Error => e
        if @dry_run
          warn("Review labels not migrated: #{e.message}") unless @quiet
          return Success(nil)
        end

        refusal("Review labels not migrated: #{e.message}\n\n" \
                "Until they are, an M3 ready-to-merge on an open pull request would read as #{Agents::Names::VERIFIER}'s " \
                "verification. Start again once gh can reach the repository, or run with --no-git-push.",
          69)
      end

      # @return [Boolean] whether this run opens and labels pull requests;
      #   the same test {#publisher_for} applies, without its warning
      def publishing? = isolation == :worktree && @options[:git_push] != false

      # Every review label on the repository, in R3's colours, before any
      # pull request is labelled (R3). Once per run. A `gh` that cannot be
      # reached is warned about rather than refused: labelling creates a
      # missing label on first use anyway, so the run loses colours, not work.
      # Against `--root`'s repository, the one the publisher opens pull
      # requests on, not whichever checkout the engine was started from.
      #
      # @param migrated [OpenLanes::Vcs::LabelMigration::Outcome, nil]
      # @return [void]
      def sync_labels(migrated = nil)
        changes = Vcs.label_sync(root: @root).call(dry_run: @dry_run).select(&:write?)
        lines = [migrated&.to_s, *changes].compact.map { "  #{it}" }
        return if lines.empty? || @quiet

        lead = @dry_run ? "Dry run: would sync review labels" : "Synced review labels"
        info("#{lead}:\n#{lines.join("\n")}")
      rescue OpenLanes::Error => e
        warn("Review labels not synced: #{e.message}") unless @quiet
      end

      # @return [void]
      def credentials
        notice = Execution.credentials_notice
        warn(notice) if notice
      end

      # A spec.md whose frontmatter does not parse routes as if it had none:
      # lane full, every override dropped. An eval agent's unquoted backtick
      # sent a quick-lane rename to research that way, and said nothing.
      # {Plans::Spec#problems} already knew; say it before agents are assigned.
      #
      # @param plans [Array<OpenLanes::Plans::Ordinal>, nil] the --plan ordinals, nil for all
      # @return [void]
      def spec_warning(plans)
        lines = @tree.subjects.filter_map do |subject|
          ordinal = subject.feature.ordinal
          next if plans && !plans.include?(ordinal)

          problems = Plans::Spec.for(subject).problems
          "#{ordinal}: #{problems.join("; ")}" unless problems.empty?
        end
        return if lines.empty?

        warn("spec.md frontmatter ignored in part, so these plans route on defaults:\n#{lines.join("\n")}")
      end

      # The live board (W6, W13, W26), which every run has but a dry one,
      # which must leave nothing behind and says so. Without Redis there is
      # no run: see {#without_live}.
      #
      # @param agents [OpenLanes::Agents::Registry]
      # @return [Dry::Monads::Result] Success(OpenLanes::Live::Session or nil)
      def live_for(agents)
        if @dry_run
          warn("Dry run: the live board is off, so nothing is published to Redis and no plan is claimed.") unless @quiet
          return Success(nil)
        end

        config = Config.current
        url = Live.redis_url(option: @options[:redis_url], config:)
        # Locks go where the board and the plan claims go, whatever named it.
        Locking.redis_url = url
        store = Live.connect(url)
        node = Live::Node.current(root: @root, role: node_role)
        session = Live.session(store:, root: @root, tree: @tree, agents:, project: config.project, node:)
        startup("Live board", session.described)
        Success(session)
      rescue Live::Unavailable => e
        without_live(e.message)
      end

      # Without Redis the run ends here, saying so. It used to go on with no
      # live board, and then refused every plan it was given, since every
      # lock lives in Redis.
      #
      # @param message [String] why there is no Redis
      # @return [Dry::Monads::Result::Failure]
      def without_live(message)
        refusal("#{message}\n\nopenlanes run needs Redis: every lock lives there, so no plan could start. " \
                "Start redis-server, or pass --redis-url.",
          UNAVAILABLE)
      end

      # Which node this engine is on the live board (see {Live::Node#role}).
      # A run is a node of its own, so its claims stay its own beside the
      # factory's.
      #
      # @return [String, nil]
      def node_role = "run-#{Process.pid}"

      # `run` serves no page (C4): the control room is `start`'s, and
      # {StartWorkflow} brings it up.
      #
      # @param _live [OpenLanes::Live::Session, nil]
      # @return [Dry::Monads::Result] Success(nil)
      def web_for(_live) = Success(nil)

      # @param agents [OpenLanes::Agents::Registry]
      # @param plans [Array<OpenLanes::Plans::Ordinal>, nil]
      # @param live [OpenLanes::Live::Session, nil]
      # @param web [OpenLanes::Web::Launcher, nil]
      # @return [OpenLanes::Engine::Runner]
      def runner_for(agents, plans, live, web)
        # One for the run, before the executor is built: its throttle waits
        # set it and the dispatcher reads it (C13).
        @adapter_pause = live&.adapter_pause || Execution::Throttle::AdapterPause.new
        worktree = (OpenLanes::Vcs.worktree(root: @root) if isolation == :worktree)
        publisher = publisher_for(@root, isolation)
        Engine.runner(
          tree:          @tree,
          agents:,
          isolation:,
          jobs:          (@options[:jobs] || UI.default_jobs).to_i,
          plans:,
          state:         Engine.state_file(@tree),
          worktree:,
          rounds:        @options[:rounds]&.to_i,
          executor:      executor(usable: usable_for(live)),
          dry_run:       @dry_run,
          publisher:,
          verification:  verification_for(publisher, worktree),
          merging:       merging_for(publisher, worktree),
          arbitration:   arbitration_for(publisher, worktree),
          upkeep:        upkeep_for(publisher, worktree),
          reviews:       reviews_for(agents, publisher, worktree),
          on_board:      on_board_for(live),
          claims:        live&.claims,
          cli_pause:     live&.cli_pause,
          adapter_pause: @adapter_pause,
          ignore_bombs:  @options.fetch(:ignore_bombs, false),
          aging_since:   Config.current.aging_since,
          events:        events,
          journal:       (journal_for(live) unless @dry_run),
          quality_gate:  (-> { Config.current.quality_unset? } unless @dry_run),
          lock_ttl:      -> { Config.current.refactor_lock_seconds },
          stop_at:,
          memory:        @options.fetch(:memory, true),
          **staying(web, live)
        )
      end

      # The board each tick goes to the page, and to whatever the command
      # asked for as `on_board`: the engine's title (S5).
      #
      # @param live [OpenLanes::Live::Session, nil]
      # @return [Proc, nil]
      def on_board_for(live)
        hooks = [live&.on_board, @options[:on_board]].compact
        return hooks.first if hooks.size < 2

        ->(board) { hooks.each { it.call(board) } }
      end

      # The run's progress journal (S9), under the runtime directory and
      # never under `.plans/`, mirrored to the live bus when there is one.
      #
      # @param live [OpenLanes::Live::Session, nil]
      # @return [OpenLanes::Engine::EventJournal]
      def journal_for(live)
        return EventJournal.new(root: @root) unless live

        EventJournal.new(root: @root, node: live.keys.node, bus: Live::EventBus.for(live.store), channel: live.keys.journal)
      end

      # @param instructions [String, nil] what the agent hears on top of its
      #   definition; `--prompt` by default, the brief for the arbitrator,
      #   which otherwise runs under the same operator limits as every agent
      # @param usable [#call] adapter name → whether reviewers may be dealt it
      # @return [OpenLanes::Execution::Executor]
      def executor(instructions: instructions_from(@options[:prompt]), usable: Agents::Dealing::ANY)
        Execution.executor(root:         @root,
          usable:,
          timeout:      @options[:timeout]&.to_i,
          dry_run:      @dry_run,
          instructions:,
          model:        @options[:model],
          max_tokens:   @options[:max_tokens]&.to_i,
          # Only where the build was published: a plan never pushed has no
          # pull request whose diff could be fetched.
          packets:      (Execution.review_packets(root: @root) if publishing? && !@dry_run),
          lean:         !@options[:user_config],
          memory:       @options.fetch(:memory, true),
          **{ pauses: @adapter_pause }.compact)
      end

      # What the live board's probes said of each adapter (plan 031, D12): one
      # they found down is not dealt a reviewer. Without a board there is no
      # probe, and every adapter is dealt.
      #
      # @param live [OpenLanes::Live::Session, nil]
      # @return [#call] adapter name → Boolean
      def usable_for(live)
        return Agents::Dealing::ANY unless live

        ->(name) { live.probes.current.find { it.name == name }&.available != false }
      end

      # `--prompt` takes the instructions themselves or a file holding them.
      # A short argument naming an existing file is read; anything else is
      # the text, so a sentence that happens to match a filename in the
      # project is not silently swapped for that file once it is long enough
      # to be a sentence.
      #
      # @param prompt [String, nil]
      # @return [String, nil]
      def instructions_from(prompt)
        path = prompt && File.expand_path(prompt, @origin)
        return prompt unless prompt && prompt.length < PROMPT_PATH_LIMIT && File.file?(path)

        File.read(path)
      end

      # The branch pull requests target, merges land on and upkeep compares
      # against: the repository's own, as {Vcs.default_branch} finds it, read
      # once per run.
      #
      # @return [String]
      def default_branch = @default_branch ||= Vcs.default_branch(@root)

      # The one thing this harness does that leaves the machine — pushing a
      # branch and opening its pull request — so it takes one more thing to
      # turn on than everything else here: not being a dry run is not enough,
      # isolation has to actually give each plan a branch of its own too.
      #
      # `nil` is how {Runner} is told to leave a finished worktree alone; it
      # is what `--no-git-push` asks for, and what a shared tree gets
      # by construction, since there is no separate branch there to push.
      #
      # @param root [String]
      # @param isolation [Symbol]
      # @return [OpenLanes::Vcs::Publisher, nil]
      def publisher_for(root, isolation)
        if isolation != :worktree || @options[:git_push] == false
          unless @quiet
            warn("No pull request will be opened (#{isolation == :worktree ? "--no-git-push" : "--isolation shared"}), " \
                 "so a finished build stays at 🟡 Building:\n🟢 Ready for Review needs an open pull request, " \
                 "and #{Agents::Names::STAFF_REVIEWER} reviews one.")
          end
          return nil
        end

        Vcs.publisher(root:, base: default_branch, dry_run: @dry_run, events:, on_push: -> { pull_snapshot.refresh! })
      end

      # The durable run log (plan 020.01), one per run: the null sink on a
      # dry run or when `.openlanes/config.yml` leaves `events:` off.
      #
      # @return [OpenLanes::Events::Sink, OpenLanes::Events::NullSink]
      def events
        @events ||= @dry_run ? Events::NullSink.new : Events.emitter(root: @root)
      end

      # A review round's verdicts are counted in every run, and labelled
      # only where the build was published: a plan never pushed has no pull
      # request to label, and a dry run changes nothing.
      #
      # @param agents [OpenLanes::Agents::Registry]
      # @param publisher [OpenLanes::Vcs::Publisher, nil]
      # @param worktree [OpenLanes::Vcs::Worktree, nil] where the diff a
      #   stage-2 reviewer watches is read; nil, a shared tree, watches all
      # @return [OpenLanes::Engine::Reviews]
      def reviews_for(agents, publisher, worktree = nil)
        published = !(publisher.nil? || @dry_run)
        Reviews.new(agents:,
          review:  (Vcs::Review.new(github: Vcs.github) if published),
          builds:  (Vcs::CiWatch.new(github: Vcs.github) if published),
          # Read live, as verification's own ceiling is.
          ci_pending_limit: -> { Config.current.ci_pending_limit },
          changes: worktree ? Vcs::Changes.new(worktree:) : ->(_) {})
      end

      # Verification (plan 014) commits, comments and labels, so it runs
      # only where the build was published: a plan never pushed has no pull
      # request to verify, and a dry run changes nothing.
      #
      # @param publisher [OpenLanes::Vcs::Publisher, nil]
      # @param worktree [OpenLanes::Vcs::Worktree, nil]
      # @return [OpenLanes::Engine::Verification::Driver, nil]
      def verification_for(publisher, worktree)
        return nil if publisher.nil? || worktree.nil? || @dry_run

        github = snapshot_github
        config = Config.current
        outcome = Verification.outcome(root: @root,
          publisher:,
          github:,
          outcomes: PrOutcomes.new(tree_dir: @tree.dir, agents: Agents::Registry.new, events:),
          agents: Agents::Registry.new,
          # Read live, like `quality:` below: U3 asks the quality mid-run, and
          # an answer of mvp lowers the cap to 1 as soon as it is given.
          max_rejections: -> { Config.current.max_rejections },
          ci_pending_limit: -> { Config.current.ci_pending_limit })
        Verification::Driver.new(outcome:, worktree:, app: Apps.definition(config), quality: -> { Config.current.desired_codebase_quality })
      end

      # The arbitrator (plan 015) rules on pull requests and labels them, so
      # it runs only where verification does.
      #
      # @param publisher [OpenLanes::Vcs::Publisher, nil]
      # @param worktree [OpenLanes::Vcs::Worktree, nil]
      # @return [OpenLanes::Engine::Arbitration, nil]
      def arbitration_for(publisher, worktree)
        return nil if publisher.nil? || worktree.nil? || @dry_run

        Arbitration.new(tree_dir: @tree.dir,
          agents: Agents::Registry.new,
          github: snapshot_github,
          root: @root,
          executor: ->(brief) { executor(instructions: brief) })
      end

      # Merging (P1 to P5) labels, merges and rebases on GitHub, so it runs
      # only where verification does: a plan never published has no pull
      # request to merge, and a dry run changes nothing.
      #
      # @param publisher [OpenLanes::Vcs::Publisher, nil]
      # @param worktree [OpenLanes::Vcs::Worktree, nil]
      # @return [OpenLanes::Engine::Merging, nil]
      def merging_for(publisher, worktree)
        return nil if publisher.nil? || worktree.nil? || @dry_run

        Merging.new(github: snapshot_github,
          outcomes: PrOutcomes.new(tree_dir: @tree.dir, agents: Agents::Registry.new),
          # Read live, as the quality is: a person may switch `merge.by`
          # while a plan waits at 🏁.
          merge_by: -> { Config.current.merger },
          worktree:,
          publisher:,
          # A merged plan's checkout with somebody's lock in it stays.
          held:     ->(path) { Engine.agent_locks(@tree.dir)&.held_in(path)&.to_s },
          branch:   default_branch)
      end

      # Pull requests nobody is working on, kept from going stale (U1 to U4).
      # Under the same conditions as {#merging_for}: it labels and pushes, so
      # a run that publishes nothing has none.
      #
      # @return [OpenLanes::Engine::Upkeep::Keeper, nil]
      def upkeep_for(publisher, worktree)
        return nil if publisher.nil? || worktree.nil? || @dry_run

        Upkeep.keeper(push: ->(checkout) { publisher.pushed!(checkout, "HEAD") }, github: snapshot_github, branch: default_branch)
      end

      # What the runner is told about idling past its fixed points: nothing,
      # since `run` always ends at its first (C4). {StartWorkflow} stays.
      #
      # A run still watches once at the start, so a plan whose pull requests
      # are already merged is settled before anyone is assigned (#304). It
      # names the pull requests still open at the end, which a staying run
      # would keep watching.
      #
      # @param _web [OpenLanes::Web::Launcher, nil]
      # @param _live [OpenLanes::Live::Session, nil]
      # @return [Hash] `stay:`, `rescan:` and `watch:` for {Runner}
      def staying(_web, _live = nil) = { watch: watch }

      # The startup box's closing line about how the engine ends, when it
      # does not end by itself; nil for a run, which does.
      #
      # @return [String, nil]
      def stays_note = nil

      # The pull request watch every run carries, whoever merges (#171).
      # Under `merge.by: auto` the engine merges only at 🏁, so a person who
      # merged or closed a pull request at 🟢, 👀, 🧪, 🔴 or 🟡 went unnoticed:
      # the row stayed `Open`, staff-reviewer kept reviewing a merged pull
      # request, and a 👀 plan left for a person never moved. A
      # `review-rejected` label is acted on in every mode too: `merge.by` says
      # who merges, not whose review counts. Kept as its own method so
      # {StartWorkflow}, which overrides {#staying}, cannot leave it behind.
      #
      # One snapshot of the open pull requests per {Steps::POLL}, shared by
      # every reader in the run (plan 061, B3).
      #
      # @return [Steps::Snapshot]
      def pull_snapshot = @pull_snapshot ||= Steps::Snapshot.new(github: Vcs.github)

      # @return [Vcs::SnapshotReads] GitHub, with pull requests, labels and checks read from {#pull_snapshot}
      def snapshot_github = Vcs::SnapshotReads.new(Vcs.github, snapshot: pull_snapshot)

      # @return [OpenLanes::Engine::PrWatch, nil]
      def watch
        PrWatch.new(github: Vcs.github, snapshot: pull_snapshot) unless @dry_run
      end

      # The open pull requests a run that does not stay leaves for a person,
      # logged so the next `openlanes start` is known to be the one to watch them.
      #
      # @param runner [OpenLanes::Engine::Runner]
      # @return [void]
      def unwatched(runner)
        return if stays_note

        open = runner.in_scope.flat_map { |s| s.pull_requests.select(&:open?).map { "#{s.feature.ordinal} ##{it.number}" } }
        return if open.empty?

        UI.log("not watching #{open.join(", ")}: openlanes start watches pull requests until they merge")
      end

      # One line of the startup box, kept until {#startup_box} draws it.
      #
      # @param label [String]
      # @param value [String, Array<String>] parts a narrow box may break between
      # @return [void]
      def startup(label, value) = @startup << [label, value]

      # Which Claude models this run offers and where the list came from, so
      # a page showing last month's models says why: "12 Claude models from
      # cache (3 days old, no ANTHROPIC_API_KEY)".
      #
      # @return [String]
      def models_note
        catalogue = Adapters::Claude::Catalogue.current
        "#{catalogue.models.size} Claude models from #{catalogue.source}"
      end

      # Where the run writes, what it publishes to, and where its page is:
      # one Info box, drawn once all three are known. A line that does not
      # apply (no Redis, no control room) is left out, not drawn empty.
      #
      # @return [void]
      def startup_box
        return if @quiet || @startup.empty?

        info([UI.labelled(@startup), stays_note].compact.join("\n\n"))
      end

      # The terminal hears the run as it happens, one appended line per
      # event, whether or not a control room is up: the page is the board,
      # and the terminal is its log. Nothing here redraws, so nothing can
      # draw over a box or over another line.
      #
      # @param runner [OpenLanes::Engine::Runner]
      # @param live [OpenLanes::Live::Session, nil]
      # @param web [OpenLanes::Web::Launcher, nil]
      # @return [Array<OpenLanes::Engine::Runner::Attempt>]
      def run(runner, live, web)
        narrator = UI.tap_log(Narrator.new) unless @quiet
        Execution.on_interrupt(signals:) { runner.call { |dispatcher| live&.attach(dispatcher) } }
      ensure
        UI.untap_log(narrator) if narrator
        live&.close
        web&.stop
      end

      # Signals that stop the run gracefully, the way the first Ctrl-C does.
      # Not TERM: TERM ends the engine at once and leaves its agents running
      # for the engine that replaces it to reattach (B2 in plan 041). A
      # service manager stops `openlanes start`, whose supervisor sends INT.
      #
      # @return [Array<String>]
      def signals = %w[INT]

      # The closing report. A halted run that exited 0 would read to a
      # script as a tree with nothing left to do, so a 💣 makes it 1 (N9).
      #
      # The curator, over every plan this run ended: rejected, rewritten,
      # merged or discarded. Nothing under `--no-memory` or `-n`, and a
      # curator that fails costs its lessons, never the run's exit status.
      #
      # @param ended [Set<Array(String, Symbol)>] what {Curating.snapshot} saw before the run
      # @return [void]
      def curate(ended)
        return if @dry_run || !@options.fetch(:memory, true)

        curation = Memory.curation(root: @root, agent: Agents.find(Agents::Names::CURATOR))
        Curating.new(curation:, before: ended).call(Plans::Tree.new(dir: @tree.dir, all: true).subjects).each do |report|
          UI.log("curated #{report.ordinal}: #{report.outcomes.count { it.status != :dropped }} lesson candidate(s)")
        end
      rescue OpenLanes::Error => e
        UI.log("plans not curated this time: #{e.message.lines.first.to_s.strip}", level: :warn)
      end

      # The memory pull request, once the curator has filed this run's
      # candidates (C1): what `openlanes memory promote` opens, opened
      # without anybody typing it. Only a run that publishes its own pull
      # requests opens one, so `--no-git-push` and `--isolation shared` push
      # nothing here either.
      #
      # Every failure is logged and swallowed, not only {OpenLanes::Error}:
      # a refused push surfaces as `TTY::Command::ExitError`, and memory is
      # a by-product of the run, so it must never cost the run its exit status.
      #
      # @return [void]
      def promote_memory
        return if @dry_run || !@options.fetch(:memory, true) || @options[:memory_pr] == false || !publishing?

        outcome = Memory.autopromotion(root: @root).call
        return UI.log("no memory pull request: #{outcome.why}") unless outcome.status == :published

        UI.log("memory pull request: #{outcome.url} (#{outcome.lessons} lesson#{"s" unless outcome.lessons == 1})")
      rescue StandardError => e
        UI.log("memory pull request not opened: #{e.message.lines.first.to_s.strip}", level: :warn)
      end

      # The project's merged lessons, mirrored into the operator's global
      # store (C3). At the end of every run rather than when the memory pull
      # request opens: only a merged lesson is promoted, and the sync is
      # idempotent, so a lesson merged since the last run is carried by
      # this one. It pushes nothing, so `--no-git-push` and shared
      # isolation mirror too; only a dry run and `--no-memory` do not.
      #
      # Logged and swallowed like {#promote_memory}: the global store is a
      # by-product, and an unwritable `~/.config` must not fail the run.
      #
      # @return [void]
      def mirror_memory
        return if @dry_run || !@options.fetch(:memory, true)

        written = Memory.mirror(root: @root).reject { it.kind == :known }
        written.each { UI.log("global memory: #{it.kind} #{it.id || it.slug}#{": #{it.why}" if it.why}", level: it.kind == :refuse ? :warn : :info) }
      rescue StandardError => e
        UI.log("lessons not mirrored to global memory: #{e.message.lines.first.to_s.strip}", level: :warn)
      end

      # @param runner [OpenLanes::Engine::Runner]
      # @param attempts [Array<OpenLanes::Engine::Runner::Attempt>]
      # @param seconds [Float] wall clock for the whole loop
      # @return [Integer] the exit status: 1 when any attempt failed, or
      #   when a 💣 halted the run
      def finish(runner, attempts, seconds:)
        unwatched(runner)
        report(runner, attempts, seconds:)
        bombs = runner.halted_by
        bomb_report(bombs)
        aside = runner.set_aside.entries
        tripped = runner.breaker.open?
        status = failures(attempts).empty? && bombs.empty? && aside.empty? && !tripped ? 0 : 1
        finished = { attempts: attempts.size, failed: failures(attempts).size, seconds: seconds.round(1), exit: status }
        # Literal calls rather than a computed level: a failed run warns.
        status.zero? ? Log.logger.info("run finished", **finished) : Log.logger.warn("run finished", **finished)
        status
      end

      # Named on STDERR even under --quiet: it is why the run exits 1.
      #
      # @param bombs [Array<OpenLanes::Plans::Subject>]
      # @return [void]
      def bomb_report(bombs)
        return if bombs.empty?

        names = bombs.map { |b| "  #{b.feature.ordinal} #{b.feature.title} — see blocked.md" }.join("\n")
        error("Halted: #{bombs.size} 💣 plan#{"s" unless bombs.size == 1} other plans wait on, " \
              "blocked too long:\n#{names}\n\n" \
              "Answer blocked.md, resume anyway from the control room, or re-run with --ignore-bombs.")
      end

      # @param attempts [Array<OpenLanes::Engine::Runner::Attempt>]
      # @return [Array<OpenLanes::Engine::Runner::Attempt>]
      def failures(attempts) = attempts.reject(&:ok)

      # One line per attempt: the plan, who ran, which of that agent's rounds
      # it was, what moved, and the note. There is no round header because
      # the loop has no rounds of its own: each agent counts its own per
      # plan, so two agents on one plan can be on different numbers.
      #
      # @param runner [OpenLanes::Engine::Runner]
      # @param attempts [Array<OpenLanes::Engine::Runner::Attempt>]
      # @param seconds [Float]
      # @return [void]
      def report(runner, attempts, seconds:)
        # What the run cost, on STDOUT with the attempts it belongs to, so a run
        # redirected to a file keeps its bill. A dry run spent nothing and gets
        # none of this.
        puts_report(attempts, (Engine.tally(attempts:, seconds:).render unless @dry_run))
        return if @quiet

        if Execution::Control.quit?
          warn("Stopped from the keyboard — q. Unfinished plans keep their state; " \
               "re-run to resume where they stand.")
        end

        summarize(runner, attempts)
        held_report(runner.held)
        blocked_report(runner.blocked)
      end

      # @param runner [OpenLanes::Engine::Runner]
      # @param attempts [Array<OpenLanes::Engine::Runner::Attempt>]
      # @return [void]
      def summarize(runner, attempts)
        failed  = failures(attempts)
        summary = ["#{attempts.size} invocation#{"s" unless attempts.size == 1}", "#{attempts.count(&:advanced?)} advanced"]
        summary << (runner.isolated? ? "#{runner.jobs} at a time, one worktree each" : "serial, shared tree")
        summary << "#{runner.blocked.size} blocked" unless runner.blocked.empty?
        summary << "#{failed.size} failed" unless failed.empty?

        aside = runner.set_aside.entries
        fault = runner.breaker.entry
        if @dry_run
          warn("Dry run — no agent was invoked.\n#{summary.join(" · ")}\n\nRe-run without --dry-run.")
        elsif !failed.empty?
          error("#{summary.join(" · ")}\n\n#{failed.map { |f| "#{f.ordinal} #{f.agent}: #{f.note}" }.join("\n")}")
        elsif !aside.empty?
          error("#{summary.join(" · ")}\n\n#{aside.size} plan#{"s" unless aside.size == 1} set aside:\n#{aside.join("\n")}")
        elsif fault
          error("#{summary.join(" · ")}\n\nEngine-wide fault: #{fault.reason}; starts were paused, no plan was capped.")
        else
          success("#{summary.join(" · ")}#{"\n\nEvery plan is done or deliberately parked." if runner.settled?}")
        end
      end

      # Plans the dependency gate held back, and why, so a run that stops at a
      # fixed point with work left says what it is waiting for.
      #
      # @param held [Hash{String => String}] ordinal => reason
      # @return [void]
      def held_report(held)
        return if held.empty?

        warn("#{held.size} plan#{"s" unless held.size == 1} held by dependencies:\n" +
             held.map { |ordinal, why| "  #{ordinal} #{why}" }.join("\n"))
      end

      # @param blocked [Array<OpenLanes::Plans::Subject>]
      # @return [void]
      def blocked_report(blocked)
        return if blocked.empty?

        warn("#{blocked.size} plan#{"s" unless blocked.size == 1} need a human decision:\n" +
             blocked.map { |b| "  #{b.feature.ordinal} #{b.status.emoji} #{b.feature.title} — see blocked.md" }.join("\n") +
             "\n\nWrite the answers into blocked.md, then: openlanes unblock " \
             "#{blocked.map { |b| b.feature.ordinal }.join(",")}")
      end

      # The attempts and the bill, one blank line before each part that has
      # anything in it. `puts []` prints an empty line, so a run with no
      # attempts used to open its report with two blank lines and a third
      # before the tally.
      #
      # @param attempts [Array<OpenLanes::Engine::Runner::Attempt>]
      # @param tally [String, nil] nil prints none
      # @return [void]
      def puts_report(attempts, tally)
        lines = attempt_lines(attempts)
        puts("", *lines) unless lines.empty?
        puts("", tally) if tally
      end

      # The attempts list, padded into columns. Widths come from the rows
      # themselves, so the columns are as narrow as the run allows and still
      # square; tabs put every column on the next multiple of eight, so one
      # agent's name a character longer pushed a whole column a stop right.
      #
      # @param attempts [Array<OpenLanes::Engine::Runner::Attempt>]
      # @return [Array<String>] one line per attempt, indented by two
      def attempt_lines(attempts)
        rows   = attempts.map { |a| [a.ordinal.to_s, a.agent.to_s, "[R:#{a.round}]", mark(a), a.note.to_s] }
        widths = rows.transpose.map { |column| column.map { |cell| UI.display_width(cell) }.max.to_i }
        rows.map do |cells|
          # The note is last and is left as it is: padding the final column
          # only adds trailing whitespace a copy-paste then carries.
          last = cells.size - 1
          "  #{cells.each_with_index.map { |cell, i| i == last ? cell : UI.fit(cell, widths[i] + 2) }.join}"
        end
      end

      # @param attempt [OpenLanes::Engine::Runner::Attempt]
      # @return [String] what the attempt did to its plan's state
      def mark(attempt)
        return "FAIL" unless attempt.ok
        return "#{attempt.from} -> #{attempt.to}" if attempt.advanced?

        "no change"
      end
    end
  end
end
