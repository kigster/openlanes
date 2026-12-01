# frozen_string_literal: true

require_relative "live_context"

RSpec.describe OpenLanes::Live::Commands, :tree do
  subject(:commands) do
    described_class.new(store:, keys:, node:, run_state:, claims:, clock: -> { Time.utc(2026, 10, 13, 9) })
  end

  include_context "with a live run"

  let(:sent) { [] }

  # Queue commands the way the API server does.
  def send_command(kind, plan: nil, agent: nil, id: "C#{sent.size + 1}", **payload)
    sent << id
    OpenLanes::Live.enqueue(store:, keys:, input: { id:, kind:, plan:, agent:, payload: })
  end

  def apply = commands.call(dispatcher)

  def reply_to(id) = JSON.parse(store.hget(keys.done, id))

  def control_of(key) = File.read(dispatcher.job(key).handle.control).strip

  def mailbox(ordinal) = OpenLanes::Plans::Mailbox.new(dir: path_of(ordinal)).messages

  describe "delivery" do
    before do
      building("001.00", "tax-rule-dsl")
      start_agents
      send_command("hold", plan: "001.00", agent: dispatcher.running.first.task.agent.name, id: "01JA")
    end

    it "applies a command once, records its reply in done and on replies, and acknowledges it" do
      aggregate_failures do
        expect(apply.map(&:wire)).to eq([{ id: "01JA", status: "done", reason: nil, at: "2026-10-13T09:00:00Z" }])
        expect(reply_to("01JA")).to include("status" => "done")
        expect(OpenLanes::Live.replies(store:, keys:, after: "0").map(&:last).map { it["id"] }).to eq(%w[01JA])
        expect(store.xreadgroup(keys.commands, OpenLanes::Live::Keys::GROUP, node.name, id: "0")).to eq([])
      end
    end

    it "nudges the pages for the reply, once it is on the stream" do
      news = OpenLanes::Live::News.subscribe(store:, keys:)
      apply
      expect(news.next_message(0)&.last).to eq('{"kind":"reply"}')
    ensure
      news&.close
    end

    context "when the same id arrives again" do
      before do
        apply
        send_command("message", plan: "001.00", agent: "frontend-coder", id: "01JA", text: "second time")
      end

      it "answers it with its first reply, and does not apply it again" do
        aggregate_failures do
          expect(apply.map(&:status)).to eq(%w[done])
          expect(mailbox("001.00")).to be_empty
          expect(OpenLanes::Live.replies(store:, keys:, after: "0").size).to eq(2)
        end
      end
    end

    it "takes up the commands a dead engine read but never acknowledged" do
      store.xgroup_create(keys.commands, OpenLanes::Live::Keys::GROUP)
      store.xreadgroup(keys.commands, OpenLanes::Live::Keys::GROUP, node.name)
      expect(apply.map(&:id)).to eq(%w[01JA])
    end

    # #59: a Redis restarted empty takes the consumer group with it, and
    # XREADGROUP's NOGROUP stopped the engine.
    it "makes the group again when Redis lost it, and still reads the command" do
      commands.call(dispatcher)
      store.del(keys.commands)
      send_command("hold", plan: "001.00", agent: dispatcher.running.first.task.agent.name, id: "01JB")

      expect(apply.map(&:id)).to eq(%w[01JB])
    end

    it "carries on, and says so, when Redis goes away" do
      allow(store).to receive(:xreadgroup).and_raise(OpenLanes::Live::Unavailable, "gone")
      allow(OpenLanes::UI).to receive(:log)
      expect(apply).to eq([])
      expect(OpenLanes::UI).to have_received(:log).with("commands not read: gone")
    end

    it "says what came from the page, once, naming the plan and agent it addresses" do
      allow(OpenLanes::UI).to receive(:log)
      apply
      apply
      expect(OpenLanes::UI).to have_received(:log)
        .with("from the page: hold", plan: "001.00", agent: dispatcher.running.first.task.agent.name).once
    end

    it "is a block the dispatcher calls at the top of its tick" do
      dispatcher.before_tick(&commands)
      dispatcher.tick
      expect(reply_to("01JA")["status"]).to eq("done")
    end
  end

  describe "a malformed command" do
    it "is refused under its own id when it has one" do
      store.xadd(keys.commands, { json: JSON.generate(id: "01JB", kind: "dance") })
      expect(apply.map { [it.id, it.status, it.reason] }).to match([["01JB", "refused", a_string_including("unknown kind")]])
    end

    context "when it carries no id" do
      let!(:entry) { store.xadd(keys.commands, { json: "{not json" }) }

      it "is refused under its stream id" do
        expect(apply.map { [it.id, it.status] }).to eq([[entry, "refused"]])
      end
    end

    context "when its id is unusable" do
      let!(:entry) { store.xadd(keys.commands, { json: JSON.generate(id: "a b", kind: "stop_all") }) }

      it "is refused under its stream id" do
        expect(apply.map(&:id)).to eq([entry])
      end
    end
  end

  describe "answer" do
    before { blocked("002.00", "rebase", "# Blocked\n\n## B1 Rebase\nanswers: yes, no\n\nShould I rebase?\n") }

    it "appends a signed A<n> to blocked.md" do
      send_command("answer", plan: "002.00", question: "B1", text: "yes")
      apply
      expect(File.read(File.join(path_of("002.00"), "blocked.md")))
        .to end_with("Should I rebase?\n\n## A1\n\nyes\n\nAnswered by dana on 2026-10-13\n<!-- cmd:C1 -->\n")
    end

    # A Redis that fails after the answer is written leaves the command
    # unacknowledged; applied again, it must find its own answer.
    it "writes nothing the second time the same command is applied" do
      send_command("answer", plan: "002.00", question: "B1", text: "yes", id: "01JX")
      allow(store).to receive(:multi).and_raise(OpenLanes::Live::Unavailable, "gone")
      allow(OpenLanes::UI).to receive(:log)
      apply
      allow(store).to receive(:multi).and_call_original
      aggregate_failures do
        expect(apply.map { [it.id, it.status, it.reason] }).to eq([["01JX", "done", nil]])
        expect(File.read(File.join(path_of("002.00"), "blocked.md")).scan("## A1").size).to eq(1)
      end
    end

    # Issue 300: an aged-out block is filed under deferred/, and the page's
    # answer was refused with "there is no plan".
    context "when the plan aged out into deferred/" do
      let(:filed) { File.join(plans_root, "deferred", File.basename(path_of("002.00")).sub("⭕️", "💤")) }

      before do
        from = path_of("002.00")
        FileUtils.mkdir_p(File.dirname(filed))
        FileUtils.mv(from, filed)
        File.write(File.join(filed, "delayed.md"), "Deferred by aging on 2026-10-01.\n\n#{OpenLanes::Lifecycle::AgingNote::TRIGGER}\n")
      end

      it "appends the answer in the folder where it lies" do
        send_command("answer", plan: "002.00", question: "B1", text: "yes")

        aggregate_failures do
          expect(apply.map { [it.status, it.reason] }).to eq([["done", nil]])
          expect(File.read(File.join(filed, "blocked.md"))).to include("## A1\n\nyes\n\nAnswered by dana on 2026-10-13")
        end
      end

      it "holds its question, and still refuses a command that would work the plan" do
        send_command("hold_blocked", plan: "002.00", question: "B1")
        send_command("resume", plan: "002.00", agent: "backend-coder")

        aggregate_failures do
          expect(apply.map(&:reason)).to eq([nil, "002.00 is set aside in deferred/: answer its open questions to bring it back first"])
          expect(run_state.question_held?("002.00/B1")).to be(true)
        end
      end
    end

    it "refuses each command that would work a plan set aside in deferred/, and says what brings it back" do
      path = path_of("002.00")
      FileUtils.mkdir_p(File.join(plans_root, "deferred"))
      FileUtils.mv(path, File.join(plans_root, "deferred", File.basename(path).sub("⭕️", "💤")))
      send_command("discard", plan: "002.00")
      send_command("message", plan: "002.00", agent: "backend-coder", text: "hello")

      expect(apply.map(&:reason).uniq).to eq(["002.00 is set aside in deferred/: answer its open questions to bring it back first"])
    end

    it "does not answer twice" do
      File.write(File.join(path_of("002.00"), "blocked.md"), "\n## A1\n\nno\n", mode: "a")
      send_command("answer", plan: "002.00", question: "1", text: "yes")
      expect(apply.map(&:reason)).to eq(["B1 already has an answer waiting"])
    end

    it "refuses a question the file does not ask, a number that is not one, and a plan that is not there" do
      send_command("answer", plan: "002.00", question: "B9", text: "yes")
      send_command("answer", plan: "002.00", question: "Q", text: "yes")
      send_command("answer", plan: "099.00", question: "B1", text: "yes")
      send_command("answer", plan: "x", question: "B1", text: "yes")
      expect(apply.map(&:reason)).to eq(["002.00 has no open question B9", "Q is not a question number like B2",
                                         "there is no plan 099.00", "x is not a plan number"])
    end
  end

  # E1: the harness's own request for more time or rounds, X<n>.
  describe "answer to X<n>" do
    before do
      building("001.00", "tax-rule-dsl")
      start_agents
    end

    after { executor.release_all }

    let(:agent) { dispatcher.running.first.task.agent.name }
    let(:plan) { OpenLanes::Plans::PlanState.for(path_of("001.00")) }

    it "gives a running agent more time on the clock it is running on" do
      plan.ask_extension!(agent:, state: :building, round: 1, limit: "time")
      send_command("answer", plan: "001.00", question: "X1", text: "c) Extend Time by 20 minutes")
      aggregate_failures do
        expect(apply.map { [it.status, it.reason] }).to eq([["done", "backend-coder has 20 more minutes"]])
        expect(plan.extensions.first).to include("answer" => "c", "by" => "dana", "grant" => "live", "seconds" => 1200)
      end
    end

    it "gives a round to an agent that is not running, and refuses what is not a choice or not open" do
      plan.ask_extension!(agent: "researcher", state: :building, round: 1, limit: "rounds")
      send_command("answer", plan: "001.00", question: "X1", text: "never")
      send_command("answer", plan: "001.00", question: "X1", text: "a) Extend Rounds by 1")
      send_command("answer", plan: "001.00", question: "X1", text: "b")
      aggregate_failures do
        expect(apply.map(&:reason)).to eq(['X1 takes a), b) or c), not "never"', "researcher gets one more round",
                                           "001.00 has no open request X1"])
        expect(plan.extensions.first).to include("answer" => "a", "grant" => "round")
      end
    end
  end

  # R4 (plan 032, U3): desired_codebase_quality, asked once per project as Q1.
  describe "answer to Q1" do
    before do
      plans { |t| t.plan "001.00", :in_review, "tax-rule-dsl" }
      OpenLanes::Engine::QualityQuestion.ask!(path_of("001.00"))
    end

    let(:config) { File.join(File.dirname(plans_root), OpenLanes::Config::FILE) }

    it "writes the chosen quality into .openlanes/config.yml, and refuses what is not a choice or not open" do
      send_command("answer", plan: "001.00", question: "Q1", text: "maybe")
      send_command("answer", plan: "001.00", question: "Q1", text: "c) mvp: the fastest")
      send_command("answer", plan: "001.00", question: "Q1", text: "a")
      aggregate_failures do
        expect(apply.map(&:reason)).to eq(['Q1 takes a), b) or c), not "maybe"', "desired_codebase_quality: mvp in .openlanes/config.yml",
                                           "001.00 has no open question Q1"])
        expect(File.read(config)).to eq("desired_codebase_quality: mvp\n")
        expect(OpenLanes::Plans::PlanState.for(path_of("001.00")).quality_ask).to include("answer" => "mvp", "by" => "dana")
      end
    end
  end

  # A dependency cycle, asked as C1 on its lowest plan.
  describe "answer to C1" do
    def needs(*ordinals) = "---\ndepends_on: #{ordinals.inspect}\n---\n#{spec_body}"

    def declared(ordinal) = OpenLanes::Plans::Spec.parse(File.read(File.join(path_of(ordinal), "spec.md"))).depends_on

    before do
      plans do |t|
        t.plan "001.00", :planned, "a", files: { "spec.md" => needs("002.00") }
        t.plan "002.00", :planned, "b", files: { "spec.md" => needs("001.00") }
      end
    end

    it "frees the lowest plan for the option, and refuses what names no plan or finds no cycle left" do
      send_command("answer", plan: "001.00", question: "C1", text: "maybe")
      send_command("answer", plan: "002.00", question: "C1", text: "a")
      send_command("answer", plan: "001.00", question: "C1", text: "a) Remove 001.00's dependency on 002.00, so 001.00 runs next")
      send_command("answer", plan: "001.00", question: "C1", text: "a")
      aggregate_failures do
        expect(apply.map(&:reason)).to eq(['C1 takes a) or one of 001.00, 002.00, not "maybe"', "002.00 has no open question C1",
                                           "001.00 no longer depends on 002.00", "001.00 has no open question C1"])
        expect(declared("001.00")).to eq([])
        expect(declared("002.00")).to eq(["001.00"])
      end
    end

    it "frees the plan named in words" do
      send_command("answer", plan: "001.00", question: "C1", text: "002")
      expect(apply.map(&:reason)).to eq(["002.00 no longer depends on 001.00"])
      expect(declared("002.00")).to eq([])
    end
  end

  # Plan 009: the 💣 notice's three buttons.
  describe "the bomb commands" do
    def bomb(ordinal, slug, questions)
      plans do |t|
        t.plan ordinal, :bomb, slug, files: { "spec.md" => spec_body, "plan.md" => "# Plan\n\n## Unit 1\n", "blocked.md" => questions }
      end
    end

    def blocked_md(ordinal) = File.read(File.join(path_of(ordinal), "blocked.md"))

    before { bomb("002.00", "feed", "## B1 Which feed?\n\n## A1\n\nThe vendor's.\n\n## B2 How often?\n") }

    describe "respond" do
      it "answers the first question still without an answer, as answer would" do
        send_command("respond", plan: "002.00", text: "Hourly.")

        aggregate_failures do
          expect(apply.map { [it.status, it.reason] }).to eq([["done", "answered B2"]])
          expect(blocked_md("002.00")).to end_with("## B2 How often?\n\n## A2\n\nHourly.\n\nAnswered by dana on 2026-10-13\n<!-- cmd:C1 -->\n")
        end
      end

      it "writes nothing the second time the same command is applied" do
        send_command("respond", plan: "002.00", text: "Hourly.", id: "01JR")
        allow(store).to receive(:multi).and_raise(OpenLanes::Live::Unavailable, "gone")
        allow(OpenLanes::UI).to receive(:log)
        apply
        allow(store).to receive(:multi).and_call_original
        apply

        expect(blocked_md("002.00").scan("## A2").size).to eq(1)
      end

      it "refuses when every question already has an answer waiting" do
        File.write(File.join(path_of("002.00"), "blocked.md"), "\n## A2\n\nDaily.\n", mode: "a")
        send_command("respond", plan: "002.00", text: "Hourly.")

        expect(apply.map { [it.status, it.reason] }).to eq([["refused", "every question 002.00 asks already has an answer waiting"]])
      end
    end

    describe "resume_anyway" do
      it "lifts the halt for 24 hours, in state.json" do
        send_command("resume_anyway", plan: "002.00")

        aggregate_failures do
          expect(apply.map { [it.status, it.reason] }).to eq([["done", "002.00 halts nothing until 2026-10-14T09:00:00Z"]])
          expect(OpenLanes::Plans::PlanState.for(path_of("002.00")).resume_until).to eq(Time.utc(2026, 10, 14, 9))
        end
      end
    end

    describe "pause_discuss" do
      before do
        building("003.00", "other")
        start_agents
      end

      it "holds every running agent and changes no file" do
        before = Dir.glob(File.join(plans_root, "**", "*")).to_h { [it, File.file?(it) ? File.read(it) : nil] }
        send_command("pause_discuss", plan: "002.00")
        replies = apply
        after = Dir.glob(File.join(plans_root, "**", "*")).to_h { [it, File.file?(it) ? File.read(it) : nil] }

        aggregate_failures do
          expect(replies.map(&:status)).to eq(%w[done])
          expect(dispatcher.running.map { control_of(it.key) }).to all(eq("HOLD"))
          expect(dispatcher.running.map { run_state.car_held?(it.key) }).to all(be(true))
          expect(after).to eq(before)
        end
      end
    end

    it "refuses all three on a plan that is not a 💣" do
      blocked("004.00", "plain", "## B1 Which?\n")
      send_command("respond", plan: "004.00", text: "x")
      send_command("pause_discuss", plan: "004.00")
      send_command("resume_anyway", plan: "004.00")

      expect(apply.map { [it.status, it.reason] }).to all(eq(["refused", "004.00 is ⭕ Technical Block, not a 💣"]))
    end

    it "is refused before it is queued without the text a response carries" do
      expect { send_command("respond", plan: "002.00") }
        .to raise_error(OpenLanes::Live::Command::Invalid, "respond needs payload text")
    end
  end

  describe "hold_blocked and release_hold" do
    before do
      blocked("002.00", "rebase", "## B1 Rebase\n\nShould I?\n")
      send_command("hold_blocked", plan: "002.00", question: "B1")
      apply
    end

    it "marks the question held in the run state" do
      expect(run_state.question_held?("002.00/B1")).to be(true)
    end

    it "unmarks it when released" do
      send_command("release_hold", plan: "002.00", question: "B1")
      apply
      expect(run_state.question_held?("002.00/B1")).to be(false)
    end
  end

  describe "resume" do
    before { building("001.00", "tax-rule-dsl") }

    it "leaves the person's note for the interrupted agent and hands back its round" do
      OpenLanes::Plans::PlanState.for(path_of("001.00")).stage!(agent: "backend-coder", round: 1, status: "Interrupted")
      allow(dispatcher).to receive(:resume).and_call_original
      send_command("resume", plan: "001.00", note: "the parser is done")
      aggregate_failures do
        expect(apply.map(&:reason)).to eq(["backend-coder resumes on 001.00 at its next turn"])
        expect(mailbox("001.00").map { [it.from, it.to, it.body] }).to eq([["human", "backend-coder", "RESUME: the parser is done"]])
        expect(dispatcher).to have_received(:resume).with(OpenLanes::Plans::Ordinal.parse("001.00"), "backend-coder")
      end
    end

    it "uses a standing note when the person wrote none" do
      OpenLanes::Plans::PlanState.for(path_of("001.00")).stage!(agent: "frontend-coder", round: 1, status: "Interrupted")
      send_command("resume", plan: "001.00")
      apply
      expect(mailbox("001.00").map(&:body)).to eq(["RESUME: carry on from your last resume note"])
    end

    it "refuses a plan nobody was interrupted on" do
      send_command("resume", plan: "001.00")
      expect(apply.map(&:status)).to eq(%w[refused])
    end
  end

  describe "discard in a shared checkout" do
    before { building("001.00", "tax-rule-dsl") }

    it "is refused before any agent is stopped, saying why" do
      send_command("discard", plan: "001.00")
      expect(apply.first.reason).to include("this run has none: under --isolation shared")
    end
  end

  describe "rule_finding" do
    before do
      building("001.00",
        "tax-rule-dsl",
        files: { "pull-requests.md" => "# Pull Requests\n\n## Findings: staff-reviewer\n\n### F1 [critical] lib/a.rb:3\n\nBroken.\n" })
    end

    def findings = OpenLanes::Plans::Findings.for(path_of("001.00"))

    it "records a person's strike where the reviewer's prompt reads struck findings" do
      send_command("rule_finding", plan: "001.00", finding: "f1", verdict: "strike")
      aggregate_failures do
        expect(apply.map(&:reason)).to eq(["F1 strike"])
        expect(findings.map(&:ruling)).to eq(["strike"])
        expect(OpenLanes::Plans::PlanState.for(path_of("001.00")).rulings.last).to include("kind" => "finding", "trigger" => "person")
      end
    end

    it "refuses an unknown finding or verdict" do
      send_command("rule_finding", plan: "001.00", finding: "F7", verdict: "strike")
      send_command("rule_finding", plan: "001.00", finding: "F1", verdict: "maybe")
      expect(apply.map(&:reason)).to eq(["001.00 has no finding F7", 'verdict must be accept or strike, not "maybe"'])
    end
  end

  describe "with an agent at work" do
    before do
      building("001.00", "tax-rule-dsl")
      start_agents
    end

    let(:car) { dispatcher.running.first.key }
    let(:agent) { car.split("/").last }
    let(:handle) { dispatcher.job(car).handle }

    %w[hold wrap_up stop].each do |kind|
      it "writes #{kind.upcase} into the agent's control file" do
        send_command(kind, plan: "001.00", agent:)
        apply
        expect(control_of(car)).to eq(kind.upcase)
      end
    end

    context "when a person holds the car" do
      before do
        send_command("hold", plan: "001.00", agent:)
        apply
      end

      it "marks it held" do
        expect(run_state.car_held?(car)).to be(true)
      end

      it "releases it when their message reaches it" do
        send_command("message", plan: "001.00", agent:, text: "use the other parser")
        apply
        aggregate_failures do
          expect(run_state.car_held?(car)).to be(false)
          expect(mailbox("001.00").map { [it.from, it.to, it.body] }).to eq([["human", agent, "use the other parser"]])
        end
      end
    end

    it "sends a message naming no agent to every agent working the plan" do
      send_command("message", plan: "001.00", text: "status?")
      apply
      expect(mailbox("001.00").map(&:to)).to eq([agent])
    end

    describe "extend_time" do
      before do
        handle.clock = OpenLanes::Execution::Clock.new(seconds: 600, control: handle.control, on_expire: -> {})
      end

      it "moves the running agent's deadline and tells it so" do
        before = handle.remaining
        send_command("extend_time", plan: "001.00", agent:, seconds: 600)
        aggregate_failures do
          expect(apply.map(&:reason)).to eq(["#{agent} has 10 more minutes"])
          expect(handle.remaining).to be > before + 590
          expect(control_of(car)).to match(/\AWARN: \d+ minutes left, time was extended\z/)
        end
      end

      it "refuses an agent that is not running, without raising" do
        send_command("extend_time", plan: "001.00", agent: "researcher", seconds: 600)
        expect(apply.map { [it.status, it.reason] }).to eq([["refused", "001.00/researcher is not running"]])
      end

      it "refuses more than the largest grant" do
        send_command("extend_time", plan: "001.00", agent:, seconds: 3600)
        expect(apply.map(&:reason)).to eq(["seconds must be a whole number from 1 to 1200, not 3600"])
      end
    end

    it "refuses a word for an agent that is not running" do
      send_command("stop", plan: "001.00", agent: "researcher")
      expect(apply.map(&:reason)).to eq(["001.00/researcher is not running"])
    end

    it "queues a model for the agent's next round" do
      send_command("set_model", plan: "001.00", agent:, model: "haiku")
      aggregate_failures do
        expect(apply.map(&:reason)).to eq(["#{agent} runs on claude-haiku-5-5 from its next round"])
        expect(executor.preferred).to eq(["001.00", agent] => "claude-haiku-5-5")
        expect(run_state.model_for(car)).to eq("claude-haiku-5-5")
      end
    end

    it "refuses a model claude does not offer rather than promising one that will not run" do
      send_command("set_model", plan: "001.00", agent:, model: "gpt-5")
      aggregate_failures do
        expect(apply.map(&:reason)).to eq(["claude offers no model gpt-5"])
        expect(run_state.model_for(car)).to be_nil
      end
    end

    it "appends a message once, however often its command is applied" do
      send_command("message", plan: "001.00", agent:, text: "once", id: "01JM")
      allow(store).to receive(:multi).and_raise(OpenLanes::Live::Unavailable, "gone")
      allow(OpenLanes::UI).to receive(:log)
      apply
      allow(store).to receive(:multi).and_call_original
      apply
      expect(mailbox("001.00").map(&:body)).to eq(%w[once])
    end

    it "refuses a model the adapter does not offer, and an agent that does not exist" do
      send_command("set_model", plan: "001.00", agent:, model: "gpt-9")
      send_command("set_model", plan: "001.00", agent: "nobody", model: "haiku")
      expect(apply.map(&:reason)).to eq(["claude offers no model gpt-9", "no agent called nobody"])
    end

    describe "switch_model" do
      context "when the agent has not named its session" do
        before { send_command("switch_model", plan: "001.00", agent:, model: "claude-opus-5-5") }

        it "falls back to INTERRUPT and a fresh session on the new model, saying why" do
          aggregate_failures do
            expect(apply.first.reason).to eq("#{agent} stops at its next step and restarts on claude-opus-5-5 " \
                                             "from its resume note in a fresh session: it has no session id yet")
            expect(control_of(car)).to eq("INTERRUPT")
          end
        end
      end

      context "when the agent has named its session" do
        before do
          handle.session = "sess-1"
          send_command("switch_model", plan: "001.00", agent:, model: "claude-opus-5-5", id: "01JS")
          apply
        end

        it "compacts it into the new model, and waits for the continuation before replying" do
          aggregate_failures do
            expect(handle.compaction.to_h).to include(model: "claude-opus-5-5", status: nil)
            expect(store.hget(keys.done, "01JS")).to be_nil
            expect(control_of(car)).to eq("INTERRUPT")
          end
        end

        it "replies done once the continuation has started" do
          handle.compaction.done!("#{agent} compacted and carries on on claude-opus-5-5")
          expect(apply.map(&:wire)).to eq([{ id: "01JS", status: "done", reason: "#{agent} compacted and carries on on claude-opus-5-5",
                                             at: "2026-10-13T09:00:00Z" }])
        end
      end

      context "when the agent's CLI cannot resume a session" do
        before do
          handle.session = "sess-1"
          allow(dispatcher).to receive(:adapter_for).and_return(OpenLanes::Adapters.for("codex"))
          send_command("switch_model", plan: "001.00", agent:, model: "claude-opus-5-5")
        end

        it "restarts it on the new model instead" do
          expect(apply.first.reason).to end_with("in a fresh session: codex cannot resume a session")
        end
      end
    end

    describe "compact" do
      context "when the agent has not named its session" do
        before { send_command("compact", plan: "001.00", agent:) }

        it "refuses, falling back to INTERRUPT and a fresh session, and says why" do
          aggregate_failures do
            expect(apply.first).to have_attributes(status: "refused",
              reason: "#{agent} has no session id yet, so it cannot be compacted: it stops at " \
                      "its next step and restarts from its resume note in a fresh session")
            expect(control_of(car)).to eq("INTERRUPT")
          end
        end
      end

      context "when the agent has named its session" do
        before do
          handle.session = "sess-1"
          allow(handle).to receive(:compact!).and_call_original
          send_command("compact", plan: "001.00", agent:, id: "01JC")
          apply
        end

        it "stops the agent for its compaction, on the model it is on, and holds the reply" do
          aggregate_failures do
            expect(handle.compaction.to_h).to include(model: nil, status: nil)
            expect(control_of(car)).to eq("INTERRUPT")
            expect(store.hget(keys.done, "01JC")).to be_nil
          end
        end

        it "replies refused when the compaction could not happen" do
          handle.compaction.refuse!("could not compact #{agent}: /compact exited 1", restart: true)
          expect(apply.map { [it.status, it.reason] }).to eq([["refused", "could not compact #{agent}: /compact exited 1; " \
                                                                          "it restarts from its resume note in a fresh session"]])
        end

        it "answers a repeat of the command with its first reply, and compacts nothing twice" do
          handle.compaction.done!("compacted")
          apply
          send_command("compact", plan: "001.00", agent:, id: "01JC")
          aggregate_failures do
            expect(apply.map { [it.id, it.status, it.reason] }).to eq([%w[01JC done compacted]])
            expect(handle).to have_received(:compact!).once
          end
        end
      end

      it "refuses an agent on a CLI that cannot resume a session" do
        allow(dispatcher).to receive(:adapter_for).and_return(OpenLanes::Adapters.for("pi"))
        send_command("compact", plan: "001.00", agent:)
        expect(apply.first.reason).to eq("pi cannot resume a session, so #{agent} cannot be compacted")
      end

      it "refuses an agent that is not running" do
        send_command("compact", plan: "001.00", agent: "researcher")
        expect(apply.first.reason).to eq("001.00/researcher is not running")
      end
    end

    it "refuses to switch an agent that is not running" do
      send_command("switch_model", plan: "001.00", agent: "researcher", model: "haiku")
      expect(apply.first.reason).to include("use set_model")
    end

    it "stops everything on this node" do
      send_command("stop_all")
      aggregate_failures do
        expect(apply.map(&:reason))
          .to eq(["stopping 1 agent on dana@studio-mini; the engine and the control room shut down once they have gone"])
        expect(OpenLanes::Execution::Control.quit?).to be(true)
      end
    end
  end

  describe "set_model when the executor cannot change models" do
    before { building("001.00", "tax-rule-dsl") }

    let(:executor) { HeldExecutor.new(traces).tap { |e| e.singleton_class.undef_method(:prefer_model) } }

    it "is refused" do
      send_command("set_model", plan: "001.00", agent: "backend-coder", model: "haiku")
      expect(apply.map(&:reason)).to eq(["this run's executor cannot change an agent's model"])
    end
  end

  describe "a message with nobody to read it" do
    before { building("001.00", "tax-rule-dsl") }

    it "is refused" do
      send_command("message", plan: "001.00", text: "hello?")
      expect(apply.map(&:reason)).to eq(["no agent named, and none is working 001.00"])
    end
  end

  describe "add_plan" do
    before do
      building("001.00", "tax-rule-dsl")
      building("003.00", "ledger-export")
      plans { |t| t.plan "004.00", :approved, "done-already", files: { "spec.md" => spec_body } }
    end

    let(:scope) { [OpenLanes::Plans::Ordinal.parse("001.00")] }

    it "claims the plan and widens the run to it" do
      send_command("add_plan", ordinal: "003")
      apply
      aggregate_failures do
        expect(runner.in_scope.map { it.feature.ordinal.to_s }).to eq(%w[001.00 003.00])
        expect(claims.held_by("003.00")).to eq(node.name)
      end
    end

    it "refuses a plan another machine holds, naming the machine" do
      store.set(keys.claim("003.00"), "ffffffffffffffffffffffff:000000000000")
      store.hset(keys.nodes, "ffffffffffffffffffffffff:000000000000", JSON.generate(user: "lee", host: "laptop"))
      send_command("add_plan", ordinal: "003.00")
      expect(apply.map(&:reason)).to eq(["003.00 is being worked on lee@laptop"])
    end

    it "names an unknown holder as another machine" do
      store.set(keys.claim("003.00"), "gone:000000000000")
      send_command("add_plan", ordinal: "003.00")
      expect(apply.map(&:reason)).to eq(["003.00 is being worked on another machine"])
    end

    it "refuses a finished plan, a missing one, and something that is not a number" do
      send_command("add_plan", ordinal: "004.00")
      send_command("add_plan", ordinal: "009.00")
      send_command("add_plan", ordinal: "soon")
      expect(apply.map(&:reason)).to eq(["004.00 is ✅ Approved & Merged, with nothing left to do",
                                         "there is no plan 009.00", "soon is not a plan number"])
    end
  end

  describe "create_plans" do
    before { building("001.00", "tax-rule-dsl") }

    let(:scope) { [OpenLanes::Plans::Ordinal.parse("001.00")] }

    let(:created) { tree.reload.find(OpenLanes::Plans::Ordinal.parse("002.00")) }

    it "creates a ⚪️ plan whose spec opens with the idea, claims it, and adds it to the run" do
      send_command("create_plans", idea: "Export the ledger as CSV for the accountant")
      aggregate_failures do
        expect(apply.map(&:reason)).to eq(["created 002.00 export-the-ledger-as-csv-for-the-accountant"])
        expect(created.status.key).to eq(:new)
        expect(created.read("spec.md")).to include("Export the ledger as CSV for the accountant")
        expect(runner.in_scope.map { it.feature.ordinal.to_s }).to eq(%w[001.00 002.00])
        expect(claims.held).to include("002.00")
      end
    end

    it "names the plan after an idea's heading, once" do
      send_command("create_plans", idea: "# Minesweeper\n\nMinesweeper is played on a grid of covered squares.")
      expect(apply.map(&:reason)).to eq(["created 002.00 minesweeper"])
    end

    it "creates one plan however often its command is applied" do
      send_command("create_plans", idea: "Export the ledger as CSV", id: "01JC")
      allow(store).to receive(:multi).and_raise(OpenLanes::Live::Unavailable, "gone")
      allow(OpenLanes::UI).to receive(:log)
      apply
      allow(store).to receive(:multi).and_call_original
      aggregate_failures do
        expect(apply.map(&:reason)).to eq(["created 002.00 export-the-ledger-as-csv"])
        expect(tree.reload.ordinals.map(&:to_s)).to eq(%w[001.00 002.00])
      end
    end

    context "with the idea dialog's form" do
      before do
        send_command("create_plans",
          idea:        "A tic-tac-toe game",
          frontmatter: { starts: "building", research: false, frontend: "false", depth: "fast" })
        apply
      end

      let(:spec) { OpenLanes::Plans::Spec.for(created) }

      it "writes the lane, front end and depth into spec.md, where routing reads them" do
        aggregate_failures do
          expect([spec.starts, spec.frontend, spec.depth]).to eq([:building, false, :fast])
          expect(spec.problems).to be_empty
          expect(created.read("spec.md")).to include("A tic-tac-toe game")
        end
      end
    end

    context "when the form leaves everything to the plan" do
      before do
        send_command("create_plans",
          idea:        "A tic-tac-toe game",
          frontmatter: { starts: "research", research: true, frontend: "auto", depth: "auto" })
        apply
      end

      it "writes only the lane, and nothing for auto or research" do
        expect(created.read("spec.md")).to start_with("---\ncreated: #{Date.today.iso8601}\nstarts: research\n---\n\n# ")
      end
    end

    context "with an adapter and model chosen for a phase (D12)" do
      before do
        send_command("create_plans",
          idea:        "A tic-tac-toe game",
          frontmatter: { starts: "building",
                         phases: { build:        { adapter: "codex", model: "gpt-5-codex" },
                                   review:       { adapter: "", model: " " },
                                   verification: { adapter: "claude", model: "" } } })
        apply
      end

      let(:spec) { OpenLanes::Plans::Spec.for(created) }

      it "writes the phases chosen, and nothing for a phase left on its default" do
        expect(spec.phases).to eq("build" => { "adapter" => "codex", "model" => "gpt-5-codex" },
          "verification" => { "adapter" => "claude" })
      end
    end

    it "refuses an adapter Plans::Spec does not know, and creates nothing" do
      send_command("create_plans", idea: "A tic-tac-toe game", frontmatter: { phases: { build: { adapter: "cobol" } } })
      aggregate_failures do
        expect(apply.map(&:reason)).to match([a_string_starting_with("the plan's settings: phases.build.adapter: \"cobol\"")])
        expect(tree.reload.ordinals.map(&:to_s)).to eq(%w[001.00])
      end
    end

    it "refuses phases that are not a mapping" do
      send_command("create_plans", idea: "A tic-tac-toe game", frontmatter: { phases: "codex everywhere" })
      expect(apply.map(&:reason)).to eq(["the plan's settings: phases: must be a mapping of phase to adapter, model and effort"])
    end

    it "refuses a phase that is not a mapping" do
      send_command("create_plans", idea: "A tic-tac-toe game", frontmatter: { phases: { build: "codex" } })
      expect(apply.map(&:reason)).to eq(["the plan's settings: phases.build: must be a mapping"])
    end

    it "writes only created: when the command carries no form" do
      send_command("create_plans", idea: "A tic-tac-toe game")
      apply
      expect(created.read("spec.md")).to start_with("---\ncreated: #{Date.today.iso8601}\n---\n\n# ")
    end

    context "with the interview's decisions (M6)" do
      before do
        send_command("create_plans",
          idea:      "Export the ledger as CSV",
          decisions: [{ question: "Who opens the export?", answer: "a) The accountant" },
                      { question: "Blank", answer: " " }, "not a decision"])
        apply
      end

      it "records each answered decision in spec.md, under Decisions" do
        expect(created.read("spec.md")).to include("## Decisions\n\n- **Who opens the export?** a) The accountant\n")
      end

      it "leaves out a decision without an answer" do
        expect(created.read("spec.md")).not_to include("Blank")
      end
    end

    it "writes no Decisions section when the interview was skipped" do
      send_command("create_plans", idea: "Export the ledger as CSV", decisions: [])
      apply
      expect(created.read("spec.md")).not_to include("## Decisions")
    end

    it "refuses an idea that makes no folder name" do
      send_command("create_plans", idea: "!!!")
      expect(apply.first.reason).to start_with("could not create the plan")
    end
  end

  describe "a handler that breaks" do
    before { building("001.00", "tax-rule-dsl") }

    it "is refused with what broke, and logged" do
      allow(OpenLanes::Plans::Mailbox).to receive(:new).and_raise(IOError, "disk full")
      allow(OpenLanes::UI).to receive(:log)
      start_agents
      send_command("message", plan: "001.00", text: "hi")
      aggregate_failures do
        expect(apply.map(&:reason)).to eq(["message failed: disk full"])
        expect(OpenLanes::UI).to have_received(:log).with("message failed: IOError: disk full", plan: "001.00")
      end
    end
  end

  describe "restart_web" do
    subject(:commands) do
      described_class.new(store:,
        keys:,
        node:,
        run_state:,
        claims:,
        clock: -> { Time.utc(2026, 10, 13, 9) },
        restart_web: ->(root) { asked << root and supervisor })
    end

    let(:asked) { [] }

    before { send_command("restart_web", id: "01JW") }

    context "when a supervisor with a control room runs" do
      let(:supervisor) { 4242 }

      it "asks it exactly once, for this project, and says the restart has started" do
        reply = apply.first
        aggregate_failures do
          expect(asked).to eq([Dir.pwd])
          expect(reply.status).to eq("done")
          expect(reply.reason).to start_with("restarting the control room: supervisor 4242")
        end
      end
    end

    # Issue 253: `-D docs/plans` and PLANS_DIR=docs/plans put the plans a
    # level below the project root, where `openlanes start` keeps its PID
    # files. The parent of the plans directory is then `docs`.
    context "with the plans directory nested below the project root" do
      subject(:commands) { described_class.new(store:, keys:, node:, run_state:, claims:, clock: -> { Time.utc(2026, 10, 13, 9) }) }

      let(:tree) { OpenLanes::Plans::Tree.new(dir: File.join(Dir.pwd, "docs", "plans")) }
      let(:pid_dir) { OpenLanes::Supervision.dir(Dir.pwd) }
      let(:signalled) { [] }

      # The suite keeps every PID file in one directory of its own, which
      # would hide which root the lookup started from.
      around do |example|
        shared = ENV.delete(OpenLanes::Supervision::PidDir::ENV_NAME)
        example.run
      ensure
        ENV[OpenLanes::Supervision::PidDir::ENV_NAME] = shared
      end

      before do
        FileUtils.mkdir_p(tree.dir)
        pid_dir.write(OpenLanes::Supervision::PidFile.new(role: "supervisor", pid: 4242, started: "x", root: Dir.pwd, url: "http://127.0.0.1:11000"))
        allow(OpenLanes::Supervision::Probe).to receive(:new).and_return(instance_double(OpenLanes::Supervision::Probe, verified?: true))
        allow(Process).to receive(:kill) { |*args| signalled << args }
      end

      it "finds the supervisor under the project root and signals it" do
        aggregate_failures do
          expect(apply.first).to have_attributes(status: "done", reason: start_with("restarting the control room: supervisor 4242"))
          expect(signalled).to eq([["USR2", 4242]])
          expect(pid_dir.path).to eq(File.join(Dir.pwd, "tmp", "pids"))
        end
      end

      it "keeps the chime in the project's config, not in docs/" do
        send_command("set_chime", on: true)
        apply
        aggregate_failures do
          expect(File.read(File.join(Dir.pwd, OpenLanes::Config::FILE))).to include("chime: true")
          expect(File.exist?(File.join(Dir.pwd, "docs", OpenLanes::Config::FILE))).to be(false)
        end
      end
    end

    context "when no supervisor runs, or it runs with --no-web" do
      let(:supervisor) { nil }

      it "refuses with the reason a person reads" do
        expect(apply.first).to have_attributes(status: "refused",
          reason: "`/restart-web` needs `openlanes start`; no supervisor is running.")
      end
    end
  end

  describe "the done hash" do
    it "forgets replies older than a day, and keeps the rest" do
      store.hset(keys.done, "old", JSON.generate(id: "old", status: "done", reason: nil, at: "2026-10-11T09:00:00Z"))
      store.hset(keys.done, "new", JSON.generate(id: "new", status: "done", reason: nil, at: "2026-10-13T08:00:00Z"))
      apply
      expect(store.hgetall(keys.done).keys).to eq(%w[new])
    end

    it "drops what it cannot read, one entry at a time, and keeps the rest" do
      store.hset(keys.done, "bad", "{")
      store.hset(keys.done, "numeric", JSON.generate(id: "numeric", at: 12))
      store.hset(keys.done, "new", JSON.generate(id: "new", status: "done", reason: nil, at: "2026-10-13T08:00:00Z"))
      apply
      expect(store.hgetall(keys.done).keys).to eq(%w[new])
    end
  end
end
