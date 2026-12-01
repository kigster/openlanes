# frozen_string_literal: true

# `openlanes start` as a workflow. Its page is the only way in, so a missing
# live board is a refusal, not a reason to go on headless.
RSpec.describe OpenLanes::Engine::StartWorkflow, :tree do
  before { plans { |t| t.plan("001.00", :building, "tax-rule-dsl", files: { "spec.md" => spec_body }) } }

  def start
    err = CapturedStream.new
    original, $stderr = $stderr, err
    described_class.new(tree: OpenLanes::Plans.tree(plans_root),
      rescan: 5,
      isolation: "shared",
      log: File.join(plans_root, "..", "progress.log")).call
  ensure
    $stderr = original
  end

  it "refuses with 69 when Redis is not there" do
    allow(OpenLanes::Live).to receive(:connect)
      .and_raise(OpenLanes::Live::Unavailable, "Redis at redis://h/0 is unavailable")
    failure = start.failure

    expect([failure.status, failure.message]).to match([69, a_string_including("openlanes start needs Redis")])
  end

  # Issue 296: the factory rescanned for good, starting nothing, in a
  # checkout whose agent-lock marker said `file`.
  it "refuses with 78, and why, when the checkout's alock locks cannot be bound to Redis" do
    mismatch = OpenLanes::Locking::Outcome.new(status: :mismatch, message: "cannot read /repo/.git/agent-locks/backend: fix its permissions or delete it")
    register = instance_double(OpenLanes::Locking::Distributed, bind: mismatch)
    OpenLanes::Engine.agent_locks = ->(dir, **) { OpenLanes::Engine::AgentLocks.new(root: dir, adapter: register) }
    allow(OpenLanes::Live).to receive(:connect).and_return(OpenLanes::Live.memory_store)
    failure = start.failure

    expect([failure.status, failure.message]).to match([78, a_string_ending_with("fix its permissions or delete it")])
  end
end
