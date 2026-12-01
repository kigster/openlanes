# frozen_string_literal: true

require "time"

# Issue 298: a plan that comes back to a state inside one engine process. The
# desk remembered each agent's rounds by state alone, so an agent that had
# signed Completed there was never asked again: a stage-2 reviewer after the
# builder's fix, a builder sent back a second time. Nobody was assigned, no
# request for a round was raised, and the plan sat until the engine was
# restarted, because only the re-seed from `state.json` knew about visits.
#
# One `Runner#call` here is one process: nothing is restarted in between.
RSpec.describe OpenLanes::Engine::Dispatcher, :fake_gh, :tree do
  let(:tree) { OpenLanes::Plans::Tree.new(dir: plans_root) }
  let(:agents_dir) { Dir.mktmpdir }
  let(:agents) { OpenLanes::Agents::Registry.new(dir: agents_dir) }
  let(:calls) { [] }
  let(:asked) { [] }
  let(:signed_at) { [Time.iso8601("2026-09-04T11:00:00-07:00")] }
  let(:arbitration) { nil }
  let(:limits) { OpenLanes::Engine::Extensions.new(stay: false, auto: false) }
  let(:reviewer) do
    "handles: [ready_for_review, in_review]\nadvances_to: approved\nstarts_as: in_review\nphase: review\nledger: [pull-requests.md]"
  end
  let(:roster) do
    { "fixer"             => "handles: [rejected]\nadvances_to: ready_for_review\nphase: build\nledger: [pull-requests.md]\nrounds: 1",
      "staff-reviewer"    => reviewer,
      "security-reviewer" => "#{reviewer}\nreview_stage: 2" }
  end

  # Each agent's closing notes, in the order its rounds run.
  def executor
    lambda { |agent, subject, round: 1, **|
      calls << agent.name
      sign(agent.name, subject, round, notes.fetch(agent.name).shift)
      result(ok: true, note: "completed")
    }
  end

  # A minute after the last: two rejections signed in one minute read as one.
  def sign(name, subject, round, note)
    at = (signed_at << (signed_at.last + 60)).last.strftime("%Y-%m-%d %I:%M:%S %p PDT")
    OpenLanes::Plans::Ledger.append(File.join(subject.feature.path, "pull-requests.md"),
      "> [#{at}] [ agent: #{name}   status: Completed, round #{round}#{" (#{note})" if note} ]")
  end

  def result(**) = OpenLanes::Execution::Executor::Result.new(up: 0, down: 1, subagents: 0, delegated: 0, seconds: 0.0, **)

  # @return [OpenLanes::Engine::Dispatcher] the run's own, to tick further
  def run
    dispatcher = nil
    options = { isolation: :shared, jobs: 2, rounds: 1, sleeper: ->(_) {}, extensions: limits, arbitration: }
    OpenLanes::Engine::Runner.new(tree:, executor:, agents:, **options).call { dispatcher = it }
    dispatcher
  end

  def finished = OpenLanes::Plans::PlanState.for(plan.feature.path).finished&.kind

  def plan = tree.reload.find(OpenLanes::Plans::Ordinal.parse("001.00"))

  before do
    # Touched here, on the example's thread: a `let` first read from an
    # agent's thread waits on the lock the run holds.
    [calls, notes, signed_at, asked]
    roster.each { |name, front| File.write(File.join(agents_dir, "#{name}.md"), "---\nname: #{name}\n#{front}\n---\nbody") }
    plans do |t|
      t.plan "001.00", :ready_for_review, "demo", files: { "spec.md" => spec_body, "plan.md" => "# P\n\n## U\n" }, prs: [t.open(7, "[001.00](A) Demo")]
    end
    edit_gh do |gh|
      gh["labels"] = OpenLanes::Plans::ReviewLabel.known
      gh["prs"] = { "7" => gh_pr(title: "Demo", url: "https://github.com/example/repo/pull/7") }
    end
  end

  after { FileUtils.rm_rf(agents_dir) }

  describe "a second review round" do
    let(:notes) { { "staff-reviewer" => %w[great great], "security-reviewer" => ["rejected 1/2", "passed"], "fixer" => [nil] } }

    before { run }

    it "starts the stage-2 reviewer again after the builder's fix" do
      expect(calls).to eq(%w[staff-reviewer security-reviewer fixer staff-reviewer security-reviewer])
    end

    it "approves the pull request on the second round's verdicts" do
      expect(finished).to eq("approved")
    end

    it "numbers the second visit's rounds from 1, as a restart would" do
      rounds = OpenLanes::Plans::PlanState.for(plan.feature.path).stages.select { it["agent"] == "security-reviewer" }.map { it["round"] }

      expect(rounds).to eq([1, 1])
    end
  end

  describe "a builder sent back a second time" do
    let(:roster) { super().except("security-reviewer") }
    let(:notes) { { "staff-reviewer" => ["rejected 1/2", "rejected 2/2", "great"], "fixer" => [nil, nil] } }

    context "when no cap holds the plan" do
      before { run }

      it "starts the builder again" do
        expect(calls).to eq(%w[staff-reviewer fixer staff-reviewer fixer staff-reviewer])
      end

      it "ends with the pull request approved" do
        expect(finished).to eq("approved")
      end
    end

    # The fresh rounds of a new visit must not walk past the cap that is
    # there to stop a loop: at `merge.max_rejections` the plan is the
    # arbitrator's, and its no_go asks a person.
    context "when the second rejection reaches merge.max_rejections" do
      let(:arbitration) do
        OpenLanes::Engine::Arbitration.new(tree_dir: plans_root,
          agents:,
          github:         OpenLanes::Vcs::GitHub.new,
          max_rejections: -> { 2 },
          quality:        -> {},
          ask:            lambda { |agent, _subject, _brief|
            asked << agent.name
            "```ruling\nkind: cap\npr: 7\noutcome: no_go\nreason: The same finding came back.\n```\n"
          })
      end

      # A run that ends does so on the tick the rejection lands, before the
      # arbitrator is asked. The same dispatcher ticked on, as a staying
      # engine ticks, is still that one process.
      before do
        File.write(File.join(agents_dir, "arbitrator.md"), File.read(File.join(OpenLanes::Agents::Registry.new.dir, "arbitrator.md")))
        dispatcher = run
        3.times do
          dispatcher.tick
          arbitration.join
        end
      end

      it "keeps the builder off the plan and asks the arbitrator" do
        expect([calls, asked]).to eq([%w[staff-reviewer fixer staff-reviewer], %w[arbitrator]])
      end

      it "blocks the plan for a person" do
        expect(plan.status.key).to eq(:blocked)
      end
    end
  end

  # The quota of one visit is untouched: an agent that used its rounds
  # without finishing still raises a request, on each visit its own.
  describe "an agent out of rounds on its second visit" do
    let(:roster) { super().except("security-reviewer") }
    let(:notes) { { "staff-reviewer" => ["rejected 1/2", "rejected 2/2"], "fixer" => [nil] } }
    let(:requests) { OpenLanes::Plans::PlanState.for(plan.feature.path).extensions.map { it.values_at("agent", "round", "closed") } }

    def executor
      signing = super
      lambda { |agent, subject, round: 1, **rest|
        next signing.call(agent, subject, round:, **rest) unless agent.name == "fixer" && calls.count("fixer") == 1

        calls << agent.name
        result(ok: false, note: "exited 1")
      }
    end

    before { run }

    it "starts it once on that visit, then asks a person for a round" do
      expect([calls.count("fixer"), plan.status.key, requests]).to eq([2, :rejected, [["fixer", 1, nil]]])
    end
  end
end
