# frozen_string_literal: true

require_relative "../desk_context"

# The step alone: what it asks of {OpenLanes::Engine::Reviews} and how
# often, and what it says. The whole round, over real verdicts on disk, is
# in dispatcher_review_hold_spec.rb.
RSpec.describe OpenLanes::Engine::Dispatcher::Rename::Held, :tree do
  subject(:step) { described_class.new(desk, approval:, reopening: OpenLanes::Engine::Dispatcher::Rename::Reopening.new(desk)) }

  include_context "with a dispatcher desk"

  let(:approval) { instance_double(OpenLanes::Engine::Dispatcher::Rename::Approval) }
  let(:reviews) { instance_double(OpenLanes::Engine::Reviews, stalled?: false) }
  let(:passing) { OpenLanes::Engine::Reviews::Decision.of("staff-reviewer" => "great") }
  let(:held) { OpenLanes::Engine::Reviews::Hold::Held.new(decision: passing, since: Time.now, round: 1) }
  let(:labels) { OpenLanes::Engine::Reviews::Labels }
  let(:waiting) { passing.held(labels::Refusal.new(pr: 7, reason: "CI pending", ci: :pending)) }
  let(:wait_note) { "👀 review passed; waiting on CI before review-approved goes on" }

  before do
    allow(runner).to receive(:reviews).and_return(reviews)
    allow(reviews).to receive_messages(held:, conclude: waiting)
    allow(OpenLanes::UI).to receive(:log)
  end

  it "asks nothing of a plan that is held on nothing" do
    allow(reviews).to receive(:held).and_return(nil)
    step.call
    expect(reviews).not_to have_received(:conclude)
  end

  it "leaves a plan an agent is in alone" do
    desk.running << job_for(plan, coder)
    step.call
    expect(reviews).not_to have_received(:held)
  end

  it "changes nothing under a dry run" do
    allow(runner).to receive(:dry_run?).and_return(true)
    step.call
    expect(reviews).not_to have_received(:held)
  end

  context "when CI is still pending" do
    before { 3.times { step.call } }

    it "asks GitHub once, however often the loop ticks" do
      expect(reviews).to have_received(:conclude).once
    end

    it "concludes the round as it was held" do
      expect(reviews).to have_received(:conclude).with(an_object_having_attributes(feature: plan.feature), passing)
    end

    it "says so once, and keeps it on the idle line" do
      aggregate_failures do
        expect(OpenLanes::UI).to have_received(:log).with(wait_note, level: :info, plan: "001.00").once
        expect(desk.verifying).to eq("001.00" => wait_note)
      end
    end

    it "takes it off the idle line once the round is no longer held" do
      allow(reviews).to receive(:held).and_return(nil)
      step.call
      expect([desk.verifying, desk.said_verifying]).to eq([{}, {}])
    end
  end

  # The ceiling verification's wait for CI has: said, and waited on still.
  context "when CI has been pending past ci_pending_hours" do
    before do
      allow(reviews).to receive(:stalled?).and_return(true)
      step.call
    end

    it "warns a person, and goes on waiting" do
      aggregate_failures do
        expect(OpenLanes::UI).to have_received(:log).with(a_string_including("pending for more than ci_pending_hours"), level: :warn, plan: "001.00")
        expect(desk.verifying.keys).to eq(["001.00"])
      end
    end
  end

  context "when CI came back green" do
    let(:outcome) { OpenLanes::Engine::Dispatcher::Rename::Approval::Outcome.new(to: :verifying, note: "approved, on to 🧪 verification") }

    before do
      allow(reviews).to receive(:conclude).and_return(passing)
      allow(approval).to receive(:settle).and_return(outcome)
      desk.finished_plans << "001.00"
      step.call
    end

    it "takes the approval on, under the reviewer's own round" do
      expect(approval).to have_received(:settle).with(an_object_having_attributes(feature: plan.feature), round: 1)
    end

    it "says what happened, reopens the plan it moved, and wakes the run" do
      aggregate_failures do
        expect(OpenLanes::UI).to have_received(:log).with("review review-approved; approved, on to 🧪 verification", plan: "001.00")
        expect([desk.finished_plans, desk.wake]).to eq([[], true])
      end
    end
  end

  context "when CI came back red" do
    let(:rejected) { passing.rejected("#7 CI is red") }
    let(:stuck) { "review review-approved; rejected: #7 CI is red; 🔴 is not justified, so the plan stays 👀" }

    before do
      stub_const("#{described_class}::PACE", 0)
      allow(reviews).to receive(:conclude).and_return(rejected)
      allow(OpenLanes::Arbitration).to receive(:send_back!).and_call_original
    end

    # 🟡 has no edge to 🔴, as a folder missing what 🔴 requires has none.
    it "says so, and leaves the plan where it is, when the folder may not go back" do
      step.call

      aggregate_failures do
        expect(OpenLanes::UI).to have_received(:log).with(stuck, level: :warn, plan: "001.00")
        expect(tree.reload.subjects.first.status.key).to eq(:building)
        expect(OpenLanes::Arbitration).not_to have_received(:send_back!)
      end
    end

    # Concluding labels the pull request, so asking at every interval put
    # `review-rejected` on it once a minute for as long as the engine ran.
    it "asks GitHub once about a plan that may not go back, and says so once" do
      3.times { step.call }

      aggregate_failures do
        expect(reviews).to have_received(:conclude).once
        expect(OpenLanes::UI).to have_received(:log).with(stuck, level: :warn, plan: "001.00").once
        expect(desk.verifying).to eq("001.00" => stuck)
        expect(OpenLanes::Arbitration).not_to have_received(:send_back!)
      end
    end

    context "when the folder is put right" do
      def parked = tree.reload.subjects.find { it.feature.ordinal.to_s == "002.00" }

      before do
        plans { |t| t.plan "002.00", :in_review, "parked", files: { "spec.md" => spec_body }, prs: [t.open(9, "Parked")] }
        allow(reviews).to receive(:held) { held if it.feature.ordinal.to_s == "002.00" }
        2.times { step.call }
        File.write(File.join(parked.feature.path, "plan.md"), "# Plan\n\n## Unit 1\n")
        step.call
      end

      it "asks again, and sends the plan back" do
        aggregate_failures do
          expect(reviews).to have_received(:conclude).twice
          expect(parked.status.key).to eq(:rejected)
          expect(OpenLanes::UI).to have_received(:log).with("review review-approved; rejected: #7 CI is red; sent back", plan: "002.00")
          expect(OpenLanes::Arbitration).to have_received(:send_back!).once
          expect(OpenLanes::Arbitration.counter(agents: OpenLanes::Agents::Registry.new).call(parked)).to eq(1)
        end
      end
    end
  end

  # Item 1 of the review of #313: nothing is concluded from no answer.
  context "when GitHub could not be asked" do
    let(:unasked) { passing.held(labels::Unasked.new(reason: "gh: HTTP 502")) }
    let(:note) { "👀 review passed; GitHub could not be asked (gh: HTTP 502), so review-approved waits" }

    before do
      stub_const("#{described_class}::PACE", 0)
      allow(reviews).to receive(:conclude).and_return(unasked)
      allow(approval).to receive(:settle)
      2.times { step.call }
    end

    it "approves nothing, and asks again at the next interval" do
      aggregate_failures do
        expect(approval).not_to have_received(:settle)
        expect(reviews).to have_received(:conclude).twice
      end
    end

    it "says so once, as a warning, and keeps it on the idle line" do
      aggregate_failures do
        expect(OpenLanes::UI).to have_received(:log).with(note, level: :warn, plan: "001.00").once
        expect(desk.verifying).to eq("001.00" => note)
      end
    end
  end

  context "when the pull request has a new head" do
    before do
      allow(reviews).to receive(:conclude).and_return(passing.reopened("#7 has a new head since its review"))
      allow(reviews).to receive(:reopen!)
      desk.remember("001.00", "staff-reviewer", :in_review, "Completed", 1)
      desk.finished_plans << "001.00"
      step.call
    end

    it "hands the reviewers' rounds back, on disk and in this run" do
      aggregate_failures do
        expect(reviews).to have_received(:reopen!).with(an_object_having_attributes(feature: plan.feature))
        expect(desk.history.keys.map(&:first)).not_to include("001.00")
        expect(desk.finished_plans).to be_empty
      end
    end

    it "says so, and wakes the run to start them" do
      aggregate_failures do
        expect(OpenLanes::UI).to have_received(:log)
          .with("review review-approved; #7 has a new head since its review; reviewed again", level: :warn, plan: "001.00")
        expect(desk.wake).to be(true)
      end
    end
  end

  # One round per head CI has answered for.
  context "when the new head's CI has not run" do
    let(:note) { "👀 review passed; #7 has a new head, which is reviewed once its CI has run, so review-approved waits" }

    before do
      allow(reviews).to receive(:conclude).and_return(passing.held(labels::Moved.new(pr: 7)))
      allow(reviews).to receive(:reopen!)
      2.times { step.call }
    end

    it "starts nobody, and says what it waits for" do
      aggregate_failures do
        expect(reviews).not_to have_received(:reopen!)
        expect(OpenLanes::UI).to have_received(:log).with(note, level: :warn, plan: "001.00").once
        expect(desk.verifying).to eq("001.00" => note)
      end
    end
  end

  context "when every pull request of the plan was closed" do
    let(:held) { super().with(closed: %w[7 #8]) }
    let(:note) { "👀 review passed, but #7, #8 are closed: nothing to label, and the plan stays 👀 until a pull request is open" }

    before { 2.times { step.call } }

    it "asks GitHub nothing" do
      expect(reviews).not_to have_received(:conclude)
    end

    it "says so once, as a warning, and keeps it on the idle line" do
      aggregate_failures do
        expect(OpenLanes::UI).to have_received(:log).with(note, level: :warn, plan: "001.00").once
        expect(desk.verifying).to eq("001.00" => note)
      end
    end
  end

  it "logs a failure, and the loop goes on" do
    allow(reviews).to receive(:conclude).and_raise(OpenLanes::Error, "state.json is not JSON\nat line 3")
    step.call
    expect(OpenLanes::UI).to have_received(:log).with("review not concluded: state.json is not JSON", level: :warn, plan: "001.00")
  end
end
