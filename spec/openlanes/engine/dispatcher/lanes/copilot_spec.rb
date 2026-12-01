# frozen_string_literal: true

require_relative "../desk_context"

RSpec.describe OpenLanes::Engine::Dispatcher::Lanes::Copilot, :tree do
  subject(:copilot) { described_class.new(desk) }

  include_context "with a dispatcher desk"

  it "tells nobody STOP on a plan in scope with no agent, and drops it" do
    expect([copilot.stop_plan("001.00"), runner.dropped?("001.00")]).to eq([[], true])
  end

  it "refuses to restart a plan this node cannot see" do
    expect { copilot.restart_plan("009.00") }.to raise_error(OpenLanes::Error, /not on this node's board/)
  end

  it "refuses to restart a plan another machine has claimed" do
    copilot.stop_plan("001.00")
    allow(runner).to receive(:foreign?).and_return(true)
    expect { copilot.restart_plan("001.00") }.to raise_error(OpenLanes::Error, /not on this node's board/)
  end

  # The first group's old verdict once started the later group beside it.
  describe "restarting a plan under review" do
    let(:reviews) { instance_double(OpenLanes::Engine::Reviews, hand_back!: nil) }

    before do
      allow(runner).to receive(:reviews).and_return(reviews)
      plans { |t| t.plan "002.00", :in_review, "judged", files: { "spec.md" => spec_body }, prs: [t.open(9, "Judged")] }
      tree.reload
    end

    it "takes the round's verdicts back on disk" do
      copilot.restart_plan("002.00")
      expect(reviews).to have_received(:hand_back!).with(an_object_having_attributes(feature: an_object_having_attributes(slug: "judged")))
    end

    it "takes back nothing of a plan that is not under review" do
      copilot.restart_plan("001.00")
      expect(reviews).not_to have_received(:hand_back!)
    end

    it "writes nothing under a dry run" do
      allow(runner).to receive(:dry_run?).and_return(true)
      copilot.restart_plan("002.00")
      expect(reviews).not_to have_received(:hand_back!)
    end
  end

  it "takes a restarted plan off the finished list" do
    desk.finished_plans << "001.00"
    copilot.restart_plan("001.00")
    expect(desk.finished_plans).to be_empty
  end
end
