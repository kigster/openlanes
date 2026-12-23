# frozen_string_literal: true

RSpec.describe OpenLanes::Engine::Dispatcher::Desk::Rounds do
  subject(:rounds) { described_class.new(registers) }

  let(:registers) { OpenLanes::Engine::Dispatcher::Desk::Registers.fresh }

  it "keeps one entry per round, the outcome overwriting the Started" do
    rounds.remember("001.00", "coder", :building, "Started", 1)
    rounds.remember("001.00", "coder", :building, "Completed", 1)
    expect(registers.history[%w[001.00 coder]]).to eq([{ state: :building, status: "Completed", round: 1 }])
  end

  it "hands back only an interrupted round" do
    rounds.remember("001.00", "coder", :building, "Interrupted", 1)
    expect([rounds.resume("001.00", "coder"), rounds.resume("001.00", "coder")]).to eq([true, false])
  end

  it "hands back only Blocked rounds on a plan, and that it finished" do
    rounds.remember("001.00", "coder", :new, "Blocked", 1)
    rounds.remember("001.00", "coder", :new, "Interrupted", 2)
    rounds.remember("002.00", "coder", :new, "Blocked", 1)
    registers.finished_plans << "001.00"
    rounds.forget_blocked("001.00")

    expect([registers.history[%w[001.00 coder]], registers.history[%w[002.00 coder]], registers.finished_plans])
      .to eq([[{ state: :new, status: "Interrupted", round: 2 }], [{ state: :new, status: "Blocked", round: 1 }], []])
  end

  it "forgets every agent's rounds on one plan, and that it finished" do
    rounds.remember("001.00", "coder", :building, "Completed", 1)
    rounds.remember("001.00", "reviewer", :in_review, "Completed", 1)
    rounds.remember("002.00", "coder", :building, "Completed", 1)
    registers.finished_plans << "001.00"
    rounds.forget_plan("001.00")

    expect([registers.history.keys, registers.finished_plans]).to eq([[%w[002.00 coder]], []])
  end

  it "builds fresh registers that no two desks share" do
    other = OpenLanes::Engine::Dispatcher::Desk::Registers.fresh
    registers.running << :job
    expect(other.running).to be_empty
  end

  it "defaults every optional setup field" do
    setup = OpenLanes::Engine::Dispatcher::Desk::Setup.new(runner: :runner)
    expect([setup.state, setup.rounds, setup.stay, setup.budget]).to eq([nil, nil, false, nil])
  end
end
