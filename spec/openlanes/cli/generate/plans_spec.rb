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

  context "when the tracker has no open issues" do
    let(:rows) { [] }

    it "says there is nothing to append" do
      out, err, status = run(source: "github-issues")

      expect([out, unwrapped(err), status]).to match(["", a_string_including("already has a plan"), 0])
    end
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

  context "when one issue makes no folder name" do
    let(:rows) do
      [{ "number" => 3, "title" => "!!!", "body" => "", "url" => "https://github.com/e/r/issues/3" },
       { "number" => 4, "title" => "Real work", "body" => "", "url" => "https://github.com/e/r/issues/4" }]
    end

    it "creates the rest, prints every row, then exits 65" do
      out, err, status = run(source: "github-issues")

      expect([out.lines.map { it.split("\t").first }, status]).to eq([%w[failed created], 65])
      expect(unwrapped(err)).to include("Appended 1 plan", "1 of 2 issues got no plan")
    end
  end

  # Every write failing is not "already has a plan", and not a tracker that
  # cannot be read: the issues were read, and the plans were refused.
  context "when every plan is refused" do
    before { allow(OpenLanes::Lifecycle).to receive(:create_plan).and_raise(Errno::EACCES, plans_root) }

    it "says no plan was made, not that every issue has one" do
      out, err, status = run(source: "github-issues")

      expect([out, status]).to match([a_string_starting_with("failed\t#7"), 65])
      expect(unwrapped(err)).not_to include("already has a plan", "Could not read")
    end
  end

  it "refuses a --limit that is not above zero" do
    _out, err, status = run(source: "github-issues", limit: "0")

    expect([unwrapped(err), status]).to match([a_string_including("--limit must be a whole number above zero"), 64])
  end

  it "refuses a --limit that is not a number" do
    _out, _err, status = run(source: "github-issues", limit: "abc")

    expect(status).to eq(64)
  end

  it "refuses --team with a source that has no teams" do
    _out, err, status = run(source: "github-issues", team: "TAX")

    expect([unwrapped(err), status]).to match([a_string_including("--source github-issues does not take one"), 64])
  end

  context "with --source linear" do
    let(:api) { instance_double(OpenLanes::Linear::API) }

    before do
      OpenLanes::Container.stub("linear", api)
      allow(api).to receive(:team).with("TAX").and_return({ id: "team-1" })
      allow(api).to receive(:open_issues).with("team-1", first: 200).and_return(
        [{ "identifier" => "TAX-41", "title" => "Schedule K-1", "description" => "Partnership income.",
          "url" => "https://linear.app/acme/issue/TAX-41/schedule-k-1" }]
      )
    end

    it "appends a plan for the team's open issue" do
      out, _err, status = run(source: "linear", team: "tax")

      expect([out, status]).to match([a_string_starting_with("created\tTAX-41\t"), 0])
    end
  end
end
