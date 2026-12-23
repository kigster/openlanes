# frozen_string_literal: true

module OpenLanes
  module Live
    # Everything the page shows about this node, as one hash in exactly the
    # shape of `Snapshot` in `web/src/api/types.ts`.
    #
    # Built from what already says it: the dispatcher's {Engine::Board} for
    # who is running and what they spent, the `.plans` tree for each plan's
    # state, questions and pull requests, the registry for the stations, the
    # adapters' probes for what each CLI offers. Nothing here is a second copy
    # of any of them. `spec/openlanes/live/snapshot_spec.rb` holds the keys
    # to the page's fixture, level by level, so a field renamed on one side
    # fails the other's suite.
    class Snapshot
      # Plan states finished with, kept off "Choose an existing plan".
      FINISHED = %i[approved deployed abandoned discarded trashed].freeze

      # @param board [OpenLanes::Engine::Board]
      # @param tree [OpenLanes::Plans::Tree]
      # @param agents [OpenLanes::Agents::Registry]
      # @param node [OpenLanes::Live::Node]
      # @param repo [String]
      # @param project [String]
      # @param description [String, nil]
      # @param seq [Integer]
      # @param at [Time]
      # @param started_at [Time, nil] the run's start, wall clock
      # @param claims [OpenLanes::Live::Claims, nil]
      # @param run_state [OpenLanes::Live::RunState]
      # @param meter [OpenLanes::Live::Meter]
      # @param log [Array<Hash>] `LogLine`s, newest last
      # @param availability [#call] the latest {Adapters::Availability} per
      #   adapter ({Adapters::Probes#current}); an adapter it omits is shown
      #   unchecked, with its own priced models
      # @param judge [#call, nil] a second opinion on whether a question asks
      #   to choose ({ChoiceJudge}); nil leaves the parser's verdict alone
      # @param redis_url [String, nil] the store the engine itself is using,
      #   unredacted: the snapshot redacts it ({Live.redact})
      # @param outage [Hash, nil] {OutageReport#to_h} of the outage this run
      #   last recovered from; nil when there was none
      # @param max_rejections [#call] `merge.max_rejections`, asked once per
      #   snapshot, so an edited `.openlanes/config.yml` shows on the next one
      # @param budget [OpenLanes::Engine::Budget] each plan's spend against
      #   `budget.plan_usd` (plan 062.00)
      # @param lock_ttl [#call] `refactor.lock_hours` in seconds, asked the
      #   same way
      # @param chime [#call] `chime:`, asked the same way
      # @param paused_clis [#call] returns {Engine::CliPause::Entry}s, the CLIs
      #   the engine has stopped starting agents on (plan 065.00), and
      #   {Execution::Throttle::AdapterPause::Entry}s, those paused for a rate
      #   limit until a time (C13)
      # @param set_aside [#call] {Engine::SetAside#entries} of this run
      def initialize(board:, tree:, agents:, node:, repo:, project:, seq:, description: nil, at: Time.now,
        started_at: nil, claims: nil, run_state: RunState.new, meter: Meter.new, log: [],
        availability: -> { [] }, judge: Live.choice_judge, redis_url: nil,
        outage: nil, max_rejections: -> { Config.current.max_rejections },
        lock_ttl: -> { Config.current.refactor_lock_seconds }, chime: -> { Config.current.chime? }, budget: Engine.no_budget,
        paused_clis: -> { [] }, set_aside: -> { [] })
        @budget = budget
        @board = board
        @tree = tree
        @agents = agents
        @node = node
        @repo = repo
        @project = project
        @description = description
        @seq = seq
        @at = at
        @started_at = started_at
        @claims = claims
        @run_state = run_state
        @meter = meter
        @log = log
        @availability = availability
        @judge = judge
        @redis_url = redis_url
        @outage = outage
        @max_rejections = max_rejections
        @lock_ttl = lock_ttl
        @chime = chime
        @paused_clis = paused_clis
        @set_aside = set_aside
      end

      # @return [Hash]
      def to_h
        subjects = @tree.reload.subjects
        mine = ours(@tree.answerable)
        { seq:         @seq,
          at:          iso(@at),
          node:        @node.wire(heartbeat_at: @at, me: true),
          repo:        @repo,
          project:     @project,
          description: @description,
          run:         run(mine),
          stations:    Stations.all(@agents).map(&:wire),
          plans:       mine,
          backlog:     backlog(subjects, mine.map { it[:ordinal] }),
          bombs:       bombs(subjects),
          global_lock: global_lock,
          paused_clis: @paused_clis.call.map(&:to_h),
          set_aside:   aside_rows,
          adapters:    adapters,
          phases:      Phases.wire(@agents),
          autocompact: Adapters::AUTOCOMPACT / 100.0,
          redis_url:   @redis_url && Live.redact(@redis_url),
          log:         @log }
      end

      private

      # ---- adapters ---------------------------------------------------------

      # Every adapter, in {Adapters.names} order, as its probe last found it,
      # with what it can do (D9): the page draws each adapter's models, and
      # one that is not available disabled with its reason (Q2).
      #
      # @return [Array<Hash>] `AdapterAvailability`s
      def adapters
        probed = @availability.call.to_h { [it.name, it] }
        Adapters.names.map do |name|
          adapter = Adapters.for(name)
          (probed[name] || Adapters::Availability.unchecked(adapter)).wire.merge(capabilities: adapter.capabilities.wire)
        end
      end

      # ---- run --------------------------------------------------------------

      # @param plans [Array<Hash>]
      # @return [Hash]
      def run(plans)
        { status:         run_status,
          started_at:     @started_at && iso(@started_at),
          up:             @board.up.to_i,
          down:           @board.down.to_i,
          cost:           plans.sum { it[:cost] }.round(4),
          agents_working: @board.running.to_i,
          jobs:           @board.jobs.to_i,
          chime:          chime?,
          outage:         @outage }
      end

      # @return [String]
      def run_status
        return "idle" if @board.running.to_i.zero? && @board.rows.empty? && @board.status == :running

        @board.status.to_s
      end

      # ---- plans ------------------------------------------------------------

      # The plans this node is working on: the board's, and any it has
      # claimed but not yet started. The board names a plan waiting on a
      # person wherever it lives, so the subjects are the tree's
      # {Plans::Tree#answerable}: read from the top level alone, a block aged
      # out into `deferred/` left the page with its questions (issue 300).
      #
      # @param subjects [Array<OpenLanes::Plans::Subject>]
      # @return [Array<Hash>]
      def ours(subjects)
        ordinals = (@board.plans + Array(@claims&.held)).uniq
        subjects.select { |s| ordinals.include?(s.feature.ordinal.to_s) }.filter_map { |s| readable { plan(s) } }
      end

      # A plan whose `state.json` cannot be read is left off the board, not
      # drawn from guesses: the snapshot is built inside the engine's tick,
      # so raising here ended the engine over one file (issue 305). It is
      # listed under `set_aside` with the reason and the remedy, not as a
      # plain backlog row.
      #
      # @return [Object, nil] the block's value, nil when the file cannot be read
      def readable
        yield
      rescue Plans::PlanState::Unreadable, OpenLanes::Error, SystemCallError, IOError, EncodingError
        nil
      end

      # @param subject [OpenLanes::Plans::Subject]
      # @return [Hash] `Plan`
      def plan(subject)
        ordinal = subject.feature.ordinal.to_s
        state = Plans::PlanState.for(subject.feature.path)
        stages = state.stages
        finished = state.finished
        rows = @board.rows.select { it.ordinal == ordinal }
        spent = @meter.for(ordinal, method(:price))
        started = @meter.started_at(ordinal)
        mailbox = Plans.mailbox(subject.feature.path)
        { ordinal:,
          title:       subject.feature.title,
          slug:        subject.feature.slug,
          summary:     Plans::Spec.summary(subject.read(Plans::Spec::FILENAME).to_s),
          status:      status(subject.status),
          starts:      Plans::Spec.for(subject).starts.to_s,
          group:       group_of(ordinal),
          station:     Stations.key_for(subject.status.key, before: stages.last&.fetch("from", nil)&.to_sym).to_s,
          up:          spent[:up],
          down:        spent[:down],
          cost:        spent[:cost],
          spend:       spend(ordinal),
          started_at:  started && iso(started),
          elapsed:     started ? (@at - started).round : 0,
          cars:        rows.map { car(it, subject, stages) },
          pr:          pull_request(subject, finished),
          questions:   questions(subject, state),
          interrupted: interrupted(stages, rows),
          claimed_by:  claimed_by(ordinal),
          unacked:     mailbox.unacked,
          mail:        mailbox.unacked_pairs,
          last_known:  last_known(state),
          locked:      Plans::Lock.read(subject.feature.path)&.to_json_hash,
          finished:    finished && { kind: finished.kind, at: iso(finished.at) },
          rejections:  { count: counter.call(subject), max: max_rejections },
          ruling:      state.rulings.last,
          arbitrating: stages.any? { it["agent"] == Arbitration::AGENT && !it["finished_at"] },
          reviews:     reviews(stages) }
      end

      # The latest review round's verdicts, one per reviewer, each with the
      # coding agent it ran on (plan 031, D13), so the page can put that
      # agent's mark beside the word. The latest round, not the plan's
      # current one: the reviewer that decides a round moves the folder, and
      # the verdicts it settled stay worth showing until the next round.
      #
      # @param stages [Array<Hash>]
      # @return [Array<Hash>] `ReviewVote`s, in the order they were given
      def reviews(stages)
        voted = stages.select { it["verdict"] && it["review"] }
        latest = voted.map { it["review"] }.max
        voted.select { it["review"] == latest }.filter_map { review(it) }
      end

      # @param stage [Hash]
      # @return [Hash, nil] `ReviewVote`; nil for a note that carries no verdict
      def review(stage)
        note = stage["verdict"]
        vote = Plans::Verdict.vote(agent: stage["agent"], note:) or return nil
        # Verdict counts slop as a rejection; the page says which it was.
        word = note[Plans::Verdict::NOTE, 1].casecmp?("slop") ? "slop" : vote.word.to_s
        { agent: vote.agent, adapter: stage["adapter"], verdict: word, vulnerability: vote.vulnerability? }
      end

      # The plan's spend against `budget.plan_usd` (plan 062.00). A cap that
      # cannot be read shows as none rather than taking the page down.
      #
      # @param ordinal [String]
      # @return [Hash] `PlanSpend`
      def spend(ordinal)
        @budget.spend(ordinal).wire
      rescue Error
        Events::PlanSpend.for(ordinal, []).wire
      end

      # Whether the page dings; a file that does not parse leaves it on.
      #
      # @return [Boolean]
      def chime?
        @chime.call
      rescue Error
        true
      end

      # @return [OpenLanes::Arbitration::Counter]
      def counter = @counter ||= Arbitration.counter(agents: @agents)

      # A `.openlanes/config.yml` that does not parse shows the default cap rather
      # than taking the whole page down; `openlanes run` refuses it anyway.
      #
      # @return [Integer]
      def max_rejections
        @max ||= @max_rejections.call
      rescue Error
        @max = Config::DEFAULT_MAX_REJECTIONS
      end

      # The dependency group a plan belongs to, named by its lowest ordinal:
      # plans joined by an unfinished `depends_on:` edge share one, and the
      # board draws a deeper groove where the group changes between rows. A
      # plan in no group (finished, or linked to nothing open) is its own.
      #
      # @param ordinal [String]
      # @return [String]
      def group_of(ordinal)
        @group_of ||= @tree.dependencies.groups.each_with_object({}) { |g, out| g.each { out[it] = g.first } }
        @group_of.fetch(ordinal, ordinal)
      end

      # @param status [OpenLanes::Plans::Status]
      # @return [Hash] `Status`
      def status(status) = { key: status.key.to_s, emoji: status.emoji, label: status.label, note: status.note.to_s.delete("`") }

      # @param subjects [Array<OpenLanes::Plans::Subject>]
      # @param taken [Array<String>] ordinals already on the board
      # @return [Array<Hash>] plans a person could add to this run
      def backlog(subjects, taken)
        held = aside_ordinals
        subjects.reject { |s| taken.include?(s.feature.ordinal.to_s) || FINISHED.include?(s.status.key) || held.include?(s.feature.ordinal.to_s) }
                .reject { |s| foreign?(s.feature.ordinal.to_s) }
                .map do |s|
          { ordinal: s.feature.ordinal.to_s, title: s.feature.title, status: status(s.status),
            starts: Plans::Spec.for(s).starts.to_s }
        end
      end

      # @return [Array<Hash>] plans the engine has stepped around, with why
      def aside_rows
        @set_aside.call.map do |entry|
          { ordinal: entry.ordinal, reason: entry.reason, remedy: entry.remedy,
            retry_at: entry.retry_at&.utc&.iso8601 }
        end
      end

      def aside_ordinals = @set_aside.call.map(&:ordinal).to_h { [it, true] }

      # Every 💣 in the tree that is not another machine's, on the board or
      # not: a bomb halts the whole run, so the page shows it whatever this
      # node is working on (plan 009).
      #
      # @param subjects [Array<OpenLanes::Plans::Subject>]
      # @return [Array<Hash>] `Bomb`
      def bombs(subjects)
        aging = Lifecycle::Aging.new(tree: @tree, now: @at)
        subjects.select { it.status.key == :bomb && !foreign?(it.feature.ordinal.to_s) }.map do |s|
          resume = readable { Plans::PlanState.for(s.feature.path).resume_until }
          { plan:          s.feature.ordinal.to_s,
            slug:          s.feature.slug,
            blocked_md:    s.read("blocked.md").to_s,
            blocked_since: readable { iso(aging.started_at(s)) },
            resume_until:  resume && iso(resume) }
        end
      end

      # ---- global lock ------------------------------------------------------

      # The refactor holding the global lock (R6), for the banner across the
      # top of the page; failing that, the lowest one whose lock lapsed, so
      # the page can say other plans run beside it now. Nil when neither.
      #
      # @return [Hash, nil] `GlobalLock`
      def global_lock
        lock = Plans::GlobalLock.new(@tree, ttl: @lock_ttl.call, now: @at)
        ordinal = lock.holder || lock.expired.first or return nil

        subject = lock.subject(ordinal)
        { plan:       ordinal,
          slug:       subject.feature.slug,
          title:      subject.feature.title,
          taken_at:   lock.taken_at(ordinal)&.then { iso(it) },
          expires_at: lock.expires_at(ordinal)&.then { iso(it) },
          ttl:        lock.ttl,
          expired:    lock.holder.nil?,
          waits_on:   lock.holder ? lock.waits_on : [] }
      end

      # ---- cars -------------------------------------------------------------

      # @param row [OpenLanes::Engine::Board::Row]
      # @param subject [OpenLanes::Plans::Subject]
      # @param stages [Array<Hash>]
      # @return [Hash] `Car`
      def car(row, subject, stages)
        { key:           row.key,
          agent:         row.agent,
          role:          row.role.to_s,
          adapter:       adapter_for(row.model)&.name,
          round:         row.round,
          rounds:        row.rounds,
          model:         model_id(row.model),
          effort:        stages.rfind { it["agent"] == row.agent }&.fetch("effort", nil),
          state:         car_state(row, subject),
          phase:         row.phase&.to_s,
          message:       row.message.to_s,
          history:       Array(row.history).first(Engine::Board::Row::HISTORY),
          up:            row.up.to_i,
          down:          row.down.to_i,
          cost:          price(row.model)&.cost(row.up.to_i, row.down.to_i).to_f.round(4),
          context:       row.context,
          context_limit: price(row.model)&.context,
          elapsed:       row.elapsed.to_i,
          remaining:     row.remaining,
          held:          @run_state.car_held?(row.key),
          subagents:     Array(row.running),
          next_model:    next_model(row) }
      end

      # The model a person queued for the agent's next round, until a round
      # runs on it: from then on it is the model, not the next one.
      #
      # @param row [OpenLanes::Engine::Board::Row]
      # @return [String, nil]
      def next_model(row)
        queued = @run_state.model_for(row.key)
        queued unless queued == model_id(row.model)
      end

      # A running agent on a plan that has stopped for a question is stuck,
      # not working: the page says so rather than spinning.
      #
      # @return [String]
      def car_state(row, subject)
        return "stuck" if row.running? && %i[blocked product_blocked].include?(subject.status.key)

        row.state.to_s
      end

      # @param label [String, nil] a {Agents::Profile#label}: `opus`, or `codex:gpt-5`
      # @return [String] the full model id when the adapter knows it
      def model_id(label)
        name = label.to_s.split(":", 2).last
        adapter_for(label)&.model_entry(name)&.id || name
      end

      # The catalogue's entry for a model: its prices, and its context window.
      #
      # @param label [String, nil]
      # @return [OpenLanes::Adapters::Model, nil]
      def price(label) = adapter_for(label)&.model_entry(label.to_s.split(":", 2).last)

      # @param label [String, nil]
      # @return [OpenLanes::Adapters::Base, nil]
      def adapter_for(label)
        prefix = label.to_s.include?(":") ? label.to_s.split(":", 2).first : Adapters::DEFAULT
        Adapters.known?(prefix) ? Adapters.for(prefix) : nil
      end

      # ---- pull request, interruption, claim --------------------------------

      # @param subject [OpenLanes::Plans::Subject]
      # @param finished [OpenLanes::Plans::PlanState::Finished, nil]
      # @return [Hash, nil] `PullRequest`
      def pull_request(subject, finished)
        pr = subject.pull_requests.find(&:open?) || subject.pull_requests.last or return nil
        merged_at = finished.at if pr.merged? && finished&.merged?
        { number: pr.number.to_s[/\d+/].to_i, url: pr.url, state: pr_state(pr, subject, finished), ci: nil,
          merged_at: merged_at && iso(merged_at) }
      end

      # staff-reviewer's approval leaves the plan at 👀 with its pull request open,
      # which the status key alone reads as "open": `finished` is what says
      # it was approved, so the page's pill turns green.
      #
      # @return [String]
      def pr_state(pr, subject, finished)
        return "merged" if pr.merged?
        return "closed" unless pr.open?
        return "approved" if finished&.kind == "approved"

        { rejected: "rejected", approved: "approved" }.fetch(subject.status.key, "open")
      end

      # The latest stage, when it is an interruption nobody has resumed.
      #
      # @param stages [Array<Hash>]
      # @param rows [Array<OpenLanes::Engine::Board::Row>]
      # @return [Hash, nil]
      def interrupted(stages, rows)
        last = stages.last
        return nil unless last && last["status"] == "Interrupted" && rows.none? { it.agent == last["agent"] && it.running? }

        { agent: last["agent"], at: last["finished_at"] || last["started_at"], note: last["note"].to_s }
      end

      # Where each interrupted agent stood, as the next round will read it.
      # Read-only: an unacked count or a resume record never changes a round.
      #
      # @param state [OpenLanes::Plans::PlanState]
      # @return [Array<Hash>] `LastKnown`, one per agent
      def last_known(state)
        state.last_known_states.map do |agent, entry|
          { agent:, source: entry.source, at: entry.at, round: entry.round, status: entry.status,
            next_step: entry.next_step, note: entry.note }
        end
      end

      # @param ordinal [String]
      # @return [String, nil] the node id, without its checkout
      def claimed_by(ordinal) = @claims&.held_by(ordinal)&.then { it.split(":").first }

      # @param ordinal [String]
      # @return [Boolean]
      def foreign?(ordinal) = !@claims.nil? && @claims.foreign?(ordinal)

      # ---- questions --------------------------------------------------------

      # The questions `blocked.md` still asks, each with its context, the
      # options it offers (D3), and who asked; then the harness's own
      # requests for more time or rounds (E1), R4's quality question on the
      # plan that asked it, and a dependency cycle's on its lowest plan.
      #
      # @param subject [OpenLanes::Plans::Subject]
      # @param state [OpenLanes::Plans::PlanState]
      # @return [Array<Hash>] `Question`
      def questions(subject, state)
        blocked(subject, state) + Engine::Extensions.questions(subject, state) +
          Engine::QualityQuestion.questions(subject, state) + Engine::CycleQuestion.questions(subject, @tree.dependencies)
      end

      # @return [Array<Hash>] `Question`, from `blocked.md`
      def blocked(subject, state)
        open = Lifecycle::Unblocker.questions(subject).reject(&:answered)
        return [] if open.empty?

        bodies = Plans::BlockedFile.bodies(subject.read("blocked.md").to_s)
        asker = state.open_block
        asked_at = asker&.fetch("at", nil) || iso(File.mtime(File.join(subject.feature.path, "blocked.md")))
        open.map { |q| question(subject, q, bodies.fetch(q.number, ""), asker, asked_at) }
      end

      # @return [Hash]
      def question(subject, open, body, asker, asked_at)
        id = "#{subject.feature.ordinal}/B#{open.number}"
        asked, follow_ups = Plans::BlockedFile.follow_ups(body)
        choices = choices(open.heading, asked)
        { id:,
          number:   open.number,
          kind:     "block",
          heading:  open.heading.sub(Plans::Choices::YES_NO, "").strip,
          body:     choices ? choices.context : asked,
          # What the broker asked when it could not fold the last answer,
          # apart from the question, so neither hides the other.
          follow_up: follow_ups.first,
          agent:    asker&.fetch("agent", nil),
          owner:    subject.status.key == :product_blocked ? "product" : "technical",
          options:  choices&.to_a,
          held:     @run_state.question_held?(id),
          asked_at: }
      end

      # The options a question offers, or nil for one that wants words.
      #
      # A question its agent marked yes/no (W30) is taken at its word. Any
      # other the parser found options in goes past the judge, which may say
      # the list was not a choice after all; it is never asked about a
      # question the parser found nothing in, since there would be no buttons
      # to show.
      #
      # @param heading [String]
      # @param body [String]
      # @return [OpenLanes::Plans::Choices, nil]
      def choices(heading, body)
        return Plans::Choices.yes_no(body) if heading.match?(Plans::Choices::YES_NO)

        found = Plans::Choices.parse(body) or return nil
        return found if body.match?(Plans::Choices::YES_NO)

        @judge&.call(body) == false ? nil : found
      end

      # @param time [Time]
      # @return [String]
      def iso(time) = time.utc.iso8601
    end
  end
end
