# frozen_string_literal: true

require "open3"

RSpec.describe OpenLanes::Setup::ConfigMove do
  subject(:move) { described_class.new(root:) }

  let(:root) { File.realpath(Dir.mktmpdir("openlanes-config-move")) }
  let(:legacy) { File.join(root, OpenLanes::Project::LEGACY_FILE) }
  let(:target) { File.join(root, OpenLanes::Project::FILE) }

  def git(*)
    Open3.capture2e("git",
      "-C",
      root,
      "-c",
      "commit.gpgsign=false",
      "-c",
      "user.name=Test",
      "-c",
      "user.email=test@example.com",
      *).first
  end

  before do
    git("init", "-q", "-b", "main")
    File.write(legacy, "jobs: 2\n")
    git("add", ".")
    git("commit", "-qm", "seed")
  end

  after { FileUtils.rm_rf(root) }

  it "previews under dry_run and changes nothing" do
    expect([move.call(dry_run: true).moves, File.exist?(legacy), File.exist?(target)]).to eq([[[legacy, target]], true, false])
  end

  it "moves with git mv, so history follows the file" do
    move.call
    expect(git("status", "--short")).to include("R  .openlanes.yml -> .openlanes/config.yml")
    git("commit", "-qm", "move")
    expect(git("log", "--follow", "--format=%s", "--", ".openlanes/config.yml").split).to eq(%w[move seed])
  end

  it "has nothing to move once moved" do
    move.call
    expect(move.call).to be_empty
  end

  # `.openlanes.yml` as v3.1.0's `init` wrote it: see config/legacy_spec.rb.
  context "with a file v3.1.0's init wrote, which the current schema refuses" do
    let(:written) { File.read(File.expand_path("../../fixtures/legacy_config/v3.1.0-init-flags.yml", __dir__)) }

    before do
      File.write(legacy, written)
      git("commit", "-qam", "as v3.1.0 wrote it")
    end

    it "previews the move and the rewrite, and changes nothing" do
      outcome = move.call(dry_run: true)
      expect([outcome.moves, outcome.rewrites.map(&:to_s), outcome.path, File.read(legacy), File.exist?(target)])
        .to eq([[[legacy, target]], ["lane: plan as starts: planning"], target, written, false])
    end

    it "moves it and rewrites lane: as starts:, every other line untouched" do
      outcome = move.call
      expect([outcome.rewrites.map(&:to_s), File.read(target), File.exist?(legacy)])
        .to eq([["lane: plan as starts: planning"], written.sub("lane: plan", "starts: planning"), false])
    end

    it "leaves a file every command now reads without a notice" do
      move.call
      OpenLanes::Project.reset_notices!
      expect { expect(OpenLanes::Config.load(root)).to have_attributes(project: "Corner Shop", starts: :planning, jobs: 4) }
        .not_to output.to_stderr
    end

    it "still moves by git mv, the rewrite left beside it for review" do
      move.call
      expect(git("status", "--short")).to include(".openlanes.yml -> .openlanes/config.yml")
    end

    it "rewrites a file already moved by hand, where it stands" do
      FileUtils.mkdir_p(File.dirname(target))
      File.rename(legacy, target)
      outcome = move.call
      expect([outcome.moves, outcome.rewrites.map(&:to_s), File.read(target)])
        .to eq([[], ["lane: plan as starts: planning"], written.sub("lane: plan", "starts: planning")])
    end

    # The move used to land first and the write fail after it, with no
    # word about the move.
    it "changes nothing when the file cannot be written, and says how to finish" do
      File.chmod(0o444, legacy)
      expect { move.call }.to raise_error(OpenLanes::Error, /cannot be written.*nothing was rewritten or moved.*openlanes config move/)
      expect([File.read(legacy), File.exist?(target), git("status", "--short")]).to eq([written, false, ""])
    end

    it "says what landed when the rewrite is made and the move is refused" do
      FileUtils.mkdir_p(File.dirname(target))
      File.chmod(0o555, File.dirname(target))
      expect { move.call }
        .to raise_error(OpenLanes::Error, /could not be moved.*rewrote lane: plan as starts: planning.*openlanes config move/)
      expect([File.read(legacy), File.exist?(target)]).to eq([written.sub("lane: plan", "starts: planning"), false])
    ensure
      File.chmod(0o755, File.dirname(target))
    end

    it "finishes on the next run, with nothing left to rewrite" do
      File.write(legacy, written.sub("lane: plan", "starts: planning"))
      outcome = move.call
      expect([outcome.moves, outcome.rewrites, File.exist?(legacy)]).to eq([[[legacy, target]], [], false])
    end

    it "moves nothing when the old key cannot be rewritten where it stands" do
      File.write(legacy, "{project: l1, lane: full}\n")
      expect { move.call }.to raise_error(OpenLanes::Error, /by hand/)
      expect([File.exist?(legacy), File.exist?(target)]).to eq([true, false])
    end
  end

  it "moves a file the schema refuses for another reason, leaving the reader to say why" do
    File.write(legacy, "no_such_key: 1\n")
    expect([move.call.moves, File.read(target)]).to eq([[[legacy, target]], "no_such_key: 1\n"])
  end

  it "refuses when the destination exists" do
    FileUtils.mkdir_p(File.dirname(target))
    File.write(target, "jobs: 3\n")
    expect { move.call }.to raise_error(OpenLanes::Error, /both .*config\.yml and .*\.openlanes\.yml/)
  end

  # Each of these used to pass the preview and then fail, or half-succeed,
  # in the move itself, so every one is asked under a dry run as well.
  context "when the move cannot be made" do
    # @return [Array<String, Array>] the refusal's message under a dry run and without, or what the call returned
    def refusals
      [true, false].map do |dry_run|
        move.call(dry_run:)
      rescue OpenLanes::Error => e
        e.message
      end
    end

    it "refuses when .openlanes is a regular file, which mkdir would trip over" do
      File.write(File.join(root, OpenLanes::Project::DIR), "x")
      expect(refusals).to all(include('.openlanes is a file, not a folder'))
      expect(File.read(legacy)).to eq("jobs: 2\n")
    end

    it "refuses when the destination is a directory, saying so" do
      FileUtils.mkdir_p(target)
      expect(refusals).to all(include('config.yml is a directory'))
      expect(File.read(legacy)).to eq("jobs: 2\n")
    end

    it "refuses a symlinked source, which would be left pointing at nothing" do
      File.rename(legacy, File.join(root, "real.yml"))
      File.symlink("real.yml", legacy)
      expect(refusals).to all(include('is a symbolic link'))
      expect([File.symlink?(legacy), File.exist?(target)]).to eq([true, false])
    end

    it "refuses a dangling symlink too" do
      File.delete(legacy)
      File.symlink("gone.yml", legacy)
      expect { move.call }.to raise_error(OpenLanes::Error, /is a symbolic link/)
    end
  end
end
