# frozen_string_literal: true

# Issue 297: signing Blocked without a `## B<n>` in blocked.md used to fail
# the move, record the round as Blocked, and leave the plan ineligible and
# invisible (`runner.blocked == []`, `idle: nothing to do`) across a restart.
RSpec.describe "a Blocked signature without a B<n> question", :tree do
  let(:tree) { OpenLanes::Plans::Tree.new(dir: plans_root) }
  let(:agents) { OpenLanes::Agents::Registry.new.only("researcher") }
  let(:calls) { [] }
  let(:stamp) { "2026-10-13 09:00:00 AM PDT" }
  let(:blocked_md) { nil }
  let(:ticks) { [] }
  let(:extensions) { OpenLanes::Engine::Extensions.new(stay: true, auto: false) }
  let(:executor) do
    lambda { |agent, subject, round: 1, **|
      calls << agent.name
      file = File.join(subject.feature.path, agent.ledger.first)
      OpenLanes::Plans::Ledger.append(file, "> [#{stamp}] [ agent: #{agent.name}   status: Started, round #{round} ]")
      File.write(File.join(subject.feature.path, "blocked.md"), blocked_md) if blocked_md
      OpenLanes::Plans::Ledger.append(file, "> [#{stamp}] [ agent: #{agent.name}   status: Blocked, round #{round} ]")
      OpenLanes::Execution::Executor::Result.new(ok: true, note: "completed", up: 1, down: 1, subagents: 0, delegated: 0, seconds: 0.1)
    }
  end

  def engine
    OpenLanes::Engine::Dispatcher.new(runner: new_runner, stay: true, extensions:, sleeper: method(:count_tick))
  end

  def new_runner
    OpenLanes::Engine::Runner.new(tree:, executor:, agents:, isolation: :shared, jobs: 1, sleeper: ->(_) {}, extensions:)
  end

  def count_tick(_seconds)
    ticks << true
    OpenLanes::Execution::Control.quit! if ticks.size >= 8
  end

  def run_until_idle
    dispatcher = engine
    dispatcher.run
    dispatcher
  ensure
    OpenLanes::Execution::Control.reset!
  end

  def status_of(ordinal) = tree.reload.find(OpenLanes::Plans::Ordinal.parse(ordinal)).status.key

  def blocked_ordinals(dispatcher)
    dispatcher.runner.blocked.map { it.feature.ordinal.to_s }
  end

  def blocked_question
    text = File.read(File.join(tree.reload.find("001.00").feature.path, "blocked.md"))
    OpenLanes::Plans::BlockedFile.bodies(text)[1]
  end

  before do
    allow(OpenLanes::UI).to receive(:log)
    plans { |t| t.plan "001.00", :new, "minesweeper", files: { "spec.md" => spec_body } }
  end

  after { OpenLanes::Execution::Control.reset! }

  shared_examples "parks the plan and stays waiting" do
    it "writes a B1, parks the folder, and waits for an answer" do
      dispatcher = run_until_idle
      idle = dispatcher.send(:idle_reason, tree.reload.subjects)

      aggregate_failures do
        expect(calls).to eq(%w[researcher])
        expect(status_of("001.00")).to eq(:blocked)
        expect(blocked_question.to_s.strip).not_to be_empty
        expect(blocked_ordinals(dispatcher)).to eq(["001.00"])
        expect(idle).to include("waiting for answers on 001.00")
      end
    end

    it "does not start the agent again after a restart" do
      run_until_idle
      ticks.clear
      dispatcher = run_until_idle
      idle = dispatcher.send(:idle_reason, tree.reload.subjects)

      aggregate_failures do
        expect(calls).to eq(%w[researcher])
        expect(status_of("001.00")).to eq(:blocked)
        expect(blocked_ordinals(dispatcher)).to eq(["001.00"])
        expect(idle).to include("waiting for answers on 001.00")
      end
    end
  end

  context "when blocked.md is missing" do
    it_behaves_like "parks the plan and stays waiting"
  end

  context "when blocked.md uses a heading the harness cannot count" do
    let(:blocked_md) { "## Question 1\n\nWhich vendor?\n" }

    it_behaves_like "parks the plan and stays waiting"

    it "keeps the agent's own words under B1" do
      run_until_idle
      expect(blocked_question).to include("Which vendor?")
    end
  end
end
