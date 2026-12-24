# frozen_string_literal: true

# Issue 305: the plans a run steps around, and what brings each one back.
RSpec.describe OpenLanes::Engine::SetAside, :tree do
  subject(:set_aside) { described_class.new(clock:) }

  let(:clock) { OpenLanes::Clock::Fake.new(now: Time.utc(2026, 11, 30, 9)) }
  let(:tree) { OpenLanes::Plans::Tree.new(dir: plans_root) }
  let(:plan) { tree.reload.find(OpenLanes::Plans::Ordinal.parse("001.00")) }
  let(:other) { tree.reload.find(OpenLanes::Plans::Ordinal.parse("002.00")) }
  let(:state_file) { File.join(plan.feature.path, "state.json") }
  let(:logged) { [] }

  before do
    plans do |t|
      t.plan "001.00", :new, "broken-one", files: { "spec.md" => spec_body }
      t.plan "002.00", :new, "healthy-one", files: { "spec.md" => spec_body }
    end
    allow(OpenLanes::UI).to receive(:log) { |message, **fields| logged << [message, fields] }
  end

  describe "a plan whose state.json cannot be read" do
    before { File.write(state_file, "{ nope") }

    it "is held, and a plan beside it is not" do
      expect([set_aside.holds?(plan), set_aside.holds?(other)]).to eq([true, false])
    end

    it "is said once, however often it is asked about" do
      3.times { set_aside.holds?(plan) }

      expect(logged.map(&:first)).to contain_exactly(a_string_matching(/\Aset aside after an error: state\.json is not valid JSON.*repair the file/))
    end

    it "is listed with what to do, and no time to wait for" do
      set_aside.holds?(plan)

      expect(set_aside.entries.map { [it.ordinal, it.retry_at, it.to_s] })
        .to eq([["001.00", nil, "001.00 (#{set_aside.entries.first.reason}; #{described_class::REPAIR})"]])
    end

    it "comes back when the file reads again, and says so" do
      set_aside.holds?(plan)
      File.write(state_file, "{}\n")

      aggregate_failures do
        expect(set_aside.holds?(plan)).to be(false)
        expect(set_aside.entries).to be_empty
        expect(logged.last).to eq(["back in play: its state.json reads again", { plan: "001.00" }])
      end
    end

    it "is said again when the file changes and still cannot be read" do
      set_aside.holds?(plan)
      File.write(state_file, "<<<<<<< HEAD and more of it")
      set_aside.holds?(plan)

      expect(logged.size).to eq(2)
    end

    it "is not judged by a copy of the plan from before a rename, whose folder is gone" do
      set_aside.holds?(plan)
      stale = instance_double(OpenLanes::Plans::Subject,
        feature: instance_double(OpenLanes::Plans::Feature, ordinal: plan.feature.ordinal, path: "#{plan.feature.path}-renamed"))

      expect(set_aside.holds?(stale)).to be(true)
    end

    it "knows the folder as the one that is unreadable" do
      expect([set_aside.unreadable?(plan.feature.path), set_aside.unreadable?(other.feature.path)]).to eq([true, false])
    end

    it "drops the entry when the folder is gone, without treating a stale rename path as gone" do
      set_aside.holds?(plan)
      stale = instance_double(OpenLanes::Plans::Subject,
        feature: instance_double(OpenLanes::Plans::Feature, ordinal: plan.feature.ordinal, path: "#{plan.feature.path}-renamed"))
      set_aside.begin_tick([plan, other])
      still = set_aside.holds?(stale)
      FileUtils.rm_rf(plan.feature.path)
      set_aside.begin_tick([other])

      expect([still, set_aside.entries]).to eq([true, []])
    end

    it "keeps a remembered shelf while the folder is still in the tree, and drops it once it is gone" do
      set_aside.remember_shelf(plan.feature.ordinal, "researcher", 1)
      set_aside.begin_tick([plan, other])
      kept = set_aside.take_shelves(plan.feature.ordinal)
      set_aside.remember_shelf(plan.feature.ordinal, "researcher", 1)
      FileUtils.rm_rf(plan.feature.path)
      set_aside.begin_tick([other])

      expect([kept, set_aside.take_shelves(plan.feature.ordinal)]).to eq([[{ ordinal: "001.00", agent: "researcher", round: 1 }], []])
    end
  end

  it "does not take a path that is no plan folder for an unreadable plan" do
    expect(set_aside.unreadable?(Dir.tmpdir)).to be(false)
  end

  describe "a state.json whose mode changes after a readable look" do
    before { File.write(state_file, "{}\n") }
    after { File.chmod(0o644, state_file) if File.file?(state_file) }

    it "sets the plan aside when chmod 000 follows a cached readable verdict" do
      expect(set_aside.holds?(plan)).to be(false)
      File.chmod(0o000, state_file)

      expect(set_aside.holds?(plan)).to be(true)
    end

    it "takes the plan back when chmod restores a file it had set aside for mode 000" do
      File.chmod(0o000, state_file)
      set_aside.holds?(plan)
      File.chmod(0o644, state_file)

      expect(set_aside.holds?(plan)).to be(false)
    end
  end

  describe "a plan held after something else raised" do
    it "is held until its wait is over" do
      entry = set_aside.hold(plan, "start failed: no worktree")

      aggregate_failures do
        expect(entry.to_s).to eq("001.00 (start failed: no worktree; tried again in 30s)")
        expect(set_aside.holds?(plan)).to be(true)
        clock.advance(30)
        expect(set_aside.holds?(plan)).to be(false)
      end
    end

    it "waits twice as long after each failure in a row, up to the cap a failed start has" do
      waits = Array.new(5) { set_aside.hold(plan, "again").retry_at - clock.now }

      expect(waits).to eq([30, 60, 120, 120, 120])
    end

    it "starts from the shortest wait again once the plan has started" do
      2.times { set_aside.hold(plan, "again") }
      set_aside.forget("001.00")

      aggregate_failures do
        expect(set_aside.holds?(plan)).to be(false)
        expect(set_aside.hold(plan, "again").retry_at - clock.now).to eq(30)
      end
    end

    it "drops a cached in-scope answer when the plan is held later in the same tick" do
      set_aside.begin_tick([plan, other])
      expect(set_aside.holds?(plan)).to be(false)
      set_aside.hold(plan, "start failed")

      expect(set_aside.holds?(plan)).to be(true)
    end

    it "drops a cached held answer when the plan is forgotten later in the same tick" do
      set_aside.begin_tick([plan, other])
      set_aside.hold(plan, "start failed")
      expect(set_aside.holds?(plan)).to be(true)
      set_aside.forget("001.00")

      expect(set_aside.holds?(plan)).to be(false)
    end

    it "drops out of the list when its wait is over" do
      set_aside.hold(other, "start failed")
      set_aside.hold(plan, "start failed")
      listed = set_aside.entries.map(&:ordinal)
      clock.advance(30)

      expect([listed, set_aside.entries]).to eq([%w[001.00 002.00], []])
    end
  end
end
