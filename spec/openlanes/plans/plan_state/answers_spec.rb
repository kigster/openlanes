# frozen_string_literal: true

RSpec.describe OpenLanes::Plans::PlanState::Answers, :tree do
  subject(:section) { described_class.new(document) }

  let(:document) { OpenLanes::Plans::PlanState::Document.new(dir: folder) }
  let(:folder) do
    path = nil
    plans { |t| path = t.plan "001.00", :building, "work", files: { "spec.md" => "# Work\n" } }
    path
  end
  let(:at) { Time.utc(2026, 11, 17, 9, 0, 0) }

  let(:entry) { OpenLanes::Plans::Journal::Entry.new(kind: "question", text: "Which?", ref: "B1", answer: "a") }

  it "writes an answer once" do
    expect([section.answer!("a", entry), section.answer!("a", entry)]).to eq([entry, nil])
  end

  it "names whoever blocked last, by stage or signature" do
    document.update do |data|
      data["stages"] << { "agent" => "early", "status" => "Blocked", "finished_at" => at.iso8601 }
      data["signatures"] << { "agent" => "late", "status" => "Blocked", "at" => (at + 1).iso8601 }
    end
    expect(section.blocked_by).to eq("late")
  end

  describe "#open_block" do
    def sign(time) = document.update { it["signatures"] << { "agent" => "backend-coder", "status" => "Blocked", "at" => time.iso8601 } }

    def start(time) = document.update { it["stages"] << { "agent" => "backend-coder", "status" => "Started", "started_at" => time.iso8601 } }

    it "is the latest Blocked signature while no round has started since" do
      start(at - 60)
      sign(at)
      sign(at + 30)
      document.update { it["stages"] << { "agent" => "curator", "status" => "pending" } }

      expect(section.open_block).to include("at" => (at + 30).iso8601)
    end

    # Issue 300: answered, back at work, then blocked again by nobody's
    # signature. The old one is not the open block's.
    it "is nil once a round started after that signature" do
      sign(at)
      start(at + 3600)

      expect(section.open_block).to be_nil
    end

    # A drain starts no round, so nothing else on record says the block it
    # retired is closed: the plan may sit idle for weeks before a block
    # nobody signs stops it again.
    it "is nil once a drain retired the block that signature opened" do
      sign(at)
      section.unblocked!(at + 3600)

      expect(section.open_block).to be_nil
    end

    it "is a signature made after the last drain" do
      sign(at)
      section.unblocked!(at + 3600)
      sign(at + 7200)

      expect(section.open_block).to include("at" => (at + 7200).iso8601)
    end

    it "is nil for a plan nobody ever signed Blocked" do
      document.update { it["signatures"] << { "agent" => "planner", "status" => "Completed", "at" => at.iso8601 } }

      expect(section.open_block).to be_nil
    end
  end
end
