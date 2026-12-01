# frozen_string_literal: true

require_relative "round_engine_context"

# Issue 305: one plan that raised took the whole loop down, the supervisor
# restarted it into the same raise, and after three crashes gave up with the
# page still up and no engine behind it. Here plan 001.00 is the broken one
# and 002.00 the healthy one, in one run.
RSpec.describe OpenLanes::Engine::Dispatcher, :tree do
  include_context "with a restartable engine"

  let(:agent_front) { "handles: [new]\nadvances_to: researched\nrounds: 3\nadapter: claude\nledger: [spec.md]" }
  let(:stamp) { "2026-10-13 09:00:00 AM PDT" }
  let(:logged) { [] }
  # Researches and signs as an agent would, so the folder earns its move.
  let(:executor) do
    lambda { |agent, subject, round: 1, **|
      told << "#{subject.feature.ordinal}/#{round}"
      file = File.join(subject.feature.path, "spec.md")
      File.write(file, "\n## Research\n\nNothing stands in the way.\n", mode: "a")
      %w[Started Completed].each do |status|
        OpenLanes::Plans::Ledger.append(file, "> [#{stamp}] [ agent: #{agent.name}   status: #{status}, round #{round} ]")
      end
      OpenLanes::Execution::Executor::Result.new(ok: true, note: "completed", up: 1, down: 1, subagents: 0, delegated: 0, seconds: 0.1)
    }
  end
  let(:broken) { folder }
  let(:state_file) { File.join(broken, "state.json") }
  let(:conflicted) { "<<<<<<< HEAD\n{\"stages\": []}\n=======\n{\"stages\": [1]}\n>>>>>>> theirs\n" }

  before do
    plans do |t|
      t.plan "001.00", :new, "broken-one", files: { "spec.md" => spec_body }
      t.plan "002.00", :new, "healthy-one", files: { "spec.md" => spec_body }
    end
    allow(OpenLanes::UI).to receive(:log) { |message, **fields| logged << [message, fields] }
  end

  def status_of(ordinal) = tree.reload.find(OpenLanes::Plans::Ordinal.parse(ordinal)).status.key

  def lines = logged.map(&:first)

  # A staying engine, as `openlanes start` runs it, ticked by hand.
  def staying
    runner = OpenLanes::Engine::Runner.new(tree:, executor:, agents:, isolation: :shared, jobs: 1, sleeper: ->(_) {}, extensions:)
    described_class.new(runner:, sleeper: ->(_) {}, stay: true, rescan: 1, extensions:)
  end

  def tick_until(dispatcher, limit: 200)
    limit.times do
      dispatcher.tick
      dispatcher.running.each { it.thread&.join(2) }
      return true if yield
    end
    false
  end

  context "when one plan's state.json is left with a rebase's conflict markers" do
    before { File.write(state_file, conflicted) }

    it "finishes the healthy plan and ends the run without raising" do
      expect { engine }.not_to raise_error

      aggregate_failures do
        expect(status_of("002.00")).to eq(:researched)
        expect(status_of("001.00")).to eq(:new)
        expect(told).to eq(["002.00/1"])
      end
    end

    it "reports the unreadable file for that plan, with what to do about it" do
      engine

      message, fields = logged.find { |text, _| text.include?("set aside") }
      aggregate_failures do
        expect(message).to include("state.json is not valid JSON").and include("repair the file")
        expect(fields).to include(plan: "001.00", level: :error)
      end
    end

    it "never rewrites or removes the unreadable file" do
      engine

      expect(File.read(state_file)).to eq(conflicted)
    end

    it "does not stop a second engine start either, as the supervisor's restart would be" do
      engine

      expect { engine }.not_to raise_error
    end

    it "names the plan in the idle line of a staying run" do
      dispatcher = staying
      tick_until(dispatcher) { status_of("002.00") == :researched }
      3.times { dispatcher.tick }

      expect(lines.grep(/\Aidle:/).last).to include("set aside: 001.00").and include("state.json is not valid JSON")
    end

    it "picks the plan up again once a person has repaired the file" do
      dispatcher = staying
      tick_until(dispatcher) { status_of("002.00") == :researched }
      File.write(state_file, "{}\n")

      expect(tick_until(dispatcher) { status_of("001.00") == :researched }).to be(true)
    end
  end

  context "when the file goes bad under a running engine" do
    it "keeps ticking, and moves the other plan" do
      dispatcher = staying
      File.write(state_file, conflicted)

      aggregate_failures do
        expect(tick_until(dispatcher) { status_of("002.00") == :researched }).to be(true)
        expect(status_of("001.00")).to eq(:new)
      end
    end
  end

  context "when a plan's state.json goes bad while its agent runs" do
    let(:healthy_executor) { executor }
    let(:spoiling) do
      lambda { |agent, subject, **options|
        healthy_executor.call(agent, subject, **options).tap do
          File.write(File.join(subject.feature.path, "state.json"), conflicted) if subject.feature.ordinal.to_s == "001.00"
        end
      }
    end

    it "lets the round go unsettled, which frees its slot for the other plan" do
      runner = OpenLanes::Engine::Runner.new(tree:, executor: spoiling, agents:, isolation: :shared, jobs: 1, sleeper: ->(_) {}, extensions:)
      attempts = runner.call

      aggregate_failures do
        expect(status_of("002.00")).to eq(:researched)
        expect(lines).to include("round not settled: the plan is set aside")
        expect(attempts.map { [it.ordinal.to_s, it.ok] }).to include(["001.00", false], ["002.00", true])
        expect(File.read(File.join(broken, "state.json"))).to eq(conflicted)
      end
    end
  end

  context "when a plan's start raises, as `git worktree add` does for a branch checked out elsewhere" do
    let(:failure) { OpenLanes::Error.new("could not create a worktree for kig/001.00 at /tmp/gone") }

    def refusing_runner
      OpenLanes::Engine::Runner.new(tree:, executor:, agents:, isolation: :shared, jobs: 1, sleeper: ->(_) {}, extensions:).tap do |runner|
        prepare = runner.method(:prepare)
        allow(runner).to receive(:prepare) do |agent, subject, round, **options|
          raise failure if subject.feature.ordinal.to_s == "001.00"

          prepare.call(agent, subject, round, **options)
        end
      end
    end

    def stages_of(ordinal) = OpenLanes::Plans::PlanState.for(tree.reload.find(OpenLanes::Plans::Ordinal.parse(ordinal)).feature.path).stages

    it "finishes the healthy plan" do
      refusing_runner.call

      expect(status_of("002.00")).to eq(:researched)
    end

    it "writes the start as a failed start with the reason, and leaves the plan where it was" do
      refusing_runner.call

      aggregate_failures do
        expect(stages_of("001.00").last.values_at("agent", "status")).to eq(["researcher", OpenLanes::Plans::PlanState::FAILED_START])
        expect(stages_of("001.00").last["note"]).to include("could not create a worktree")
        expect(status_of("001.00")).to eq(:new)
      end
    end

    it "stops trying at the failed-start cap and asks a person, with the reason on the card" do
      dispatcher = described_class.new(runner: refusing_runner, sleeper: ->(_) {}, stay: true, rescan: 1, extensions:)
      tick_until(dispatcher, limit: 400) do
        clock.advance(600)
        !OpenLanes::Plans::PlanState.for(broken).extensions.empty?
      end
      subject = tree.reload.find(OpenLanes::Plans::Ordinal.parse("001.00"))
      card = OpenLanes::Engine::Extensions.questions(subject, OpenLanes::Plans::PlanState.for(broken)).first

      aggregate_failures do
        expect(stages_of("001.00").count { it["status"] == OpenLanes::Plans::PlanState::FAILED_START }).to eq(3)
        expect(card[:heading]).to eq("researcher keeps failing to start")
        expect(card[:body]).to include("could not create a worktree")
      end
    end

    it "gives the plan's holds back, so the next try is not refused by its own lock" do
      refusing_runner.call

      expect(Dir.children(broken)).not_to include(OpenLanes::Plans::Lock::FILENAME)
    end
  end

  context "when the engine's own code is wrong, which is no plan's doing" do
    it "still raises, so the bug is not papered over" do
      runner = OpenLanes::Engine::Runner.new(tree:, executor:, agents:, isolation: :shared, jobs: 1, sleeper: ->(_) {}, extensions:)
      allow(runner).to receive(:prepare).and_raise(NoMethodError, "undefined method 'oops' for nil")

      expect { runner.call }.to raise_error(NoMethodError, /oops/)
    end

    it "logs the backtrace before the loop dies" do
      runner = OpenLanes::Engine::Runner.new(tree:, executor:, agents:, isolation: :shared, jobs: 1, sleeper: ->(_) {}, extensions:)
      allow(runner).to receive(:prepare).and_raise(NoMethodError, "undefined method 'oops' for nil")
      runner.call
    rescue NoMethodError
      message, fields = logged.find { |text, _| text.include?("engine loop died") }

      aggregate_failures do
        expect(message).to include("NoMethodError").and include("oops")
        expect(fields[:backtrace]).to be_an(Array).and(satisfy { !it.empty? })
        expect(fields[:level]).to eq(:fatal)
      end
    end
  end
end
