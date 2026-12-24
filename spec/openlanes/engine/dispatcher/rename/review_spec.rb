# frozen_string_literal: true

require_relative "../desk_context"

# The send-back is signed only once the folder moved. A passing review
# refused over red CI whose rename is refused must not count.
RSpec.describe OpenLanes::Engine::Dispatcher::Rename::Review, :tree do
  subject(:step) do
    described_class.new(desk, advance:, reopening: OpenLanes::Engine::Dispatcher::Rename::Reopening.new(desk))
  end

  include_context "with a dispatcher desk"

  let(:advance) { instance_double(OpenLanes::Engine::Dispatcher::Rename::Advance) }
  let(:reviews) { instance_double(OpenLanes::Engine::Reviews) }
  let(:reviewer) { agents.find("staff-reviewer") }
  let(:passing) { OpenLanes::Engine::Reviews::Decision.of("staff-reviewer" => "great") }
  let(:refused) { passing.rejected("#7 CI is red") }
  let(:subject_plan) { tree.reload.subjects.find { it.feature.ordinal.to_s == "002.00" } }
  let(:base) do
    OpenLanes::Engine::Runner::Attempt.new(ordinal: "002.00",
      agent: reviewer.name,
      from: :in_review,
      to: :in_review,
      ok: true,
      note: "",
      up: 0,
      down: 0,
      subagents: 0,
      delegated: 0,
      seconds: 0)
  end
  let(:entry) do
    OpenLanes::Plans::Ledger::Entry.new(at: Time.now,
      agent: reviewer.name,
      status: "Completed",
      round: 1,
      file: "pull-requests.md",
      line: 1,
      note: "great")
  end
  let(:completed) do
    OpenLanes::Engine::Dispatcher::Rename::Completed.new(job: job_for(subject_plan, reviewer),
      base:,
      subject: subject_plan,
      entry:,
      reading: nil)
  end

  before do
    plans { |t| t.plan "002.00", :in_review, "judged", files: { "spec.md" => spec_body, "plan.md" => "# Plan\n\n## Unit 1\n" }, prs: [t.open(9, "Judged")] }
    allow(runner).to receive(:reviews).and_return(reviews)
    allow(reviews).to receive_messages(decide: passing, vote!: nil, conclude: refused)
    allow(OpenLanes::Arbitration).to receive(:send_back!)
  end

  it "signs nothing when the plan does not move to rejected" do
    allow(advance).to receive(:call).and_return(base)

    step.call(completed)

    expect(OpenLanes::Arbitration).not_to have_received(:send_back!)
  end

  it "signs the send-back once the plan has moved to rejected" do
    allow(advance).to receive(:call).and_return(base.with(to: :rejected))

    step.call(completed)

    expect(OpenLanes::Arbitration).to have_received(:send_back!).once
  end
end
