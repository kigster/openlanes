# frozen_string_literal: true

# `openlanes run` as a workflow: no dry-cli command, no exit. Every example
# runs `--isolation shared` on a bare temp tree, with the live board's Redis
# and the control room replaced, so nothing here reaches a network or
# spawns an agent CLI.
RSpec.describe OpenLanes::Engine::RunWorkflow, :tree do
  let(:tree) { OpenLanes::Plans.tree(plans_root) }

  # Run in the temp project, not the checkout: its `.openlanes.yml` says
  # `desired_codebase_quality: high`, which settles what these examples ask.
  # spec_helper puts the working directory back afterwards.
  before do
    Dir.chdir(File.dirname(plans_root))
    allow(OpenLanes::Engine::Runner).to receive(:new).and_wrap_original do |original, **keywords|
      # The temp project has no desired_codebase_quality:, whose gate
      # (plan 035, dispatcher_quality_gate_spec) would hold every plan.
      original.call(**keywords, sleeper: ->(_) {}, quality_gate: nil)
    end
    allow(OpenLanes::Live).to receive(:connect).and_return(OpenLanes::Live.memory_store)
    plans { |t| t.plan("001.00", :building, "tax-rule-dsl", files: { "spec.md" => spec_body, "plan.md" => "# Plan" }) }
  end

  def workflow(**)
    described_class.new(tree:,
      isolation: "shared",
      dry_run: true,
      plan: "001",
      log: File.join(plans_root, "..", "progress.log"),
**)
  end

  # STDOUT and STDERR captured apart, with the result the workflow answered.
  def call(**)
    out = CapturedStream.new
    err = CapturedStream.new
    original_out, original_err = $stdout, $stderr
    $stdout, $stderr = out, err
    result = workflow(**).call
    [result, strip_ansi(out.string), strip_ansi(err.string)]
  ensure
    $stdout, $stderr = original_out, original_err
  end

  # Plan 031, D12: what the live board's probes said decides which adapters are dealt.
  describe "the adapters reviewers may be dealt" do
    let(:probed) do
      [OpenLanes::Adapters::Availability.up("claude", [], Time.now),
       OpenLanes::Adapters::Availability.down("codex", "not signed in", Time.now)]
    end
    let(:live) { instance_double(OpenLanes::Live::Session, probes: instance_double(OpenLanes::Adapters::Probes, current: probed)) }

    def usable(live) = workflow.send(:usable_for, live)

    it "skips one the probe found down, and keeps one it has not probed" do
      expect(%w[claude codex gemini].map { usable(live).call(it) }).to eq([true, false, true])
    end

    it "deals every adapter without a live board, which has no probe" do
      expect(usable(nil)).to be(OpenLanes::Agents::Dealing::ANY)
    end
  end

  # Issue 296: a checkout whose agent-lock marker says `file` refused the
  # engine every plan, for good, so the marker is settled as the run starts.
  describe "the checkout's alock store" do
    let(:register) { instance_double(OpenLanes::Locking::Distributed, bind: bound) }
    let(:bound) { outcome(:done) }
    let(:live) { instance_double(OpenLanes::Live::Session, close: nil) }

    def outcome(status, message = "") = OpenLanes::Locking::Outcome.new(status:, message:)

    def lockable(live) = workflow(dry_run: false, quiet: true).send(:lockable, live)

    before { OpenLanes::Engine.agent_locks = ->(dir, **) { OpenLanes::Engine::AgentLocks.new(root: dir, adapter: register) } }

    context "when the checkout's marker cannot be read" do
      let(:bound) { outcome(:mismatch, "cannot read /repo/.git/agent-locks/backend: Is a directory; fix its permissions or delete it") }

      it "refuses the run with the line that says how to mend it, and starts nothing" do
        result, = call(dry_run: false)

        expect([result.failure.status, result.failure.message])
          .to match([78, /\ANo plan can be locked in this checkout: cannot read .*fix its permissions or delete it\z/])
        expect(OpenLanes::Engine::Runner).not_to have_received(:new)
      end

      it "closes the live board it had opened" do
        lockable(live)

        expect(live).to have_received(:close)
      end
    end

    it "goes on once the checkout is bound, binding the checkout the plans are in" do
      aggregate_failures do
        expect(lockable(live)).to be_success
        expect(register).to have_received(:bind).with(File.realpath(plans_root))
      end
    end

    # It used to start, and then refuse every plan on every pass.
    context "when Redis does not answer the register" do
      let(:bound) { outcome(:failed, "Redis did not answer on redis://h:6379/0") }

      it "ends the run with 69, saying so" do
        failure = lockable(live).failure

        expect([failure.status, failure.message]).to match([69, /alock did not answer.*Redis did not answer on/])
      end
    end

    it "ends with 69, saying so, when Redis is not there at all" do
      allow(OpenLanes::Live).to receive(:connect).and_raise(OpenLanes::Live::Unavailable, "Redis at redis://h/0 is unavailable")
      result, = call(dry_run: false)

      expect([result.failure.status, result.failure.message]).to match([69, %r{Redis at redis://h/0 is unavailable.*openlanes run needs Redis}m])
    end

    it "moves nothing on a dry run, which has no live board" do
      call

      expect(register).not_to have_received(:bind)
    end

    # "to R / edis": the box cut the line by width, inside a word.
    context "when the checkout was moved" do
      let(:bound) { outcome(:done, "moved this checkout's alock locks from the file store to Redis, discarding 12 file-store locks") }

      it "wraps the Locks line of the startup box between words" do
        allow(OpenLanes::UI).to receive(:box_room).and_return(40)
        boxed = nil
        allow(OpenLanes::UI).to receive(:box) { |_, text| boxed = text }
        run = workflow(dry_run: false)
        run.send(:lockable, live)
        run.send(:startup_box)

        expect(boxed.lines.map { it.delete_prefix("Locks:").strip })
          .to eq(["moved this checkout's alock locks", "from the file store to Redis,", "discarding 12 file-store locks"])
      end
    end

    # The whole register, on a real checkout: a second run that is refused
    # for a held plan, or any run with --quiet, deleted a live holder's
    # lock and said nothing, on the terminal or in the log.
    context "with a file marker and a live holder's lock, under --quiet", :redis do
      let(:root) { File.dirname(File.realpath(plans_root)) }
      let(:register) { OpenLanes::Locking::Distributed.new(url: -> { TestRedis.url(9) }) }
      let(:store) { File.join(root, ".git", "agent-locks") }

      before do
        system("git", "init", "-q", root, exception: true)
        FileUtils.mkdir_p(store)
        File.write(File.join(store, "backend"), "file\n")
        Agent::Lock::Facade.new(strategies: %w[file]).acquire("lib/**", "by hand", dir: root, agent_id: "claude-1", parent_id: false)
      end

      it "names the lock it discards on STDERR and in the log, before anything can refuse the run" do
        logged = []
        allow(OpenLanes::UI).to receive(:log) { |line, level: :info, **| logged << [level, line] }
        expect { lockable(live) }.to output(%r{discarded file-store lock \S+\.lock\.md: lib/\*\* held by claude-1}).to_stderr
        expect([logged.last, Dir.glob(File.join(store, "*.lock.md"))]).to match([[:warn, /lib.* held by claude-1\z/], []])
      end
    end
  end

  # C13: the executor's throttle waits set the pause the dispatcher reads.
  it "hands the runner and its executor the one adapter pause" do
    given = {}
    allow(OpenLanes::Engine::Runner).to receive(:new).and_wrap_original do |original, **keywords|
      given[:runner] = keywords[:adapter_pause]
      original.call(**keywords, sleeper: ->(_) {}, quality_gate: nil)
    end
    allow(OpenLanes::Execution).to receive(:executor).and_wrap_original do |original, **keywords|
      given[:executor] ||= keywords[:pauses]
      original.call(**keywords)
    end
    call

    expect(given[:executor]).to be(given[:runner]).and be_a(OpenLanes::Execution::Throttle::AdapterPause)
  end

  # C1: the memory pull request the engine opens once a run ends.
  describe "the memory pull request at the end of a run" do
    let(:autopromotion) { instance_double(OpenLanes::Memory::Autopromotion) }
    let(:published) { OpenLanes::Memory::Autopromotion::Outcome.new(status: :published, url: "https://example.com/pr/7", lessons: 2, why: nil) }

    before do
      allow(OpenLanes::Memory).to receive(:autopromotion).and_return(autopromotion)
      allow(OpenLanes::UI).to receive(:log)
    end

    def promote(**) = workflow(isolation: "worktree", dry_run: false, **).send(:promote_memory)

    it "publishes and logs the pull request" do
      allow(autopromotion).to receive(:call).and_return(published)

      promote

      expect(OpenLanes::UI).to have_received(:log).with("memory pull request: https://example.com/pr/7 (2 lessons)")
      expect(OpenLanes::Memory).to have_received(:autopromotion).with(root: File.dirname(plans_root))
    end

    it "logs why nothing was opened" do
      allow(autopromotion).to receive(:call)
        .and_return(OpenLanes::Memory::Autopromotion::Outcome.new(status: :skipped, url: nil, lessons: 0, why: "no candidate in the inbox is eligible"))

      promote

      expect(OpenLanes::UI).to have_received(:log).with("no memory pull request: no candidate in the inbox is eligible")
    end

    it "costs the run nothing when publishing fails: it is logged, never raised" do
      allow(autopromotion).to receive(:call).and_raise(RuntimeError, "git push: rejected") # not an OpenLanes::Error, as a refused push is not

      expect { promote }.not_to raise_error
      expect(OpenLanes::UI).to have_received(:log).with(/memory pull request not opened/, level: :warn)
    end

    {
      "a dry run"          => { dry_run: true },
      "--no-memory"        => { memory: false },
      "--no-memory-pr"     => { memory_pr: false },
      "--no-git-push"      => { git_push: false },
      "--isolation shared" => { isolation: "shared" }
    }.each do |name, options|
      it "does nothing under #{name}" do
        promote(**options)

        expect(OpenLanes::Memory).not_to have_received(:autopromotion)
      end
    end
  end

  # C3: the project's merged lessons, mirrored into the global store.
  describe "mirroring lessons at the end of a run" do
    before { allow(OpenLanes::UI).to receive(:log) }

    def mirror(**) = workflow(isolation: "shared", dry_run: false, **).send(:mirror_memory)

    def change(kind, why: nil) = OpenLanes::Memory::Mirror::Change.new(kind:, slug: "real-trees", id: "G-0001", why:)

    it "logs what it wrote, warns on a refusal, and says nothing of what was known" do
      allow(OpenLanes::Memory).to receive(:mirror).and_return([change(:activate), change(:known), change(:refuse, why: "looks like it holds a GitHub token")])

      mirror

      expect(OpenLanes::Memory).to have_received(:mirror).with(root: File.dirname(plans_root))
      expect(OpenLanes::UI).to have_received(:log).with("global memory: activate G-0001", level: :info)
      expect(OpenLanes::UI).to have_received(:log).with("global memory: refuse G-0001: looks like it holds a GitHub token", level: :warn)
      expect(OpenLanes::UI).to have_received(:log).twice
    end

    it "costs the run nothing when the store cannot be written" do
      allow(OpenLanes::Memory).to receive(:mirror).and_raise(Errno::EACCES, "~/.config/openlanes")

      expect { mirror }.not_to raise_error
      expect(OpenLanes::UI).to have_received(:log).with(/lessons not mirrored to global memory/, level: :warn)
    end

    { "a dry run" => { dry_run: true }, "--no-memory" => { memory: false } }.each do |name, options|
      it "does nothing under #{name}" do
        allow(OpenLanes::Memory).to receive(:mirror)
        mirror(**options)

        expect(OpenLanes::Memory).not_to have_received(:mirror)
      end
    end
  end

  describe "refusals, before anything is set up" do
    {
      "--prompt without --agent"        => [{ prompt: "be brief" }, 64, "--prompt only works with --agent"],
      "an unknown --agent"              => [{ agent: "nobody" }, 65, "No agent called nobody"],
      "an unknown --skip"               => [{ skip: "nobody" }, 65, "No agent called nobody"],
      "--agent and --skip the same"     => [{ agent: "backend-coder", skip: "backend-coder" }, 64, "contradict each other"],
      "an unknown --plan"               => [{ plan: "999" }, 66, "No plan 999"],
      "an --agent no plan is ready for" => [{ agent: "spec-writer" }, 65, "backend-coder takes it"],
      "worktree isolation, no git"      => [{ isolation: "worktree" }, 66, "is not a git repository"]
    }.each do |label, (options, status, phrase)|
      it "fails with #{status} for #{label}" do
        result, = call(**options)

        expect([result.failure.status, result.failure.message]).to match([status, a_string_including(phrase)])
      end
    end
  end

  # Issue 300: a run scoped to a blocked plan that aged out into deferred/
  # is how its answer gets drained, and was refused with "No plan".
  describe "a scope naming a plan filed under deferred/" do
    before do
      plans do |t|
        t.plan "007.00", :deferred, "aged", under: "deferred", files: { "blocked.md" => "## B1 Which?\n", "delayed.md" => "x\n" }
        t.plan "008.00", :approved, "shipped", under: "archive"
      end
    end

    it "is accepted" do
      expect(workflow(plan: "007").send(:scope).value!.map(&:to_s)).to eq(%w[007.00])
    end

    it "still refuses an archived plan" do
      expect(workflow(plan: "008").send(:scope).failure.message).to include("No plan 008")
    end
  end

  # C11: spend is summed from the event log, so a cap with the log off
  # would never hold a plan.
  describe "a dollar cap the event log cannot count" do
    before do
      root = File.dirname(plans_root)
      FileUtils.mkdir_p(File.join(root, ".openlanes"))
      File.write(File.join(root, ".openlanes", "config.yml"), "budget:\n  plan_usd: 25\nevents:\n  enabled: false\n")
    end

    it "refuses to start, with 78, and says why" do
      result, = call(dry_run: false)

      expect([result.failure.status, result.failure.message])
        .to match([78, a_string_including("budget.plan_usd is $25 but events.enabled is false")])
    end

    it "lets a dry run through, which spends nothing" do
      expect(workflow.send(:countable)).to be_success
    end
  end

  # Issue 174: backend-coder covers 🎨 once the front end is off, so naming
  # it for such a plan is not refused as a state it does not take.
  it "accepts an --agent that covers the plan's state" do
    plans { |t| t.plan("002.00", :building_ui, "badge", files: { "spec.md" => "---\nfrontend: false\n---\n#{spec_body}", "plan.md" => "# Plan" }) }
    result, out, = call(agent: "backend-coder", plan: "002")

    expect([result.value!, out]).to match([0, a_string_including("002.00  backend-coder")])
  end

  it "answers 1 when the only plan is set aside, and does not call that success" do
    dir = tree.reload.subjects.first.feature.path
    File.write(File.join(dir, "state.json"), '{"stages": null}')
    result, _out, err = call(dry_run: false, rounds: 1)

    aggregate_failures do
      expect(result.value!).to eq(1)
      expect(err).to include("set aside")
      expect(err).not_to include("Every plan is done or deliberately parked")
    end
  end

  it "previews a dry run, answering 0 with the agent it would invoke" do
    result, out, err = call

    aggregate_failures do
      expect(result.value!).to eq(0)
      expect(out).to include("001.00  backend-coder")
      expect(err).to include("Dry run")
    end
  end

  it "logs a crash before the loop at fatal, with the backtrace" do
    allow(OpenLanes::Engine::Curating).to receive(:snapshot).and_raise(NoMethodError, "private method 'select' called for nil")
    logged = []
    allow(OpenLanes::UI).to receive(:log) { |message, **fields| logged << [message, fields] }

    expect { call(dry_run: false) }.to raise_error(NoMethodError)
    message, fields = logged.find { |text, _| text.to_s.include?("engine loop died") }
    aggregate_failures do
      expect(message).to include("NoMethodError").and include("select")
      expect(fields).to include(level: :fatal)
      expect(fields[:backtrace]).to be_an(Array)
    end
  end

  it "answers 1 when an attempt failed" do
    executor = instance_double(OpenLanes::Execution::Executor)
    allow(executor).to receive(:call).and_return(
      OpenLanes::Execution::Executor::Result.new(ok: false,
        note: "claude exited 1",
        up: 0,
        down: 0,
        subagents: 0,
        delegated: 0,
        seconds: 0.0)
    )
    allow(OpenLanes::Execution::Executor).to receive(:new).and_return(executor)

    expect(call(dry_run: false, rounds: 1).first.value!).to eq(1)
  end

  # Plan 035: a real run holds every plan while the key is missing, so its
  # agent is never called.
  it "holds a real run while desired_codebase_quality is missing" do
    gates = []
    allow(OpenLanes::Engine::Runner).to receive(:new).and_wrap_original do |original, **keywords|
      gates << keywords[:quality_gate]
      original.call(**keywords, sleeper: ->(_) {})
    end
    executor = instance_double(OpenLanes::Execution::Executor, call: nil)
    allow(OpenLanes::Execution::Executor).to receive(:new).and_return(executor)

    call(dry_run: false, rounds: 1)
    aggregate_failures do
      expect(executor).not_to have_received(:call)
      expect(gates.last.call).to be(true)
    end
  end

  # Moved here from run_spec.rb with the method it tests.
  describe "the publisher" do
    subject(:publisher) { workflow(**options).send(:publisher_for, plans_root, :worktree) }

    context "with the default options" do
      let(:options) { { dry_run: false } }

      it { is_expected.to be_a(OpenLanes::Vcs::Publisher) }
    end

    context "with --no-git-push" do
      let(:options) { { dry_run: false, git_push: false } }

      it { is_expected.to be_nil }
    end
  end

  # Verification, the arbitrator, merging and upkeep all act on GitHub, so
  # they come up only where the run publishes: a worktree and a publisher.
  describe "what a published run brings up" do
    subject(:built) { %i[verification_for arbitration_for merging_for upkeep_for].map { flow.send(it, publisher, worktree) } }

    let(:flow) { workflow(dry_run: false) }
    let(:publisher) { instance_double(OpenLanes::Vcs::Publisher) }
    let(:worktree) { instance_double(OpenLanes::Vcs::Worktree) }

    before { allow(OpenLanes::Vcs).to receive(:github).and_return(instance_double(OpenLanes::Vcs::GitHub)) }

    it "builds all four" do
      expect(built).to match([an_instance_of(OpenLanes::Engine::Verification::Driver), an_instance_of(OpenLanes::Engine::Arbitration),
                              an_instance_of(OpenLanes::Engine::Merging), be_truthy])
    end

    context "without a worktree" do
      let(:worktree) { nil }

      it { is_expected.to eq([nil, nil, nil, nil]) }
    end
  end

  # #171: under `merge.by: auto` a person may still merge or close a pull
  # request before 🏁, and with no watch its plan kept an `Open` row for good.
  describe "the pull request watch" do
    subject(:watch) { workflow(dry_run:).send(:watch) }

    let(:dry_run) { false }

    before { allow(OpenLanes::Vcs).to receive(:github).and_return(instance_double(OpenLanes::Vcs::GitHub)) }

    %i[human auto].each do |merger|
      context "with merge.by: #{merger}" do
        before { allow(OpenLanes::Config).to receive(:current).and_return(OpenLanes::Config.new(merge_by: merger)) }

        it { is_expected.to be_an_instance_of(OpenLanes::Engine::PrWatch) }
      end
    end

    context "when the run is dry" do
      let(:dry_run) { true }

      it { is_expected.to be_nil }
    end

    it "hands the watch to a run that does not stay, so a merged pull request is read before dispatch" do
      expect(workflow(dry_run: false).send(:staying, nil)).to include(watch: an_instance_of(OpenLanes::Engine::PrWatch))
    end
  end

  # A run that ends names what it leaves unwatched, whoever merges.
  describe "the pull requests a run leaves unwatched" do
    let(:runner) { instance_double(OpenLanes::Engine::Runner, in_scope: OpenLanes::Plans.tree(plans_root).subjects) }

    before do
      plans { |t| t.plan("002.00", :in_review, "open-pr", files: { "spec.md" => spec_body, "plan.md" => "# Plan" }, prs: [t.open(7, "x")]) }
      allow(OpenLanes::Config).to receive(:current).and_return(OpenLanes::Config.new(merge_by: :auto))
      allow(OpenLanes::UI).to receive(:log)
      workflow.send(:unwatched, runner)
    end

    it "logs them under merge.by: auto too" do
      expect(OpenLanes::UI).to have_received(:log).with(/not watching 002\.00 #7/)
    end
  end

  # R4 on the terminal (plan 035): a person there is asked, and the answer
  # is written to .openlanes.yml before any agent starts.
  describe "asking the quality on a terminal" do
    subject(:asked) { workflow(dry_run: false).send(:ask_quality) }

    let(:prompt) { instance_double(TTY::Prompt, select: :high) }

    before do
      allow($stdin).to receive(:tty?).and_return(true)
      allow($stderr).to receive(:tty?).and_return(true)
      allow(TTY::Prompt).to receive(:new).and_return(prompt)
      allow(OpenLanes::Engine::QualityQuestion).to receive(:settle!)
      asked
    end

    it "settles the answer as openlanes run" do
      expect(OpenLanes::Engine::QualityQuestion).to have_received(:settle!).with(hash_including(quality: :high, by: "openlanes run"))
    end
  end

  # R3: once per run, before any pull request is labelled.
  describe "the review label sync" do
    let(:sync) { instance_double(OpenLanes::Vcs::LabelSync) }
    let(:create) do
      OpenLanes::Vcs::LabelSync::Change.new(label: OpenLanes::Plans::ReviewLabel::APPROVED, action: :create, was: nil)
    end
    let(:keep) do
      OpenLanes::Vcs::LabelSync::Change.new(label: OpenLanes::Plans::ReviewLabel::INITIAL, action: :keep, was: "c2e0c6")
    end

    let(:migration) { instance_double(OpenLanes::Vcs::LabelMigration) }
    let(:nothing_owed) { OpenLanes::Vcs::LabelMigration::Outcome.new(pending: false, moves: {}) }

    before do
      allow(OpenLanes::Vcs).to receive_messages(label_sync: sync, label_migration: migration)
      allow(sync).to receive(:call).and_return([keep, create])
      allow(migration).to receive(:call).and_return(nothing_owed)
    end

    # Calls the private step the way #prepare does, capturing STDERR.
    def sync_with(migrated: nil, **)
      err = CapturedStream.new
      original, $stderr = $stderr, err
      workflow(isolation: "worktree", **).send(:sync_labels, migrated)
      strip_ansi(err.string)
    ensure
      $stderr = original
    end

    # Calls the startup step the way #call does: its result, and STDERR.
    def migrate_with(**)
      err = CapturedStream.new
      original, $stderr = $stderr, err
      [workflow(isolation: "worktree", **).send(:labels_migrated), strip_ansi(err.string)]
    ensure
      $stderr = original
    end

    it "runs only when the run opens pull requests" do
      aggregate_failures do
        expect(workflow(isolation: "worktree").send(:publishing?)).to be(true)
        expect(workflow(isolation: "worktree", git_push: false).send(:publishing?)).to be(false)
        expect(workflow.send(:publishing?)).to be(false)
      end
    end

    it "is not asked for on a shared-tree run" do
      call
      expect(OpenLanes::Vcs).not_to have_received(:label_sync)
    end

    it "previews the labels it would write under a dry run" do
      err = sync_with(dry_run: true)

      aggregate_failures do
        expect(sync).to have_received(:call).with(dry_run: true)
        expect(err).to include("Dry run: would sync review labels", "create review-approved (#109a10)")
        expect(err).not_to include("keep ready-for-review")
      end
    end

    it "reports the labels it wrote" do
      expect(sync_with(dry_run: false)).to include("Synced review labels")
    end

    it "says nothing when every label was already right" do
      allow(sync).to receive(:call).and_return([keep])

      expect(sync_with(dry_run: false)).to be_empty
    end

    # Copilot on #69: `gh` with no -R resolves the repository from the
    # directory it runs in, so the sync must run in --root's checkout.
    it "syncs the repository --root names, not the current directory's" do
      elsewhere = Dir.mktmpdir("openlanes-root")
      sync_with(dry_run: true, root: elsewhere)

      expect(OpenLanes::Vcs).to have_received(:label_sync).with(root: elsewhere)
    ensure
      FileUtils.rm_rf(elsewhere)
    end

    it "says which pull requests the migration moved, beside the labels it synced" do
      moved = OpenLanes::Vcs::LabelMigration::Outcome.new(pending: true, moves: { OpenLanes::Vcs::LabelMigration::STEPS.first => [7, 9] })

      expect(sync_with(dry_run: false, migrated: moved)).to include("relabel ready-to-merge → review-approved on #7, #9")
    end

    # R3 and Copilot on #78: verifier trusts `ready-to-merge`, so a publishing
    # run must not start while an M3 one could still be on an open PR.
    describe "the migration of M3's labels" do
      it "runs before the run starts, against --root's repository" do
        result, = migrate_with(dry_run: false)

        aggregate_failures do
          expect(result.value!).to eq(nothing_owed)
          expect(migration).to have_received(:call).with(dry_run: false)
          expect(OpenLanes::Vcs).to have_received(:label_migration).with(root: plans_root.sub(%r{/\.plans\z}, ""))
        end
      end

      it "refuses to start a publishing run it could not finish, so the next start migrates again" do
        allow(migration).to receive(:call).and_raise(OpenLanes::Error, "could not label #7: HTTP 502")
        result, = migrate_with(dry_run: false)

        aggregate_failures do
          expect(result.failure.status).to eq(69)
          expect(result.failure.message).to include("Review labels not migrated: could not label #7: HTTP 502", "--no-git-push")
        end
      end

      it "only warns under a dry run, which labels nothing" do
        allow(migration).to receive(:call).and_raise(OpenLanes::Error, "could not list labels: HTTP 401")
        result, err = migrate_with(dry_run: true)

        aggregate_failures do
          expect(result.value!).to be_nil
          expect(err).to include("Review labels not migrated: could not list labels: HTTP 401")
        end
      end

      it "is not asked for when the run opens no pull requests" do
        result, = migrate_with(dry_run: false, git_push: false)

        aggregate_failures do
          expect(result.value!).to be_nil
          expect(OpenLanes::Vcs).not_to have_received(:label_migration)
        end
      end
    end

    it "warns and goes on when gh cannot be reached" do
      allow(sync).to receive(:call).and_raise(OpenLanes::Error, "could not list labels: HTTP 401")

      expect(sync_with(dry_run: false)).to include("Review labels not synced: could not list labels: HTTP 401")
    end
  end
end
