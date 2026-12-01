# frozen_string_literal: true

require "rack/test"

# Issue 300 end to end. A ⭕ nobody depends on ages out, and `resync dirs`
# files the 💤 under `deferred/`, where every reader of the top level lost
# it: the page, the answer command, `openlanes unblock` and the drain. A
# real `.plans` tree, the real control-room app taking the answer over HTTP,
# and the engine's own ticks. Nothing is stubbed but the agent process: the
# executor retires blocked.md for the broker, and notes every other agent it
# is asked to run.
RSpec.describe "a blocked plan aged out into deferred/, end to end", :tree do
  include Rack::Test::Methods

  let(:project) { File.dirname(plans_root) }
  let(:tree) { OpenLanes::Plans::Tree.new(dir: plans_root) }

  let(:store) { OpenLanes::Live.memory_store }
  let(:node) do
    OpenLanes::Live::Node.new(id: "aaaa", user: "pat", host: "box", ip: nil, checkout: "~/widgets", checkout_id: "bbbb")
  end
  let(:keys) { OpenLanes::Live::Keys.new(repo: "github.com/acme/widgets", node: node.name) }
  let(:context) do
    OpenLanes::Web.context(stores: OpenLanes::Web::Stores.shared(store),
      keys:,
      plans_dir: plans_root,
      url: "redis://localhost:6379/12",
      dist: project,
      node:,
      lifetime: 0.2,
      copilot: OpenLanes::Web::Demo::COPILOT,
      background: ->(&work) { work })
  end
  let(:app) { OpenLanes::Web.app(context) }
  let(:run_state) { OpenLanes::Live::RunState.new }
  let(:commands) { OpenLanes::Live::Commands.new(store:, keys:, node:, run_state:) }

  # Who was asked to work the plan, in order. The broker folds every answer
  # by retiring blocked.md, as unblocker would; nobody else does anything.
  let(:calls) { [] }
  let(:executor) do
    lambda { |agent, subject, **|
      calls << agent.name
      FileUtils.rm_f(File.join(subject.feature.path, "blocked.md")) if agent.name == "unblocker"
      OpenLanes::Execution::Executor::Result.new(ok: true, note: "done", up: 0, down: 0, subagents: 0, delegated: 0, seconds: 0.0)
    }
  end
  let(:runner) { OpenLanes::Engine::Runner.new(tree:, executor:, isolation: :shared, sleeper: ->(_) {}) }
  let(:dispatcher) { OpenLanes::Engine::Dispatcher.new(runner:, sleeper: ->(_) {}, stay: true, rescan: 1) }

  let(:question) { "## B1 Which feed?\n\nVendor or ours?\n" }
  let(:deferred_dir) { File.join(plans_root, "deferred") }

  def found = tree.reload.locate("001.00")

  def snapshot
    OpenLanes::Live::Snapshot.new(board: dispatcher.board,
      tree:,
      agents: runner.agents,
      node:,
      repo: keys.repo,
      project: "widgets",
      seq: 1,
      run_state:).to_h
  end

  def asked = snapshot[:plans].flat_map { |plan| plan[:questions].map { [plan[:ordinal], it[:number]] } }

  def post_answer(text)
    header "Host", "127.0.0.1:11000"
    header "X-CSRF-Token", context.csrf
    post "/api/commands",
      JSON.generate(id: "01JANSWER", kind: "answer", plan: "001.00", agent: nil, payload: { question: "B1", text: }),
      "CONTENT_TYPE" => "application/json"
    expect(last_response.status).to eq(202)
    commands.call(dispatcher)
  end

  def unblocker
    OpenLanes::Lifecycle.unblocker(tree: tree.reload, agent: OpenLanes::Agents.registry.find("unblocker"), executor:)
  end

  # The tick that reads the answer starts the broker; the one after its
  # thread ends settles the drain and reconciles the folder's name.
  def drain
    drains = dispatcher.instance_variable_get(:@unblocking)
    3.times { dispatcher.tick if drains.empty? }
    drains.each { it.thread.join(5) }
    dispatcher.tick
  end

  before do
    allow(OpenLanes::UI).to receive(:log)
    system("git", "init", "-q", project, exception: true)
    path = nil
    plans do |t|
      path = t.plan "001.00",
        :blocked,
        "aged",
        files: { "spec.md" => spec_body, "plan.md" => "# Plan\n\n## U1\n", "blocked.md" => question }
    end
    OpenLanes::Plans::PlanState.for(path).sign!(agent: "planner", round: 1, status: "Blocked", at: Time.now - (15 * 86_400))
  end

  after { OpenLanes::Execution::Control.reset! }

  # The sweep defers it on the first reconcile, and a later one files the 💤
  # under deferred/.
  def file_under_deferred
    6.times { dispatcher.tick if tree.reload.find("001.00") }
  end

  it "is deferred by the sweep, then filed under deferred/ by the next reconcile" do
    dispatcher.tick
    deferred_first = tree.reload.find("001.00").status.key
    file_under_deferred

    aggregate_failures do
      expect(deferred_first).to eq(:deferred)
      expect(tree.reload.find("001.00")).to be_nil
      expect(File.dirname(found.feature.path)).to eq(deferred_dir)
    end
  end

  context "when it is filed under deferred/" do
    before { file_under_deferred }

    it "still counts as waiting on a person, and the idle line says so" do
      aggregate_failures do
        expect(runner.blocked.map { it.feature.ordinal.to_s }).to eq(%w[001.00])
        expect(OpenLanes::UI).to have_received(:log).with("idle: waiting for answers on 001.00")
        expect(OpenLanes::UI).not_to have_received(:log).with(OpenLanes::Engine::Dispatcher::Assign::IdleReason::ALL_FINISHED)
      end
    end

    it "keeps its questions on the page" do
      expect(asked).to eq([["001.00", 1]])
    end

    it "is found by `openlanes unblock`" do
      expect(unblocker.resolve(["001"]).map(&:problem)).to eq([nil])
    end

    it "takes the page's answer in the folder where it lies" do
      post_answer("The vendor's feed.")

      aggregate_failures do
        expect(File.dirname(found.feature.path)).to eq(deferred_dir)
        expect(found.read("blocked.md")).to include("## A1\n\nThe vendor's feed.\n\nAnswered by pat on")
      end
    end

    context "when the answer is drained" do
      before do
        post_answer("The vendor's feed.")
        drain
      end

      # The state it was blocked from is the one its contents justify: the
      # block and the deferral were the only things in the way.
      it "comes back to the top level, building again, with no trace of the deferral" do
        back = tree.reload.find("001.00")

        aggregate_failures do
          expect(back&.status&.key).to eq(:building)
          expect(back.feature.archived_on).to be_nil
          expect(%w[blocked.md delayed.md].map { back.file?(it) }).to eq([false, false])
          expect(Dir.children(deferred_dir).grep(/\A001/)).to be_empty
          expect(runner.blocked).to be_empty
        end
      end

      it "is handed to an agent again" do
        dispatcher.tick

        aggregate_failures do
          expect(calls.first).to eq("unblocker")
          expect(calls.drop(1)).to include("backend-coder")
        end
      end
    end
  end
end
