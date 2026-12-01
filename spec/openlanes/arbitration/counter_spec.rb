# frozen_string_literal: true

RSpec.describe OpenLanes::Arbitration::Counter, :tree do
  subject(:counter) { OpenLanes::Arbitration.counter(agents: OpenLanes::Agents::Registry.new) }

  before { plans { |t| t.plan "015.00", :rejected, "arbiter", files: { "spec.md" => spec_body, "plan.md" => "## U1" } } }

  let(:start) { Time.now - 3600 }

  def plan = OpenLanes::Plans::Tree.new(dir: plans_root).find("015.00")
  def state = OpenLanes::Plans::PlanState.for(plan.feature.path)
  def sign(agent, note, minute) = state.sign!(agent:, round: 1, status: "Completed", note:, at: start + (minute * 60))

  def rule(kind, outcome, minute, critical: [])
    state.rule!(kind:,
      pr: 1,
      round: 1,
      outcome:,
      findings: { struck: %w[F2], critical: },
      winner: nil,
      reason: "r",
      trigger: kind,
      at: start + (minute * 60))
  end

  it "counts staff-reviewer's and verifier's rejections, and nothing else" do
    sign("staff-reviewer", "rejected 1/2", 1)
    sign("verifier", "rejected: CI is red; signed by harness", 2)
    sign("staff-reviewer", "approved, nothing to reject", 3)
    sign("backend-coder", "rejected the idea", 4)
    expect(counter.call(plan)).to eq(2)
  end

  # No judge signed these: the harness sent the plan back itself. Uncounted,
  # builder and reviewer took turns for as long as the cause stood.
  context "with send-backs the harness made itself" do
    it "counts each one, even two with one note inside a minute" do
      2.times { OpenLanes::Arbitration.send_back!(plan, why: "#7 CI is red.\nMore below.") }
      expect(counter.call(plan)).to eq(2)
    end

    it "signs them under the harness's name, with the first line of the reason" do
      OpenLanes::Arbitration.send_back!(plan, why: "#7 CI is red.\nMore below.")
      expect(state.signatures.last.values_at("agent", "note")).to eq(["openlanes", "sent back: #7 CI is red; signed by harness"])
    end

    it "counts one signed on a judge's round, as verification signs a setup gap" do
      sign("verifier", "sent back: Coverage is not declared yet; signed by harness", 1)
      expect(counter.call(plan)).to eq(1)
    end

    it "leaves a person's changes requested, which nobody signs, uncounted" do
      sign("backend-coder", "sent back to the drawing board", 1)
      expect(counter.call(plan)).to eq(0)
    end
  end

  context "with three reviewers (plan 031, D10a)" do
    def voted(agent, note, review) = state.stage!(agent:, round: 1, status: "Completed", verdict: note, review:)

    before do
      %w[staff-reviewer security-reviewer design-reviewer].each_with_index do |agent, minute|
        sign(agent, "rejected 1/2", minute)
        voted(agent, "rejected 1/2", 4)
      end
    end

    it "counts the rejections of one review round once" do
      expect(counter.call(plan)).to eq(1)
    end

    it "counts the next round's again" do
      state.stage!(agent: "staff-reviewer", round: 2, status: "Completed", verdict: "rejected 2/2", review: 8)
      state.sign!(agent: "staff-reviewer", round: 2, status: "Completed", note: "rejected 2/2", at: start + 600)
      expect(counter.call(plan)).to eq(2)
    end
  end

  # Rounds restart at 1 on each visit to a state, so a reviewer's verdict
  # after the builder's fix can repeat an earlier one word for word.
  it "counts the same verdict in the same numbered round of a later review" do
    [4, 8].each_with_index do |review, minute|
      state.stage!(agent: "staff-reviewer", round: 1, status: "Completed", verdict: "rejected 1/2", review:, reset: true)
      sign("staff-reviewer", "rejected 1/2", minute * 5)
    end
    expect(counter.call(plan)).to eq(2)
  end

  # The ledger is the agent's to write; the stage is the engine's record
  # that a review round ran and what it came to.
  context "when a reviewer keeps one ledger line and rewrites it on every visit" do
    before do
      [4, 8, 12].each { state.stage!(agent: "staff-reviewer", round: 1, status: "Completed", verdict: "rejected 1/2", review: it, reset: true) }
      sign("staff-reviewer", "rejected 1/2", 9)
    end

    it "counts each review round that rejected" do
      expect(counter.call(plan)).to eq(3)
    end

    it "names who rejected and what they said, for the arbitrator and the person asked" do
      expect(counter.rejections(plan).map { [it.by, it.note] }.uniq).to eq([["staff-reviewer", "rejected 1/2"]])
    end
  end

  it "counts a review round whose ledger line is gone" do
    state.stage!(agent: "staff-reviewer", round: 1, status: "Completed", verdict: "rejected 2/2", review: 4, started_at: start.iso8601)
    expect(counter.call(plan)).to eq(1)
  end

  it "names the reviewers of one review round together" do
    %w[staff-reviewer security-reviewer].each do |agent|
      state.stage!(agent:, round: 1, status: "Completed", verdict: "rejected 1/2", review: 4, started_at: start.iso8601)
    end
    expect(counter.rejections(plan).map(&:by)).to eq(["staff-reviewer, security-reviewer"])
  end

  it "starts again after a cap ruling" do
    sign("staff-reviewer", "rejected 1/2", 1)
    sign("staff-reviewer", "rejected 2/2", 2)
    rule("cap", "go", 3)
    sign("verifier", "rejected: still red", 4)
    expect(counter.call(plan)).to eq(1)
  end

  it "skips a rejection whose findings were all struck" do
    sign("staff-reviewer", "rejected 1/2", 1)
    sign("staff-reviewer", "rejected 2/2", 2)
    rule("appeal", "struck", 3)
    expect(counter.call(plan)).to eq(1)
  end

  it "still counts a rejection a struck appeal left a critical finding in" do
    sign("staff-reviewer", "rejected 1/2", 1)
    rule("appeal", "struck", 2, critical: %w[F1])
    expect(counter.call(plan)).to eq(1)
  end

  it "counts a too_lenient ruling as one rejection more" do
    sign("staff-reviewer", "rejected 1/2", 1)
    rule("passed_check", "too_lenient", 2)
    expect(counter.call(plan)).to eq(2)
  end
end
