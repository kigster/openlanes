# frozen_string_literal: true

# Issue #303: a unanimously passing review became Changes Requested because
# the harness rebased and pushed as it started a stage-2 reviewer, which
# restarted CI under a verdict given a minute later.
#
# A real Runner over a real `.plans` tree, under worktree isolation. The
# worktree and the publisher are doubles, so no git runs, and `main` has
# always moved: every refresh rebases, and every push it causes turns CI
# pending. GitHub is a double too, read through the real {Vcs::Review}.
RSpec.describe OpenLanes::Engine::Dispatcher, :tree do
  let(:tree) { OpenLanes::Plans::Tree.new(dir: plans_root) }
  let(:state) { OpenLanes::Engine::StateFile.new(path: OpenLanes::Engine::StateFile.for(tree)) }
  let(:stamp) { "2026-09-04 11:29:20 AM PDT" }
  let(:agents_dir) { File.join(File.dirname(plans_root), "reviewers") }
  let(:agents) { OpenLanes::Agents::Registry.new(dir: agents_dir) }
  # What CI says, what the pull request carries, and who has started: read
  # and written from the agents' threads, so each is made before a run.
  let(:ci) { { bucket: "pass" } }
  let(:labels) { [] }
  let(:pushes) { [] }
  let(:started) { [] }
  # What CI does while each reviewer reads, by name.
  let(:during) { { "staff-reviewer" => "pass" } }
  let(:github) { instance_double(OpenLanes::Vcs::GitHub) }
  let(:checkout) { instance_double(OpenLanes::Vcs::Worktree::Checkout, branch: "kig/001.00-judged", path: plans_root, dirty?: false) }
  let(:rebased) { OpenLanes::Vcs::Refresh::Outcome.new(kind: :rebased, base: "origin/main", commits: 1) }
  let(:worktree) { instance_double(OpenLanes::Vcs::Worktree, checkout_for: checkout, refresh: rebased, root: File.dirname(plans_root)) }
  let(:publisher) { instance_double(OpenLanes::Vcs::Publisher) }

  let(:limits) { OpenLanes::Engine::Extensions.new(stay: false, auto: false) }
  let(:wiring) do
    { tree:, agents:, isolation: :worktree, jobs: 2, worktree:, publisher:, state:, sleeper: ->(_) {}, extensions: limits, rounds: 1 }
  end

  def plan = tree.reload.find(OpenLanes::Plans::Ordinal.parse("001.00"))
  def plan_state = OpenLanes::Plans::PlanState.for(plan.feature.path)
  def verdict_of(checks) = OpenLanes::Vcs::CiGate.verdict(checks)

  def reviews
    OpenLanes::Engine::Reviews.new(agents:,
      review: OpenLanes::Vcs::Review.new(github:),
      builds: ->(_) { verdict_of(github.checks(number: 7, repo: nil)) })
  end

  # A new engine each time, as a restart is: nothing is carried in memory.
  def run = OpenLanes::Engine::Runner.new(**wiring, executor: reviewer, reviews:).call

  # Signs `great`, after CI has done what it does while this one reads.
  def reviewer
    lambda { |agent, subject, round: 1, **|
      started << agent.name
      ci[:bucket] = during.fetch(agent.name, ci[:bucket])
      OpenLanes::Plans::Ledger.append(File.join(subject.feature.path, "pull-requests.md"),
        "> [#{stamp}] [ agent: #{agent.name}   status: Completed, round #{round} (great) ]")
      OpenLanes::Execution::Executor::Result.new(ok: true, note: "completed", up: 0, down: 0, subagents: 0, delegated: 0, seconds: 0.0)
    }
  end

  before do
    [ci, labels, pushes, started, during, stamp, wiring]
    FileUtils.mkdir_p(agents_dir)
    { "staff-reviewer" => "", "design-reviewer" => "review_stage: 2\n" }.each do |name, stage|
      File.write(File.join(agents_dir, "#{name}.md"),
        "---\nname: #{name}\nhandles: [ready_for_review, in_review]\nadvances_to: approved\nstarts_as: in_review\n" \
        "phase: review\nledger: [pull-requests.md]\n#{stage}---\nbody")
    end
    plans do |t|
      t.plan "001.00",
        :ready_for_review,
        "judged",
        files: { "spec.md" => spec_body, "plan.md" => "# P\n\n## U\n" },
        prs:   [t.open(7, "[001.00](A) Judged")]
    end
    allow(github).to receive(:checks) { [{ name: "ci", bucket: ci[:bucket] }] }
    allow(github).to receive(:labels) { labels.dup }
    allow(github).to receive(:swap_label) { |add:, remove:, **| labels.replace((labels - remove) | [add.name]) }
    allow(github).to receive(:remove_label) { |name:, **| labels.delete(name) }
    # The harness's own push: CI starts again on the rebased head.
    allow(publisher).to receive(:catch_up) do
      pushes << started.dup
      ci[:bucket] = "pending"
      true
    end
    allow(OpenLanes::UI).to receive(:log)
  end

  context "when `main` moved, CI went green under stage 1, and stage 2 passes" do
    before { run }

    it "approves the plan, and never sends it back" do
      aggregate_failures do
        expect(started).to eq(%w[staff-reviewer design-reviewer])
        expect(plan.status.key).to eq(:in_review)
        expect(labels).to eq(%w[review-approved])
        expect(plan_state.finished&.kind).to eq("approved")
      end
    end

    it "rebases and pushes once, as the round opens, and not under a later reviewer" do
      expect(pushes).to eq([[]])
    end
  end

  context "when CI is pending as the last reviewer passes" do
    let(:during) { super().merge("design-reviewer" => "pending") }

    before { run }

    # The label left is the first group's own verdict, put on while CI was
    # green ({Reviews#paused}); the round has said nothing yet.
    it "holds the verdict at 👀: no rejection, nothing in progress, nothing finished" do
      aggregate_failures do
        expect(plan.status.key).to eq(:in_review)
        expect(labels).to eq(%w[review-approved])
        expect(plan_state.finished).to be_nil
      end
    end

    it "says what the plan waits for" do
      expect(OpenLanes::UI).to have_received(:log)
        .with("👀 review passed; waiting on CI before review-approved goes on", level: :info, plan: "001.00")
    end

    it "starts nobody on it while it waits, in a restarted engine either" do
      run
      expect(started).to eq(%w[staff-reviewer design-reviewer])
    end

    it "applies the verdict in a restarted engine once CI is green" do
      ci[:bucket] = "pass"
      run

      aggregate_failures do
        expect(plan.status.key).to eq(:in_review)
        expect(labels).to eq(%w[review-approved])
        expect(plan_state.finished&.kind).to eq("approved")
        expect(started).to eq(%w[staff-reviewer design-reviewer])
      end
    end

    it "rejects in a restarted engine once CI is red" do
      ci[:bucket] = "fail"
      run

      aggregate_failures do
        expect(plan.status.key).to eq(:rejected)
        expect(labels).to eq(%w[review-rejected])
      end
    end
  end
end
