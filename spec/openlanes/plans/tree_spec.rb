# frozen_string_literal: true

# Finished, deferred and discarded plans live one level down (decision N3),
# so the top level is what somebody may still work on. Their numbers are
# still taken, which is the half that bites if a reader forgets them.
RSpec.describe OpenLanes::Plans::Tree, :tree do
  before do
    plans do |t|
      t.plan "001.00", :building, "open-one", files: { "plan.md" => "## Units\n" }
      t.plan "002.00", :approved, "shipped", under: "archive", archived_on: Date.new(2026, 9, 1)
      t.plan "003.00", :deferred, "later", under: "deferred", archived_on: Date.new(2026, 9, 2)
      t.plan "004.00", :discarded, "dropped", under: "discarded", archived_on: Date.new(2026, 9, 3)
      t.plan "000.00", :new, "first", files: { "spec.md" => spec_body }
    end
  end

  let(:tree) { described_class.new(dir: plans_root) }

  it "reads only the top level by default, and never calls a subfolder a plan or a stray" do
    aggregate_failures do
      expect(tree.ordinals.map(&:to_s)).to eq(%w[000.00 001.00])
      expect(tree.skipped).to be_empty
      expect(tree.find("002.00")).to be_nil
    end
  end

  it "reads every subfolder with all: true, open plans first, then archive, deferred, discarded" do
    everything = described_class.new(dir: plans_root, all: true)

    aggregate_failures do
      expect(everything.ordinals.map(&:to_s)).to eq(%w[000.00 001.00 002.00 003.00 004.00])
      expect(everything.find("002.00").feature.archived_on).to eq(Date.new(2026, 9, 1))
      expect(everything.find("004.00").status.key).to eq(:discarded)
    end
  end

  # Issue 300: a block that ages out is filed under deferred/ with its
  # questions open, where every reader of the top level lost it.
  describe "#answerable and #locate" do
    it "reads the top level and deferred/, and no other subfolder" do
      expect(tree.answerable.map { it.feature.ordinal.to_s }).to eq(%w[000.00 001.00 003.00])
    end

    it "reads the same plans from a tree that already reads everything" do
      expect(described_class.new(dir: plans_root, all: true).answerable.map { it.feature.ordinal.to_s }).to eq(%w[000.00 001.00 003.00])
    end

    it "finds a plan in deferred/ that #find does not, and still not an archived or discarded one" do
      aggregate_failures do
        expect(tree.find("003.00")).to be_nil
        expect(File.basename(File.dirname(tree.locate("003.00").feature.path))).to eq("deferred")
        expect(tree.locate("001")&.status&.key).to eq(:building)
        expect([tree.locate("002.00"), tree.locate("004.00"), tree.locate("099.00")]).to eq([nil, nil, nil])
      end
    end

    # Two cards with one id on the board, and the answer went to the top
    # level twin whichever card it was typed into.
    it "leaves a deferred folder out when a top level folder has its number, and names it" do
      plans { |t| t.plan "003.00", :blocked, "reused", files: { "blocked.md" => "## B1 Which?\n" } }

      aggregate_failures do
        expect(tree.answerable.map { it.feature.slug }).to eq(%w[first open-one reused])
        expect(tree.locate("003.00").feature.slug).to eq("reused")
        expect(tree.shadowed.map { it.feature.slug }).to eq(%w[later])
      end
    end

    it "shadows nothing while every number is worn once" do
      expect(tree.shadowed).to be_empty
    end

    it "tells a plan set aside in deferred/ from one at the top level" do
      expect(%w[001.00 003.00].map { tree.set_aside?(tree.locate(it)) }).to eq([false, true])
    end

    it "sees a folder moved into deferred/ after a reload" do
      FileUtils.mkdir_p(File.join(plans_root, "deferred"))
      tree.answerable
      FileUtils.mv(tree.find("001.00").feature.path, File.join(plans_root, "deferred"))

      expect(File.basename(File.dirname(tree.reload.locate("001.00").feature.path))).to eq("deferred")
    end
  end

  it "orders by group before number, so an archived plan never sorts among open ones" do
    plans { |t| t.plan "005.00", :new, "late", files: { "spec.md" => spec_body } }
    plans { |t| t.plan "000.01", :deployed, "early", under: "archive", archived_on: Date.new(2026, 1, 1) }

    expect(tree.everything.reload.ordinals.map(&:to_s)).to eq(%w[000.00 001.00 005.00 000.01 002.00 003.00 004.00])
  end

  it "counts every number as taken, the subfolders included" do
    expect(tree.taken.map(&:to_s)).to contain_exactly("000.00", "001.00", "002.00", "003.00", "004.00")
  end

  it "reports a number claimed both at the top and in a subfolder as a duplicate" do
    plans { |t| t.plan "002.00", :new, "reused", files: { "spec.md" => spec_body } }

    expect(tree.duplicates.keys.map(&:to_s)).to eq(%w[002.00])
  end

  it "tells a plan in an inactive subfolder from one at the top level" do
    everything = described_class.new(dir: plans_root, all: true)
    by_level = everything.features.group_by { everything.inactive?(it) }.transform_values { |fs| fs.map { it.ordinal.to_s } }
    expect(by_level[false]).to all(satisfy { File.dirname(everything.find(it).feature.path) == everything.dir })
    expect(by_level[true]).not_to be_empty
    expect(by_level[true]).to all(satisfy { File.dirname(everything.find(it).feature.path) != everything.dir })
  end

  it "names the subfolder each inactive state belongs in" do
    aggregate_failures do
      expect(described_class.subfolder_for(OpenLanes::Plans.status(:approved))).to eq("archive")
      expect(described_class.subfolder_for(OpenLanes::Plans.status(:deployed))).to eq("archive")
      expect(described_class.subfolder_for(OpenLanes::Plans.status(:deferred))).to eq("deferred")
      expect(described_class.subfolder_for(OpenLanes::Plans.status(:discarded))).to eq("discarded")
      expect(described_class.subfolder_for(OpenLanes::Plans.status(:building))).to be_nil
    end
  end

  describe ".plan_folder" do
    it "looks through an inactive subfolder to the plan inside it" do
      aggregate_failures do
        expect(described_class.plan_folder(".plans/archive/002.00━━✅━━❯[2026-09-01]━━x/spec.md"))
          .to eq("002.00━━✅━━❯[2026-09-01]━━x")
        expect(described_class.plan_folder(".plans/001.00━━🟡━━❯y/plan.md")).to eq("001.00━━🟡━━❯y")
        expect(described_class.plan_folder(".plans/INDEX.md")).to be_nil
        expect(described_class.plan_folder(".plans/archive/README.md")).to be_nil
        expect(described_class.plan_folder("lib/openlanes.rb")).to be_nil
      end
    end
  end

  # Git removes a renamed folder only once it is empty, so an ignored
  # .DS_Store kept a plan archived in another checkout alive at the top.
  describe "#husks" do
    let(:husk) do
      path = nil
      plans { |t| path = t.raw("002.00━━⚪━━❯shipped", files: { ".DS_Store" => "", "state.json" => "{}" }) }
      path
    end

    before do
      File.write(File.join(tree.everything.find("002.00").feature.path, "spec.md"), spec_body)
      husk
    end

    it "leaves a folder holding only bookkeeping out of the plans, and reports it with its twin" do
      everything = described_class.new(dir: plans_root, all: true)
      aggregate_failures do
        expect(tree.ordinals.map(&:to_s)).to eq(%w[000.00 001.00])
        expect(everything.duplicates).to be_empty
        expect(tree.husks.map(&:dirname)).to eq(["002.00━━⚪━━❯shipped"])
        expect(tree.husks.first.twin).to start_with("archive/002.00")
        expect(tree.husks.first.to_s).to include("the plan lives on as archive/002.00")
      end
    end

    it "calls a folder with only a .DS_Store a husk when an archived plan carries its number" do
      File.delete(File.join(husk, "state.json"))
      expect(tree.reload.husks.map(&:dirname)).to eq(["002.00━━⚪━━❯shipped"])
    end

    it "keeps a real plan that shares an archived plan's number" do
      File.write(File.join(husk, "spec.md"), spec_body)
      aggregate_failures do
        expect(tree.reload.husks).to be_empty
        expect(tree.duplicates.keys.map(&:to_s)).to eq(%w[002.00])
      end
    end

    it "keeps an empty folder with a number of its own, as openlanes create leaves it for a moment" do
      plans { |t| t.raw("009.00━━⚪━━❯fresh") }
      expect([tree.reload.husks.map(&:dirname), tree.ordinals.map(&:to_s)]).to eq([["002.00━━⚪━━❯shipped"], %w[000.00 001.00 009.00]])
    end

    it "finds an archived husk too, beside the archived plan it duplicates" do
      File.write(File.join(tree.everything.find("003.00").feature.path, "spec.md"), spec_body)
      plans { |t| t.raw("archive/003.00━━💤━━❯[2026-09-01]━━later", files: { "state.json" => "{}" }) }
      husks = described_class.new(dir: plans_root, all: true).husks
      expect(husks.map(&:dirname)).to include("003.00━━💤━━❯[2026-09-01]━━later")
    end
  end
end
