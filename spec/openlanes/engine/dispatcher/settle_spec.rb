# frozen_string_literal: true

require_relative "desk_context"

RSpec.describe OpenLanes::Engine::Dispatcher::Settle, :tree do
  subject(:settle) { described_class.new(desk, rename:, poll:, row: rows.method(:row_for)) }

  include_context "with a dispatcher desk"

  let(:rename) { OpenLanes::Engine::Dispatcher::Rename.new(desk) }
  let(:poll) { OpenLanes::Engine::Dispatcher::Poll.new(desk) }
  let(:rows) { OpenLanes::Engine::Dispatcher::Rows.new(desk, waiting_on: -> { {} }) }
  let(:handle) { OpenLanes::Execution::Executor::Handle.new }
  let(:crashed) do
    job_for(plan,
      coder,
      handle:,
      up: 0,
      down: 0,
      started_at: OpenLanes::UI.monotonic,
      thread: Thread.new { nil }.tap(&:join),
      result: RuntimeError.new("boom\nand a backtrace"))
  end

  it "reaps nothing while every job is still at work" do
    desk.running << job_for(plan, coder, handle:, thread: Thread.current)
    expect([settle.reap, desk.running.size]).to eq([[], 1])
  end

  it "ends the journal feed when shelving a round on a set-aside plan" do
    File.write(File.join(plan.feature.path, "state.json"), "{ nope")
    desk.running << crashed
    allow(desk.feed).to receive(:ended).and_call_original
    settle.reap

    expect(desk.feed).to have_received(:ended)
  end

  it "closes the Started stage at once when the plan is set aside for something other than the file" do
    runner.set_aside.hold(plan, "start failed: no worktree")
    desk.running << crashed
    settle.reap

    expect(OpenLanes::Plans::PlanState.for(plan.feature.path).stages.last)
      .to include("handed_back" => true, "status" => "Interrupted")
  end

  it "remembers the round when writing Interrupted raises, and writes it on the next reap" do
    runner.set_aside.hold(plan, "start failed: no worktree")
    desk.running << crashed
    allow(desk).to receive(:stage!).and_raise(Errno::EACCES, "state.json")
    settle.reap
    allow(desk).to receive(:stage!).and_call_original
    allow(runner.set_aside).to receive(:holds?).and_return(false)
    settle.reap

    expect(OpenLanes::Plans::PlanState.for(plan.feature.path).stages.last)
      .to include("handed_back" => true, "status" => "Interrupted")
  end

  it "puts the shelf back when closing it after a repair still cannot write" do
    File.write(File.join(plan.feature.path, "state.json"), "{ nope")
    desk.running << crashed
    settle.reap
    File.write(File.join(plan.feature.path, "state.json"), "{}\n")
    allow(desk).to receive(:stage!).and_raise(Errno::EACCES, "state.json")
    settle.reap
    allow(desk).to receive(:stage!).and_call_original
    settle.reap

    expect(OpenLanes::Plans::PlanState.for(plan.feature.path).stages.last)
      .to include("handed_back" => true)
  end

  it "makes a failed attempt of a job whose thread raised, and keeps its row on the screen" do
    desk.running << crashed
    settle.reap
    attempt = desk.attempts.first
    expect([desk.running, attempt.ok, attempt.note, desk.recent.first[:row].state]).to eq([[], false, "boom", :failed])
  end

  it "records the crashed round as Interrupted, so the agent may run it again" do
    desk.running << crashed
    settle.reap
    expect(desk.history[["001.00", coder.name]]).to eq([{ state: :building, status: "Interrupted", round: 1 }])
  end

  it "drops the model labels a review round's replacements used" do
    replacing = Class.new(HeldExecutor) { def end_replacements(_ordinal) = nil }.new(traces)
    allow(runner).to receive(:executor).and_return(replacing)
    desk.models[["001.00", "staff-reviewer"]] = "opus"
    settle.end_replacements("001.00")
    expect(desk.models).to be_empty
  end
end
