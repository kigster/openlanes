# frozen_string_literal: true

# The `gh issue list` contract `generate plans --source github-issues` reads.
RSpec.describe OpenLanes::Vcs::GitHub, "#open_issues" do
  subject(:issues) { described_class.new(command:).open_issues(limit: 5) }

  let(:command) { instance_double(TTY::Command) }
  let(:out) do
    JSON.generate([{ "number" => 9, "title" => "Later", "body" => "", "url" => "u9" },
                   { "number" => 2, "title" => "Earlier", "body" => "", "url" => "u2" }])
  end

  before { allow(command).to receive(:run).and_return(instance_double(TTY::Command::Result, out:)) }

  it "asks gh for the open issues and the four fields" do
    issues
    expect(command).to have_received(:run)
      .with("gh", "issue", "list", "--state", "open", "--limit", "5", "--json", "number,title,body,url")
  end

  it "returns them oldest first" do
    expect(issues.map { it["number"] }).to eq([2, 9])
  end

  context "when gh prints nothing" do
    let(:out) { "" }

    it { expect { issues }.to raise_error(OpenLanes::Error, /gh auth status/) }
  end

  context "when gh fails" do
    before do
      failure = TTY::Command::ExitError.new("gh issue list",
        instance_double(TTY::Command::Result, exit_status: 1, out: "", err: "no repo\n"))
      allow(command).to receive(:run).and_raise(failure)
    end

    it { expect { issues }.to raise_error(OpenLanes::Error, /could not list issues via `gh`/) }
  end

  context "when gh is not installed" do
    before { allow(command).to receive(:run).and_raise(Errno::ENOENT, "gh") }

    it { expect { issues }.to raise_error(OpenLanes::Error, /could not list issues via `gh`/) }
  end
end
