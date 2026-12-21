# frozen_string_literal: true

# The one query `generate plans --source linear` sends.
RSpec.describe OpenLanes::Linear::API, "#open_issues" do
  subject(:issues) { described_class.new(transport:).open_issues("team-1", first: 3) }

  let(:sent) { [] }
  let(:transport) do
    lambda do |document, variables|
      sent << [document, variables]
      { "data" => { "team" => { "issues" => { "nodes" => [{ "identifier" => "TAX-1" }] } } } }
    end
  end

  it { is_expected.to eq([{ "identifier" => "TAX-1" }]) }

  it "sends the team and the limit" do
    issues
    expect(sent.first.last).to eq(teamId: "team-1", first: 3)
  end

  it "leaves out sub-issues and finished work" do
    issues
    expect(sent.first.first).to include("parent: { null: true }", 'nin: ["completed", "canceled"]')
  end
end
