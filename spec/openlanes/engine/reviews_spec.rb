# frozen_string_literal: true

# A review round over a real `.plans` tree and the fake `gh`: what is under
# test is who counts, when the round is decided, and which label lands.
RSpec.describe OpenLanes::Engine::Reviews, :fake_gh, :tree do
  subject(:reviews) { described_class.new(agents:, review:) }

  let(:review) { OpenLanes::Vcs::Review.new(github: OpenLanes::Vcs::GitHub.new) }
  let(:agents_dir) { File.join(File.dirname(plans_root), "agents") }
  let(:agents) { OpenLanes::Agents::Registry.new(dir: agents_dir) }
  let(:starts) { "research" }
  let(:green) { [{ "name" => "ci", "state" => "SUCCESS", "bucket" => "pass" }] }
  let(:checks) { green }
  let(:pending_checks) { [{ "name" => "ci", "state" => "PENDING", "bucket" => "pending" }] }
  let(:staff) { agents.find("staff-reviewer") }
  let(:security) { agents.find("security-reviewer") }
  let(:design) { agents.find("design-reviewer") }
  let(:stages) { { "security-reviewer" => "", "design-reviewer" => "" } }

  def plan = OpenLanes::Plans::Tree.new(dir: plans_root).find("031.00")
  def state = OpenLanes::Plans::PlanState.for(plan.feature.path)
  def labels = gh.dig("prs", "1", "labels")
  def voted(name, note, round: 1) = reviews.vote!(plan, agents.find(name), round, note)

  before do
    FileUtils.mkdir_p(agents_dir)
    { "staff-reviewer" => "", "security-reviewer" => "starts: [research, planning]\n",
      "design-reviewer" => "starts: [research, planning]\n" }.each do |name, extra|
      extra += stages.fetch(name, "")
      File.write(File.join(agents_dir, "#{name}.md"),
        "---\nname: #{name}\nhandles: [ready_for_review, in_review]\nphase: review\nadvances_to: approved\nstarts_as: in_review\n#{extra}---\nbody")
    end
    File.write(File.join(agents_dir, "backend-coder.md"), "---\nname: backend-coder\nhandles: [in_review]\nadvances_to: rejected\n---\nbody")
    plans do |t|
      t.plan "031.00",
        :in_review,
        "three-reviewers",
        files: { "spec.md" => "---\nstarts: #{starts}\n---\n#{spec_body}" },
        prs:   [t.open(1, "Three reviewers")]
    end
    edit_gh do |data|
      data["labels"] = OpenLanes::Plans::ReviewLabel::ALL.map(&:name)
      data["prs"] = { "1" => gh_pr(title: "Three reviewers",
        url: "https://github.com/example/repo/pull/1",
        labels: %w[review-in-progress],
        checks:) }
    end
  end

  describe "#reviewers" do
    it "gives a plan that started at research all three, and no one else" do
      expect(reviews.reviewers(plan).map(&:name)).to contain_exactly("staff-reviewer", "security-reviewer", "design-reviewer")
    end

    context "when the plan starts at building" do
      let(:starts) { "building" }

      it { expect(reviews.reviewers(plan).map(&:name)).to eq(%w[staff-reviewer]) }
    end
  end

  # D10a: the counter folds a round's rejections into one by this stage.
  # Staff first; security and design only once staff has passed it and CI is
  # green. Started together, all three read a diff staff was about to send back.
  describe "#due?" do
    subject(:reviews) { described_class.new(agents:, review:, builds: ->(_) { build }) }

    let(:build) { :green }

    before do
      %w[security-reviewer design-reviewer].each do |name|
        path = File.join(agents_dir, "#{name}.md")
        File.write(path, File.read(path).sub("phase: review\n", "phase: review\nreview_stage: 2\n"))
      end
    end

    it "starts the first pass at once, and holds the second until the first has reported" do
      expect([staff, security, design].map { reviews.due?(plan, it) }).to eq([true, false, false])
    end

    it "starts the second pass once the first has passed and CI is green" do
      voted("staff-reviewer", "passed")
      expect([security, design].map { reviews.due?(plan, it) }).to eq([true, true])
    end

    it "never starts the second pass on a pull request the first rejected" do
      voted("staff-reviewer", "rejected 1/2")
      expect(reviews.due?(plan, security)).to be(false)
    end

    it "is not held by anything for an agent that is not a reviewer" do
      expect(reviews.due?(plan, agents.find("backend-coder"))).to be(true)
    end

    it "ends the round on the first pass's rejection, since the second never starts" do
      expect(reviews.decide(plan, staff, "rejected 1/2")).to have_attributes(pending?: false, target: :rejected)
    end

    %i[pending red none].each do |state|
      context "when CI is #{state}" do
        let(:build) { state }

        before { voted("staff-reviewer", "passed") }

        it "holds the second pass, and says so once" do
          allow(OpenLanes::UI).to receive(:log)
          2.times { expect(reviews.due?(plan, security)).to be(false) }
          expect(OpenLanes::UI).to have_received(:log)
            .with("review: the next reviewers wait for green CI, which is #{state}", plan: "031.00", level: state == :red ? :warn : :info).once
        end
      end
    end

    context "with no CI to ask, as in a run that publishes nothing" do
      subject(:reviews) { described_class.new(agents:, review:) }

      it "starts the second pass on the first one's word alone" do
        voted("staff-reviewer", "great")
        expect(reviews.due?(plan, design)).to be(true)
      end
    end
  end

  describe "#vote!" do
    before do
      state.update { it["moves"] = 5 }
      voted("security-reviewer", "rejected 1/2, vulnerability", round: 3)
    end

    it "records the verdict against the review round, the plan's moves when it was given" do
      expect(state.stages.last).to include("agent" => "security-reviewer", "round" => 3, "verdict" => "rejected 1/2, vulnerability", "review" => 5)
    end

    it "records the head the pull request had then, as the merge gate reads it" do
      expect(state.stages.last).to include("heads" => { "1" => "c0ffee1" })
    end

    it "records no head when GitHub does not say" do
      allow(review).to receive(:standing).and_raise(OpenLanes::Error, "gh is down")
      allow(OpenLanes::UI).to receive(:log)
      voted("staff-reviewer", "great")
      expect(state.stages.last).not_to include("heads")
    end
  end

  describe "staged review (plan 061, B5)" do
    subject(:reviews) { described_class.new(agents:, review:, changes: ->(_) { changed }) }

    let(:stages) { { "security-reviewer" => "review_stage: 2\n", "design-reviewer" => "review_stage: 2\nwatches: [\"lib/**\"]\n" } }
    let(:changed) { ["lib/openlanes/engine/reviews.rb"] }

    it "starts only staff-reviewer until it has passed" do
      expect([staff, security, design].map { reviews.due?(plan, it) }).to eq([true, false, false])
    end

    it "decides at once on a staff rejection, with no stage 2" do
      decision = reviews.decide(plan, staff, "rejected 1/2")
      expect([decision.pending?, decision.target]).to eq([false, :rejected])
    end

    it "leaves security and design pending after a staff approval" do
      expect(reviews.decide(plan, staff, "great").pending).to contain_exactly("security-reviewer", "design-reviewer")
    end

    it "starts stage 2 once staff's approval is on its stage" do
      voted("staff-reviewer", "great")
      expect([security, design].map { reviews.due?(plan, it) }).to eq([true, true])
    end

    context "when the diff touches nothing design-reviewer watches" do
      let(:changed) { ["README.md"] }

      it "skips design-reviewer" do
        voted("staff-reviewer", "great")
        expect([reviews.due?(plan, design), reviews.decide(plan, security, "passed").target]).to eq([false, :approved])
      end
    end

    it "still counts a stage-1 verdict from before a restart" do
      voted("staff-reviewer", "great")
      fresh = described_class.new(agents: OpenLanes::Agents::Registry.new(dir: agents_dir), review:, changes: ->(_) { changed })
      expect(fresh.decide(plan, security, "passed").pending).to eq(%w[design-reviewer])
    end
  end

  describe "#decide" do
    it "reads a note with no verdict as no vote" do
      expect(reviews.decide(plan, staff, "looks fine to me")).to be_nil
    end

    context "when reviewers are still to report" do
      subject(:decision) { reviews.decide(plan, security, "passed") }

      before { voted("staff-reviewer", "great") }

      it { is_expected.to be_pending }
      it { expect(decision.pending).to eq(%w[design-reviewer]) }
      it { expect(decision.note).to eq("passed; waiting for design-reviewer") }
      it { expect(decision.target).to be_nil }
    end

    # Plan 057: two rejections waited thirteen rounds for a reviewer whose
    # note nobody could read, and never reached the builder.
    context "when a reviewer rejects and the ones still to report are not running" do
      before { voted("staff-reviewer", "rejected 1/2") }

      it "decides the round without them" do
        decision = reviews.decide(plan, design, "rejected 1/2")
        expect([decision.pending?, decision.target, decision.pending]).to eq([false, :rejected, []])
      end

      it "waits for one that is reading the pull request now" do
        decision = reviews.decide(plan, design, "rejected 1/2", running: ["security-reviewer"])
        expect([decision.pending?, decision.pending]).to eq([true, ["security-reviewer"]])
      end

      it "reads a verdict signed as the whole ledger line" do
        voted("design-reviewer", "rejected 1/2")
        expect(reviews.decide(plan, security, "Completed, round 1 (passed)").target).to eq(:rejected)
      end
    end

    it "waits for the others while nobody has rejected, running or not" do
      expect(reviews.decide(plan, staff, "passed")).to have_attributes(pending?: true, pending: contain_exactly("security-reviewer", "design-reviewer"))
    end

    context "when the last reviewer reports" do
      subject(:decision) { reviews.decide(plan, design, last) }

      let(:last) { "great" }

      before do
        voted("staff-reviewer", "great")
        voted("security-reviewer", "passed")
      end

      it { is_expected.not_to be_pending }
      it { expect(decision.target).to eq(:approved) }
      it { expect(decision.verdict.names).to eq(%w[review-approved]) }
      it { expect(decision.note).to eq("review review-approved") }

      context "with a rejection" do
        let(:last) { "rejected 1/2: the page leaks" }

        it { expect(decision.target).to eq(:rejected) }
        it { expect(decision.verdict.names).to eq(%w[review-rejected]) }
      end

      context "with slop" do
        let(:last) { "slop" }

        it { expect(decision.target).to eq(:slop) }
      end

      context "with only one great among three" do
        let(:last) { "passed" }

        before { voted("staff-reviewer", "passed") }

        it { expect(decision.verdict.names).to eq(%w[review-passed]) }
        it { expect(decision.target).to eq(:approved) }
      end
    end

    context "when the security reviewer finds a vulnerability" do
      subject(:decision) { reviews.decide(plan, security, "rejected 1/2: an exploitable vulnerability in auth") }

      before do
        voted("staff-reviewer", "great")
        voted("design-reviewer", "great")
      end

      it { expect(decision.verdict.names).to eq(%w[review-rejected]) }
      it { expect(decision.verdict.opsec.name).to eq("opsec-rejected") }
    end

    context "when an earlier round's verdicts are on file" do
      subject(:decision) { reviews.decide(plan, staff, "great") }

      before do
        voted("security-reviewer", "rejected 1/2")
        voted("design-reviewer", "rejected 1/2")
        state.update { it["moves"] = 3 }
      end

      it "counts none of them" do
        expect(decision.pending).to contain_exactly("security-reviewer", "design-reviewer")
      end
    end

    context "when a reviewer reported twice in one round" do
      subject(:decision) { reviews.decide(plan, design, "great") }

      before do
        voted("staff-reviewer", "rejected 1/2")
        voted("staff-reviewer", "great", round: 2)
        voted("security-reviewer", "great")
      end

      it "counts its last" do
        expect(decision.target).to eq(:approved)
      end
    end

    context "when the plan starts at building" do
      let(:starts) { "building" }

      it "decides on staff-reviewer alone" do
        expect(reviews.decide(plan, staff, "great").verdict.names).to eq(%w[review-approved])
      end
    end
  end

  describe "#conclude" do
    subject(:concluded) { reviews.conclude(plan, decision) }

    let(:decision) { reviews.decide(plan, staff, verdict) }
    let(:starts) { "building" }
    let(:verdict) { "great" }

    it "labels the pull request with the round's verdict" do
      concluded
      expect(labels).to eq(%w[review-approved])
    end

    it { is_expected.to eq(decision) }

    context "when CI is red" do
      let(:checks) { [{ "name" => "ci", "state" => "FAILURE", "bucket" => "fail" }] }

      it "rejects instead, and says why" do
        aggregate_failures do
          expect(concluded.target).to eq(:rejected)
          expect(concluded.note).to eq("review review-approved; rejected: #1 CI is red")
          expect(labels).to eq(%w[review-rejected])
        end
      end
    end

    # Issue #303: pending is no answer about the code, and a push made as
    # the last reviewers started is what made it pending.
    context "when CI is pending" do
      let(:checks) { [{ "name" => "ci", "state" => "PENDING", "bucket" => "pending" }] }

      it "holds the verdict, and says why" do
        aggregate_failures do
          expect(concluded).to be_held
          expect(concluded.verdict).to eq(decision.verdict)
          expect(concluded.note).to eq("review review-approved; held: #1 CI pending")
        end
      end

      it "labels nothing, and takes review-in-progress off while nobody reads it" do
        concluded
        expect(labels).to be_empty
      end

      it "concludes the same decision once CI is green" do
        concluded
        edit_gh { it["prs"]["1"]["checks"] = green }

        aggregate_failures do
          expect(reviews.conclude(plan, decision)).to eq(decision)
          expect(labels).to eq(%w[review-approved])
        end
      end
    end

    context "when the round rejected" do
      let(:verdict) { "rejected 1/2" }

      it "labels it rejected while CI is pending too" do
        edit_gh { it["prs"]["1"]["checks"] = [{ "name" => "ci", "state" => "PENDING", "bucket" => "pending" }] }

        aggregate_failures do
          expect(concluded).to eq(decision)
          expect(labels).to eq(%w[review-rejected])
        end
      end

      it "labels it rejected while CI is red too" do
        concluded
        expect(labels).to eq(%w[review-rejected])
      end
    end

    # One HTTP 502 once read as "nothing refused", and approved a plan
    # whose CI had just turned red.
    context "when gh fails as the label goes on" do
      before do
        allow(review).to receive(:call).and_raise(OpenLanes::Error, "gh is down")
        allow(OpenLanes::UI).to receive(:log)
      end

      it "holds a passing verdict, since nothing is known about CI" do
        aggregate_failures do
          expect(concluded).to be_held
          expect(concluded.reason).to eq(described_class::Labels::Unasked.new(reason: "gh is down"))
          expect(concluded.note).to eq("review review-approved; held: GitHub could not be asked (gh is down)")
        end
      end

      it "logs it" do
        concluded
        expect(OpenLanes::UI).to have_received(:log).with("could not label 031.00: gh is down", level: :warn, plan: "031.00")
      end

      context "when the round rejected" do
        let(:verdict) { "rejected 1/2" }

        it { is_expected.to eq(decision) }
      end
    end

    context "when gh fails as the pull request is read" do
      before do
        allow(review).to receive(:standing).and_raise(OpenLanes::Error, "gh is down")
        allow(OpenLanes::UI).to receive(:log)
        concluded
      end

      it { is_expected.to be_held }

      it "labels nothing" do
        expect(labels).to eq(%w[review-in-progress])
      end

      it "logs it" do
        expect(OpenLanes::UI).to have_received(:log).with("could not read the pull requests of 031.00: gh is down", level: :warn, plan: "031.00")
      end
    end

    context "when gh fails as red CI is labelled" do
      let(:checks) { [{ "name" => "ci", "state" => "FAILURE", "bucket" => "fail" }] }
      let(:real) { review.method(:call) }

      before do
        real
        allow(review).to receive(:call) do |pr:, label:, **rest|
          raise OpenLanes::Error, "gh is down" if label == "review-rejected"

          real.call(pr:, label:, **rest)
        end
        allow(OpenLanes::UI).to receive(:log)
      end

      it "holds the verdict, to say it once GitHub answers" do
        expect(concluded).to be_held
      end
    end

    # The round's start takes `review-rejected` off, so one that is there
    # was put on while the reviewers read.
    context "when a person labelled the pull request review-rejected meanwhile" do
      before { edit_gh { it["prs"]["1"]["labels"] = %w[review-in-progress review-rejected] } }

      it "rejects, as red CI does, and says why" do
        aggregate_failures do
          expect(concluded.target).to eq(:rejected)
          expect(concluded.note).to eq("review review-approved; rejected: #1 carries review-rejected")
        end
      end

      it "leaves the person's label, and takes review-in-progress off" do
        concluded
        expect(labels).to eq(%w[review-rejected])
      end

      # Sent back by the round before the pull request watch looked, a
      # builder once got the label's name and nothing to act on.
      context "with an agent that fixes what was rejected" do
        let(:mail) { OpenLanes::Plans::Mailbox.new(dir: plan.feature.path).messages }

        before do
          File.write(File.join(agents_dir, "fixer.md"), "---\nname: fixer\nhandles: [rejected]\nadvances_to: ready_for_review\n---\nbody")
          edit_gh do |data|
            data["prs"]["1"]["comments"] = [{ "author" => { "login" => "a-person" }, "body" => "The retry loop never ends.", "url" => "https://github.com/example/repo/pull/1#issuecomment-9" }]
          end
        end

        it "mails it what the person wrote, and says who was mailed" do
          aggregate_failures do
            expect(concluded.note).to eq("review review-approved; rejected: #1 carries review-rejected; mailed fixer")
            expect(mail.map { [it.from, it.to] }).to eq([%w[github fixer]])
            expect(mail.first.body).to include("PR #1 was labelled review-rejected on GitHub.", "a-person", "The retry loop never ends.")
          end
        end

        it "holds the verdict, and sends nothing back, when the comments cannot be read" do
          allow(review).to receive(:comments).and_raise(OpenLanes::Error, "gh is down")
          allow(OpenLanes::UI).to receive(:log)

          aggregate_failures do
            expect(concluded).to be_held
            expect(mail).to be_empty
            expect(labels).to eq(%w[review-in-progress review-rejected])
          end
        end
      end
    end

    context "when the pull request is no longer open on GitHub" do
      before { edit_gh { it["prs"]["1"]["state"] = "CLOSED" } }

      it "holds the verdict, and labels nothing" do
        aggregate_failures do
          expect(concluded).to be_held
          expect(concluded.note).to eq("review review-approved; held: #1 is no longer open on GitHub")
          expect(labels).to eq(%w[review-in-progress])
        end
      end
    end

    # A verdict is for the commit it was given on, whether the round is
    # concluded as the last reviewer signs or after a wait for CI.
    describe "a round whose pull request moved under it" do
      before do
        decision
        voted("staff-reviewer", verdict)
        allow(OpenLanes::UI).to receive(:log)
      end

      it { is_expected.to eq(decision) }

      # Labels and checks were once read again, by two more calls a minute
      # for every plan that waited.
      context "when CI is still pending" do
        let(:checks) { pending_checks }

        # As it is every minute after the first, which takes
        # `review-in-progress` off.
        it "asks GitHub once for all it reads, while it waits" do
          reviews.conclude(plan, decision)
          File.write(gh_log, "")
          concluded
          expect(gh_calls.map { it.first(2) }).to eq([%w[pr view]])
        end
      end

      context "when a commit was pushed to the pull request since" do
        before { edit_gh { it["prs"]["1"]["head"] = "deadbee" } }

        it "is reviewed again, and nothing is labelled" do
          aggregate_failures do
            expect(concluded).to be_reopened
            expect(concluded.note).to eq("review review-approved; #1 has a new head since its review")
            expect(labels).to eq(%w[review-in-progress])
          end
        end

        # A branch pushed to in a loop once cost a round per push.
        it "waits while CI has not answered for the new head: a head is reviewed once CI has run on it" do
          edit_gh { it["prs"]["1"]["checks"] = pending_checks }

          aggregate_failures do
            expect(concluded).to be_held
            expect(concluded.reason).to eq(described_class::Labels::Moved.new(pr: 1))
            expect(concluded.reason).not_to be_pending
          end
        end

        it "rejects when CI is red on the new head, and starts no review of it" do
          edit_gh { it["prs"]["1"]["checks"] = [{ "name" => "ci", "state" => "FAILURE", "bucket" => "fail" }] }
          expect(concluded.target).to eq(:rejected)
        end
      end

      # `gh` failing as a verdict was signed once read as a moved head, and
      # started the reviewers again every interval.
      context "when the head could not be read as the verdict was given" do
        before do
          state.update { |data| data["stages"].each { it.delete("heads") } }
        end

        it "takes the head there is now, says so, and reviews nothing again" do
          aggregate_failures do
            expect(concluded).to eq(decision)
            expect(state.stages.map { it["heads"] }).to eq([{ "1" => "c0ffee1" }])
            expect(labels).to eq(%w[review-approved])
            expect(OpenLanes::UI).to have_received(:log).with(a_string_including("head not read as staff-reviewer reviewed"), level: :warn, plan: "031.00")
          end
        end

        it "is held on CI while it is pending, as a round whose head is known" do
          edit_gh { it["prs"]["1"]["checks"] = pending_checks }
          expect(concluded.reason).to be_pending
        end
      end
    end

    # The start records the head, before the packet is built: a verdict is
    # for what its reviewer was handed, not for what was there as it signed.
    describe "the head a verdict is recorded for" do
      before { state.stage!(agent: "staff-reviewer", round: 1, reset: true, status: "Started", heads: reviews.heads(plan)) }

      it "is the one read as the reviewer began, whatever is there as it signs" do
        edit_gh { it["prs"]["1"]["head"] = "deadbee" }
        voted("staff-reviewer", verdict)
        expect(state.stages.last["heads"]).to eq("1" => "c0ffee1")
      end

      it "is nothing when GitHub cannot be asked" do
        allow(review).to receive(:standing).and_raise(OpenLanes::Error, "gh is down")
        allow(OpenLanes::UI).to receive(:log)
        expect(reviews.heads(plan)).to be_nil
      end
    end

    # A person's `/restart` of a plan under review.
    describe "#hand_back!" do
      let(:starts) { "research" }
      let(:stages) { { "security-reviewer" => "review_stage: 2\n", "design-reviewer" => "review_stage: 2\n" } }

      before { voted("staff-reviewer", "great") }

      it "leaves the later group nothing of the first group's old verdict to start on" do
        expect { reviews.hand_back!(plan) }.to change { reviews.due?(plan, design) }.from(true).to(false)
      end
    end

    context "without a pull request to label" do
      let(:review) { nil }

      it { is_expected.to eq(decision) }
    end
  end

  # The security reviewer's verdict is said on its own, beside the round's.
  describe "#conclude, with the security reviewer's verdict" do
    def concluded_with(note)
      voted("staff-reviewer", "great")
      voted("design-reviewer", "great")
      voted("security-reviewer", note)
      reviews.conclude(plan, reviews.decide(plan, security, note))
      labels
    end

    it "labels a pull request it found nothing in opsec-approved" do
      expect(concluded_with("great")).to eq(%w[review-approved opsec-approved])
    end

    it "labels one it let through with concerns opsec-concerned-approved" do
      expect(concluded_with("passed")).to eq(%w[review-approved opsec-concerned-approved])
    end

    it "labels one it rejected opsec-rejected, beside review-rejected" do
      expect(concluded_with("rejected 1/2, vulnerability")).to eq(%w[review-rejected opsec-rejected])
    end

    it "says the security verdict on a round CI turned into a rejection too" do
      edit_gh { it["prs"]["1"]["checks"] = [{ "name" => "ci", "state" => "FAILURE", "bucket" => "fail" }] }

      expect(concluded_with("great")).to eq(%w[review-rejected opsec-approved])
    end
  end

  # A held round is read off state.json, so the engine that concludes it
  # need not be the one that counted it.
  describe "#held" do
    subject(:held) { reviews.held(plan) }

    let(:stages) { { "security-reviewer" => "review_stage: 2\n", "design-reviewer" => "review_stage: 2\n" } }

    it { is_expected.to be_nil }

    context "when the first group has passed and the second has not reported" do
      before { voted("staff-reviewer", "great") }

      it { is_expected.to be_nil }
    end

    context "when every reviewer has passed it" do
      before do
        voted("staff-reviewer", "great")
        voted("security-reviewer", "passed")
        voted("design-reviewer", "great", round: 2)
      end

      it "is the round's passing decision, as it was first decided" do
        aggregate_failures do
          expect(held.decision).to have_attributes(target: :approved, pending: [], note: "review review-approved")
          expect(held.decision.verdict.opsec.name).to eq("opsec-concerned-approved")
          expect(held.round).to eq(2)
        end
      end

      it "is nothing once the approval is recorded" do
        state.finish!("approved")
        expect(held).to be_nil
      end

      it "is nothing in a later visit to 👀, which is a round of its own" do
        state.state!(:rejected)
        state.state!(:in_review)
        expect(held).to be_nil
      end

      it "is nothing for a reviewer that rejected" do
        voted("design-reviewer", "rejected 1/2", round: 2)
        expect(held).to be_nil
      end

      # A person's `/restart`: nothing moves the folder, and the stages
      # say the pull request is being read a second time.
      context "when a reviewer was started again after its verdict" do
        def started(name, round) = state.stage!(agent: name, round:, reset: true, status: "Started")

        before { started("staff-reviewer", 2) }

        it "is nothing: the verdicts from before it do not count" do
          expect(held).to be_nil
        end

        it "is nothing once that reviewer has passed it again, until the later group has too" do
          voted("staff-reviewer", "great", round: 2)
          expect(held).to be_nil
        end

        it "is the round every reviewer has passed again" do
          voted("staff-reviewer", "great", round: 2)
          %w[security-reviewer design-reviewer].each do |name|
            started(name, 3)
            voted(name, "great", round: 3)
          end

          expect(held.decision).to have_attributes(target: :approved, note: "review review-approved")
        end
      end

      context "when the round was handed back over a new head" do
        before { reviews.reopen!(plan) }

        it { is_expected.to be_nil }

        it "counts no reviewer's round as spent, in the engine after this one either" do
          rounds = OpenLanes::Plans::Rounds.from(state)
          expect(%w[staff-reviewer security-reviewer design-reviewer].map { rounds.used(it, :in_review, moves: state.moves) }).to eq([0, 0, 0])
        end

        it "says on the pull request that it is being read again" do
          expect(labels).to include("review-in-progress")
        end
      end

      # No reviewer is routed to a plan with no open pull request, so the
      # round is found by who gave a verdict.
      context "when every pull request was closed" do
        def record(state)
          file = File.join(plan.feature.path, "pull-requests.md")
          File.write(file, File.read(file).sub("Open 🟡", state))
        end

        it "is a hold on nothing, naming the pull requests" do
          record("Closed 🔴")
          expect(held).to have_attributes(closed?: true, closed: %w[1])
        end

        it "is nothing once one of them merged, which is the resync's to archive" do
          record("Merged 🟣")
          expect(held).to be_nil
        end
      end
    end

    # The wait for CI has verification's ceiling, and like it only warns.
    describe "a round that has waited for CI" do
      subject(:reviews) { described_class.new(agents:, review:, ci_pending_limit: -> { 3600.0 }) }

      let(:starts) { "building" }
      let(:began) { Time.utc(2026, 11, 18, 21, 40) }
      let(:waiting) { reviews.held(plan) }

      before do
        voted("staff-reviewer", "great")
        state.stage!(agent: "staff-reviewer", round: 1, finished_at: began.iso8601)
      end

      it "counts from the last reviewer's round" do
        expect(waiting.since).to eq(began)
      end

      it "is not stalled within ci_pending_hours" do
        expect(reviews.stalled?(waiting, now: began + 3599)).to be(false)
      end

      it "is stalled past it" do
        expect(reviews.stalled?(waiting, now: began + 3601)).to be(true)
      end

      it "is never stalled when no stage says when it began" do
        expect(reviews.stalled?(waiting.with(since: nil), now: began + 99_999)).to be(false)
      end
    end
  end

  # `review-in-progress` comes off after each group of reviewers, not only
  # at the end of the round.
  describe "#paused" do
    subject(:paused) { reviews.paused(plan, decision) }

    let(:decision) { reviews.decide(plan, staff, "great") }
    let(:stages) { { "security-reviewer" => "review_stage: 2\n", "design-reviewer" => "review_stage: 2\n" } }

    before do
      decision
      voted("staff-reviewer", "great")
    end

    it "labels the pull request with the first group's verdict, in place of review-in-progress" do
      aggregate_failures do
        expect(decision).to be_pending
        expect(paused).to eq(decision)
        expect(labels).to eq(%w[review-approved])
      end
    end

    it "puts review-in-progress back beside that verdict when the next group starts" do
      paused
      reviews.started(plan)

      expect(labels).to eq(%w[review-approved review-in-progress])
    end

    context "when CI is not green yet" do
      let(:checks) { [{ "name" => "ci", "state" => "PENDING", "bucket" => "pending" }] }

      it "still takes review-in-progress off, and gives no passing verdict" do
        paused
        expect(labels).to be_empty
      end
    end

    context "when a later reviewer has reported and another has not" do
      before { voted("security-reviewer", "great") }

      it "leaves the pull request in progress" do
        paused
        expect(labels).to eq(%w[review-in-progress])
      end
    end

    context "when gh fails" do
      before do
        allow(review).to receive(:call).and_return(OpenLanes::Vcs::Review::Result.new(pr: 1, from: [], to: "review-approved", ci: :red, refused: true, reason: "CI is red", dry_run: false))
        allow(review).to receive(:finish).and_raise(OpenLanes::Error, "gh is down")
        allow(OpenLanes::UI).to receive(:log)
      end

      it "logs it, and the round goes on" do
        aggregate_failures do
          expect(paused).to eq(decision)
          expect(OpenLanes::UI).to have_received(:log).with("could not take review-in-progress off 031.00: gh is down", level: :warn, plan: "031.00")
        end
      end
    end

    context "without a pull request to label" do
      let(:review) { nil }

      it { is_expected.to eq(decision) }
    end
  end

  describe "#started" do
    it "marks every open pull request in progress" do
      edit_gh { it["prs"]["1"]["labels"] = %w[ready-for-review] }
      reviews.started(plan)
      expect(labels).to eq(%w[review-in-progress])
    end
  end
end
