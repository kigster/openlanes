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
  # The pull request as GitHub has it, and whether `gh` answers at all.
  let(:pull) { { open: true, head: "aaa1111" } }
  let(:outage) { { left: 0 } }
  let(:mode) { { crash: false } }
  # What CI does while each reviewer reads, by name.
  let(:during) { { "staff-reviewer" => "pass" } }
  let(:github) { instance_double(OpenLanes::Vcs::GitHub) }
  let(:checkout) { instance_double(OpenLanes::Vcs::Worktree::Checkout, branch: "kig/001.00-judged", path: plans_root, dirty?: false) }
  let(:rebased) { OpenLanes::Vcs::Refresh::Outcome.new(kind: :rebased, base: "origin/main", commits: 1) }
  let(:worktree) { instance_double(OpenLanes::Vcs::Worktree, checkout_for: checkout, refresh: rebased, follow: :current, root: File.dirname(plans_root)) }
  # The packet every reviewer opens with, built as a run builds it, and
  # what each reviewer found in it: whose turn, on how many standing
  # verdicts, and which head's diff.
  let(:packets) { OpenLanes::Execution::ReviewPacket.new(github:, dir: File.join(File.dirname(plans_root), "packets")) }
  let(:read) { [] }
  let(:publisher) { instance_double(OpenLanes::Vcs::Publisher) }

  let(:limits) { OpenLanes::Engine::Extensions.new(stay: false, auto: false) }
  let(:wiring) do
    { tree:, agents:, isolation: :worktree, jobs: 2, worktree:, publisher:, state:, sleeper: ->(_) {}, extensions: limits, rounds: 1 }
  end

  let(:engine) { {} }
  let(:ticks) { [] }
  let(:script) { {} }
  let(:sleeper) do
    lambda { |_|
      ticks << 1
      script[ticks.size]&.call
      OpenLanes::Execution::Control.quit! if ticks.size >= 40
      Thread.pass
    }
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

  # One engine that stays up, as `openlanes start` does. The script is what
  # the world does before a tick, by its number; the run quits after 40.
  def stay
    OpenLanes::Engine::Runner.new(**wiring, sleeper:, stay: true, rescan: 5, executor: reviewer, reviews:).call { engine[:dispatcher] = it }
  ensure
    OpenLanes::Execution::Control.reset!
  end

  def logged(text) = have_received(:log).with(a_string_including(text), any_args)

  # Signs `great`, after CI has done what it does while this one reads.
  def reviewer
    lambda { |agent, subject, round: 1, **|
      opened(agent.name, subject)
      raise OpenLanes::Error, "agent crashed" if mode[:crash]

      world_moves_under(agent.name)
      sign(agent.name, subject.feature.path, round)
      OpenLanes::Execution::Executor::Result.new(ok: true, note: "completed", up: 0, down: 0, subagents: 0, delegated: 0, seconds: 0.0)
    }
  end

  # What a reviewer finds as it begins.
  def opened(name, subject)
    read << [name, standing_verdicts(subject), packets.call(subject)[/DIFF-OF-\w+/]]
    started << name
  end

  # A push, and what CI does, while +name+ reads.
  def world_moves_under(name)
    pull[:head] = mode.delete(:pushes) if mode[:pushed_under] == name && mode[:pushes]
    ci[:bucket] = during.fetch(name, ci[:bucket])
  end

  def standing_verdicts(subject)
    OpenLanes::Plans::PlanState.for(subject.feature.path).stages.count { it["verdict"] && !it["handed_back"] }
  end

  def sign(name, path, round)
    OpenLanes::Plans::Ledger.append(File.join(path, "pull-requests.md"), "> [#{stamp}] [ agent: #{name}   status: Completed, round #{round} (great) ]")
  end

  before do
    [ci, labels, pushes, started, during, stamp, wiring, pull, outage, mode, engine, ticks, script, packets, read]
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
    # The one read a verdict is checked against. It fails while an outage
    # lasts, or for as long as fewer reviewers have begun than `blind` says.
    allow(github).to receive(:standing) do
      raise OpenLanes::Error, "gh: HTTP 502" if (outage[:left].positive? && (outage[:left] -= 1)) || started.size < mode.fetch(:blind, 0)

      { number: 7, open: pull[:open], head: pull[:head], labels: labels.dup, checks: [{ name: "ci", bucket: ci[:bucket] }] }
    end
    allow(github).to receive(:review_comments).and_return([])
    allow(github).to receive(:diff) { "diff --git a/x.rb b/x.rb\n+DIFF-OF-#{pull[:head]}\n" }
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

  # What the reviewer of #313 found: everything that can happen to a pull
  # request while its verdict waits, in the engine that is waiting.
  describe "a held verdict, while the engine stays up" do
    let(:during) { super().merge("design-reviewer" => "pending") }

    before do
      stub_const("OpenLanes::Engine::Dispatcher::Rename::Held::PACE", 0)
      stay
    end

    context "when `gh` fails once, as CI turns red" do
      let(:script) do
        { 14 => lambda {
          ci[:bucket] = "fail"
          outage[:left] = 1
        } }
      end

      it "approves nothing on the failure, and rejects once GitHub answers" do
        aggregate_failures do
          expect(OpenLanes::UI).not_to logged("approved, awaiting merge")
          expect(plan.status.key).to eq(:rejected)
          expect(plan_state.finished).to be_nil
        end
      end
    end

    context "when `gh` fails once, with CI still pending" do
      let(:script) { { 14 => -> { outage[:left] = 1 } } }

      it "stays held" do
        aggregate_failures do
          expect(OpenLanes::UI).to logged("could not read the pull requests of 001.00: gh: HTTP 502")
          expect(plan.status.key).to eq(:in_review)
          expect(plan_state.finished).to be_nil
        end
      end
    end

    context "when a commit is pushed to the pull request, and its CI goes green" do
      let(:script) { { 15 => -> { pull[:head] = "bbb2222" }, 20 => -> { ci[:bucket] = "pass" }, 32 => -> { ci[:bucket] = "pass" } } }

      it "reviews the new head, and does not approve it on the old verdict" do
        aggregate_failures do
          expect(OpenLanes::UI).to logged("#7 has a new head since its review; reviewed again")
          expect(started).to eq(%w[staff-reviewer design-reviewer staff-reviewer design-reviewer])
          expect(plan_state.stages.map { it["heads"] }.uniq).to eq([{ "7" => "aaa1111" }, { "7" => "bbb2222" }])
        end
      end

      # The second reading once got the first one's packet, and signed the
      # new head for a diff of the old one.
      it "gives the second round the diff of the head it signs, in a checkout brought to it" do
        aggregate_failures do
          expect(read.map(&:last)).to eq(%w[DIFF-OF-aaa1111 DIFF-OF-aaa1111 DIFF-OF-bbb2222 DIFF-OF-bbb2222])
          expect(worktree).to have_received(:follow).with(checkout).at_least(:twice)
          expect(pushes).to eq([[]])
        end
      end

      it "starts the later group only on the first one's new verdict" do
        expect(read.map { it.first(2) }).to eq([["staff-reviewer", 0], ["design-reviewer", 1], ["staff-reviewer", 0], ["design-reviewer", 1]])
      end

      it "applies the second review, given on the new head, once its CI is green" do
        expect([plan_state.finished&.kind, labels]).to eq(["approved", %w[review-approved]])
      end
    end

    # One round per head CI has answered for: a branch pushed to in a loop
    # once cost a round of reviewers per push.
    context "when the head keeps moving, with CI never done" do
      let(:script) { (12..38).step(3).to_h { |tick| [tick, -> { pull[:head] = "h#{tick}" }] } }

      it "starts nobody, and says what it waits for" do
        aggregate_failures do
          expect(started).to eq(%w[staff-reviewer design-reviewer])
          expect(OpenLanes::UI).to logged("idle: 001.00 👀 review passed; #7 has a new head, which is reviewed once its CI has run, so review-approved waits")
          expect(plan_state.finished).to be_nil
        end
      end
    end

    # "Not known" is not "moved": every `gh` failure once started a round.
    context "when GitHub would not say the head as the reviewers began" do
      let(:mode) { super().merge(blind: 2) }
      let(:script) { { 20 => -> { ci[:bucket] = "pass" } } }

      it "takes the head there is at the conclusion, and starts nobody over it" do
        aggregate_failures do
          expect(started).to eq(%w[staff-reviewer design-reviewer])
          expect(OpenLanes::UI).to logged("head not read as staff-reviewer reviewed; taken as it is now")
          expect(plan_state.stages.map { it["heads"] }).to eq([{ "7" => "aaa1111" }] * 2)
          expect(plan_state.finished&.kind).to eq("approved")
        end
      end
    end

    context "when a person labels it review-rejected, and CI goes green" do
      let(:script) { { 15 => -> { labels.replace(%w[review-rejected]) }, 20 => -> { ci[:bucket] = "pass" } } }

      it "sends the plan back, and leaves the person's label on" do
        aggregate_failures do
          expect(plan.status.key).to eq(:rejected)
          expect(labels).to eq(%w[review-rejected])
          expect(plan_state.finished).to be_nil
        end
      end
    end

    context "when the pull request is recorded as closed" do
      let(:note) { "👀 review passed, but #7 is closed: nothing to label, and the plan stays 👀 until a pull request is open" }
      let(:script) do
        { 15 => lambda {
          file = File.join(plan.feature.path, "pull-requests.md")
          File.write(file, File.read(file).sub("Open 🟡", "Closed 🔴"))
        } }
      end

      it "says so, and keeps saying it on the idle line" do
        aggregate_failures do
          expect(OpenLanes::UI).to have_received(:log).with(note, level: :warn, plan: "001.00").once
          expect(OpenLanes::UI).to logged("idle: 001.00 #{note}")
          expect(plan.status.key).to eq(:in_review)
        end
      end
    end
  end

  # A commit lands while the last group reads. The round is concluded as
  # that group signs, with nothing held in between.
  describe "a head that moves between two groups of reviewers" do
    let(:during) { super().merge("design-reviewer" => "pass") }
    let(:mode) { super().merge(pushed_under: "design-reviewer", pushes: "bbb2222") }

    before { stay }

    it "is not approved on a verdict given for the head before it" do
      aggregate_failures do
        expect(OpenLanes::UI).to logged("finished: completed; review review-approved; #7 has a new head since its review; reviewed again")
        expect(started).to eq(%w[staff-reviewer design-reviewer staff-reviewer design-reviewer])
        expect(read.last(2).map(&:last)).to eq(%w[DIFF-OF-bbb2222 DIFF-OF-bbb2222])
        expect(plan_state.finished&.kind).to eq("approved")
      end
    end
  end

  # A person asks for an approved plan to be reviewed again.
  describe "a round a person restarts" do
    let(:during) { super().merge("design-reviewer" => "pass") }
    let(:script) { { 10 => -> { engine[:dispatcher].restart_plan("001.00") } } }

    before { stay }

    # The first group's verdict from before the restart once still counted,
    # and both groups started in one tick.
    it "starts the later group only once the first has passed it again" do
      expect(read.map { it.first(2) }).to eq([["staff-reviewer", 0], ["design-reviewer", 1], ["staff-reviewer", 0], ["design-reviewer", 1]])
    end
  end

  # An approved plan rests at 👀. A person asks for it to be reviewed again,
  # and the reviewer that starts dies before it says anything.
  describe "a round reopened after its approval" do
    let(:during) { super().merge("design-reviewer" => "pass") }
    let(:script) do
      { 10 => lambda {
        mode[:crash] = true
        ci[:bucket] = "fail"
        engine[:dispatcher].restart_plan("001.00")
      } }
    end

    before do
      stub_const("OpenLanes::Engine::Dispatcher::Rename::Held::PACE", 0)
      stay
    end

    it "is not concluded on the verdicts from before it was reopened" do
      aggregate_failures do
        expect(started).to eq(%w[staff-reviewer design-reviewer staff-reviewer])
        expect(plan.status.key).to eq(:in_review)
        expect(OpenLanes::UI).not_to logged("sent back")
      end
    end
  end
end
