# frozen_string_literal: true

# Real folders in a temp `.plans`: the numbers a generated plan takes, and the
# record that keeps a second run from making it twice, are both on disk.
RSpec.describe OpenLanes::Generate::Generator, :tree do
  subject(:results) { described_class.new(tree:, dry_run:).call(issues) }

  let(:tree) { OpenLanes::Plans.tree(plans_root) }
  let(:dry_run) { false }
  let(:issues) { [issue(7, "Add a CSV export"), issue(9, "Import bank statements")] }
  # A fresh tree: the one the generator read has memoized its folders.
  let(:folders) { OpenLanes::Plans.tree(plans_root).everything.features.map { File.basename(it.path) } }

  def issue(number, title, body: "As a user I want #{title.downcase}.")
    OpenLanes::Generate::OpenIssue.new(reference: "##{number}",
      title:,
      body:,
      url: "https://github.com/example/repo/issues/#{number}")
  end

  def spec_of(folder) = File.read(File.join(plans_root, folder, "spec.md"))

  def meta_of(folder) = OpenLanes::Frontmatter.split(spec_of(folder)).first

  context "with plans already here" do
    before do
      plans do |t|
        t.plan "001.00", :new, "first", files: { "spec.md" => spec_body }
        t.plan "004.00", :new, "fourth", files: { "spec.md" => spec_body }
      end
    end

    it "appends after the highest plan, in the order the issues came" do
      results
      expect(folders).to include(a_string_starting_with("005.00").and(ending_with("add-a-csv-export")),
        a_string_starting_with("006.00").and(ending_with("import-bank-statements")))
    end

    it "leaves the plans that were there alone" do
      results
      expect(folders).to include(a_string_starting_with("001.00"), a_string_starting_with("004.00"))
    end

    it { expect(results.map(&:outcome)).to eq(%i[created created]) }

    it "claims the issue in the spec's frontmatter, by url and by reference" do
      created = results.first.detail
      expect(meta_of(created).slice("issue", "issue-key"))
        .to eq("issue" => "https://github.com/example/repo/issues/7", "issue-key" => "#7")
    end

    it "opens the spec with the issue's own words" do
      expect(spec_of(results.first.detail)).to include("As a user I want add a csv export.")
    end
  end

  context "when run a second time" do
    before { described_class.new(tree: OpenLanes::Plans.tree(plans_root)).call(issues) }

    it "creates nothing new" do
      expect(results.map(&:outcome)).to eq(%i[known known])
    end

    it "keeps one plan per issue" do
      results
      expect(folders.size).to eq(2)
    end
  end

  context "when a plan was imported into Linear" do
    let(:issues) do
      [OpenLanes::Generate::OpenIssue.new(reference: "TAX-41",
        title: "Schedule K-1",
        body: "",
        url: "https://linear.app/acme/issue/TAX-41")]
    end

    before do
      record = OpenLanes::Linear::Issues.render(team: "TAX",
        project: nil,
        issues: [
          OpenLanes::Linear::Issue.new(unit: "PLAN",
            identifier: "TAX-41",
            url: nil,
            title: "Schedule K-1",
            state: "Backlog",
            digest: "abcd1234")
        ])
      plans { |t| t.plan "001.00", :new, "schedule-k1", files: { "spec.md" => spec_body, "linear.md" => record } }
    end

    it "knows it by its identifier and leaves it alone" do
      expect(results.map(&:outcome)).to eq(%i[known])
    end
  end

  # Linear urls carry the title, so a renamed issue arrives with a new url;
  # the reference it was claimed by has not changed.
  context "when a Linear issue was renamed since its plan was made" do
    let(:issues) do
      [OpenLanes::Generate::OpenIssue.new(reference: "TAX-41",
        title: "Schedule K-1 for partners",
        body: "",
        url: "https://linear.app/acme/issue/TAX-41/schedule-k-1-for-partners")]
    end

    before do
      spec = "---\nissue: https://linear.app/acme/issue/TAX-41/schedule-k-1\nissue-key: TAX-41\n---\n\n#{spec_body}"
      plans { |t| t.plan "001.00", :new, "schedule-k1", files: { "spec.md" => spec } }
    end

    it { expect(results.map(&:outcome)).to eq(%i[known]) }
  end

  context "when the plan for an issue was abandoned" do
    before do
      spec = "---\nissue: https://github.com/example/repo/issues/7\n---\n\n#{spec_body}"
      plans do |t|
        t.plan "001.00",
          :abandoned,
          "add-a-csv-export",
          under: "abandoned",
          files: { "spec.md" => spec, "abandoned-reason.md" => "# Abandoned\n\nNot needed." }
      end
    end

    it "still counts as answered" do
      expect(results.map(&:outcome)).to eq(%i[known created])
    end
  end

  context "with an issue the tracker gave no url" do
    let(:issues) { [OpenLanes::Generate::OpenIssue.new(reference: "#5", title: "No url", body: "", url: "")] }

    it { expect(results.map(&:outcome)).to eq(%i[failed]) }
  end

  context "when creating a plan raises" do
    before do
      calls = 0
      allow(OpenLanes::Lifecycle).to receive(:create_plan).and_wrap_original do |original, **kwargs|
        calls += 1
        raise Errno::EACCES, kwargs[:dir] if calls == 1

        original.call(**kwargs)
      end
    end

    it "fails that issue and carries on with the rest" do
      expect(results.map(&:outcome)).to eq(%i[failed created])
    end

    it { expect(results.first.detail).to include("Errno::EACCES") }
  end

  # A plan that cannot show its claim would be appended again next run.
  context "when the claim cannot be read back" do
    before { allow(OpenLanes::Generate::Known).to receive(:claimed_by?).and_return(false) }

    it { expect(results.map(&:outcome)).to eq(%i[failed failed]) }

    it { expect(results.first.detail).to include("could not record the issue", "issue: https://github.com/example/repo/issues/7") }
  end

  context "with a dry run" do
    let(:dry_run) { true }

    it { expect(results.map(&:outcome)).to eq(%i[pending pending]) }

    it "creates nothing" do
      results
      expect(folders).to be_empty
    end
  end

  context "with a title that makes no folder name" do
    let(:issues) { [issue(3, "!!!"), issue(4, "Real work")] }

    it "reports the failure and carries on with the rest" do
      expect(results.map(&:outcome)).to eq(%i[failed created])
    end

    it { expect(results.first.detail).to include("Could not create the plan") }
  end

  describe OpenLanes::Generate::Generator::Result do
    subject(:row) { described_class.new(issue: issue(7, "X"), outcome: :created, detail: "005.00━━⚪━━❯x").to_row }

    it { is_expected.to eq("created\t#7\thttps://github.com/example/repo/issues/7\t005.00━━⚪━━❯x") }
  end
end
