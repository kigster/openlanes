# frozen_string_literal: true

# The human-mode watch (M4) inside the tick loop. GitHub is a double; the
# clock is a variable; the plans are real folders that really move.
RSpec.describe OpenLanes::Engine::Dispatcher, :tree do
  let(:tree) { OpenLanes::Plans::Tree.new(dir: plans_root) }
  let(:state) { OpenLanes::Engine::StateFile.new(path: OpenLanes::Engine::StateFile.for(tree)) }
  let(:clock) { [100.0] }
  let(:github) { instance_double(OpenLanes::Vcs::GitHub, pulls: rows, review_comments: comments) }
  let(:comments) { [{ author: "octo", body: "Rename the method", url: "https://github.com/o/r/pull/11#c1" }] }
  let(:rows) do
    [{ number: 11, open: true, state: "Open 🟡", labels: %w[review-rejected] },
     { number: 12, open: true, state: "Open 🟡", labels: %w[review-approved] },
     { number: 13, open: false, state: "Merged 🟣", labels: [] },
     { number: 14, open: false, state: "Closed 🔴", labels: [] }]
  end
  let(:watch) { OpenLanes::Engine::PrWatch.new(github:, clock: -> { clock.first }) }
  let(:boards) { [] }
  # researcher handles only ⚪, so no agent starts on these plans: what moves them is the watch.
  let(:runner) do
    OpenLanes::Engine::Runner.new(tree:,
      executor: ->(*) { raise "no agent should start" },
      agents:   OpenLanes::Agents::Registry.new.only("researcher"),
      state:,
      sleeper:  ->(_) {})
  end
  let(:dispatcher) do
    described_class.new(runner:, state:, sleeper: ->(_) {}, on_board: ->(b) { boards << b }, stay: true, watch:)
  end

  def files = { "spec.md" => spec_body, "plan.md" => "# Plan\n\n## U1\n" }
  def status_of(ordinal) = tree.everything.reload.find(ordinal).status.key

  before do
    plans do |t|
      t.plan "001.00", :in_review, "rejected", files:, prs: [t.open(11, "a")]
      t.plan "002.00", :in_review, "waiting", files:, prs: [t.open(12, "b")]
      t.plan "003.00", :in_review, "merged", files:, prs: [t.open(13, "c")]
      t.plan "004.00", :in_review, "closed", files:, prs: [t.open(14, "d")]
    end
    allow(OpenLanes::Execution::Control).to receive(:quit?).and_return(false)
  end

  it "asks GitHub on the first tick" do
    dispatcher.tick

    expect(github).to have_received(:pulls).once
  end

  it "does not ask again until the interval has passed" do
    dispatcher.tick
    clock[0] = 114.0
    dispatcher.tick

    expect(github).to have_received(:pulls).once
  end

  context "when the first poll has been applied" do
    before { dispatcher.tick }

    it "moves a rejected plan to 🔴 and leaves the comments for backend-coder and frontend-coder" do
      mail = OpenLanes::Plans::Mailbox.new(dir: tree.reload.find("001.00").feature.path).messages

      aggregate_failures do
        expect(status_of("001.00")).to eq(:rejected)
        expect(mail.map(&:to)).to include("backend-coder", "frontend-coder")
        expect(mail.first.body).to include("Rename the method")
      end
    end

    it "moves a merged plan to ✅ and a closed one to ❌" do
      aggregate_failures do
        expect(status_of("003.00")).to eq(:approved)
        expect(status_of("004.00")).to eq(:discarded)
      end
    end

    it "puts the pull request still open on the board and in the state file" do
      state.save
      reread = OpenLanes::Engine::StateFile.new(path: state.path).load

      aggregate_failures do
        expect(status_of("002.00")).to eq(:in_review)
        expect(boards.last.waiting_on).to eq("002.00" => [12])
        expect(reread.waiting_on).to eq("002.00" => [12])
      end
    end

    it "keeps the merged plan on the board for the rest of the run, and the rejected one off it" do
      aggregate_failures do
        expect(OpenLanes::Plans::PlanState.for(tree.everything.reload.find("003.00").feature.path).finished.kind).to eq("merged")
        expect(dispatcher.board.plans).to include("003.00")
        expect(dispatcher.board.plans).not_to include("001.00")
      end
    end

    it "makes one pulls call for every plan" do
      expect(github).to have_received(:pulls).once
    end
  end

  it "carries on when GitHub cannot be read, and tries again next interval" do
    allow(github).to receive(:pulls).and_raise(OpenLanes::Error, "gh: HTTP 502")
    dispatcher.tick

    aggregate_failures do
      expect(status_of("001.00")).to eq(:in_review)
      expect(boards.last.waiting_on).to eq({})
    end
  end

  it "carries on when the poll dies of an error that is not an OpenLanes::Error" do
    allow(github).to receive(:pulls).and_raise(JSON::ParserError, "unexpected token")

    aggregate_failures do
      expect { dispatcher.tick }.not_to raise_error
      expect(status_of("001.00")).to eq(:in_review)
    end
  end

  it "never watches when no watch is given" do
    plain = described_class.new(runner:, state:, sleeper: ->(_) {}, stay: false)
    plain.tick
    clock[0] = 1000.0
    plain.tick

    aggregate_failures do
      expect(github).not_to have_received(:pulls)
      expect(plain.board.waiting_on).to eq({})
    end
  end

  # stay=false used to grant a round and dispatch before any poll (#304).
  describe "a 🔴 plan whose pull request is already merged" do
    let(:started) { [] }
    let(:rows) do
      super() + [{ number: 21, open: false, state: "Merged 🟣", labels: [] }]
    end
    let(:runner) do
      OpenLanes::Engine::Runner.new(tree:,
        executor: ->(*) { started << true; raise "no agent should start" },
        agents:   OpenLanes::Agents::Registry.new.only("backend-coder"),
        plans:    [OpenLanes::Plans::Ordinal.parse("006.00")],
        state:,
        sleeper:  ->(_) {},
        stay:     false)
    end
    let(:dispatcher) do
      described_class.new(runner:, state:, sleeper: ->(_) {}, stay: false, watch:)
    end

    before { plans { |t| t.plan "006.00", :rejected, "split-plan-state", files:, prs: [t.open(21, "x")] } }

    it "settles it on the first tick and starts nobody" do
      dispatcher.tick

      aggregate_failures do
        expect(status_of("006.00")).to eq(:approved)
        expect(started).to be_empty
      end
    end
  end
end
