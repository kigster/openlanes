# frozen_string_literal: true

require "erb"

# Real git with a bare origin, a real `.plans` tree and the real GitHub seam,
# answered by the fake `gh`: what is under test is the order things reach
# GitHub and what lands in the branch, which a stubbed seam would only echo.
RSpec.describe OpenLanes::Engine::Verification::Outcome, :fake_gh, :tree do
  subject(:outcome) do
    described_class.new(root: repo_root,
      publisher: OpenLanes::Vcs::Publisher.new(root: repo_root, dry_run: false),
      github:,
      outcomes:,
      agents:,
      review:,
      coverage_gate: gate,
      max_rejections: 2,
      arbitration:,
      screenshots: ->(dir) { OpenLanes::Engine::Verification::Screenshots.new(dir:, which: ->(_) { false }) },
      clock: -> { now })
  end

  let(:github) { OpenLanes::Vcs::GitHub.new }
  let(:now) { Time.now }
  let(:review) { OpenLanes::Vcs::Review.new(github: OpenLanes::Vcs::GitHub.new) }
  let(:outcomes) { OpenLanes::Engine::PrOutcomes.new(tree_dir: plans_root, agents:) }

  let(:agents) { OpenLanes::Agents::Registry.new }
  let(:arbitration) { instance_double(OpenLanes::Engine::Arbitration, call: nil) }
  let(:passing) { OpenLanes::Engine::CoverageGate::Verdict.new(passed: true, reason: "coverage 97.00% meets the 95% minimum (simplecov: x)") }
  let(:gate) { instance_double(OpenLanes::Engine::CoverageGate, call: passing) }
  let(:origin) { "#{repo_root}-origin.git" }
  let(:fixture_png) { File.expand_path("../../../fixtures/verification/step.png", __dir__) }
  let(:checkout) { instance_double(OpenLanes::Vcs::Worktree::Checkout, branch: "main", path: repo_root, dirty?: false) }
  let(:plan_md) { "# Plan\n\n## How to test\n\n1. Open the board.\n2. Click New game.\n" }

  def plan = OpenLanes::Plans::Tree.new(dir: plans_root).find("014.00")
  def pr = plan.pull_requests.last
  def round(number = 1) = OpenLanes::Engine::Verification::Round.new(plan_dir: plan.feature.path, number:)
  def origin_files = repo_git("ls-tree", "-r", "-z", "--name-only", "origin/main").split("\0")
  def labels = gh.dig("prs", "1", "labels")
  def comments = gh.dig("prs", "1", "comments").map { it["body"] }
  def mail_to = OpenLanes::Plans::Mailbox.new(dir: plan.feature.path).messages.map(&:to)

  def verifier_left(verdict, step: nil)
    dir = round.make!.dir
    %w[step-01.png step-02.png final.png].each { FileUtils.cp(fixture_png, File.join(dir, it)) }
    File.write(File.join(dir, "app.md"), "# The app\n\nport 11100\n")
    failing = "\n## Failing step\n\n- Step: #{step}\n- What: Click New game\n- Expected: a grid\n- Seen: a 500 page\n" if step
    File.write(File.join(dir, "report.md"), "# Verification, round 1\n\nVerdict: #{verdict}\n#{failing}")
  end

  before do
    plans do |t|
      t.plan "014.00",
        :verifying,
        "verifier",
        files: { "spec.md" => spec_body, "plan.md" => plan_md },
        prs:   [t.open(1, "Verifier")]
    end
    init_repo
    repo_git("config", "user.name", "Test Author")
    repo_git("config", "user.email", "test@example.com")
    repo_git("config", "commit.gpgsign", "false")
    commit_all("seed")
    system("git", "init", "-q", "--bare", origin, exception: true)
    repo_git("remote", "add", "origin", origin)
    repo_git("push", "-q", "-u", "origin", "main")
    allow(OpenLanes::Execution::Boundary).to receive(:sanction)
    edit_gh do |state|
      state["labels"] = %w[review-approved]
      state["prs"] = { "1" => gh_pr(title: "Verifier", url: "https://github.com/example/repo/pull/1", labels: %w[review-approved]) }
    end
  end

  after { FileUtils.rm_rf(origin) }

  describe "#reject" do
    before { verifier_left("rejected", step: 2) }

    it "pushes the failing step, comments with it, then labels, then sends the plan to 🔴" do
      result = outcome.reject(checkout:, plan:, pull: pr, round:)
      verbs = gh_calls.map { it.take(2) }

      aggregate_failures do
        expect(result).to have_attributes(kind: :rejected, to: :rejected)
        expect(verbs.index(%w[pr comment])).to be < verbs.index(%w[pr edit])
        expect(labels).to eq(%w[review-rejected])
        expect(plan.status.key).to eq(:rejected)
        expect(mail_to).to include("backend-coder", "frontend-coder")
      end
    end

    # M8: after a cap/go ruling the next failure goes to a person, not back to the builders.
    it "blocks the plan with blocked.md when it fails the last verification a go ruling gave it" do
      OpenLanes::Plans::PlanState.for(plan.feature.path)
                                 .rule!(kind: "cap",
                                   pr: 1,
                                   round: 1,
                                   outcome: "go",
                                   findings: {},
                                   winner: nil,
                                   reason: "minor only",
                                   trigger: "cap",
                                   at: now - 60)
      OpenLanes::Plans::PlanState.for(plan.feature.path).sign!(agent: "verifier", round: 1, status: "Completed", note: "rejected")
      result = outcome.reject(checkout:, plan:, pull: pr, round:)

      aggregate_failures do
        expect(result).to have_attributes(kind: :rejected, to: :blocked)
        expect(plan.status.key).to eq(:blocked)
        expect(plan.read("blocked.md")).to include("## B1", "(Recommended)")
      end
    end

    # A refused `go` blocked the plan; a person answering that starts
    # builders again. Those visits mean the go was never the last chance.
    it "does not treat a refused go as a last chance once builders have run after it" do
      OpenLanes::Plans::PlanState.for(plan.feature.path)
                                 .rule!(kind: "cap",
                                   pr: 1,
                                   round: 1,
                                   outcome: "go",
                                   findings: {},
                                   winner: nil,
                                   reason: "minor only",
                                   trigger: "cap",
                                   at: now - 60)
      OpenLanes::Plans::PlanState.for(plan.feature.path)
                                 .stage!(agent: "backend-coder", round: 1, status: "Completed", started_at: now.iso8601)
      OpenLanes::Plans::PlanState.for(plan.feature.path).sign!(agent: "verifier", round: 1, status: "Completed", note: "rejected")
      result = outcome.reject(checkout:, plan:, pull: pr, round:)

      aggregate_failures do
        expect(result).to have_attributes(kind: :rejected, to: :rejected)
        expect(result.note).not_to include("the last verification after a go ruling failed")
        expect(plan.status.key).to eq(:rejected)
      end
    end

    it "keeps only the failing step and final.png, and none of the engine's own note" do
      outcome.reject(checkout:, plan:, pull: pr, round:)
      pushed = origin_files.grep(%r{/verification/1/}).map { File.basename(it) }

      expect(pushed).to contain_exactly("step-02.png", "final.png", "report.md")
    end

    it "publishes no image that is not PNG, and still prunes the step screenshots" do
      FileUtils.cp(fixture_png, File.join(round.dir, "step-03.webp"))
      allow(OpenLanes::UI).to receive(:log)
      outcome.reject(checkout:, plan:, pull: pr, round:)
      pushed = origin_files.grep(%r{/verification/1/}).map { File.basename(it) }

      aggregate_failures do
        expect(pushed).to contain_exactly("step-02.png", "final.png", "report.md")
        expect(OpenLanes::UI).to have_received(:log).with(a_string_including("not PNG", "deleted step-03.webp rather than publish them"), level: :warn)
      end
    end

    it "names the step, what was expected and what was seen, and links the PNG by SHA, every byte escaped" do
      dirname = plan.feature.dirname
      outcome.reject(checkout:, plan:, pull: pr, round:)
      sha = repo_git("rev-parse", "origin/main").strip
      encoded = ERB::Util.url_encode(dirname)

      aggregate_failures do
        expect(encoded).to include("%F0%9F%A7%AA")
        expect(comments.first).to include("**Step 2:** Click New game", "**Expected:** a grid", "**Seen:** a 500 page")
        expect(comments.first).to include("(https://github.com/example/repo/blob/#{sha}/.plans/#{encoded}/verification/1/step-02.png?raw=true)")
        expect(comments.first.scan(/\(https[^)]*\)/).join).to be_ascii_only
      end
    end

    it "mails the comment itself to the builders" do
      outcome.reject(checkout:, plan:, pull: pr, round:)

      body = OpenLanes::Plans::Mailbox.new(dir: plan.feature.path).messages.find { it.to == "backend-coder" }.body
      expect(body).to include("**Seen:** a 500 page")
    end

    it "counts the rejection against the cap, staff-reviewer's included, and calls the arbitrator at it" do
      OpenLanes::Plans::PlanState.for(plan.feature.path)
                                 .sign!(agent: "staff-reviewer", round: 1, status: "Completed", note: "rejected 1/2")
      OpenLanes::Plans::PlanState.for(plan.feature.path)
                                 .sign!(agent: "verifier", round: 1, status: "Completed", note: "rejected")

      result = outcome.reject(checkout:, plan:, pull: pr, round:)

      aggregate_failures do
        expect(result.note).to include("rejected 2 of 2")
        expect(arbitration).to have_received(:call).with(plan: anything, count: 2, max: 2)
      end
    end
  end

  describe "#reject when the cap moves mid-run" do
    subject(:outcome) do
      described_class.new(root: repo_root,
        publisher: OpenLanes::Vcs::Publisher.new(root: repo_root, dry_run: false),
        github: OpenLanes::Vcs::GitHub.new,
        outcomes: OpenLanes::Engine::PrOutcomes.new(tree_dir: plans_root, agents:),
        agents:,
        review:,
        coverage_gate: gate,
        max_rejections: -> { OpenLanes::Config.current.max_rejections },
        arbitration:,
        screenshots: ->(dir) { OpenLanes::Engine::Verification::Screenshots.new(dir:, which: ->(_) { false }) },
        clock: -> { now })
    end

    before do
      verifier_left("rejected", step: 2)
      OpenLanes::Plans::PlanState.for(plan.feature.path)
                                 .sign!(agent: "verifier", round: 1, status: "Completed", note: "rejected")
      outcome
      # Q1 answered mvp after the run started, with no merge.max_rejections.
      FileUtils.mkdir_p(File.join(repo_root, OpenLanes::Project::DIR))
      File.write(File.join(repo_root, OpenLanes::Config::FILE), "desired_codebase_quality: mvp\n")
    end

    it "reads the cap at the rejection, so mvp's 1 makes the first one the last" do
      result = Dir.chdir(repo_root) { outcome.reject(checkout:, plan:, pull: pr, round:) }
      aggregate_failures do
        expect(result.note).to include("rejected 1 of 1")
        expect(arbitration).to have_received(:call).with(plan: anything, count: 1, max: 1)
      end
    end
  end

  describe "#reject with a reason verifier could not give" do
    let(:failed) do
      OpenLanes::Engine::Verification::AppSession::Failed.new(process: "web",
        reason: "web exited with status 3 before it was ready",
        tail: (1..20).map { "line #{it}" })
    end

    it "writes the report for it, signs for verifier, and comments with the app's last lines" do
      result = outcome.reject(checkout:, plan:, pull: pr, round:, why: failed.to_markdown)
      report = File.read(File.join(OpenLanes::Plans::Tree.new(dir: plans_root).find("014.00").feature.path, "verification/1/report.md"))

      aggregate_failures do
        expect(result.kind).to eq(:rejected)
        expect(comments.first).to include("the app does not start: web exited with status 3", "line 1\n", "line 20\n")
        expect(report).to include("Verdict: rejected", "verifier could not say so")
        expect(outcome.rejections(plan)).to eq(1)
        expect(origin_files.grep(%r{verification/1/report\.md})).not_to be_empty
      end
    end
  end

  describe "#rejections" do
    def sign(agent, note) = OpenLanes::Plans::PlanState.for(plan.feature.path).sign!(agent:, round: 1, status: "Completed", note:)

    it "counts only notes that start with the word, never one that merely mentions it" do
      sign("staff-reviewer", "rejected 1/2")
      sign("verifier", "rejected: CI is red on PR #1; signed by harness")
      sign("staff-reviewer", "approved, nothing to reject")
      sign("verifier", "verified; the rejected alternative is gone")

      expect(outcome.rejections(plan)).to eq(2)
    end

    it "counts a send-back the harness signed" do
      sign("verifier", "sent back: Coverage is not declared yet; signed by harness")

      expect(outcome.rejections(plan)).to eq(1)
    end
  end

  describe "#send_back_for_quality (R4, under high and standard)" do
    it "signs a counted rejection, mails the builders, and moves the plan to 🔴 without touching the labels" do
      result = outcome.send_back_for_quality(plan:, pull: pr)

      aggregate_failures do
        expect(result).to have_attributes(kind: :rejected, to: :rejected)
        expect(result.note).to include("rejected 1 of 2", "labels left as staff-reviewer set them")
        expect(outcome.rejections(plan)).to eq(1)
        expect(plan.status.key).to eq(:rejected)
        expect(mail_to).to include("backend-coder", "frontend-coder")
        expect(labels).to eq(%w[review-approved])
        expect(arbitration).not_to have_received(:call)
      end
    end

    it "moves the plan from 👀 to 🟡 under standard, still counted (plan 035)" do
      # Sent back at the hand-off, so from 👀, where the fixture's 🧪 is not.
      status = OpenLanes::Plans::STATUS_BY_KEY
      File.rename(plan.feature.path, plan.feature.path.sub(status.fetch(:verifying).emoji, status.fetch(:in_review).emoji))
      result = outcome.send_back_for_quality(plan:, pull: pr, quality: :standard)

      aggregate_failures do
        expect(result).to have_attributes(kind: :rejected, to: :building)
        expect(result.note).to include("rejected 1 of 2")
        expect(outcome.rejections(plan)).to eq(1)
        expect(plan.status.key).to eq(:building)
        expect(mail_to).to include("backend-coder")
      end
    end

    it "reaches the arbitrator at the cap, so a PR labelled review-passed round after round cannot loop for ever" do
      OpenLanes::Plans::PlanState.for(plan.feature.path)
                                 .sign!(agent: "verifier",
                                   round: 1,
                                   status: "Completed",
                                   note: "rejected: PR #1 is labelled review-passed, an earlier round; signed by harness")

      result = outcome.send_back_for_quality(plan:, pull: pr)

      aggregate_failures do
        expect(result.note).to include("rejected 2 of 2")
        expect(arbitration).to have_received(:call).with(plan: anything, count: 2, max: 2)
      end
    end
  end

  describe "#pass and #settle" do
    before { verifier_left("verified") }

    it "pushes final.png alone, and leaves the plan at 🧪" do
      result = outcome.pass(checkout:, plan:, pull: pr, round:)

      aggregate_failures do
        expect(result).to have_attributes(kind: :committed, to: nil)
        expect(result.note).to include("final.png pushed in", "waiting on CI")
        expect(origin_files.grep(%r{/verification/1/}).map { File.basename(it) }).to contain_exactly("final.png", "report.md")
        expect(plan.status.key).to eq(:verifying)
        expect(labels).to eq(%w[review-approved])
      end
    end

    it "sends the round back, counted as a send-back, when final.png cannot be committed" do
      File.write(File.join(repo_root, "app.rb"), "puts :stray\n")
      result = outcome.pass(checkout:, plan:, pull: pr, round:)

      aggregate_failures do
        expect(result).to have_attributes(kind: :rejected, to: :rejected)
        expect(result.note).to start_with("verified PR #1 but NOT published (refused to commit 014.00: changes outside its plan folder")
        expect(result.note).to include("sent back for setup 1 of 2")
        expect(comments.first).to include("final.png never reached the pull request, so it carries no evidence")
        expect(labels).to eq(%w[review-rejected])
        expect(outcome.rejections(plan)).to eq(1)
        expect(OpenLanes::Engine::Verification.latest(plan.feature.path).report.verdict).to eq(:rejected)
      end
    end

    it "sends the round back, saying the commit is local, when the push fails" do
      repo_git("remote", "set-url", "origin", "#{repo_root}-nowhere.git")
      result = outcome.pass(checkout:, plan:, pull: pr, round:)

      aggregate_failures do
        expect(result).to have_attributes(kind: :rejected, to: :rejected)
        expect(result.note).to match(/\Averified PR #1 but NOT published \(committed \h{7} locally, but the push failed: /)
        expect(gate).not_to have_received(:call)
      end
    end

    it "waits while CI is pending, then labels ready-to-merge once it is green and the gate passes" do
      outcome.pass(checkout:, plan:, pull: pr, round:)
      edit_gh { it["prs"]["1"]["checks"] = [{ "name" => "ci", "state" => "PENDING", "bucket" => "pending" }] }
      waiting = outcome.settle(checkout:, plan:, pull: pr, round:)
      edit_gh { it["prs"]["1"]["checks"] = [{ "name" => "ci", "state" => "SUCCESS", "bucket" => "pass" }] }
      ready = outcome.settle(checkout:, plan:, pull: pr, round:)

      aggregate_failures do
        expect(waiting).to have_attributes(kind: :waiting, note: "🧪 waiting on CI for PR #1")
        expect(ready).to have_attributes(kind: :ready, to: :completed)
        expect(labels).to eq(%w[review-approved ready-to-merge])
        expect(gh_calls.map { it.take(2) }).not_to include(%w[pr merge])
        expect(plan.status.key).to eq(:completed)
      end
    end

    context "when the plan has a sibling not yet ready-to-merge" do
      before do
        plan_path = plan.feature.path
        File.write(File.join(plan_path, "pull-requests.md"), <<~MARKDOWN)
          # Pull Requests

          | Pull Request Number | Pull Request Name | Status |
          | ------------------: | :---------------- | -----: |
          | 2 | [Sibling](https://github.com/example/repo/pull/2) | Open 🟡 |
          | 1 | [Verifier](https://github.com/example/repo/pull/1) | Open 🟡 |
        MARKDOWN
        edit_gh do |state|
          state["prs"]["2"] = gh_pr(title: "Sibling", url: "https://github.com/example/repo/pull/2", labels: %w[review-in-progress])
          state["prs"]["1"]["checks"] = [{ "name" => "ci", "state" => "SUCCESS", "bucket" => "pass" }]
        end
      end

      # Issue #170: only the last open pull request used to be looked at,
      # so nothing ever labelled the sibling and the plan waited for ever.
      context "when the driver looks at the plan" do
        subject(:driver) do
          OpenLanes::Engine::Verification::Driver.new(outcome:,
            worktree: instance_double(OpenLanes::Vcs::Worktree, checkout_for: checkout),
            clock:    -> { 0.0 },
            interval: 0)
        end

        def settle!
          outcome.pass(checkout:, plan:, pull: pr, round:)
          round.publish!("abc1234")
          look_again!
        end

        # Across two polls too: PR #1 labelled while #2 is pending, then #2
        # red, must not leave #1 ready-to-merge on a rejected plan.
        def look_again!
          driver.poll([plan])
          driver.join
          driver.poll([plan]).first&.result
        end

        def sibling_labels = gh.dig("prs", "2", "labels")

        it "puts every open pull request through CI and the gate, labels each, and moves on to 🏁" do
          edit_gh { it["prs"]["2"]["checks"] = [{ "name" => "ci", "state" => "SUCCESS", "bucket" => "pass" }] }
          result = settle!

          aggregate_failures do
            expect(result).to have_attributes(kind: :ready, to: :completed)
            expect([labels, sibling_labels]).to eq([%w[review-approved ready-to-merge], %w[ready-to-merge]])
            expect(gate).to have_received(:call).once
            expect(plan.status.key).to eq(:completed)
          end
        end

        it "rejects on a sibling whose CI is red, and labels neither ready-to-merge" do
          edit_gh { it["prs"]["2"]["checks"] = [{ "name" => "ci", "state" => "FAILURE", "bucket" => "fail" }] }
          result = settle!

          aggregate_failures do
            expect(result).to have_attributes(kind: :rejected, to: :rejected)
            expect(result.note).to include("PR #2")
            expect(sibling_labels).to eq(%w[review-rejected])
            expect(labels).not_to include("ready-to-merge")
          end
        end

        it "leaves a sibling built from another branch to its CI, never measuring the plan's checkout for it" do
          edit_gh do |state|
            state["prs"]["2"]["branch"] = "someone-else"
            state["prs"]["2"]["checks"] = [{ "name" => "ci", "state" => "SUCCESS", "bucket" => "pass" }]
          end
          result = settle!

          aggregate_failures do
            expect(result).to have_attributes(kind: :ready, to: :completed)
            expect(result.note).to include("not measured here")
            expect(sibling_labels).to eq(%w[ready-to-merge])
            expect(gate).to have_received(:call).once
          end
        end

        it "waits, labelling the green one, while the sibling's CI is pending" do
          edit_gh { it["prs"]["2"]["checks"] = [{ "name" => "ci", "state" => "PENDING", "bucket" => "pending" }] }
          result = settle!

          aggregate_failures do
            expect(result).to have_attributes(kind: :waiting, to: nil)
            expect(result.note).to include("waiting on CI for PR #2")
            expect(labels).to eq(%w[review-approved ready-to-merge])
            expect(plan.status.key).to eq(:verifying)
          end
        end

        # Across two polls: PR #1 is labelled while #2 is pending, then #2
        # goes red. #1 must not keep ready-to-merge on a rejected plan, or
        # the next verification would take it as already labelled.
        it "rejects a sibling gone red a poll later, and takes ready-to-merge off the one labelled before" do
          edit_gh { it["prs"]["2"]["checks"] = [{ "name" => "ci", "state" => "PENDING", "bucket" => "pending" }] }
          waiting = settle!
          labelled = labels.dup
          edit_gh { it["prs"]["2"]["checks"] = [{ "name" => "ci", "state" => "FAILURE", "bucket" => "fail" }] }
          result = look_again!

          aggregate_failures do
            expect([waiting.kind, labelled]).to eq([:waiting, %w[review-approved ready-to-merge]])
            expect(result).to have_attributes(kind: :rejected, to: :rejected)
            expect(result.note).to include("ready-to-merge taken off PR #1")
            expect(labels).not_to include("ready-to-merge")
            expect(sibling_labels).to eq(%w[review-rejected])
            expect(plan.status.key).to eq(:rejected)
          end
        end

        it "names a pull request whose ready-to-merge could not be taken off, and still sends the plan back" do
          edit_gh { it["prs"]["2"]["checks"] = [{ "name" => "ci", "state" => "PENDING", "bucket" => "pending" }] }
          settle!
          edit_gh { it["prs"]["2"]["checks"] = [{ "name" => "ci", "state" => "FAILURE", "bucket" => "fail" }] }
          allow(github).to receive(:remove_label).and_raise(OpenLanes::Error, "could not label #1: offline")
          result = look_again!

          aggregate_failures do
            expect(result).to have_attributes(kind: :rejected, to: :rejected)
            expect(result.note).to include("PR #1 (could not: could not label #1: offline)")
            expect(labels).to include("ready-to-merge")
          end
        end
      end

      it "labels this one ready-to-merge and keeps the plan at 🧪 until every one is (P1)" do
        outcome.pass(checkout:, plan:, pull: pr, round:)
        result = outcome.settle(checkout:, plan:, pull: pr, round:)

        aggregate_failures do
          expect(result).to have_attributes(kind: :waiting, to: nil)
          expect(result.note).to end_with("waiting for the plan's other pull requests")
          expect(labels).to eq(%w[review-approved ready-to-merge])
          expect(plan.status.key).to eq(:verifying)
        end
      end
    end

    # Issue #175: pending CI used to be waited on with no ceiling.
    context "when CI stays pending past ci_pending_hours" do
      before do
        outcome.pass(checkout:, plan:, pull: pr, round:)
        round.publish!("abc1234")
        edit_gh { it["prs"]["1"]["checks"] = [{ "name" => "ci", "state" => "PENDING", "bucket" => "pending" }] }
      end

      it "still waits within the ceiling" do
        expect(outcome.settle(checkout:, plan:, pull: pr, round:)).to have_attributes(kind: :waiting, note: "🧪 waiting on CI for PR #1")
      end

      context "when the ceiling has passed" do
        let(:now) { Time.now + (OpenLanes::Config::DEFAULT_CI_PENDING_HOURS * 3600) + 1 }

        it "says the plan is stalled and what a person must do, and leaves it at 🧪" do
          result = outcome.settle(checkout:, plan:, pull: pr, round:)

          aggregate_failures do
            expect(result).to have_attributes(kind: :stalled, to: nil)
            expect(result.note).to include("PR #1", "pending for more than 4h", "ci_pending_hours", "re-run")
            expect(plan.status.key).to eq(:verifying)
            expect(labels).to eq(%w[review-approved])
          end
        end
      end
    end

    context "when the verification commit has no checks yet" do
      it "waits for CI to register rather than taking none for green" do
        outcome.pass(checkout:, plan:, pull: pr, round:)

        aggregate_failures do
          expect(outcome.settle(checkout:, plan:, pull: pr, round:))
            .to have_attributes(kind: :waiting, note: "🧪 no checks yet on PR #1; waiting for CI to start")
          expect(gate).not_to have_received(:call)
          expect(labels).to eq(%w[review-approved])
        end
      end

      context "when the grace period is over" do
        let(:now) { Time.now + described_class::NO_CHECKS_GRACE + 1 }

        it "takes none at its word, as a project with no CI, and labels ready-to-merge" do
          outcome.pass(checkout:, plan:, pull: pr, round:)

          expect(outcome.settle(checkout:, plan:, pull: pr, round:).kind).to eq(:ready)
          expect(labels).to eq(%w[review-approved ready-to-merge])
        end
      end
    end

    context "when ready-to-merge is refused after the gate passed" do
      let(:review) { instance_double(OpenLanes::Vcs::Review) }

      def review_result(refused)
        OpenLanes::Vcs::Review::Result.new(pr: 1,
          from: [],
          to: "ready-to-merge",
          ci: refused ? :pending : :green,
          refused:,
          reason: refused ? "CI pending" : nil,
          dry_run: false)
      end

      before do
        allow(review).to receive(:call).and_return(review_result(true), review_result(true), review_result(false))
        edit_gh { it["prs"]["1"]["checks"] = [{ "name" => "ci", "state" => "SUCCESS", "bucket" => "pass" }] }
        outcome.pass(checkout:, plan:, pull: pr, round:)
      end

      it "runs the coverage gate once for the commit, however often it is asked" do
        kinds = Array.new(3) { outcome.settle(checkout:, plan:, pull: pr, round:).kind }

        aggregate_failures do
          expect(kinds).to eq(%i[waiting waiting ready])
          expect(gate).to have_received(:call).once
        end
      end

      it "measures a new commit on the branch afresh" do
        outcome.settle(checkout:, plan:, pull: pr, round:)
        File.write(File.join(repo_root, "fix.rb"), "puts :fixed\n")
        commit_all("a fix")
        outcome.settle(checkout:, plan:, pull: pr, round:)

        expect(gate).to have_received(:call).twice
      end
    end

    it "does nothing more once the pull request is ready-to-merge" do
      edit_gh { it["prs"]["1"]["labels"] = %w[ready-to-merge] }

      expect(outcome.settle(checkout:, plan:, pull: pr, round:).kind).to eq(:ready)
      expect(gate).not_to have_received(:call)
    end

    it "rejects with the gate's message when it withholds" do
      withheld = OpenLanes::Engine::CoverageGate::Verdict.new(passed: false,
        reason: "coverage 80.00% is below the 95% minimum",
        output: ["Finished in 1s", "COVERAGE 80%"])
      allow(gate).to receive(:call).and_return(withheld)
      edit_gh { it["prs"]["1"]["checks"] = [{ "name" => "ci", "state" => "SUCCESS", "bucket" => "pass" }] }

      result = outcome.settle(checkout:, plan:, pull: pr, round:)

      aggregate_failures do
        expect(result).to have_attributes(kind: :rejected, to: :rejected)
        expect(comments.first).to include("coverage 80.00% is below the 95% minimum", "COVERAGE 80%")
        expect(labels).to eq(%w[review-rejected])
      end
    end

    context "when the branch's .openlanes.yml has no coverage: section" do
      let(:unconfigured) do
        OpenLanes::Engine::CoverageGate::Verdict.new(passed: false,
          unconfigured: true,
          reason: ".openlanes/config.yml in /x has no coverage: section, so nothing was measured")
      end

      before do
        allow(gate).to receive(:call).and_return(unconfigured)
        edit_gh { it["prs"]["1"]["checks"] = [{ "name" => "ci", "state" => "SUCCESS", "bucket" => "pass" }] }
      end

      it "signs nothing when the folder cannot go back" do
        allow(outcomes).to receive(:apply).and_return(nil)
        allow(OpenLanes::Arbitration).to receive(:send_back!).and_call_original

        outcome.settle(checkout:, plan:, pull: pr, round:)

        expect(OpenLanes::Arbitration).not_to have_received(:send_back!)
        expect(plan.status.key).to eq(:verifying)
      end

      it "sends the pull request back to backend-coder with the section to write, in both shapes" do
        result = outcome.settle(checkout:, plan:, pull: pr, round:)
        mail = OpenLanes::Plans::Mailbox.new(dir: plan.feature.path).messages.find { it.to == "backend-coder" }

        aggregate_failures do
          expect(result).to have_attributes(kind: :rejected, to: :rejected)
          expect(result.note).to include("sent back PR #1, sent back for setup 1 of 2")
          expect(comments.first).to include("verifier: sent back for setup",
            "Add a `coverage:` section to `.openlanes/config.yml`",
            "report_command:",
            "format: lcov",
            "still counts toward `merge.max_rejections`")
          expect(mail.body).to include("Add a `coverage:` section to `.openlanes/config.yml` for this stack")
          expect(labels).to eq(%w[review-rejected])
          expect(OpenLanes::Engine::Verification.latest(plan.feature.path).report.verdict).to eq(:rejected)
        end
      end

      # Uncounted, a section nobody wrote sent the plan to the builders
      # and back for as long as it was missing.
      it "counts toward merge.max_rejections, and calls the arbitrator at the cap" do
        OpenLanes::Plans::PlanState.for(plan.feature.path)
                                   .sign!(agent: "staff-reviewer", round: 1, status: "Completed", note: "rejected 1/2")

        result = outcome.settle(checkout:, plan:, pull: pr, round:)

        aggregate_failures do
          expect(outcome.rejections(plan)).to eq(2)
          expect(result.note).to include("sent back for setup 2 of 2")
          expect(arbitration).to have_received(:call).with(hash_including(count: 2, max: 2))
        end
      end
    end

    it "rejects when CI turns red after verification" do
      edit_gh { it["prs"]["1"]["checks"] = [{ "name" => "ci", "state" => "FAILURE", "bucket" => "fail" }] }

      expect(outcome.settle(checkout:, plan:, pull: pr, round:).kind).to eq(:rejected)
      expect(comments.first).to include("CI is red on PR #1 after verification.")
      expect(OpenLanes::Engine::Verification.latest(plan.feature.path).report.verdict).to eq(:rejected)
    end
  end
end
