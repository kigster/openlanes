# frozen_string_literal: true

RSpec.describe OpenLanes::Generate::Sources do
  describe ".build" do
    it "builds the GitHub source" do
      github = instance_double(OpenLanes::Vcs::GitHub)
      OpenLanes::Container.stub("github", github)

      expect(OpenLanes::Generate.source("github-issues")).to be_a(described_class::GitHubIssues)
    end

    it "builds the Linear source for a team" do
      expect(OpenLanes::Generate.source("linear", team: "tax")).to be_a(described_class::LinearIssues)
    end

    it "refuses an unknown source and names the known ones" do
      expect { OpenLanes::Generate.source("jira") }
        .to raise_error(OpenLanes::Error, /"jira" is not a source.*github-issues, linear/)
    end
  end

  describe described_class::GitHubIssues do
    subject(:source) { described_class.new(limit: 5, github:) }

    let(:github) { instance_double(OpenLanes::Vcs::GitHub) }

    before do
      allow(github).to receive(:open_issues).with(limit: 5).and_return(
        [{ "number" => 7, "title" => "Add a CSV export", "body" => nil, "url" => "https://github.com/e/r/issues/7" }]
      )
    end

    its(:label) { is_expected.to eq("GitHub issues") }

    it "turns each row into an open issue" do
      expect(source.issues).to eq([
                                    OpenLanes::Generate::OpenIssue.new(reference: "#7",
                                      title: "Add a CSV export",
                                      body: "",
                                      url: "https://github.com/e/r/issues/7")
                                  ])
    end
  end

  describe described_class::LinearIssues do
    subject(:source) { described_class.new(team: "tax", limit: 9, api:) }

    let(:api) { instance_double(OpenLanes::Linear::API) }

    before do
      allow(api).to receive(:team).with("TAX").and_return({ id: "team-1" })
      allow(api).to receive(:open_issues).with("team-1", first: 9).and_return(
        [{ "identifier" => "TAX-41", "title" => "Schedule K-1", "description" => "Partnership income.",
          "url" => "https://linear.app/acme/issue/TAX-41" }]
      )
    end

    its(:label) { is_expected.to eq("TAX issues in Linear") }

    it "turns each node into an open issue" do
      expect(source.issues.map(&:to_h)).to eq([
                                                { reference: "TAX-41", title: "Schedule K-1", body: "Partnership income.",
                                                 url: "https://linear.app/acme/issue/TAX-41" }
                                              ])
    end

    it "refuses to start without a team, before reaching for a token" do
      expect { described_class.new(team: nil) }.to raise_error(OpenLanes::Error, /needs the team.*--team/)
    end

    it "refuses a malformed team key" do
      expect { described_class.new(team: "not a key") }.to raise_error(OpenLanes::Error, /not a Linear team key/)
    end
  end
end
