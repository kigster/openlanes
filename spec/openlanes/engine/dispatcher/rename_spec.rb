# frozen_string_literal: true

require_relative "desk_context"

RSpec.describe OpenLanes::Engine::Dispatcher::Rename, :tree do
  subject(:rename) { described_class.new(desk) }

  include_context "with a dispatcher desk"

  def folder = File.basename(tree.reload.subjects.first.feature.path)

  def entry(agent: coder, status: "Blocked", note: nil)
    OpenLanes::Plans::Ledger::Entry.new(at: Time.now, agent: agent.name, status:, round: 1, note:, file: "plan.md", line: 1)
  end

  let(:base_attempt) do
    OpenLanes::Engine::Runner::Attempt.new(
      ordinal:   "001.00",
      agent:     coder.name,
      from:      :building,
      to:        :building,
      ok:        true,
      note:      "",
      up:        0,
      down:      0,
      subagents: 0,
      delegated: 0,
      seconds:   0
    )
  end

  it "leaves the folder alone when the agent starts in the state it was picked at" do
    stays = instance_double(OpenLanes::Agents::Agent, starts_as: nil)
    expect(rename.rename_on_start(plan, stays)).to equal(plan)
  end

  it "keeps a pair's hold while a partner still runs on the plan" do
    desk.holds["001.00"] = :ready_for_review
    desk.running << job_for(plan, coder)
    rename.apply_hold("001.00")
    expect(desk.holds).to eq("001.00" => :ready_for_review)
  end

  it "drops a hold, renaming nothing, once the plan is being discarded" do
    before = folder
    desk.holds["001.00"] = :ready_for_review
    desk.discarding["001.00"] = OpenLanes::Engine::Dispatcher::Discard.new(ordinal: "001.00")
    rename.apply_hold("001.00")
    expect([desk.holds, folder]).to eq([{}, before])
  end

  # Issue 297: a Blocked signature with no B<n> used to fail the move, record
  # the round as Blocked anyway, and leave the plan ineligible and invisible.
  it "writes a B1 and parks a Blocked signature the folder did not justify" do
    parked = rename.park(job_for(plan, coder), base_attempt, entry)
    path = tree.reload.find("001.00").feature.path
    body = File.read(File.join(path, "blocked.md"))

    aggregate_failures do
      expect(parked).to have_attributes(ok: true, status: "Blocked", to: :blocked)
      expect(File.basename(path)).to include("⭕")
      expect(body).to match(/^## B1/)
      expect(body).to include("#{coder.name} signed Blocked without a `## B<n>` question")
      expect(desk.past_rounds(plan, coder).last[:status]).to eq("Blocked")
    end
  end

  it "keeps a malformed question's body under the B1 it writes" do
    File.write(File.join(plan.feature.path, "blocked.md"), "## Question 1\n\nWhich vendor?\n")
    parked = rename.park(job_for(plan, coder), base_attempt, entry)
    body = File.read(File.join(tree.reload.find("001.00").feature.path, "blocked.md"))

    aggregate_failures do
      expect(parked.to).to eq(:blocked)
      expect(body).to match(/^## B1/)
      expect(body).to include("Which vendor?")
    end
  end

  it "puts the signature note on the B1 it writes" do
    parked = rename.park(job_for(plan, coder), base_attempt, entry(note: "technical"))
    body = File.read(File.join(tree.reload.find("001.00").feature.path, "blocked.md"))

    aggregate_failures do
      expect(parked.to).to eq(:blocked)
      expect(body).to include("(technical)")
    end
  end

  it "parks a product note at 🛑" do
    parked = rename.park(job_for(plan, coder), base_attempt, entry(note: "product"))
    path = tree.reload.find("001.00").feature.path

    aggregate_failures do
      expect(parked.to).to eq(:product_blocked)
      expect(File.basename(path)).to include("🛑")
    end
  end

  it "reports when the plan folder has vanished" do
    FileUtils.rm_rf(plan.feature.path)
    parked = rename.park(job_for(plan, coder), base_attempt, entry)
    expect(parked).to have_attributes(ok: false, note: "plan folder vanished")
  end

  context "when the state cannot become ⭕" do
    let(:reviewer) { agents.find("staff-reviewer") }
    let(:reviewed) do
      plans do |t|
        t.plan "002.00",
          :in_review,
          "review-me",
          files: { "spec.md" => spec_body, "plan.md" => "# Plan\n\n## Unit 1\n" },
          prs:   [t.open(1, "Work")]
      end
      tree.reload.find("002.00")
    end

    it "records the round as Interrupted and leaves the folder where it was" do
      before = File.basename(reviewed.feature.path)
      parked = rename.park(
        job_for(reviewed, reviewer),
        base_attempt.with(ordinal: "002.00", agent: reviewer.name, from: :in_review, to: :in_review),
        entry(agent: reviewer)
      )

      aggregate_failures do
        expect(parked).to have_attributes(ok: false, status: "Interrupted")
        expect(File.basename(tree.reload.find("002.00").feature.path)).to eq(before)
        expect(desk.past_rounds(tree.reload.find("002.00"), reviewer).last[:status]).to eq("Interrupted")
        expect(File).not_to exist(File.join(reviewed.feature.path, "blocked.md"))
      end
    end
  end
end
