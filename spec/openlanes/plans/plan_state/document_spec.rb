# frozen_string_literal: true

RSpec.describe OpenLanes::Plans::PlanState::Document, :tree do
  subject(:document) { described_class.new(dir: folder) }

  let(:folder) do
    path = nil
    plans { |t| path = t.plan "001.00", :building, "work", files: { "spec.md" => "# Work\n" } }
    path
  end

  it "reads a skeleton, naming the plan, before anything is written" do
    expect(document.read.slice("version", "plan", "stages")).to eq("version" => 1,
      "plan" => { "ordinal" => "001.00", "slug" => "work" },
      "stages" => [])
  end

  it "refuses a file that is not JSON, naming it" do
    File.write(document.path, "{ nope")
    expect { document.read }.to raise_error(OpenLanes::Error, /state\.json is not valid JSON/)
  end

  # Issue 305: the engine's loop steps around the plan this names.
  it "names the plan folder of the file it could not parse" do
    File.write(document.path, "{ nope")
    expect { document.read }.to raise_error(OpenLanes::Plans::PlanState::Unreadable) { |error|
      expect([error.dir, error.reason]).to match([folder, a_string_starting_with("state.json is not valid JSON")])
    }
  end

  it "refuses a file it cannot open the same way" do
    File.write(document.path, "{}")
    File.chmod(0o000, document.path)
    expect { document.read }.to raise_error(OpenLanes::Plans::PlanState::Unreadable, /state\.json cannot be read/)
  end

  # Issue 305: valid JSON of the wrong shape used to crash Curating.snapshot
  # (`nil.select`) and then overwrite a non-Hash root as an empty document.
  {
    "null"           => "null",
    "an array"       => "[]",
    "a string"       => '"nope"',
    "stages: null"   => '{"stages": null}',
    "stages: {}"     => '{"stages": {}}',
    "stages: [1]"    => '{"stages": [1]}',
    "stages: [null]" => '{"stages": [null]}',
    "extensions: 5"  => '{"extensions": 5}',
    "signatures: 3"  => '{"signatures": 3}',
    "plan: 5"        => '{"plan": 5}'
  }.each do |name, body|
    it "refuses #{name} as unreadable, and never writes the file" do
      File.write(document.path, body)
      expect { document.read }.to raise_error(OpenLanes::Plans::PlanState::Unreadable)
      expect { document.update { it["state"] = "building" } }.to raise_error(OpenLanes::Plans::PlanState::Unreadable)
      expect(File.read(document.path)).to eq(body)
    end
  end

  it "refuses a directory sitting at the path" do
    FileUtils.rm_f(document.path)
    Dir.mkdir(document.path)
    expect { document.read }.to raise_error(OpenLanes::Plans::PlanState::Unreadable, /directory/)
  end

  it "refuses a file that is not valid UTF-8" do
    File.binwrite(document.path, "{\xFF}")
    expect { document.read }.to raise_error(OpenLanes::Plans::PlanState::Unreadable)
  end

  it "refuses a write that JSON cannot generate, without replacing the file" do
    document.update { it["state"] = "building" }
    before = File.read(document.path)
    expect { document.update { it["note"] = (+"\xFF").force_encoding("UTF-8") } }
      .to raise_error(OpenLanes::Plans::PlanState::Unreadable, /cannot be written/)
    expect(File.read(document.path)).to eq(before)
  end

  it "refuses a write the folder will not take, without replacing the file" do
    document.update { it["state"] = "building" }
    before = File.read(document.path)
    File.chmod(0o555, folder)
    expect { document.update { it["state"] = "researched" } }
      .to raise_error(OpenLanes::Plans::PlanState::Unreadable, /cannot be written/)
    expect(File.read(document.path)).to eq(before)
  ensure
    File.chmod(0o755, folder)
  end

  it "loses nothing when two threads update at once" do
    Array.new(2) { |i| Thread.new { 20.times { |n| document.update { it["stages"] << { "n" => "#{i}-#{n}" } } } } }.each(&:join)
    expect(document.read["stages"].size).to eq(40)
  end

  it "writes pretty JSON with a trailing newline, and leaves no temp file behind" do
    document.update { it["state"] = "building" }
    expect([File.read(document.path).end_with?("}\n"), Dir.glob("#{document.path}.*.tmp")]).to eq([true, []])
  end

  it "keeps one lock across a rename of the folder, since the key is the plan's number" do
    moved = folder.sub("work", "work-renamed")
    key = document.send(:lock_key)
    expect(described_class.new(dir: moved).send(:lock_key)).to eq(key)
  end

  it "reads the epoch for a time it cannot parse" do
    expect(described_class.parse_time("not a time")).to eq(Time.at(0))
  end
end
