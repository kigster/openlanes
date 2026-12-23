# frozen_string_literal: true

require_relative "../desk_context"

RSpec.describe OpenLanes::Engine::Dispatcher::Assign::IdleReason, :tree do
  subject(:reason) { described_class.new(desk) }

  include_context "with a dispatcher desk"

  # The drain of answered blocks: none under way, with the failures given.
  def drainer(failures = {}) = Struct.new(:failures) { def map(&) = [] }.new(failures)

  before { desk.unblocking = drainer }

  it "says nothing to do when a plan in scope waits on nothing" do
    expect(reason.call([plan])).to eq("idle: nothing to do")
  end

  it "names an adapter paused for a rate limit, and until when" do
    pause = desk.adapter_pause.hold("claude", 120)
    expect(reason.call([plan])).to eq("idle: claude paused for rate limit until #{pause.ends_at.strftime("%H:%M")}")
  end

  it "names the plans waiting for answers" do
    allow(desk).to receive(:waiting).and_return(["002.00"])
    desk.unblocking = drainer
    expect(reason.call([plan])).to eq("idle: waiting for answers on 002.00")
  end

  # Issue 300: a block aged out into deferred/ is outside the scope read
  # here, and the line said every plan was finished over its open questions.
  it "names a plan waiting for answers when nothing else is in scope" do
    allow(desk).to receive(:waiting).and_return(["002.00"])
    expect(reason.call([])).to eq("idle: waiting for answers on 002.00")
  end

  it "says every plan is finished when nothing is in scope and nothing waits" do
    expect(reason.call([])).to eq(described_class::ALL_FINISHED)
  end

  it "names a plan held back because its state lacks a required file" do
    plans { |t| t.plan "002.00", :new, "no-spec" }
    held = tree.reload.subjects.find { it.feature.ordinal.to_s == "002.00" }
    expect(reason.call([plan, held])).to include("missing files: 002.00 (New needs spec.md)")
  end

  it "names a failed unblock with its reason" do
    allow(desk).to receive(:waiting).and_return(["002.00"])
    desk.unblocking = drainer({ "002.00" => "boom" })
    expect(reason.call([plan])).to include("unblock failed on 002.00 (boom); edit blocked.md to try again")
  end

  # Issue 301: a drain that retired blocked.md and then came back not-ok
  # left the plan no longer "waiting", so the idle line swallowed the
  # failure as "nothing to do".
  it "names a failed unblock even after the plan has left the blocked states" do
    desk.unblocking = drainer({ "002.00" => "HEAD moved" })
    expect(reason.call([plan])).to eq("idle: unblock failed on 002.00 (HEAD moved)")
  end
end
