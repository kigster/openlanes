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
  let(:reviews) { nil }
  let(:cap) { 2 }
  let(:ruling) { "no_go" }
  let(:briefs) { [] }
  # `merge.max_rejections` at +cap+, and an arbitrator whose no_go asks a person.
  let(:capped) do
    File.write(File.join(agents_dir, "arbitrator.md"), File.read(File.join(OpenLanes::Agents::Registry.new.dir, "arbitrator.md")))
    OpenLanes::Engine::Arbitration.new(tree_dir: plans_root,
      agents:,
      github:         OpenLanes::Vcs::GitHub.new,
      max_rejections: -> { cap },
      quality:        -> {},
      ask:            lambda { |agent, _subject, brief|
        asked << agent.name
        briefs << brief
        "```ruling\nkind: cap\npr: 7\noutcome: #{ruling}\nreason: The same finding came back.\n```\n"
      })
  end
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
  # `:unsigned` is a round that ends well and signs nothing.
  def sign(name, subject, round, note)
    return if note == :unsigned

    at = (signed_at << (signed_at.last + 60)).last.strftime("%Y-%m-%d %I:%M:%S %p PDT")
    OpenLanes::Plans::Ledger.append(File.join(subject.feature.path, "pull-requests.md"),
      "> [#{at}] [ agent: #{name}   status: Completed, round #{round}#{" (#{note})" if note} ]")
  end

  def result(**) = OpenLanes::Execution::Executor::Result.new(up: 0, down: 1, subagents: 0, delegated: 0, seconds: 0.0, **)

  # @return [OpenLanes::Engine::Dispatcher] the run's own, to tick further
  def run(agents: self.agents)
    dispatcher = nil
    options = { isolation: :shared, jobs: 2, rounds: 1, sleeper: ->(_) {}, extensions: limits, arbitration:, reviews: }
    OpenLanes::Engine::Runner.new(tree:, executor:, agents:, **options).call { dispatcher = it }
    dispatcher
  end

  # A run that ends does so on the tick a rejection lands, before the
  # arbitrator is asked. The same dispatcher ticked on, as a staying engine
  # ticks, is still that one process.
  def run_on(ticks = 3)
    dispatcher = run
    ticks.times do
      dispatcher.tick
      arbitration.join
    end
  end

  # @return [Array<Array>] `[status, verdict]` of each of the agent's rounds, in order
  def rounds_of(name)
    OpenLanes::Plans::PlanState.for(plan.feature.path).stages.select { it["agent"] == name }.map { it.values_at("status", "verdict") }
  end

  def count = OpenLanes::Arbitration.counter(agents:).call(plan)

  def finished = OpenLanes::Plans::PlanState.for(plan.feature.path).finished&.kind

  def plan = tree.reload.find(OpenLanes::Plans::Ordinal.parse("001.00"))

  before do
    # Touched here, on the example's thread: a `let` first read from an
    # agent's thread waits on the lock the run holds.
    [calls, notes, signed_at, asked, briefs]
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
    # arbitrator's, and its no_go asks a person. The cap is 3, so the
    # builder's second visit comes before it: without that visit's fresh
    # rounds the plan never reaches the third rejection at all.
    context "when the third rejection reaches merge.max_rejections" do
      let(:notes) { { "staff-reviewer" => ["rejected 1/2", "rejected 2/2", "rejected 2/2", "great"], "fixer" => Array.new(3) } }
      let(:cap) { 3 }
      let(:arbitration) { capped }

      before { run_on }

      it "starts the builder twice, then keeps it off the plan and asks the arbitrator" do
        expect([calls, asked]).to eq([%w[staff-reviewer fixer staff-reviewer fixer staff-reviewer], %w[arbitrator]])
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

  # Rounds are numbered from 1 on each visit, so a later visit's round shares
  # its number with an earlier one's. A round that ended well without signing
  # was then settled with the earlier visit's closing line: one `rejected 1/2`
  # was counted for every round after it, the plan went back to the builder
  # each time, and the cap never saw a second rejection.
  describe "a round that signs nothing on a later visit" do
    let(:roster) { super().except("security-reviewer") }
    let(:notes) { { "staff-reviewer" => ["rejected 1/2", *Array.new(6, :unsigned)], "fixer" => Array.new(8) } }

    context "when it happens in one process" do
      before { run }

      it "stops at the reviewer, whose round failed" do
        expect(calls).to eq(%w[staff-reviewer fixer staff-reviewer])
      end

      it "does not read the first visit's verdict as the second's" do
        expect(rounds_of("staff-reviewer")).to eq([["Completed", "rejected 1/2"], ["Interrupted", nil]])
      end
    end

    # A restarted engine numbers the visit from 1 as well, with nothing in
    # memory to tell it the line is an old one.
    context "when the engine was restarted between the visits" do
      before do
        run(agents: agents.only("staff-reviewer"))
        run
      end

      it "stops at the reviewer, whose round failed" do
        expect(calls).to eq(%w[staff-reviewer fixer staff-reviewer])
      end

      it "does not read the first visit's verdict as the second's" do
        expect(rounds_of("staff-reviewer")).to eq([["Completed", "rejected 1/2"], ["Interrupted", nil]])
      end
    end
  end

  # The reviewers pass the pull request, CI is red, and the harness turns the
  # round into a rejection itself. No judge signed `rejected`, so nothing
  # counted it: builder and reviewer took turns for as long as CI stayed red.
  describe "a passing review refused while CI is red" do
    let(:roster) { super().except("security-reviewer") }
    let(:notes) { { "staff-reviewer" => Array.new(8, "great"), "fixer" => Array.new(8) } }
    let(:arbitration) { capped }
    let(:reviews) { OpenLanes::Engine::Reviews.new(agents:, review: OpenLanes::Vcs::Review.new(github: OpenLanes::Vcs::GitHub.new)) }

    before do
      edit_gh { |gh| gh["prs"]["7"]["checks"] = [{ "name" => "ci", "bucket" => "fail", "state" => "FAIL" }] }
    end

    it "counts each send-back toward merge.max_rejections" do
      run

      expect([calls, count, plan.status.key]).to eq([%w[staff-reviewer fixer staff-reviewer], 2, :rejected])
    end

    it "hands the plan to the arbitrator at the cap, whose no_go asks a person" do
      run_on

      expect([calls, asked, plan.status.key]).to eq([%w[staff-reviewer fixer staff-reviewer], %w[arbitrator], :blocked])
    end

    # The reviewers found nothing, so the arbitrator's own rule points to
    # `go`, which red CI refuses. Recorded all the same, the ruling restarted
    # the count and the builders with it: 27 agent starts and 6 rulings in
    # 60 ticks, and still going.
    context "when the arbitrator rules go, which red CI refuses" do
      let(:ruling) { "go" }
      let(:blocked) { File.read(File.join(plan.feature.path, "blocked.md")) }

      before { run_on(12) }

      it "blocks the plan for a person after the one ruling" do
        expect([calls, asked, plan.status.key]).to eq([%w[staff-reviewer fixer staff-reviewer], %w[arbitrator], :blocked])
      end

      it "asks the person one question: what was ruled, what refused it, what was counted" do
        expect(blocked.scan(/^## B\d/).size).to eq(1)
        expect(blocked).to include("ruled go", "CI is red", "sent back: #7 CI is red; signed by harness", "a) ")
      end

      it "tells the arbitrator what each counted send-back was, and who signed it" do
        expect(briefs.first).to include("rejected 2 of 2", "openlanes: sent back: #7 CI is red; signed by harness")
      end
    end

    # A review that finished before CI did is held, not refused: the plan
    # stays 👀 until CI answers (#313). Counting it, or bouncing it to the
    # fixer, started the reviewer again with nothing to fix; `calls.first(3)`
    # hid the tail of that loop.
    context "when CI is still pending" do
      let(:cap) { 1 }
      let(:notes) { { "staff-reviewer" => Array.new(8, "great"), "fixer" => Array.new(8) } }

      before do
        edit_gh { |gh| gh["prs"]["7"]["checks"] = [{ "name" => "ci", "bucket" => "pending", "state" => "PENDING" }] }
        run_on(12)
      end

      it "holds the review, counts nothing, and starts nobody again" do
        expect([calls, count, asked, plan.status.key]).to eq([%w[staff-reviewer], 0, [], :in_review])
      end
    end

    # Derived from `state.json`, so a new engine counts what the last one sent back.
    it "holds the builder at the cap after a restart, and asks the arbitrator" do
      run
      run

      expect([calls, asked]).to eq([%w[staff-reviewer fixer staff-reviewer], %w[arbitrator]])
    end
  end

  # A reviewer whose ledger is one line, rewritten on every visit. The count
  # read the ledger, saw one rejection however many review rounds had run,
  # and never reached the cap: 25 starts, the arbitrator never asked.
  describe "a reviewer that rewrites its one ledger line on every visit" do
    let(:roster) { super().except("security-reviewer") }
    let(:notes) { { "staff-reviewer" => Array.new(12, "rejected 1/2"), "fixer" => Array.new(12) } }
    let(:arbitration) { capped }

    def sign(name, subject, round, note)
      path = File.join(subject.feature.path, "pull-requests.md")
      return super unless name == "staff-reviewer" && File.read(path).include?("agent: staff-reviewer")

      at = (signed_at << (signed_at.last + 60)).last.strftime("%Y-%m-%d %I:%M:%S %p PDT")
      File.write(path, File.read(path).sub(/^> \[[^\]]+\] \[ agent: staff-reviewer .*$/, "> [#{at}] [ agent: staff-reviewer   status: Completed, round #{round} (#{note}) ]"))
    end

    before { run_on }

    it "counts each review round that rejected, and stops at the cap" do
      expect([calls, asked, plan.status.key]).to eq([%w[staff-reviewer fixer staff-reviewer], %w[arbitrator], :blocked])
    end
  end

  # Tidying a ledger is not signing it. Any change to the agent's lines was
  # taken for a signature, so a reviewer that deleted an old line and signed
  # nothing had the `rejected 2/2` it left behind read as this round's.
  describe "a reviewer that deletes an old line and signs nothing" do
    let(:roster) { super().except("security-reviewer") }
    let(:notes) { { "staff-reviewer" => ["rejected 1/2", "rejected 2/2", *Array.new(6, :tidy)], "fixer" => Array.new(8) } }

    def sign(name, subject, round, note)
      return super unless note == :tidy

      path = File.join(subject.feature.path, "pull-requests.md")
      File.write(path, File.read(path).sub(/^> \[[^\]]+\] \[ agent: staff-reviewer .*\n/, ""))
    end

    before { run }

    it "fails the round, and sends nothing back on the old verdict" do
      expect([calls.count("fixer"), rounds_of("staff-reviewer").map(&:last).compact]).to eq([2, ["rejected 1/2", "rejected 2/2"]])
    end
  end
end
