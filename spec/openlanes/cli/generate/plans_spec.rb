# frozen_string_literal: true

# `generate plans` writes plan folders, so the examples pin the refusals as
# firmly as the creations: a missing team, an unreadable tracker and a plan
# that could not be made each exit non-zero with the reason on STDERR.
RSpec.describe OpenLanes::CLI::Generate::Plans, :tree do
  subject(:command) { described_class.new }

  let(:github) { instance_double(OpenLanes::Vcs::GitHub) }
  let(:rows) do
    [{ "number" => 7, "title" => "Add a CSV export", "body" => "Export every plan.", "url" => "https://github.com/e/r/issues/7" }]
  end

  before do
    OpenLanes::Container.stub("github", github)
    allow(github).to receive(:open_issues).and_return(rows)
  end

  def run(**)
    out = CapturedStream.new
    err = CapturedStream.new
    status = capturing(out, err) { command.call(dir: plans_root, limit: 200, **) }
    [strip_ansi(out.string), strip_ansi(err.string), status]
  end

  # @return [Integer] the exit status: 0 unless the command exited
  def capturing(out, err)
    original = [$stdout, $stderr]
    $stdout, $stderr = out, err
    yield
    0
  rescue SystemExit => e
    e.status
  ensure
    $stdout, $stderr = original
  end

  def folders = Dir.children(plans_root).grep(/\A\d{3}\.\d{2}/)

  it "appends a plan and prints one row per issue" do
    out, err, status = run(source: "github-issues")

    expect([out, status]).to match([a_string_starting_with("created\t#7\thttps://github.com/e/r/issues/7\t000.00"), 0])
    expect(unwrapped(err)).to include("Appended 1 plan from GitHub issues")
  end

  it "previews with -n and writes nothing" do
    out, err, = run(source: "github-issues", dry_run: true)

    expect([out, folders]).to eq(["pending\t#7\thttps://github.com/e/r/issues/7\t\n", []])
    expect(unwrapped(err)).to include("1 plan pending")
  end

  it "says so when every issue already has a plan" do
    run(source: "github-issues")
    _out, err, status = run(source: "github-issues")

    expect([unwrapped(err), status]).to match([a_string_including("already has a plan"), 0])
  end

  it "prints only rows with --quiet" do
    _out, err, = run(source: "github-issues", quiet: true)

    expect(err).to be_empty
  end

  it "refuses --source linear without a team, as a usage error" do
    _out, err, status = run(source: "linear")

    expect([unwrapped(err), status]).to match([a_string_including("--team"), 64])
  end

  it "reports a tracker it cannot read as a service failure" do
    allow(github).to receive(:open_issues).and_raise(OpenLanes::Error, "gh is not signed in")
    _out, err, status = run(source: "github-issues")

    expect([unwrapped(err), status]).to match([a_string_including("Could not read GitHub issues", "gh is not signed in"), 69])
  end

  context "when an issue makes no folder name" do
    let(:rows) { [{ "number" => 3, "title" => "!!!", "body" => "", "url" => "https://github.com/e/r/issues/3" }] }

    it "creates the rest, then exits 65" do
      out, err, status = run(source: "github-issues")

      expect([out, status]).to match([a_string_starting_with("failed\t#3"), 65])
      expect(unwrapped(err)).to include("1 of the plans could not be created")
    end
  end
end
