# frozen_string_literal: true

require "json"
require_relative "live_context"

RSpec.describe OpenLanes::Live::Snapshot, :tree do
  subject(:snapshot) do
    described_class.new(board:,
      tree:,
      agents:,
      node:,
      repo: keys.repo,
      project: "openlanes",
      seq: 42,
      description: "A software factory",
      at:,
      started_at: at - 60,
      claims:,
      run_state:,
      meter:,
      log:).to_h
  end

  include_context "with a live run"

  let(:at) { Time.utc(2026, 10, 13, 9) }
  let(:meter) { OpenLanes::Live::Meter.new }
  let(:log) { [{ at: "2026-10-13T09:00:00Z", source: "engine", level: "info", text: "started", plan: "001.00" }] }
  let(:refactor_plan) { "---\nexecution: global-lock-required\n---\n# Plan\n" }
  let(:fixture) { JSON.parse(File.read(File.expand_path("../../../web/src/api/fixtures/snapshot.json", __dir__))) }
  let(:rows) { [] }
  let(:board) do
    OpenLanes::Engine::Board.new(started_at: 0,
      status: :running,
      plans: rows.map(&:ordinal).uniq,
      up: 2_000_000,
      down: 200_000,
      rows:,
      root: File.dirname(plans_root),
      running: rows.count(&:running?),
      live_up: 0,
      live_down: 0)
  end

  def row(ordinal, agent, model: "sonnet", state: :running, up: 1_000_000, down: 100_000, **)
    OpenLanes::Engine::Board::Row.new(key: "#{ordinal}/#{agent}",
      at: at,
      ordinal:,
      file: "plan.md",
      agent:,
      role: agent.split("-").last,
      round: 1,
      rounds: 2,
      model:,
      remaining: 971,
      phase: :calm,
      up:,
      down:,
      message: "working",
      state:,
      elapsed: 229,
      history: ["working"],
**)
  end

  # Every key at every level, arrays folded into the union of their
  # elements' keys, so the comparison is about shape and not about values.
  def shape(value)
    case value
    when Hash then value.to_h { |k, v| [k.to_s, shape(v)] }
    when Array then value.map { shape(it) }.reduce { |a, b| merge(a, b) }
    end
  end

  def merge(left, right)
    return left || right unless left.is_a?(Hash) && right.is_a?(Hash)

    left.merge(right) { |_, a, b| merge(a, b) }
  end

  describe "against the page's fixture" do
    before do
      blocked("001.00",
        "clean-boundaries",
        "# Blocked\n\n## B1 Redis key layout\n\nShould keys carry the path?\n\n" \
        "## B2 Rebase\nanswers: yes, no\n\nShould I rebase onto main?\n")
      state = OpenLanes::Plans::PlanState.for(path_of("001.00"))
      state.stage!(agent: "backend-coder", round: 1, status: "Blocked", from: "building", effort: "high")
      state.sign!(agent: "backend-coder", round: 1, status: "Blocked", note: "technical", at: at)
      state.record_last_known("frontend-coder",
        OpenLanes::Plans::LastKnownState.new(source: "harness",
          round: 1,
          status: "Interrupted",
          next_step: "draw the panel",
          note: "harness died"))
      plans do |t|
        t.plan "005.00",
          :in_review,
          "review-state-labels",
          files: { "spec.md" => spec_body, "plan.md" => "# Plan\n\n## U1\n" },
          prs:   [t.open(44, "Review state labels")]
        t.plan "013.00", :new, "plain-numbers", files: { "spec.md" => spec_body }
        t.plan "012.00", :product_blocked, "linear-sync", files: { "spec.md" => spec_body, "blocked.md" => "## B1 Which?\n" }
        t.plan "014.00", :approved, "shipped", files: { "spec.md" => spec_body }, prs: [t.merged(46, "Shipped")]
        t.plan "015.00", :new, "theirs", files: { "spec.md" => spec_body }
        t.plan "016.00", :bomb, "stack-ports", files: { "spec.md" => spec_body, "blocked.md" => "## B1 Which port range?\n" }
      end
      review = OpenLanes::Plans::PlanState.for(path_of("005.00"))
      review.stage!(agent: "staff-reviewer", round: 1, status: "Completed", adapter: "claude", verdict: "passed", review: 0)
      review.stage!(agent: "security-reviewer", round: 1, status: "Completed", adapter: "codex", verdict: "rejected 1/2, vulnerability", review: 0)
      store.set(keys.claim("015.00"), "ffffffffffffffffffffffff:000000000000")
      claims.claim("001.00")
      # Merged earlier in the run: on the board with no cars, as the page's 014.00 is.
      OpenLanes::Plans::PlanState.for(path_of("014.00")).finish!("merged", at: at - 600)
      claims.claim("014.00")
      meter.record(rows, now: at - 30)
    end

    let(:rows) do
      [row("001.00", "backend-coder", model: "opus", up: 374_000, down: 26_400),
       row("001.00", "frontend-coder"),
       row("005.00", "staff-reviewer")]
    end

    let(:blocked_plan) { snapshot[:plans].find { it[:ordinal] == "001.00" } }
    let(:by_ordinal) { snapshot[:plans].to_h { [it[:ordinal], it] } }

    it "reports a plan's lock, and null for a plan without one" do
      dir = Dir.glob(File.join(plans_root, "001.00*")).first
      OpenLanes::Plans::Lock.write(dir, now: Time.utc(2026, 10, 13, 9))

      expect(by_ordinal["001.00"][:locked]).to eq(pid: Process.pid, host: Socket.gethostname, started_at: "2026-10-13T09:00:00Z", foreign: false)
      expect(by_ordinal.except("001.00").values.map { it[:locked] }.uniq).to eq([nil])
    end

    describe "the global lock" do
      def lock = snapshot[:global_lock]
      def refactor(state = :planned) = plans { |t| t.plan "031.00", state, "rename-everything", files: { "spec.md" => spec_body, "plan.md" => refactor_plan } }

      it "is null while no refactor runs alone" do
        expect(lock).to be_nil
      end

      it "names the refactor, what its build waits on, and counts from the time it was taken" do
        refactor
        OpenLanes::Plans::PlanState.for(path_of("031.00")).take_global_lock!(at: at - 3600)

        expect(lock).to eq(plan: "031.00",
          slug: "rename-everything",
          title: "Rename Everything",
          taken_at: (at - 3600).utc.iso8601,
          expires_at: (at + 82_800).utc.iso8601,
          ttl: 86_400,
          expired: false,
          waits_on: ["005.00"])
      end

      it "says the lock lapsed, and stops naming what it waited on" do
        refactor(:building)
        OpenLanes::Plans::PlanState.for(path_of("031.00")).take_global_lock!(at: at - 86_400)

        expect(lock).to include(plan: "031.00", expired: true, waits_on: [], expires_at: at.utc.iso8601)
      end
    end

    # Plan 031, D13.
    describe "the reviewers' verdicts" do
      def reviews = by_ordinal["005.00"][:reviews]
      def voted(agent, verdict, review, adapter: "gemini") = OpenLanes::Plans::PlanState.for(path_of("005.00")).stage!(agent:, round: 2, status: "Completed", adapter:, verdict:, review:)

      it "carries each one with the coding agent it ran on, and none for a plan not yet reviewed" do
        expect(reviews).to eq([{ agent: "staff-reviewer", adapter: "claude", verdict: "passed", vulnerability: false },
                               { agent: "security-reviewer", adapter: "codex", verdict: "rejected", vulnerability: true }])
        expect(by_ordinal.except("005.00").values.map { it[:reviews] }.uniq).to eq([[]])
      end

      it "shows only the latest round, and says slop rather than rejected" do
        voted("design-reviewer", "slop", 3)
        expect(reviews).to eq([{ agent: "design-reviewer", adapter: "gemini", verdict: "slop", vulnerability: false }])
      end

      it "leaves out a note that carries no verdict" do
        voted("design-reviewer", "looked at it", 3)
        expect(reviews).to eq([])
      end
    end

    it "has the fixture's keys at every level" do
      # Unacked mail fills `mail`, whose entries the fixture's keys describe.
      OpenLanes::Plans.mailbox(path_of("001.00")).append(from: "backend-coder", to: "frontend-coder", body: "B1 landed")
      # A refactor holding the global lock fills `global_lock`.
      plans { |t| t.plan "031.00", :planned, "rename-everything", files: { "spec.md" => spec_body, "plan.md" => refactor_plan } }
      expect(shape(JSON.parse(JSON.generate(snapshot)))).to eq(shape(fixture))
    end

    it "counts unacked mail and carries each agent's resume record, and nothing for a plan without them" do
      OpenLanes::Plans.mailbox(path_of("001.00")).append(from: "backend-coder", to: "frontend-coder", body: "B1 landed")

      aggregate_failures do
        expect(blocked_plan[:unacked]).to eq(1)
        expect(blocked_plan[:status]).to include(key: "blocked", note: a_string_matching(/\S/))
        expect(blocked_plan[:mail]).to match([{ from: "backend-coder", to: "frontend-coder", count: 1, since: anything }])
        expect(blocked_plan[:last_known]).to match([{ agent: "frontend-coder", source: "harness", at: anything, round: 1,
          status: "Interrupted", next_step: "draw the panel", note: "harness died" }])
        expect(by_ordinal["005.00"].values_at(:unacked, :mail, :last_known)).to eq([0, [], []])
      end
    end

    it "derives the stations from the spine and the agents' handles" do
      expect(snapshot[:stations].map { [it[:key], it[:label]] }).to eq(fixture["stations"].map { [it["key"], it["label"]] })
    end

    it "lists the phases each lane walks, for the idea dialog (D10)" do
      expect(snapshot[:phases]["building"].map { it[:phase] }).to eq(%w[build review verification completion])
    end

    it "lists the agents at each station from their definitions" do
      expect(snapshot[:stations].to_h { [it[:key], it[:agents]] }).to include(
        "new"                => %w[researcher],
        "ready_for_planning" => %w[planner],
        "pr"                 => %w[deploy-assessor],
        "in_review"          => %w[design-reviewer security-reviewer staff-reviewer verifier]
      )
    end

    it "shows a plan stopped for a question at the station it stopped in, its agents stuck" do
      aggregate_failures do
        expect(blocked_plan[:station]).to eq("building")
        expect(blocked_plan[:cars].map { it[:state] }).to eq(%w[stuck stuck])
        expect(blocked_plan[:cars].first).to include(model: "claude-opus-5-5", effort: "high", phase: "calm", held: false)
        expect(blocked_plan[:claimed_by]).to eq(node.id)
      end
    end

    # Plan 056 on the page: three answers the broker could not fold, each put
    # back above the last, so the card opened on quotes and offered no buttons.
    it "sends a reopened question as it was asked, with only the newest follow-up beside it" do
      File.write(File.join(path_of("001.00"), "blocked.md"), <<~MD)
        # Blocked

        ## B1 Ship with the flaky outage spec?

        > **You answered:** a) Ship it.
        >
        > **unblocker asks:** Ship it now, or after the fix lands?

        > **Answer not accepted:** what is B1?
        >
        > unblocker left it unfolded and said nothing

        One outage spec fails now and then, and this plan did not cause it.

        a) Ship it and fix the race separately. (Recommended)
        b) Fix the race here.
      MD

      expect(blocked_plan[:questions].first).to include(
        heading:   "B1 Ship with the flaky outage spec?",
        body:      "One outage spec fails now and then, and this plan did not cause it.",
        follow_up: "> **You answered:** a) Ship it.\n>\n> **unblocker asks:** Ship it now, or after the fix lands?",
        options:   [a_hash_including(letter: "a", recommended: true), a_hash_including(letter: "b")]
      )
    end

    it "sends no follow-up with a question nobody has answered yet" do
      expect(blocked_plan[:questions].map { it[:follow_up] }).to eq([nil, nil])
    end

    it "offers Yes and No only for the question the agent marked, without the mark" do
      aggregate_failures do
        expect(blocked_plan[:questions].map { it[:options]&.map { |o| o[:answer] } }).to eq([nil, %w[yes no]])
        expect(blocked_plan[:questions].map { it[:heading] }).to eq(["B1 Redis key layout", "B2 Rebase"])
        expect(blocked_plan[:questions].map { it[:body] }).to eq(["Should keys carry the path?", "Should I rebase onto main?"])
        expect(blocked_plan[:questions].first).to include(id: "001.00/B1",
          agent: "backend-coder",
          owner: "technical",
          asked_at: "2026-10-13T09:00:00Z")
      end
    end

    it "prices what each plan spent at its models' rates" do
      aggregate_failures do
        expect(by_ordinal["005.00"].slice(:up, :down, :cost)).to eq(up: 1_000_000, down: 100_000, cost: 3.0)
        expect(by_ordinal["001.00"][:cost]).to eq(((374_000 * 4) + (26_400 * 20) + (1_000_000 * 2) + (100_000 * 10)) / 1e6)
        expect(snapshot[:run][:cost]).to eq((by_ordinal["005.00"][:cost] + by_ordinal["001.00"][:cost]).round(4))
        expect(by_ordinal["005.00"][:elapsed]).to eq(30)
      end
    end

    it "prices each car at its model's rates, and a plan at no less than its cars" do
      cars = by_ordinal.values.flat_map { it[:cars] }
      aggregate_failures do
        expect(cars).to all(include(:cost))
        expect(cars.map { it[:cost] }).to all(be_a(Float))
        expect(by_ordinal["005.00"][:cost]).to eq(by_ordinal["005.00"][:cars].sum { it[:cost] }.round(4))
        expect(by_ordinal.values).to all(satisfy { |plan| plan[:cost] >= plan[:cars].sum { it[:cost] }.round(4) })
      end
    end

    it "carries an open pull request as open" do
      expect(snapshot[:plans].find { it[:ordinal] == "005.00" }[:pr])
        .to eq(number: 44, url: "https://github.com/example/repo/pull/44", state: "open", ci: nil, merged_at: nil)
    end

    it "offers as backlog what is neither finished, nor ours, nor another machine's" do
      expect(snapshot[:backlog].map { it[:ordinal] }).to eq(%w[012.00 013.00 016.00])
    end

    it "has no outage in the run unless one was given" do
      expect(snapshot[:run]).to include(outage: nil)
    end

    it "carries the outage this run recovered from" do
      outage = { started_at: "2026-10-16T18:40:00Z", ended_at: "2026-10-16T18:41:12Z", seconds: 72,
                 measured_by: "heartbeat", reconciled_from: "redis" }
      run = described_class.new(board:,
        tree:,
        agents:,
        node:,
        repo: keys.repo,
        project: "openlanes",
        seq: 1,
        at:,
        outage:).to_h[:run]
      expect(run[:outage]).to eq(outage)
    end

    it "describes the run, the node and the adapters" do
      aggregate_failures do
        expect(snapshot[:run]).to include(status: "running", started_at: "2026-10-13T08:59:00Z", agents_working: 3)
        expect(snapshot[:node]).to include(user: "dana", me: true, heartbeat_at: "2026-10-13T09:00:00Z")
        expect(snapshot[:adapters].map { it[:name] }).to eq(OpenLanes::Adapters.names)
        expect(snapshot[:autocompact]).to eq(0.4)
      end
    end

    describe "adapters before any probe has answered" do
      subject(:claude) { snapshot[:adapters].first }

      it { is_expected.to include(name: "claude", available: nil, reason: nil, checked_at: nil) }
      it { expect(claude[:models].map { it[:id] }).to eq(OpenLanes::Adapters::Claude::Pricing::BUNDLED.map(&:id)) }
      it("puts Fable first: there is no ceiling") { expect(claude[:models].first[:id]).to eq("claude-fable-5-2") }
      it { expect(claude[:capabilities]).to eq(compacts: true, resumes: true, enforces_tool_denial: true) }
    end

    describe "adapters a probe has answered for" do
      subject(:adapters) do
        described_class.new(board:,
          tree:,
          agents:,
          node:,
          repo: keys.repo,
          project: "openlanes",
          seq: 1,
          at:,
          availability: -> { [OpenLanes::Adapters::Availability.down("codex", "not signed in", at)] }).to_h[:adapters]
      end

      let(:codex) { adapters.find { it[:name] == "codex" } }

      it "shows the probe's verdict and reason" do
        expect(codex).to include(available: false, reason: "not signed in", models: [], checked_at: "2026-10-13T09:00:00Z")
      end

      it "leaves the adapters it did not probe unchecked" do
        expect(adapters.find { it[:name] == "pi" }).to include(available: nil)
      end
    end

    it "carries the run's concurrency limit as jobs" do
      expect(snapshot[:run][:jobs]).to eq(1)
    end

    context "when the copilot's /concurrency has set the limit" do
      let(:board) { super().with(jobs: 3) }

      it "carries the new limit, which the page's header reads" do
        expect(snapshot[:run]).to include(jobs: 3, agents_working: 3)
      end
    end

    context "when a person has held a question and an agent" do
      before do
        run_state.hold_question("001.00/B1")
        run_state.hold_car("001.00/frontend-coder")
      end

      it "says so" do
        expect([blocked_plan[:questions].map { it[:held] }, blocked_plan[:cars].map { it[:held] }]).to eq([[true, false], [false, true]])
      end
    end
  end

  describe "paused_clis (plan 065.00)" do
    def paused(entries)
      described_class.new(board:,
        tree:,
        agents:,
        node:,
        repo: keys.repo,
        project: "openlanes",
        seq: 1,
        at:,
        paused_clis: -> { entries }).to_h[:paused_clis]
    end

    it "is an empty array when nothing is paused" do
      expect(paused([])).to eq([])
    end

    it "names each paused CLI, why, and since when" do
      cli = OpenLanes::Engine::CliPause.new(prober: ->(_) { false }, clock: -> { at })
      cli.pause("claude", "OAuth session expired")

      expect(paused(cli.entries)).to eq([{ adapter: "claude", reason: "OAuth session expired", since: "2026-10-13T09:00:00Z" }])
    end

    it "names an adapter paused for a rate limit, and until when (C13)" do
      limited = OpenLanes::Execution::Throttle::AdapterPause.new(clock: -> { at })
      limited.hold("claude", 120)

      expect(paused(limited.entries)).to eq([{ adapter: "claude",
                                               reason:  "paused for rate limit",
                                               since:   "2026-10-13T09:00:00Z",
                                               until:   "2026-10-13T09:02:00Z" }])
    end
  end

  describe "plans on a dependency cycle" do
    subject(:asked) do
      described_class.new(board:, tree:, agents:, node:, repo: keys.repo, project: "openlanes", seq: 1, at:, claims:)
                     .to_h[:plans].to_h { [it[:ordinal], it[:questions].map { |q| q[:id] }] }
    end

    def needs(*ordinals) = "---\ndepends_on: #{ordinals.inspect}\n---\n#{spec_body}"

    before do
      plans do |t|
        t.plan "001.00", :planned, "a", files: { "spec.md" => needs("002.00") }
        t.plan "002.00", :planned, "b", files: { "spec.md" => needs("001.00") }
      end
      %w[001.00 002.00].each { claims.claim(it) }
    end

    it "asks which goes first, once, on the lowest of them" do
      expect(asked).to include("001.00" => ["001.00/C1"], "002.00" => [])
    end
  end

  describe "a question that offers lettered options (D3)" do
    subject(:question) do
      described_class.new(board:, tree:, agents:, node:, repo: keys.repo, project: "openlanes", seq: 1, at:, claims:, judge:)
                     .to_h[:plans].find { it[:ordinal] == "001.00" }[:questions].first
    end

    let(:judge) { nil }

    before do
      blocked("001.00",
        "clean-boundaries",
        "# Blocked\n\n## B1 Layout\n\nWhich layout?\n\na) Path (Recommended)\nb) Remote URL\nc) Type something instead\n")
      claims.claim("001.00")
    end

    it "shows the context as the body and the options as buttons, the free-text one left to the box" do
      aggregate_failures do
        expect(question[:body]).to eq("Which layout?")
        expect(question[:options]).to eq([{ letter: "a", label: "Path", recommended: true, answer: "a) Path" },
                                          { letter: "b", label: "Remote URL", recommended: false, answer: "b) Remote URL" }])
      end
    end

    context "when the judge says it does not ask to choose" do
      let(:judge) { ->(_text) { false } }

      it "offers the text box alone, with the whole question as its body" do
        expect(question).to include(options: nil, body: start_with("Which layout?\n\na) Path"))
      end
    end

    context "when the judge has no verdict" do
      let(:judge) { ->(_text) {} }

      it "keeps the parser's options" do
        expect(question[:options].size).to eq(2)
      end
    end
  end

  describe "bombs" do
    let(:path) do
      path = nil
      plans { |t| path = t.plan "016.00", :bomb, "stack-ports", files: { "spec.md" => spec_body, "blocked.md" => "## B1 Range?\n" } }
      path
    end

    before do
      OpenLanes::Plans::PlanState.for(path).sign!(agent: "backend-coder", round: 1, status: "Blocked", at: at - 86_400)
    end

    it "lists every 💣, on the board or not, with its blocked.md and when it was blocked" do
      expect(snapshot[:bombs]).to eq([{ plan: "016.00", slug: "stack-ports", blocked_md: "## B1 Range?\n",
                                        blocked_since: "2026-10-12T09:00:00Z", resume_until: nil }])
    end

    it "says until when a halt is lifted" do
      OpenLanes::Plans::PlanState.for(path).resume_anyway!(till: at + 3600)
      expect(snapshot[:bombs].first[:resume_until]).to eq("2026-10-13T10:00:00Z")
    end

    # Issue 305: the snapshot is built inside the engine's tick.
    it "still lists a 💣 whose state.json cannot be read, without its dates" do
      File.write(File.join(path, "state.json"), "<<<<<<< HEAD\n")

      expect(snapshot[:bombs]).to eq([{ plan: "016.00", slug: "stack-ports", blocked_md: "## B1 Range?\n",
                                        blocked_since: nil, resume_until: nil }])
    end

    context "when the unreadable plan is on the board" do
      let(:rows) { [row("016.00", "backend-coder")] }
      let(:aside) do
        OpenLanes::Engine::SetAside::Entry.new(ordinal: "016.00",
          reason: "state.json is not valid JSON: nope",
          remedy: OpenLanes::Engine::SetAside::REPAIR,
          retry_at: nil)
      end

      it "leaves it off the plans, and still answers" do
        File.write(File.join(path, "state.json"), "<<<<<<< HEAD\n")

        expect(snapshot[:plans]).to eq([])
      end

      it "lists it under set_aside with the reason, not as a plain backlog row" do
        File.write(File.join(path, "state.json"), "<<<<<<< HEAD\n")
        board = described_class.new(board: self.board,
          tree:,
          agents:,
          node:,
          repo: keys.repo,
          project: "openlanes",
          seq: 42,
          at:,
          log:,
          set_aside: -> { [aside] }).to_h

        aggregate_failures do
          expect(board[:set_aside]).to eq([{ ordinal: "016.00", reason: aside.reason, remedy: aside.remedy, retry_at: nil }])
          expect(board[:backlog].map { it[:ordinal] }).not_to include("016.00")
        end
      end
    end

    it "is empty, never missing, when nothing has bombed" do
      FileUtils.rm_rf(path)
      expect(snapshot[:bombs]).to eq([])
    end
  end

  describe "a quiet run" do
    before { building("001.00", "tax-rule-dsl") }

    it "is idle, with nothing on the board" do
      expect([snapshot[:run][:status], snapshot[:plans]]).to eq(["idle", []])
    end
  end

  describe "rejections, the latest ruling and an arbitration under way (plan 015)" do
    subject(:plan) do
      described_class.new(board:,
        tree:,
        agents:,
        node:,
        repo: keys.repo,
        project: "openlanes",
        seq: 1,
        at:,
        claims:,
        max_rejections: -> { 3 }).to_h[:plans].first
    end

    before do
      building("001.00", "tax-rule-dsl")
      claims.claim("001.00")
    end

    it "carries a zero count, no ruling and no arbitration on a plan with neither" do
      expect(plan.slice(:rejections, :ruling, :arbitrating)).to eq(rejections: { count: 0, max: 3 }, ruling: nil, arbitrating: false)
    end

    context "with two rejections, one ruling and the arbitrator running" do
      before do
        state = OpenLanes::Plans::PlanState.for(path_of("001.00"))
        state.sign!(agent: "staff-reviewer", round: 1, status: "Completed", note: "rejected 1/3", at: at - 300)
        state.sign!(agent: "verifier", round: 1, status: "Completed", note: "rejected: CI is red", at: at - 200)
        state.rule!(kind: "appeal",
          pr: 4,
          round: 1,
          outcome: "upheld",
          findings: {},
          winner: nil,
          reason: "F1 stands",
          trigger: "appeal",
          at: at - 100)
        state.stage!(agent: "arbitrator", round: 1, status: "Started", started_at: at.iso8601)
      end

      it "carries the count, the latest ruling and the marker" do
        aggregate_failures do
          expect(plan[:rejections]).to eq(count: 2, max: 3)
          expect(plan[:ruling].values_at("kind", "outcome", "reason")).to eq(["appeal", "upheld", "F1 stands"])
          expect(plan[:arbitrating]).to be(true)
        end
      end
    end

    it "shows the default cap when .openlanes.yml does not parse" do
      broken = described_class.new(board:,
        tree:,
        agents:,
        node:,
        repo: keys.repo,
        project: "openlanes",
        seq: 1,
        at:,
        claims:,
        max_rejections: -> { raise OpenLanes::Error, "bad yaml" })
      expect(broken.to_h[:plans].first[:rejections][:max]).to eq(OpenLanes::Config::DEFAULT_MAX_REJECTIONS)
    end
  end

  describe "a plan whose agent was interrupted" do
    before do
      building("001.00", "tax-rule-dsl")
      OpenLanes::Plans::PlanState.for(path_of("001.00"))
                                 .stage!(agent: "backend-coder",
                                   round: 1,
                                   status: "Interrupted",
                                   note: "harness died",
                                   finished_at: "2026-10-13T08:00:00Z")
      claims.claim("001.00")
    end

    it "carries who, when and why, until the agent runs again" do
      expect(snapshot[:plans].first[:interrupted]).to eq(agent: "backend-coder", at: "2026-10-13T08:00:00Z", note: "harness died")
    end

    context "when the agent is running again" do
      let(:rows) { [row("001.00", "backend-coder")] }

      it "carries nothing" do
        expect(snapshot[:plans].first[:interrupted]).to be_nil
      end
    end
  end

  describe "a car's context and next model" do
    before { building("001.00", "tax-rule-dsl") }

    let(:rows) { [row("001.00", "backend-coder", model: "opus", context: 54_100)] }
    let(:car) { snapshot[:plans].first[:cars].first }

    it "carries the context the stream reported, against the model's window" do
      expect(car.slice(:context, :context_limit)).to eq(context: 54_100, context_limit: 1_000_000)
    end

    it "prices the car's own tokens at its model's rates" do
      rows.replace([row("001.00", "backend-coder", model: "opus", up: 1_000_000, down: 100_000)])
      entry = OpenLanes::Adapters.for("claude").model_entry("opus")
      expect(car[:cost]).to eq(entry.cost(1_000_000, 100_000).round(4)).and be_positive
    end

    it "costs nothing on a model the catalogue does not know" do
      rows.replace([row("001.00", "backend-coder", model: "codex:gpt-5-codex")])
      expect(car[:cost]).to eq(0.0)
    end

    it "has no window for a model the catalogue does not know" do
      rows.replace([row("001.00", "backend-coder", model: "codex:gpt-5-codex")])
      expect(car.slice(:context, :context_limit)).to eq(context: nil, context_limit: nil)
    end

    it "names the adapter it runs on (D13)" do
      expect(car[:adapter]).to eq("claude")
    end

    it "names codex for a car on codex" do
      rows.replace([row("001.00", "backend-coder", model: "codex:gpt-5-codex")])
      expect(car[:adapter]).to eq("codex")
    end

    it "names the model queued for the next round" do
      run_state.choose_model("001.00/backend-coder", "claude-haiku-5-5")
      expect(car[:next_model]).to eq("claude-haiku-5-5")
    end

    it "names none once a round runs on it" do
      run_state.choose_model("001.00/backend-coder", "claude-opus-5-5")
      expect(car[:next_model]).to be_nil
    end

    it "names the sub-agents still running, and none for a row that has none" do
      rows.replace([row("001.00", "backend-coder", running: %w[Explore researcher]), row("001.00", "frontend-coder")])
      expect(snapshot[:plans].first[:cars].map { it[:subagents] }).to eq([%w[Explore researcher], []])
    end
  end

  describe "the Redis URL" do
    it "is the engine's own, with its userinfo redacted" do
      expect(described_class.new(board:,
        tree:,
        agents:,
        node:,
        repo: keys.repo,
        project: "openlanes",
        seq: 1,
        redis_url: "redis://dana:secret@10.0.4.2:6379/0").to_h[:redis_url]).to eq("redis://:***@10.0.4.2:6379/0")
    end

    it "is null when nobody said which" do
      expect(snapshot[:redis_url]).to be_nil
    end
  end

  describe "an unclaimed plan" do
    before { building("001.00", "tax-rule-dsl") }

    let(:rows) { [row("001.00", "backend-coder")] }

    it "is claimed by nobody, not by an empty name" do
      expect(snapshot[:plans].first[:claimed_by]).to be_nil
    end
  end

  describe "pull requests in their other states" do
    before do
      plans do |t|
        files = { "spec.md" => spec_body, "plan.md" => "# Plan\n\n## U1\n" }
        t.plan "001.00", :rejected, "rejected", files:, prs: [t.open(1, "One")]
        t.plan "002.00", :approved, "approved", files:, prs: [t.open(2, "Two")]
        t.plan "003.00", :approved, "merged", files:, prs: [t.merged(3, "Three")]
        t.plan "004.00", :in_review, "closed", files:, prs: [t.pr(4, "Four", "Closed ⚫️")]
      end
      %w[001.00 002.00 003.00 004.00].each { claims.claim(it) }
    end

    it "names each as the page does" do
      expect(snapshot[:plans].map { it[:pr][:state] }).to eq(%w[rejected approved merged closed])
    end
  end

  describe "a plan that finished in this run" do
    let(:files) { { "spec.md" => spec_body, "plan.md" => "# Plan\n\n## U1\n" } }
    let(:by_ordinal) { snapshot[:plans].to_h { [it[:ordinal], it] } }

    before do
      plans do |t|
        t.plan "001.00", :in_review, "approved", files:, prs: [t.open(1, "One")]
        t.plan "002.00", :approved, "merged", files:, prs: [t.merged(2, "Two")]
        t.plan "003.00", :in_review, "reviewing", files:, prs: [t.open(3, "Three")]
      end
      OpenLanes::Plans::PlanState.for(path_of("001.00")).finish!("approved", at: at - 120)
      OpenLanes::Plans::PlanState.for(path_of("002.00")).finish!("merged", at: at - 60)
      %w[001.00 002.00 003.00].each { claims.claim(it) }
    end

    it "says how and when, and nothing for a plan that has not finished" do
      expect(by_ordinal.transform_values { it[:finished] })
        .to eq("001.00" => { kind: "approved", at: "2026-10-13T08:58:00Z" },
          "002.00" => { kind: "merged", at: "2026-10-13T08:59:00Z" },
          "003.00" => nil)
    end

    it "calls staff-reviewer's approval of an open pull request approved, though the plan is still at 👀" do
      expect(by_ordinal["001.00"][:pr]).to include(state: "approved", merged_at: nil)
    end

    it "dates the merge from when it finished" do
      expect(by_ordinal["002.00"][:pr]).to include(state: "merged", merged_at: "2026-10-13T08:59:00Z")
    end

    it "leaves an open pull request nobody approved open" do
      expect(by_ordinal["003.00"][:pr]).to include(state: "open", merged_at: nil)
    end
  end

  describe "models the adapter does not price" do
    before do
      building("001.00", "tax-rule-dsl")
      meter.record(rows)
    end

    let(:rows) { [row("001.00", "backend-coder", model: "codex:gpt-5-codex"), row("001.00", "frontend-coder", model: "zz:odd")] }

    it "keeps each model's own name, and costs nothing on the meter" do
      expect([snapshot[:plans].first[:cars].map { it[:model] }, snapshot[:plans].first[:cost]]).to eq([%w[gpt-5-codex odd], 0.0])
    end
  end
end
