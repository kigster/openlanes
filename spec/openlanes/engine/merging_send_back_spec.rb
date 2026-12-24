# frozen_string_literal: true

# Red CI after a rebase is one event however many polls it takes to act on
# it. The send-back was signed before the label was swapped, and a poll
# whose GitHub write failed was tried again ten seconds later: five polls
# signed five send-backs for a plan that had not moved, and the first poll
# that got through handed it to the arbitrator before a builder had a round.
RSpec.describe OpenLanes::Engine::Merging, :fake_gh, :tree do
  subject(:merging) do
    described_class.new(github:,
      outcomes:,
      merge_by: -> { :auto },
      clock:    -> { Time.now })
  end

  let(:outcomes) { OpenLanes::Engine::PrOutcomes.new(tree_dir: plans_root, agents: OpenLanes::Agents::Registry.new) }

  let(:github) do
    Class.new(OpenLanes::Vcs::GitHub) do
      attr_accessor :down

      def swap_label(add:, **rest)
        raise OpenLanes::Error, "API rate limit exceeded" if down && add == OpenLanes::Plans::ReviewLabel::REJECTED

        super
      end
    end.new
  end
  let(:down) { false }
  let(:red) { [{ "name" => "ci", "state" => "FAILURE", "bucket" => "fail" }] }
  let(:carried) { %w[review-approved opsec-approved ready-to-merge] }

  def plan = OpenLanes::Plans::Tree.new(dir: plans_root).find("033.00")
  def count = OpenLanes::Arbitration.counter(agents: OpenLanes::Agents::Registry.new).call(plan)

  # @return [Integer] polls GitHub refused
  def poll(times)
    Array.new(times) do
      block_given? ? yield : merging.advance(plan)
      nil
    rescue OpenLanes::Error => e
      e.message
    end.compact.size
  end

  before do
    plans do |t|
      t.plan "033.00", :completed, "merge-risk", files: { "spec.md" => spec_body, "plan.md" => "# Plan\n\n## U1\n" }, prs: [t.open(1, "Part 1")]
    end
    edit_gh do |state|
      state["labels"] = carried
      state["prs"] = { "1" => gh_pr(title: "Part 1", url: "https://github.com/example/repo/pull/1", labels: carried, checks: red) }
    end
    github.down = down
    poll(1) { merging.assess(plan, "auto") }
  end

  context "when GitHub takes the label" do
    it "sends the plan back, counted once" do
      expect([plan.status.key, count]).to eq([:rejected, 1])
    end
  end

  # The send-back is signed only once the folder moved. GitHub taking the
  # label is not enough: a move the machine refuses must not count.
  context "when the folder cannot go back" do
    let(:outcomes) { instance_double(OpenLanes::Engine::PrOutcomes, apply: nil) }

    it "signs nothing" do
      expect([plan.status.key, count]).to eq([:completed, 0])
    end
  end

  context "when the label edit fails on every poll" do
    let(:down) { true }

    it "counts nothing while the plan has not moved" do
      refused = poll(4)

      expect([refused, plan.status.key, count]).to eq([4, :completed, 0])
    end

    it "counts the send-back once when a poll gets through" do
      poll(4)
      github.down = false
      poll(1)

      expect([plan.status.key, count]).to eq([:rejected, 1])
    end
  end
end
