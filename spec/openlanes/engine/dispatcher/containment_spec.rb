# frozen_string_literal: true

require_relative "desk_context"

# Issue 305: the loop's one barrier, asked directly. What it does to a whole
# run is in `dispatcher_containment_spec.rb`.
RSpec.describe OpenLanes::Engine::Dispatcher::Containment, :tree do
  subject(:containment) { desk.containment }

  include_context "with a dispatcher desk"

  let(:logged) { [] }
  let(:stages) { OpenLanes::Plans::PlanState.for(plan.feature.path).stages }
  let(:unreadable) { OpenLanes::Plans::PlanState::Unreadable.new(plan.feature.path, "is not valid JSON: nope") }

  before { allow(OpenLanes::UI).to receive(:log) { |message, **fields| logged << [message, fields] } }

  def attempt(error = nil, **, &work)
    work ||= -> { raise error }
    containment.plan(plan, during: "start", **, &work)
  end

  describe "#plan" do
    it "answers what the work answered" do
      expect(attempt { :started }).to eq(:started)
    end

    it "answers nil for a plan that raised, and sets it aside" do
      result = attempt(OpenLanes::Error.new("could not create a worktree\nwith more below"))

      aggregate_failures do
        expect(result).to be_nil
        expect(runner.set_aside.entries.map(&:reason)).to eq(["start failed: could not create a worktree"])
        expect(desk.refusals).to include("001.00")
      end
    end

    it "logs it as an error, with the plan, the class and where it came from" do
      attempt(OpenLanes::Error.new("could not create a worktree\nwith more below"))
      message, fields = logged.last

      aggregate_failures do
        expect(message).to start_with("set aside after an error: start failed: could not create a worktree").and end_with("tried again in 30s")
        expect(fields).to include(level: :error, plan: "001.00", error: "OpenLanes::Error", agent: nil)
        expect(fields[:backtrace].first).to include(__FILE__)
      end
    end

    it "trips the breaker for a full disk, without capping the plan" do
      attempt(Errno::ENOSPC.new("state.json"))

      aggregate_failures do
        expect(runner.breaker).to be_open
        expect(runner.set_aside.entries).to be_empty
        expect(logged.map(&:first).grep(/engine-wide fault/).first).to include("Errno::ENOSPC")
      end
    end

    it "contains a JSON generator error, as when a note is not valid UTF-8" do
      attempt(JSON::GeneratorError.new("invalid utf-8"))

      expect(runner.set_aside.holds?(plan)).to be(true)
    end

    it "clears the breaker once a start succeeds" do
      runner.breaker.trip(Errno::ENOSPC.new("disk"), %w[001.00])
      attempt { true }

      expect(runner.breaker).not_to be_open
    end

    it "does not clear the breaker when the start did not happen" do
      runner.breaker.trip(Errno::ENOSPC.new("disk"), %w[001.00])
      attempt { false }

      expect(runner.breaker).to be_open
    end

    it "does not work a plan that is already set aside" do
      attempt(OpenLanes::Error.new("no"))

      expect(attempt { raise "never reached" }).to be_nil
    end

    it "writes a failed start for the agent that was being started, which spends no round" do
      attempt(OpenLanes::Error.new("could not create a worktree"), agent: coder)

      aggregate_failures do
        expect(stages.last.values_at("agent", "status", "state", "round", "note"))
          .to eq(["backend-coder", "Failed start", "building", 1, "failed start: could not create a worktree"])
        expect(desk.failed_start_hold(plan, coder)).to eq(:backing_off)
        expect(desk.next_round(plan, coder)).to eq(1)
      end
    end

    it "says so when the failed start cannot be written, and still sets the plan aside" do
      allow(desk).to receive(:next_round).and_raise(unreadable)
      attempt(OpenLanes::Error.new("no"), agent: coder)

      aggregate_failures do
        expect(logged.map(&:first)).to include(a_string_starting_with("failed start not written: "))
        expect(runner.set_aside.holds?(plan)).to be(true)
      end
    end

    it "leaves the plan in play when the caller has its own way on" do
      result = attempt(OpenLanes::Error.new("no worktree"), hold: false)

      aggregate_failures do
        expect(result).to be_nil
        expect(runner.set_aside.entries).to be_empty
        expect(logged.last.first).to eq("left in play after an error: start failed: no worktree")
      end
    end

    it "lets the engine's own mistakes through", :aggregate_failures do
      expect { attempt(NoMethodError.new("undefined method 'oops' for nil")) }.to raise_error(NoMethodError)
      expect { attempt(TypeError.new("no implicit conversion")) }.to raise_error(TypeError)
      expect(runner.set_aside.entries).to be_empty
    end

    it "lets a lost Redis through, which is the whole run's and has its own handler" do
      expect { attempt(OpenLanes::Live::Unavailable.new("redis is gone")) }.to raise_error(OpenLanes::Live::Unavailable)
    end

    it "trips the breaker when the same error hits two plans in one pass, without capping either" do
      building("002.00", "second")
      other = tree.reload.subjects.find { it.feature.ordinal.to_s == "002.00" }
      containment.begin_pass
      [plan, other].each do |subject|
        containment.plan(subject, during: "start") do
          raise OpenLanes::Error, "could not create a worktree for kig/#{subject.feature.ordinal} at /tmp/x"
        end
      end
      containment.end_pass

      aggregate_failures do
        expect(runner.breaker).to be_open
        expect(runner.set_aside.entries).to be_empty
        expect(logged.map(&:first).grep(/engine-wide fault/)).not_to be_empty
      end
    end
  end

  describe "#step" do
    before { File.write(File.join(plan.feature.path, "state.json"), "{ nope") }

    it "ends the part, not the loop, when a set-aside plan's file was read anyway" do
      expect { containment.step(:look) { raise unreadable } }.not_to raise_error
    end

    it "says so once per part, not on every tick" do
      3.times { containment.step(:look) { raise unreadable } }

      expect(logged.map(&:first).grep(/cut short/)).to eq(["look cut short this tick: state.json is not valid JSON: nope"])
    end

    it "raises what names a folder that is no plan of this run" do
      stray = OpenLanes::Plans::PlanState::Unreadable.new(Dir.tmpdir, "is not valid JSON")

      expect { containment.step(:look) { raise stray } }.to raise_error(OpenLanes::Plans::PlanState::Unreadable)
    end

    it "raises anything else, which is not known to be one plan's" do
      expect { containment.step(:look) { raise OpenLanes::Error, "the whole tree is gone" } }.to raise_error(OpenLanes::Error)
    end
  end

  describe "#aside?" do
    it "is false for a running job on a healthy plan" do
      expect(containment.aside?(job_for(plan, coder))).to be(false)
    end

    it "is true once the job's plan is set aside" do
      runner.set_aside.hold(plan, "start failed")

      expect(containment.aside?(job_for(plan, coder))).to be(true)
    end
  end

  it "writes the whole backtrace when the loop dies" do
    error = RuntimeError.new("out of ideas\nand more")
    error.set_backtrace(%w[a.rb:1 b.rb:2])
    containment.died(error)

    expect(logged.last).to eq(["engine loop died: RuntimeError: out of ideas", { level: :fatal, backtrace: %w[a.rb:1 b.rb:2] }])
  end

  it "scrubs invalid UTF-8 in a dying error so the fatal line itself cannot raise" do
    error = RuntimeError.new("out of ideas \xFF\nand more".b)
    error.set_backtrace(%w[a.rb:1])

    expect { containment.died(error) }.not_to raise_error
    expect(logged.last.first).to start_with("engine loop died: RuntimeError:")
  end

  it "contains a raised error whose message is not valid UTF-8" do
    expect { attempt(OpenLanes::Error.new("could not start \xFF".b)) }.not_to raise_error
    expect(runner.set_aside.holds?(plan)).to be(true)
  end
end
