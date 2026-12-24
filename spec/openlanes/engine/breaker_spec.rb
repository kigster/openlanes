# frozen_string_literal: true

RSpec.describe OpenLanes::Engine::Breaker do
  subject(:breaker) { described_class.new(clock:) }

  let(:clock) { OpenLanes::Clock::Fake.new(now: Time.utc(2026, 11, 30, 9)) }
  let(:logged) { [] }

  before { allow(OpenLanes::UI).to receive(:log) { |message, **fields| logged << [message, fields] } }

  it "pauses starts until the wait is over, without naming a plan as capped" do
    entry = breaker.trip(Errno::ENOSPC.new("state.json"), %w[001.00 002.00])

    aggregate_failures do
      expect(breaker).to be_paused
      expect(breaker).to be_open
      expect(entry.retry_at).to eq(clock.now + 30)
      expect(breaker.reason).to include("starts paused").and include("retried in 30s")
      expect(logged.first.first).to include("engine-wide fault").and include("no plan was capped")
    end
  end

  it "lets a start through after the wait, and closes once a start succeeds" do
    breaker.trip(Errno::ENOSPC.new("disk"), %w[001.00])
    clock.advance(30)

    aggregate_failures do
      expect(breaker).not_to be_paused
      expect(breaker).to be_open
      breaker.clear
      expect(breaker).not_to be_open
      expect(logged.last.first).to eq("engine-wide fault cleared: starts resume")
    end
  end

  it "waits twice as long after each trip of the same fault" do
    waits = Array.new(4) do
      breaker.trip(Errno::ENOSPC.new("disk"), %w[001.00])
      (breaker.entry.retry_at - clock.now).tap { clock.advance(600) }
    end

    expect(waits).to eq([30, 60, 120, 120])
  end

  it "treats two worktree errors that name different folders as the same fault" do
    expect(described_class.key(OpenLanes::Error.new("could not create a worktree for kig/001.00 at /tmp/a")))
      .to eq(described_class.key(OpenLanes::Error.new("could not create a worktree for kig/002.00 at /tmp/b")))
  end

  it "keys and briefs an error whose message is not valid UTF-8 without raising" do
    error = OpenLanes::Error.new("could not create a worktree \xFF at /tmp/a".b)

    aggregate_failures do
      expect { described_class.key(error) }.not_to raise_error
      expect { breaker.trip(error, %w[001.00]) }.not_to raise_error
      expect(breaker).to be_open
    end
  end
end
