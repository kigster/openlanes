# frozen_string_literal: true

RSpec.describe OpenLanes::Engine::Arbitration::CapNotes do
  subject(:notes) { described_class.new(rejections) }

  let(:at) { Time.new(2026, 9, 4, 11, 30) }
  let(:rejections) { signed.map { |by, note| OpenLanes::Arbitration::Counter::Rejection.new(at:, by:, note:) } }
  let(:signed) do
    [["staff-reviewer", "rejected 1/2"],
     ["openlanes", "sent back: #7 CI is red; signed by harness"]]
  end

  it "tells the arbitrator each counted rejection, with who signed it" do
    expect(notes.brief).to eq(<<~TEXT.strip)
      Counted toward the cap, oldest first:
      - 2026-09-04 11:30 staff-reviewer: rejected 1/2
      - 2026-09-04 11:30 openlanes: sent back: #7 CI is red; signed by harness
    TEXT
  end

  it "tells the person what to do about red CI" do
    expect(notes.grounds).to include("- 2026-09-04 11:30 openlanes: sent back: #7 CI is red; signed by harness", "Read the failing check")
  end

  context "when verification sent it back for a missing coverage: section" do
    let(:signed) { Array.new(2) { ["verifier", OpenLanes::Arbitration::Counter.sent_back(OpenLanes::Engine::Verification::Outcome::SETUP)] } }

    # The section to write was only in the pull request comment and the
    # builders' mail; the person asked at the cap was told to go and read.
    it "shows the section to write, once, in both shapes" do
      aggregate_failures do
        expect(notes.grounds).to include("Add a `coverage:` section to `.openlanes/config.yml`", "report_command:", "format: lcov")
        expect(notes.grounds.scan("report_command:").size).to eq(1)
        expect(notes.grounds).not_to include("Read the failing check")
      end
    end
  end

  context "when the causes were a rebase conflict and evidence that could not be pushed" do
    let(:signed) do
      [["openlanes", "sent back: PR #2 no longer rebases onto main: conflicts in lib/a.rb; signed by harness"],
       ["verifier", "sent back: Verified, but final.png never reached the pull request, so it carries no evidence: push refused; signed by harness"]]
    end

    it "says what to do about each" do
      expect(notes.grounds).to include("rebase and resolve", "a stray file or a refused push")
    end
  end
end
