# frozen_string_literal: true

# The two fixtures are `.openlanes.yml` byte for byte as v3.1.0's `init`
# wrote it (`git show v3.1.0:lib/openlanes/cli/init/init.rb`, and
# `Config#to_yaml` at the same tag): `init -y --project l1`, and
# `init -y --project 'Corner Shop' --lane plan --no-frontend -j 4 --quality mvp`.
RSpec.describe OpenLanes::Config::Legacy do
  let(:fixtures) { File.expand_path("../../fixtures/legacy_config", __dir__) }
  let(:defaults) { File.read(File.join(fixtures, "v3.1.0-init-defaults.yml")) }
  let(:flags) { File.read(File.join(fixtures, "v3.1.0-init-flags.yml")) }
  let(:path) { "/project/.openlanes.yml" }

  around do |example|
    OpenLanes::Project.reset_notices!
    example.run
  ensure
    OpenLanes::Project.reset_notices!
  end

  def parse(text) = OpenLanes::Config.parse(text, path:)

  # @return [OpenLanes::Config] parsed with the notice swallowed
  def quietly(text)
    config = nil
    expect { config = parse(text) }.to output.to_stderr
    config
  end

  describe "reading a file v3.1.0's init wrote" do
    it "reads lane: full as starts: research" do
      expect(quietly(defaults)).to have_attributes(project: "l1", starts: :research)
    end

    it "reads every other key the file holds" do
      expect(quietly(flags))
        .to have_attributes(project: "Corner Shop", starts: :planning, frontend: false, jobs: 4, desired_codebase_quality: :mvp)
    end

    it "maps each lane to where its plans start" do
      starts = %w[full plan quick].map do |lane|
        OpenLanes::Project.reset_notices!
        quietly("lane: #{lane}\n").starts
      end
      expect(starts).to eq(%i[research planning building])
    end

    it "says what it read, and the command that rewrites it, once per process" do
      expect { 2.times { parse(defaults) } }
        .to output(/\A[^\n]*lane: full[^\n]*starts: research[^\n]*openlanes config move[^\n]*\n\z/).to_stderr
    end

    it "writes the file back with starts: and no lane:" do
      written = YAML.safe_load(quietly(defaults).to_yaml)
      expect([written["starts"], written.key?("lane")]).to eq(["research", false])
    end

    it "reads a key this release added beside the old one" do
      expect(quietly("project: l1\nlane: quick\ndefault_branch: trunk\n"))
        .to have_attributes(starts: :building, default_branch: "trunk")
    end

    it "reads the per-command spelling too" do
      config = quietly("commands:\n  create:\n    lane: quick\n")
      expect(config.for(:create)).to eq(starts: "building")
    end
  end

  describe "a file this release wrote" do
    it "is read without a word" do
      expect { parse("project: l1\nstarts: research\n") }.not_to output.to_stderr
    end
  end

  describe "what is still refused" do
    it "refuses a lane that never existed, naming the key to write and what it takes" do
      expect { parse("lane: slow\n") }
        .to raise_error(OpenLanes::Error,
          /#{Regexp.escape(path)}: lane: "slow" is not a lane; write starts: with one of research, planning, building/)
    end

    it "says the same of the per-command spelling, under its own name" do
      expect { parse("commands:\n  create:\n    lane: slow\n") }
        .to raise_error(OpenLanes::Error, /commands\.create\.lane: "slow" is not a lane; write commands\.create\.starts: with one of/)
    end

    it "refuses both spellings of the one setting" do
      expect { parse("lane: full\nstarts: building\n") }
        .to raise_error(OpenLanes::Error, /lane and starts are the same setting; keep starts/)
    end

    it "still refuses a key nobody ever wrote" do
      expect { parse("lanes: full\n") }.to raise_error(OpenLanes::Error, /unknown key lanes/)
    end
  end

  describe ".rewrite" do
    it "leaves a current file exactly as it is" do
      text = "project: l1\nstarts: research\n"
      expect(described_class.rewrite(text, path:)).to eq([text, []])
    end

    it "rewrites the one line, keeping every comment and every other line" do
      text = "# our project\nproject: l1\nlane: \"plan\"   # skip research\njobs: 4\n"
      rewritten, changes = described_class.rewrite(text, path:)
      expect(rewritten).to eq("# our project\nproject: l1\nstarts: \"planning\"   # skip research\njobs: 4\n")
      expect(changes.map(&:to_s)).to eq(["lane: plan as starts: planning"])
    end

    it "rewrites the per-command spelling where it stands" do
      rewritten, changes = described_class.rewrite("commands:\n  create:\n    lane: quick\n", path:)
      expect([rewritten, changes.map(&:to_s)])
        .to eq(["commands:\n  create:\n    starts: building\n", ["commands.create.lane: quick as commands.create.starts: building"]])
    end

    it "refuses a spelling it cannot rewrite in place, rather than guess" do
      expect { described_class.rewrite("{project: l1, lane: full}\n", path:) }
        .to raise_error(OpenLanes::Error, /lane: full.*by hand/)
    end

    # YAML reads the last of a repeated key and the first document only,
    # so rewriting every matching line would change lines nobody is told of.
    {
      "a repeated key"         => "lane: full\nproject: l1\nlane: quick\n",
      "a second YAML document" => "lane: full\n---\nlane: quick\n"
    }.each do |what, text|
      it "refuses #{what} rather than rewrite a line it does not report" do
        expect { described_class.rewrite(text, path:) }
          .to raise_error(OpenLanes::Error, /lane: is written on more lines than are read.*openlanes config move/)
      end
    end

    it "has one mapping, the plan model's" do
      expect(described_class::STARTS).to equal(OpenLanes::Plans::Spec::STARTS_FOR_LANE)
    end

    it "leaves a file that is not YAML for the reader to refuse" do
      text = "project: [\n"
      expect(described_class.rewrite(text, path:)).to eq([text, []])
    end
  end
end
