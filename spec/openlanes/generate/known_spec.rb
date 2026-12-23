# frozen_string_literal: true

# Known is the record that keeps a second generate from appending a plan for
# an issue one already stands for. The claim lives on disk: spec.md frontmatter,
# or linear.md. Silently dropping a claim is how a plan gets appended twice.
RSpec.describe OpenLanes::Generate::Known, :tree do
  subject(:known) { described_class.new(OpenLanes::Plans.tree(plans_root)) }

  def issue(reference, url)
    OpenLanes::Generate::OpenIssue.new(reference:, title: "X", body: "", url:)
  end

  def github(number) = issue("##{number}", "https://github.com/example/repo/issues/#{number}")

  def claim_spec(url:, key:)
    %(---\nissue: #{url}\nissue-key: "#{key}"\n---\n\n#{spec_body})
  end

  def plan_folder(files:)
    folder = nil
    plans { |t| folder = t.plan "001.00", :new, "claimed", files: }
    folder
  end

  describe ".spec_claims" do
    it "reads the url and the reference the spec recorded" do
      folder = plan_folder(files: { "spec.md" => claim_spec(url: github(7).url, key: "#7") })

      expect(described_class.spec_claims(folder)).to eq([github(7).url, "#7"])
    end

    it "claims nothing when spec.md is missing" do
      expect(described_class.spec_claims(plan_folder(files: {}))).to eq([])
    end

    it "omits a key the spec did not write" do
      folder = plan_folder(files: { "spec.md" => "---\nissue: #{github(7).url}\n---\n\n#{spec_body}" })

      expect(described_class.spec_claims(folder)).to eq([github(7).url])
    end

    # A broken claim that returned nothing without saying so would be appended
    # again on the next generate.
    it "warns and claims nothing when the frontmatter is not valid YAML" do
      folder = plan_folder(files: { "spec.md" => "---\nissue: [unclosed\n---\n\n#{spec_body}" })
      claims = nil
      _out, err, = CapturedStream.capture { claims = described_class.spec_claims(folder) }

      expect([claims, unwrapped(err)]).to match(
        [[], a_string_including("#{folder}/spec.md", "not valid YAML", "any issue it claims is not seen")]
      )
    end
  end

  describe ".claimed_by?" do
    let(:the_issue) { github(7) }

    it "is true only when the spec names both the url and the reference" do
      folder = plan_folder(files: { "spec.md" => claim_spec(url: the_issue.url, key: the_issue.reference) })

      expect(described_class.claimed_by?(folder, the_issue)).to be true
    end

    it "is false when the spec names only the url" do
      folder = plan_folder(files: { "spec.md" => "---\nissue: #{the_issue.url}\n---\n\n#{spec_body}" })

      expect(described_class.claimed_by?(folder, the_issue)).to be false
    end
  end

  describe "#include?" do
    it "knows an issue by the url its spec recorded" do
      plan_folder(files: { "spec.md" => "---\nissue: #{github(7).url}\n---\n\n#{spec_body}" })

      expect(known.include?(github(7))).to be true
    end

    it "knows a Linear issue by the url linear.md recorded" do
      record = OpenLanes::Linear::Issues.render(team: "TAX",
        project: nil,
        issues: [
          OpenLanes::Linear::Issue.new(unit: "PLAN",
            identifier: "TAX-41",
            url: "https://linear.app/acme/issue/TAX-41",
            title: "Schedule K-1",
            state: "Backlog",
            digest: "abcd1234")
        ])
      plan_folder(files: { "spec.md" => spec_body, "linear.md" => record })

      expect(known.include?(issue("OTHER", "https://linear.app/acme/issue/TAX-41"))).to be true
    end

    it "does not treat an unrelated issue as known" do
      plan_folder(files: { "spec.md" => claim_spec(url: github(7).url, key: "#7") })

      expect(known.include?(github(9))).to be false
    end
  end

  describe "#add" do
    it "remembers an issue a plan was just made for, without reading the disk again" do
      expect(known.include?(github(9))).to be false

      known.add(github(9))

      expect(known.include?(github(9))).to be true
    end
  end
end
