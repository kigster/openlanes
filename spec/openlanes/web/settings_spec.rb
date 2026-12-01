# frozen_string_literal: true

require "digest"
require "tmpdir"

RSpec.describe OpenLanes::Web::Settings do
  let(:root) { Dir.mktmpdir("settings") }
  let(:file) { File.join(root, OpenLanes::Config::FILE) }

  before { FileUtils.mkdir_p(File.dirname(file)) }
  after { FileUtils.rm_rf(root) }

  describe ".read" do
    it "answers the schema, the keys in Config::KEYS order, the file's values and the defaults" do
      File.write(file, "jobs: 3\nmerge:\n  by: human\n")
      view = described_class.read(root)

      expect(view.schema).to eq(OpenLanes::Config::Schema.document)
      expect(view.keys).to eq(OpenLanes::Config::KEYS)
      expect(view.values).to eq("jobs" => 3, "merge" => { "by" => "human" })
      expect(view.defaults).to eq(OpenLanes::Config::Schema.defaults)
      expect(view.etag).to eq(Digest::SHA256.hexdigest("jobs: 3\nmerge:\n  by: human\n"))
      expect(view.to_json_hash.keys).to eq(%i[schema keys values defaults etag branch file])
    end

    it "carries one schema node per command, for the commands sub-panes" do
      commands = described_class.read(root).schema.dig("properties", "commands", "properties")
      expect(commands).to include("run")
    end

    it "reads a missing file as empty, and its etag as that of nothing" do
      view = described_class.read(root)
      expect(view.values).to eq({})
      expect(view.etag).to eq(Digest::SHA256.hexdigest(""))
      expect(view.branch).to be_nil
    end

    it "reads a file that is not a mapping, or not YAML, as empty" do
      File.write(file, "- one\n")
      expect(described_class.read(root).values).to eq({})
      File.write(file, "jobs: [\n")
      expect(described_class.read(root).values).to eq({})
    end

    context "when the project still has the legacy file" do
      let(:legacy) { File.join(root, OpenLanes::Project::LEGACY_FILE) }

      around do |example|
        OpenLanes::Project.reset_notices!
        example.run
      ensure
        OpenLanes::Project.reset_notices!
      end

      it "reads the legacy file, values and etag" do
        File.write(legacy, "jobs: 5\n")
        view = nil
        expect { view = described_class.read(root) }.to output(/config move/).to_stderr
        expect([described_class.file(root), view.file, view.values, view.etag])
          .to eq([OpenLanes::Project::LEGACY_FILE, OpenLanes::Project::LEGACY_FILE, { "jobs" => 5 }, Digest::SHA256.hexdigest("jobs: 5\n")])
      end

      it "falls back to the new file when both are present, leaving the refusal to Config" do
        File.write(legacy, "jobs: 5\n")
        File.write(file, "jobs: 3\n")
        expect([described_class.file(root), described_class.read(root).values])
          .to eq([OpenLanes::Config::FILE, { "jobs" => 3 }])
      end
    end

    it "names the branch the checkout is on" do
      system("git", "init", "-q", "--initial-branch=main", root, out: File::NULL, err: File::NULL)
      expect(described_class.read(root).branch).to eq("main")
    end
  end

  # Issue #306: the page read the file raw, so on a file v3.1.0's `init`
  # wrote it showed `starts` unset while the engine read `building`.
  describe "a file v3.1.0's init wrote" do
    around do |example|
      OpenLanes::Project.reset_notices!
      example.run
    ensure
      OpenLanes::Project.reset_notices!
    end

    it "is read as the engine reads it, lane: as starts:" do
      File.write(file, "project: l1\nlane: quick\n")
      expect(described_class.read(root).values).to eq("project" => "l1", "starts" => "building")
    end

    it "reads and validates a key this release added beside the old one" do
      File.write(file, "lane: quick\ndefault_branch: trunk\n")
      values = described_class.read(root).values
      expect([values, described_class.validate(values)]).to eq([{ "starts" => "building", "default_branch" => "trunk" }, []])
    end

    it "shows a lane it cannot read as the file has it, for the save to refuse" do
      File.write(file, "lane: slow\n")
      expect(described_class.read(root).values).to eq("lane" => "slow")
    end

    it "validates what the page sends back" do
      File.write(file, "project: l1\nlane: quick\n")
      expect { expect(described_class.validate(described_class.read(root).values)).to eq([]) }.not_to output.to_stderr
    end

    it "answers a problem, never an exception, for both spellings at once" do
      problems = nil
      expect { problems = described_class.validate({ "lane" => "quick", "starts" => "building" }) }.not_to raise_error
      expect(problems.map(&:to_json_hash)).to all(include(path: ["lane"], message: /\S/))
    end
  end

  describe ".validate" do
    # On a key the schema does not know, json_schemer's error carries
    # `false` where a schema would be, and reading its description raised
    # TypeError: a 500 where the page expected the field to mark.
    it "answers a problem, never an exception, for a key nobody knows" do
      problems = nil
      expect { problems = described_class.validate({ "wibble" => 1 }) }.not_to raise_error
      expect(problems.map(&:path)).to eq([%w[wibble]])
    end

    it "accepts what Config.parse accepts, unset spelled any way" do
      expect(described_class.validate({ "jobs" => 2, "project" => "", "merge" => { "by" => nil } })).to eq([])
    end

    it "places a schema refusal on its key path" do
      problems = described_class.validate({ "merge" => { "by" => "robot" } })
      expect(problems.map(&:path)).to eq([%w[merge by]])
      expect(problems.first.message).to match(/\S/)
    end

    it "says a refused pattern in the key's own words, not the regex" do
      problem = described_class.validate({ "events" => { "dir" => "events.log" } }).first
      expect(problem.to_json_hash).to eq(path: %w[events dir], message: "\"events.log\" is not accepted here: An absolute path; null is under $XDG_STATE_HOME")
    end

    it "places a parser refusal on the key it names" do
      problems = described_class.validate({ "jobs" => 0 })
      expect(problems.map(&:path)).to eq([["jobs"]])
    end

    it "keeps a refusal that names no key, on the whole file" do
      problem = described_class.parser_problem(".openlanes/config.yml: expected a mapping of settings at the top")
      expect(problem.to_json_hash).to eq(path: [], message: "expected a mapping of settings at the top")
    end
  end
end
