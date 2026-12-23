# frozen_string_literal: true

require_relative "../dispatcher/desk_context"

RSpec.describe OpenLanes::Engine::Unblocking::Forgiver, :tree do
  subject(:forgiver) { described_class.new(desk) }

  include_context "with a dispatcher desk"

  let(:researcher) { agents.find("researcher") }
  let(:quota) { OpenLanes::Engine::Dispatcher::Assign::Quota.new(desk) }
  let(:asked) { tree.reload.find("002.00") }
  let(:drain) { Struct.new(:failures, :forgotten).new({ "002.00" => "HEAD moved" }, []) }

  def drain_with_forget
    drain.define_singleton_method(:forget) { |ordinal| forgotten << ordinal }
    drain
  end

  before do
    desk.finished_plans << "001.00"
    plans { |t| t.plan "002.00", :blocked, "asked", files: { "spec.md" => spec_body, "blocked.md" => "## B1 Which?\n\nThis?\n" } }
    runner.tree.reload
    desk.remember("002.00", researcher.name, :new, "Blocked", 1)
    desk.unblocking = drain_with_forget
  end

  def out_of_block
    File.delete(File.join(asked.feature.path, "blocked.md"))
    OpenLanes::Lifecycle::Resync::Dirs.new(tree: runner.tree.reload).call(commit: true)
    runner.tree.reload
  end

  it "leaves a plan that is still blocked alone" do
    forgiver.call

    aggregate_failures do
      expect(desk.history[["002.00", researcher.name]].last[:status]).to eq("Blocked")
      expect(drain.forgotten).to be_empty
      expect(desk.wake).to be(false)
    end
  end

  # Issue 301: resync renamed the folder after blocked.md went away outside
  # the engine drain, and Quota still saw the last round as Blocked.
  it "hands the asker their Blocked round back once the folder has left ⭕" do
    out_of_block
    forgiver.call
    subject_now = runner.tree.find("002.00")

    aggregate_failures do
      expect(subject_now.status.key).to eq(:new)
      expect(desk.history[["002.00", researcher.name]]).to eq([])
      expect(quota.eligible?(researcher, subject_now)).to be(true)
      expect(drain.forgotten).to eq(["002.00"])
      expect(desk.wake).to be(true)
    end
  end

  it "forgets a failed drain's reason once the folder has left the blocked states, even with no Blocked round left" do
    desk.forget_blocked("002.00")
    out_of_block
    forgiver.call

    expect(drain.forgotten).to eq(["002.00"])
  end
end
