# frozen_string_literal: true

require_relative "../../live/live_context"

# Issue 301: the asker's Blocked round was forgiven only by an ok in-engine
# drain. `openlanes unblock` from another terminal, deleting blocked.md, or
# a drain that retired the file and then came back not-ok left the engine
# idle with history still ending in Blocked until it restarted.
RSpec.describe "a plan unblocked outside the engine drain", :tree do
  include_context "with a live run"

  let(:stamp) { "2026-10-13 09:00:00 AM PDT" }
  let(:calls) { [] }
  let(:notes) { [] }
  let(:rescan) { 3 }
  let(:runner) do
    OpenLanes::Engine::Runner.new(tree:, executor:, agents:, isolation: :shared, claims:, sleeper: ->(_) {})
  end
  let(:dispatcher) do
    OpenLanes::Engine::Dispatcher.new(runner:, sleeper:, stay: true, rescan:, rounds: 1)
  end
  let(:script) { ->(_) {} }
  let(:ticks) { [] }
  let(:sleeper) do
    lambda { |seconds|
      ticks << seconds
      script.call(ticks.size)
      OpenLanes::Execution::Control.quit! if ticks.size > 80
      Thread.pass
    }
  end
  let(:behaviour) { ->(_agent, _subject, _round) {} }
  let(:executor) do
    lambda { |agent, subject, round: 1, **|
      calls << agent.name
      file = File.join(subject.feature.path, agent.ledger.first)
      OpenLanes::Plans::Ledger.append(file, "> [#{stamp}] [ agent: #{agent.name}   status: Started, round #{round} ]")
      outcome = behaviour.call(agent, subject, round)
      OpenLanes::Plans::Ledger.append(file, "> [#{stamp}] [ agent: #{agent.name}   status: #{outcome}, round #{round} ]") if outcome
      ok = agent.name != "unblocker" || notes.empty?
      OpenLanes::Execution::Executor::Result.new(ok:, note: ok ? "completed" : notes.first, up: 1, down: 1, subagents: 0, delegated: 0, seconds: 0.1)
    }
  end

  def status_of(ordinal) = tree.reload.find(OpenLanes::Plans::Ordinal.parse(ordinal)).status.key

  def run_until_stopped
    dispatcher.run
  end

  def research(subject)
    File.write(File.join(subject.feature.path, "spec.md"), "#{spec_body}\n## Research\n\nFound.\n")
    "Completed"
  end

  def block_on(subject)
    File.write(File.join(subject.feature.path, "blocked.md"), "## B1 Which vendor\n\nOurs or theirs?\n")
    "Blocked"
  end

  def drain_beside(ordinal)
    fresh = OpenLanes::Plans::Tree.new(dir: plans_root)
    subject = fresh.find(ordinal)
    File.write(File.join(subject.feature.path, "blocked.md"), "#{subject.read("blocked.md")}\n## A1\n\nOurs.\n")
    outside_unblocker(fresh).call([subject])
  end

  def outside_unblocker(fresh)
    OpenLanes::Lifecycle::Unblocker.new(tree: fresh,
      agent: OpenLanes::Agents::Registry.new.find("unblocker"),
      executor: lambda { |_agent, plan, **|
        File.delete(File.join(plan.feature.path, "blocked.md"))
        [true, "completed"]
      },
      commit: true)
  end

  before { allow(OpenLanes::UI).to receive(:log) }

  after { OpenLanes::Execution::Control.reset! }

  describe "Lifecycle::Unblocker running beside a live dispatcher" do
    let(:agents) { OpenLanes::Agents::Registry.new.only("researcher") }
    let(:seen) { {} }
    let(:behaviour) do
      lambda { |agent, subject, _round|
        next unless agent.name == "researcher"

        calls.count("researcher") == 1 ? block_on(subject) : research(subject)
      }
    end
    let(:script) do
      lambda { |_|
        if !seen[:unblocked] && dispatcher.running.empty? && calls.include?("researcher") && status_of("001.00") == :blocked
          seen[:unblocked] = true
          drain_beside("001.00")
        end
        OpenLanes::Execution::Control.quit! if calls.count("researcher") >= 2 && dispatcher.running.empty?
      }
    end

    before do
      plans { |t| t.plan "001.00", :new, "asked", files: { "spec.md" => spec_body } }
      run_until_stopped
    end

    it "starts the asker again without restarting the engine" do
      aggregate_failures do
        expect(calls).to eq(%w[researcher researcher])
        expect(status_of("001.00")).to eq(:researched)
        expect(ticks.size).to be < 80
      end
    end
  end

  describe "an in-engine drain that retires blocked.md and then comes back not-ok" do
    let(:agents) { OpenLanes::Agents::Registry.new.only("researcher", "unblocker") }
    let(:notes) { ["HEAD moved"] }
    let(:seen) { {} }
    let(:behaviour) do
      lambda { |agent, subject, _round|
        case agent.name
        when "unblocker"
          File.delete(File.join(subject.feature.path, "blocked.md"))
          nil
        when "researcher"
          calls.count("researcher") == 1 ? block_on(subject) : research(subject)
        end
      }
    end
    let(:script) do
      lambda { |_|
        if !seen[:answered] && dispatcher.running.empty? && status_of("001.00") == :blocked
          seen[:answered] = true
          path = File.join(tree.reload.find("001.00").feature.path, "blocked.md")
          File.write(path, "#{File.read(path)}\n## A1\n\nOurs.\n")
        end
        OpenLanes::Execution::Control.quit! if calls.count("researcher") >= 2 && dispatcher.running.empty?
      }
    end

    before do
      plans { |t| t.plan "001.00", :new, "asked", files: { "spec.md" => spec_body } }
      run_until_stopped
    end

    it "still starts the asker again, and names the drain's failure" do
      aggregate_failures do
        expect(calls).to eq(%w[researcher unblocker researcher])
        expect(status_of("001.00")).to eq(:researched)
        expect(OpenLanes::UI).to have_received(:log).with("unblock failed: HEAD moved", level: :warn, plan: "001.00")
      end
    end
  end
end
