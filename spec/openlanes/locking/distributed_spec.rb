# frozen_string_literal: true

require "open3"

# agent-lock's Ruby API, in this process, on the local Redis: the gem's own
# code takes and refuses every lock, and nothing about it is mocked.
#
# Database 9 is these examples' alone. On 15, an integration run's
# ControlRoomProcess#stop_all flushed it mid-claim, deleting agent-lock's
# mutex key, and the claim failed as a lost lease.
RSpec.describe OpenLanes::Locking::Distributed, :redis do
  subject(:adapter) { described_class.new(url: -> { url }) }

  let(:url) { TestRedis.url(9) }
  let(:redis) { Agent::Lock::Facade.new(strategies: %w[redis], redis_url: url) }
  let(:root) { File.realpath(Dir.mktmpdir("distributed")) }
  let(:plans) { File.join(root, ".plans") }
  let(:scope) { "003.00━━🟡━━❯tax-rule-dsl/**" }

  before do
    Redis.new(url:).then { it.flushdb && it.close }
    system("git", "init", "-q", root, exception: true)
    FileUtils.mkdir_p(File.join(plans, "003.00━━🟡━━❯tax-rule-dsl"))
  end

  after { FileUtils.rm_rf(root) }

  it "takes a lock, refuses it to another holder, lists it, and releases it" do
    outcomes = [adapter.acquire(scope, "building", dir: plans, as: "openlanes@one"),
                adapter.acquire(scope, "also", dir: plans, as: "openlanes@two")]
    listed = adapter.list(root)
    released = adapter.release(scope, dir: plans, as: "openlanes@one")

    expect([outcomes.map(&:status), outcomes.last.message, outcomes.last.holder, listed, released.status, adapter.list(root)])
      .to eq([%i[done refused], "REFUSED, do not write here", "openlanes@one (building)",
              [OpenLanes::Locking::Lock.new(agent: "openlanes@one", scope: ".plans/#{scope}", tree: root, intent: "building")],
              :done, []])
  end

  # agent-lock infers a parent for a named holder: the session that launched
  # the process. With one, that session's lock would not block the engine.
  it "is nobody's child, so a lock the session that started it holds still blocks it" do
    launcher = redis.whoami.id
    # Wider than the engine's claim: a claim on a parent's exact scope is
    # refused either way, so only a narrower one tells the two apart.
    redis.acquire("**", "a person at work", dir: plans, agent_id: launcher, parent_id: false)

    expect(adapter.acquire(scope, "building", dir: plans, as: "openlanes@one").status).to eq(:refused)
  end

  it "says acquiring a lock it already holds is done" do
    adapter.acquire(scope, "building", dir: plans, as: "openlanes@one")

    expect(adapter.acquire(scope, "again", dir: plans, as: "openlanes@one")).to be_done
  end

  it "refuses to release what nobody holds, and what somebody else holds" do
    adapter.acquire(scope, "building", dir: plans, as: "openlanes@one")

    expect([adapter.release("other/**", dir: plans, as: "openlanes@one"),
            adapter.release(scope, dir: plans, as: "openlanes@two")].map(&:status))
      .to eq(%i[refused refused])
  end

  it "keeps working AgentLocks, unchanged, through the process-wide adapter" do
    OpenLanes::Locking.adapter = adapter
    folder = File.join(plans, "003.00━━🟡━━❯tax-rule-dsl")
    one = OpenLanes::Engine::AgentLocks.new(root:, id: "openlanes@one")
    two = OpenLanes::Engine::AgentLocks.new(root:, id: "openlanes@two")

    expect([one.acquire(folder, "x"), two.acquire(folder, "y"), two.held_elsewhere(folder)&.agent])
      .to eq([true, false, "openlanes@one"])
  ensure
    OpenLanes::Locking.adapter = nil
  end

  it "fails each call, and asks Redis again on the next, while Redis does not answer" do
    asked = 0
    down = described_class.new(facade: ->(_) { (asked += 1) && raise(Agent::Lock::RedisUnavailableError, "Redis did not answer") })

    status = down.acquire(scope, "x", dir: plans, as: "me").status

    expect { down.list(root) }.to raise_error(OpenLanes::Locking::Unreadable, /did not answer/)
    expect([status, asked]).to eq([:failed, 2])
  end

  it "fails one call, and keeps the adapter on, when the store does not answer" do
    broken = Class.new { def acquire(*, **) = raise(Redis::CannotConnectError, "Connection refused\nsecond line") }.new
    down = described_class.new(facade: ->(_) { broken })

    expect(down.acquire(scope, "x", dir: plans, as: "me")).to eq(OpenLanes::Locking::Outcome.new(status: :failed, message: "Connection refused"))
  end

  it "masks the password in a Redis URL before the message reaches the log" do
    down = described_class.new(facade: ->(_) { raise(Agent::Lock::RedisUnavailableError, "Redis did not answer on redis://kig:s3cret@h:6379/0") })

    expect(down.acquire(scope, "x", dir: plans, as: "me").message).to eq("Redis did not answer on redis://:***@h:6379/0")
  end

  it "says a listing that failed is unreadable" do
    broken = Class.new { def list(**) = raise(Agent::Lock::Error, "git rev-parse failed") }.new

    expect { described_class.new(facade: ->(_) { broken }).list(root) }
      .to raise_error(OpenLanes::Locking::Unreadable, /rev-parse failed/)
  end

  it "says a checkout no lock was taken in is bound to Redis already, and moves nothing" do
    expect([adapter.fault(root), adapter.bind(root), adapter.fault(root)])
      .to eq([nil, OpenLanes::Locking::Outcome.new(status: :done), nil])
  end

  it "says what kept it from asking, when a checkout cannot be asked about at all" do
    expect(adapter.fault(File.join(root, "gone"))).to have_attributes(message: /No such file or directory/, mend: nil)
  end

  # A mismatch the marker does not explain: it changed in between, or the
  # checkout is gone. agent-lock's own line is all there is to say.
  describe "a mismatch with nothing in the marker to explain it" do
    let(:refusing) do
      Class.new { def acquire(*, **) = raise(Agent::Lock::Store::Mismatch, "this tree moved to file\nmore") }.new
    end
    let(:mismatched) { described_class.new(facade: ->(_) { refusing }) }

    it "passes on agent-lock's first line when the marker is sound" do
      expect(mismatched.acquire(scope, "building", dir: plans, as: "openlanes@one"))
        .to have_attributes(status: :mismatch, message: "this tree moved to file")
    end

    it "passes it on when the marker cannot be asked either" do
      expect(mismatched.acquire(scope, "building", dir: File.join(root, "gone"), as: "openlanes@one"))
        .to have_attributes(status: :mismatch, message: "this tree moved to file")
    end
  end

  # agent-lock binds a checkout to the store it used first, in
  # `<git-common-dir>/agent-locks/backend`. One `alock` run while Redis was
  # down leaves `file` there, and from then on every Redis facade is refused.
  describe "in a checkout whose backend marker says file" do
    let(:marker) { File.join(root, ".git", "agent-locks", "backend") }
    let(:files) { Agent::Lock::Facade.new(strategies: %w[file]) }
    let(:way_out) { /run: alock switch-backend redis/ }

    def recorded = File.read(marker).strip

    def files_left = Dir.glob(File.join(File.dirname(marker), "*.lock.md"), File::FNM_DOTMATCH)

    def swap_stderr(io)
      original = $stderr
      $stderr = io
      yield
    ensure
      $stderr = original
    end

    before do
      FileUtils.mkdir_p(File.dirname(marker))
      File.write(marker, "file\n")
    end

    it "tells the mismatch apart from an outage and from a hold, and names the way out" do
      outcome = adapter.acquire(scope, "building", dir: plans, as: "openlanes@one")

      expect([outcome.status, outcome.message]).to match([:mismatch, /live in the file store.*#{way_out.source}/])
    end

    it "says the listing is mismatched, which is one kind of unreadable" do
      expect { adapter.list(root) }.to raise_error(OpenLanes::Locking::Mismatch, way_out)
      expect(OpenLanes::Locking::Mismatch).to be < OpenLanes::Locking::Unreadable
    end

    it "is at fault, and a move mends it" do
      expect(adapter.fault(root)).to have_attributes(message: /live in the file store/, mend: nil)
    end

    # The advice comes from what is wrong with the marker. Cut out of
    # agent-lock's text, an unreadable one was answered with a switch.
    it "tells a marker it cannot read mid-run to be mended by hand, not by a switch" do
      FileUtils.rm(marker)
      FileUtils.mkdir(marker)
      outcome = adapter.acquire(scope, "building", dir: plans, as: "openlanes@one")

      expect([outcome.status, outcome.message, adapter.fault(root).mend])
        .to match([:mismatch, /\Acannot read .*backend: .*; fix its permissions or delete it\z/, "fix its permissions or delete it"])
    end

    # A full disk, or an older alock that crashed between creating the
    # marker and writing it. Read as "nothing yet", the run started, locked
    # no plan and ended as a success.
    context "when the marker is empty" do
      before { File.write(marker, "") }

      it "is at fault, which a switch mends" do
        expect(adapter.fault(root)).to have_attributes(message: /backend is empty/, mend: nil)
      end

      it "is bound to Redis, and then takes the lock" do
        moved = adapter.bind(root)

        expect([moved.status, moved.message, recorded, adapter.acquire(scope, "building", dir: plans, as: "openlanes@one").status])
          .to eq([:done, "bound this checkout's alock locks to Redis; its marker was empty", "redis", :done])
      end
    end

    it "moves the checkout to Redis, and then takes the lock" do
      moved = adapter.bind(root)

      expect([moved.status, moved.message, recorded, adapter.acquire(scope, "building", dir: plans, as: "openlanes@one").status])
        .to eq([:done, "moved this checkout's alock locks from the file store to Redis", "redis", :done])
    end

    # Redis is the only store: a lock left in the file store would block
    # nobody once the marker moves, so it is discarded, and said.
    it "discards what the file store held, a live holder's lock included, and names it" do
      files.acquire("lib/**", "by hand", dir: root, agent_id: "claude-1", parent_id: false)
      held = files_left
      moved = adapter.bind(root)

      expect([moved.status, moved.message, moved.discarded, recorded, files_left])
        .to eq([:done, "moved this checkout's alock locks from the file store to Redis, discarding 1 file-store lock",
                ["discarded file-store lock #{held.first}: lib/** held by claude-1"], "redis", []])
    end

    # Said by the register as it deletes, not handed up for a caller to
    # print: a run refused after this, or run with --quiet, printed nothing.
    it "writes each lock it discards to STDERR and to the log at warn, as it goes" do
      files.acquire("lib/**", "by hand", dir: root, agent_id: "claude-1", parent_id: false)
      files.acquire("docs/**", "by hand", dir: root, agent_id: "claude-2", parent_id: false)
      logged = []
      allow(OpenLanes::UI).to receive(:log) { |line, level: :info, **| logged << [level, line] }

      said = StringIO.new.tap { |io| swap_stderr(io) { adapter.bind(root) } }.string

      expect(said).to match(%r{! discarded file-store lock \S+/lib-all-\h+\.lock\.md: lib/\*\* held by claude-1$})
        .and match(%r{! discarded file-store lock \S+\.lock\.md: docs/\*\* held by claude-2$})
      expect(logged).to contain_exactly([:warn, /discarding 2 file-store locks\z/],
        [:warn, %r{\Adiscarded file-store lock \S+: lib/\*\* held by claude-1\z}],
        [:warn, %r{\Adiscarded file-store lock \S+: docs/\*\* held by claude-2\z}])
    end

    it "deletes agent-lock's own lock records and nothing else in the checkout" do
      File.write(File.join(root, "keep.md"), "kept")
      files.acquire("keep.md", "by hand", dir: root, agent_id: "claude-1", parent_id: false)
      adapter.bind(root)

      expect([File.read(File.join(root, "keep.md")), files_left]).to eq(["kept", []])
    end

    it "says a marker it cannot read is a mismatch, with agent-lock's line on mending it, and discards nothing" do
      files.acquire("lib/**", "by hand", dir: root, agent_id: "claude-1", parent_id: false)
      FileUtils.rm(marker)
      FileUtils.mkdir(marker)
      refused = adapter.bind(root)

      expect([refused.status, refused.message, files_left.size]).to match([:mismatch, /cannot read .*backend/, 1])
    end

    it "fails, moving and discarding nothing, while Redis does not answer" do
      files.acquire("lib/**", "by hand", dir: root, agent_id: "claude-1", parent_id: false)
      down = described_class.new(url: -> { TestRedis::UNREACHABLE })

      expect([down.bind(root).status, recorded, files_left.size]).to eq([:failed, "file", 1])
    end

    it "rebinds a marker that names no backend, which no lock was ever taken under" do
      File.write(marker, "bogus\n")
      before = adapter.fault(root)

      expect([before.message, before.mend, adapter.bind(root).status, recorded, adapter.fault(root)])
        .to match([/backend names "bogus", which is no lock store\z/, nil, :done, "redis", nil])
    end

    # The discard deletes the only file a holder's notes are in. Named by
    # path alone, "halfway: moved Invoice, Payment left" was gone for good.
    it "writes a lock's intent and notes to the log before it deletes the file they are in" do
      files.acquire("lib/**", "splitting billing", dir: root, agent_id: "claude-1", parent_id: false)
      files.note("lib/**", "halfway: moved Invoice, Payment left", dir: root, agent_id: "claude-1", parent_id: false)
      logged = []
      allow(OpenLanes::UI).to receive(:log) { |line, level: :info, **| logged << [level, line, files_left.size] }
      adapter.bind(root)

      expect(logged.first)
        .to match([:warn, %r{\Afile-store lock \S+\.lock\.md \(lib/\*\* held by claude-1\) is about to be discarded; it says: splitting billing \| .*halfway: moved Invoice, Payment left\z}, 1])
      expect(files_left).to eq([])
    end

    # Agents are started with AGENT_LOCK_BACKEND=redis, so in a checkout
    # still marked file their own `alock` was refused as the engine was.
    it "leaves an agent's alock in the engine's store once moved" do
      OpenLanes::Locking.redis_url = url
      adapter.bind(root)
      env = OpenLanes::Locking.child_environment.merge("AGENT_ID" => "backend-coder")
      out, status = Open3.capture2e(env, Gem.ruby, Gem.bin_path("agent-lock", "alock"), "acquire", "lib/a.rb", "writing", "--dir", root)

      expect([status.exitstatus, redis.list(dir: root).records.map(&:agent_id)]).to eq([0, ["backend-coder"]]), out
    end
  end

  # The contract's lifetime rule: a lock ends with the engine. agent-lock
  # reaps a lock on this host when the pid in its record is gone, so that
  # pid must be this process, not the terminal above it.
  it "signs every lock with this process, so the lock ends with the engine" do
    adapter.acquire(scope, "building", dir: plans, as: "openlanes@one")

    expect(redis.list(dir: root).records.map(&:pid)).to eq([Process.pid])
  end

  # The dispatcher is not the only locker: the agents it starts run
  # `alock` in shells of their own. Given the engine's environment, a child
  # lands in the engine's Redis database and may claim inside the plan the
  # engine holds, while a stranger on the same Redis is refused.
  describe "an agent's alock, given the engine's environment" do
    let(:engine) { OpenLanes::Locking.holder }
    let(:file) { "003.00━━🟡━━❯tax-rule-dsl/plan.md" }

    def alock(*argv, **env)
      Open3.capture2e(env.transform_keys(&:to_s), Gem.ruby, Gem.bin_path("agent-lock", "alock"), *argv, "--dir", plans, unsetenv_others: false)
    end

    before do
      OpenLanes::Locking.redis_url = url
      adapter.acquire(scope, "building", dir: plans, as: engine)
    end

    it "claims inside the engine's plan as its child, in the engine's database" do
      _, status = alock("acquire", file, "writing the plan", **OpenLanes::Locking.child_environment, AGENT_ID: "backend-coder")
      held = redis.list(dir: root).records.to_h { [it.agent_id, it.parent_agent_id] }

      expect([status.exitstatus, held]).to eq([0, { engine => nil, "backend-coder" => engine }])
    end

    it "is refused when it is nobody's child" do
      out, status = alock("acquire", file, "x", **OpenLanes::Locking.child_environment.except("AGENT_PARENT_ID"), AGENT_ID: "stranger")

      expect([status.exitstatus, out]).to match([1, /REFUSED/])
    end

    it "fails, and falls back to no file store, when the engine's Redis does not answer" do
      out, status = alock("acquire", file, "x", **OpenLanes::Locking.child_environment, AGENT_LOCK_REDIS_URL: TestRedis::UNREACHABLE, AGENT_ID: "backend-coder")

      expect([status.exitstatus, out]).to match([2, /ERROR/])
    end
  end

  it "is the adapter openlanes uses unless told otherwise" do
    OpenLanes::Locking.adapter = nil

    expect(OpenLanes::Locking.adapter).to be_a(described_class)
  ensure
    OpenLanes::Locking.adapter = nil
  end
end
