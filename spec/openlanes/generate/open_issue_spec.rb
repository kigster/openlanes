# frozen_string_literal: true

RSpec.describe OpenLanes::Generate::OpenIssue do
  subject(:issue) do
    described_class.new(reference: "#12",
      title: title,
      body: body,
      url: "https://github.com/example/repo/issues/12")
  end

  let(:title) { "Rule: taxes & credits" }
  let(:body) { "Credits reduce tax owed.\n" }
  let(:meta) { OpenLanes::Frontmatter.split(issue.seed).first }
  let(:text) { OpenLanes::Frontmatter.split(issue.seed).last }
  let(:source_line) { "Generated from #12, \"#{title}\": https://github.com/example/repo/issues/12" }

  its(:to_s) { is_expected.to eq("#12 Rule: taxes & credits") }

  describe "#seed" do
    # A title with a colon is still one YAML string, so `create --from` never
    # reads broken frontmatter.
    it { expect(meta).to eq("title" => "Rule: taxes & credits") }
    it { expect(text).to include("Credits reduce tax owed.") }
    it { expect(text).to include(source_line) }

    context "with an empty body" do
      let(:body) { "  " }

      it { expect(text.strip).to eq(source_line) }
    end

    context "with a sentence for a title" do
      let(:title) { "One unreadable plan crashes the engine loop until the supervisor gives up" }

      it { expect(meta["title"]).to eq("One unreadable plan crashes the engine") }
      it { expect(text).to include(source_line) }
    end
  end
end
