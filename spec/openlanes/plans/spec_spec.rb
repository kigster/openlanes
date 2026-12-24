# frozen_string_literal: true

RSpec.describe OpenLanes::Plans::Spec do
  def parse(frontmatter) = described_class.parse("---\n#{frontmatter}\n---\n# Title\n")

  describe ".plan_text" do
    it "raises OpenLanes::Error when plan.md is not valid UTF-8" do
      Dir.mktmpdir do |dir|
        File.binwrite(File.join(dir, "plan.md"), "\xFF")
        subject = instance_double(OpenLanes::Plans::Subject, feature: instance_double(OpenLanes::Plans::Feature, path: dir))

        expect { described_class.plan_text(subject) }.to raise_error(OpenLanes::Error, /plan\.md is not valid UTF-8/)
      end
    end
  end

  describe ".parse" do
    it "defaults to the full lane with nothing overridden" do
      expect(described_class.parse("# Just a body\n")).to be_default
    end

    # spec.md as v3.1.0's `create --lane quick --depth fast` stamped it
    # (`git show v3.1.0:lib/openlanes/lifecycle/brief.rb`, `stamp!`). This
    # release read only `starts:`, so the plan fell back to research and
    # went through the two phases its author had skipped.
    context "with a spec.md v3.1.0 wrote" do
      def stamped(lane) = described_class.parse("---\ncreated: '2026-10-01'\nlane: #{lane}\ndepth: fast\n---\n\n# Title\n")

      it "reads each lane as where its plans start, with nothing to report" do
        specs = %w[full plan quick].map { stamped(it) }
        expect([specs.map(&:starts), specs.flat_map(&:problems)]).to eq([%i[research planning building], []])
      end

      it "lets starts: win when the plan carries both, and refuses nothing" do
        spec = parse("lane: quick\nstarts: planning")
        expect([spec.starts, spec.problems]).to eq([:planning, []])
      end

      it "reports a lane that never existed, naming the key to write, and still runs" do
        spec = parse("lane: slow")
        expect([spec.starts, spec.problems])
          .to eq([:research, ["lane: \"slow\" is not a lane; write starts: with one of research, planning, building"]])
      end
    end

    it "reads lane, frontend and depth" do
      expect(parse("starts: building\nfrontend: false\ndepth: deep").to_h.slice(:starts, :frontend, :depth))
        .to eq(starts: :building, frontend: false, depth: :deep)
    end

    it "reads per-phase overrides" do
      expect(parse("phases:\n  build: { adapter: codex, model: gpt-5-codex, effort: medium }").override_for(:build))
        .to eq("adapter" => "codex", "model" => "gpt-5-codex", "effort" => "medium")
    end

    it "reads implementation suggestions given as a list" do
      expect(parse("implementation_suggestions:\n  - Ruby with dry-cli\n  - Reuse the existing gems").suggestions)
        .to eq(["Ruby with dry-cli", "Reuse the existing gems"])
    end

    it "reads implementation suggestions given as one string" do
      expect(parse("implementation_suggestions: Rust, with clap").suggestions).to eq(["Rust, with clap"])
    end

    it "reads implementation requirements, apart from the suggestions" do
      spec = parse("implementation_requirements:\n  - The database is PG-strict\nimplementation_suggestions: Ruby")
      expect(spec.to_h.slice(:requirements, :suggestions))
        .to eq(requirements: ["The database is PG-strict"], suggestions: ["Ruby"])
    end

    it "reads how the task is finished and how to verify it" do
      spec = parse("task-completed-when:\n  - the editor opens\nhow-to-verify: bundle exec rspec")
      expect(spec.to_h.slice(:completed_when, :how_to_verify))
        .to eq(completed_when: ["the editor opens"], how_to_verify: ["bundle exec rspec"])
    end

    it "has neither completion list unless the author wrote them" do
      expect(parse("starts: planning").to_h.slice(:completed_when, :how_to_verify))
        .to eq(completed_when: [], how_to_verify: [])
    end

    it "has no requirements unless the author wrote some" do
      expect(parse("starts: planning").requirements).to eq([])
    end

    it "has no suggestions unless the author wrote some" do
      expect(parse("starts: planning").suggestions).to eq([])
    end

    it "returns no override for a phase the author did not name" do
      expect(parse("starts: planning").override_for("review")).to eq({})
    end
  end

  describe "#how_to_test" do
    let(:heading) { described_class::HOW_TO_TELL }

    it "reads the items under the heading in the body" do
      spec = described_class.parse("---\nstarts: planning\n---\n# T\n\n#{heading}\n\n- run it\n- see green\n\n## Next\n\n- not this\n")
      expect(spec.how_to_test).to eq(["run it", "see green"])
    end

    # Copied into plan.md as `- item`; a step's command must arrive with it.
    it "keeps a step's indented lines and fenced block with that step" do
      body = "#{heading}\n\n- Run this:\n\n  ```bash\n  bin/setup\n\n  - not an item\n  ```\n- see green\n  in the board\n"
      expect(described_class.parse(body).how_to_test)
        .to eq(["Run this:\n```bash\nbin/setup\n\n- not an item\n```", "see green\nin the board"])
    end

    it "takes plain lines when the section has no bullets" do
      expect(described_class.parse("# T\n\n#{heading}\n\nOpen the board.\n").how_to_test).to eq(["Open the board."])
    end

    it "finds the heading with a curly apostrophe and no question mark" do
      expect(described_class.parse("# T\n\n## How to tell it\u2019s working\n\n- run it\n").how_to_test).to eq(["run it"])
    end

    it "falls back to how-to-verify when the heading is missing" do
      expect(parse("how-to-verify: bundle exec rspec").how_to_test).to eq(["bundle exec rspec"])
    end

    it "prefers the heading when both exist" do
      spec = described_class.parse("---\nhow-to-verify: old\n---\n#{heading}\n\n- new\n")
      expect(spec.how_to_test).to eq(["new"])
    end

    it "is empty when neither exists" do
      expect(parse("starts: planning").how_to_test).to eq([])
    end
  end

  describe "what it ignores, and says so" do
    it "an unknown lane falls back to full" do
      expect(parse("starts: express").to_h.slice(:starts, :problems))
        .to eq(starts: :research, problems: ["starts: \"express\" is not one of research, planning, building"])
    end

    it "a frontend that is not a boolean" do
      expect(parse("frontend: maybe").problems).to eq(["frontend: \"maybe\" is not true or false"])
    end

    it "an effort outside the scale, and keeps the rest of the phase" do
      expect(parse("phases:\n  review: { model: opus, effort: ultra }").override_for(:review)).to eq("model" => "opus")
    end

    it "an adapter nothing answers to" do
      expect(parse("phases:\n  build: { adapter: gpt }").problems.first).to start_with("phases.build.adapter:")
    end

    it "an unknown key in a phase" do
      expect(parse("phases:\n  build: { temperature: 1 }").problems).to eq(["phases.build.temperature: unknown key"])
    end

    it "phases that are not a mapping" do
      expect(parse("phases: [build]").problems.first).to start_with("phases: must be a mapping")
    end

    it "a phase that is not a mapping" do
      expect(parse("phases:\n  build: codex").problems).to eq(["phases.build: must be a mapping"])
    end

    it "suggestions that are not text, and says so" do
      expect(parse("implementation_suggestions: { language: ruby }").to_h.slice(:suggestions, :problems))
        .to eq(suggestions: [], problems: ["implementation_suggestions: must be text or a list of text"])
    end

    it "requirements that are not text, and says so" do
      expect(parse("implementation_requirements: { db: pg }").to_h.slice(:requirements, :problems))
        .to eq(requirements: [], problems: ["implementation_requirements: must be text or a list of text"])
    end

    it "a completion list that is not text, and says so" do
      expect(parse("how-to-verify: { run: it }").to_h.slice(:how_to_verify, :problems))
        .to eq(how_to_verify: [], problems: ["how-to-verify: must be text or a list of text"])
    end

    it "blank suggestions are dropped" do
      expect(parse("implementation_suggestions: ['', '  ', Ruby]").suggestions).to eq(["Ruby"])
    end

    it "reads summary: as text" do
      expect(parse("summary: What it is.").summary).to eq("What it is.")
    end

    it "names a summary: that is not text, and drops it" do
      spec = parse("summary: {a: 1}")
      expect([spec.summary, spec.problems]).to eq([nil, ["summary: must be one paragraph of text"]])
    end

    it "frontmatter that is not YAML" do
      expect(parse("starts: [unclosed").problems.first).to start_with("spec.md frontmatter is not valid YAML")
    end
  end

  describe ".summary" do
    it "is the first paragraph of prose, past the frontmatter, headings, comments and lists" do
      text = <<~MD
        ---
        starts: building
        ---

        # Init Interview

        <!-- a note to the author -->

        - not this list

        ## Problem statement

        `lanes init` interviews in the terminal,
        then writes the answers down.

        A second paragraph.
      MD

      expect(described_class.summary(text)).to eq("`lanes init` interviews in the terminal, then writes the answers down.")
    end

    it "cuts a long paragraph at a word, and says so" do
      expect(described_class.summary("#{"word " * 200}\n", limit: 22)).to eq("word word word word…")
    end

    it "prefers the summary: key, on one line" do
      text = "---\nsummary: |\n  A graph of the plans,\n  one box each.\n---\n\nSome prose.\n"
      expect(described_class.summary(text)).to eq("A graph of the plans, one box each.")
    end

    it "falls back to the first prose paragraph under What we are trying to achieve" do
      text = "# T\n\nAn opening aside.\n\n## What we are trying to achieve\n\n- a list\n\nThe goal, in prose.\n\n## Why\n\nNo.\n"
      expect(described_class.summary(text)).to eq("The goal, in prose.")
    end

    it "falls back to the first prose paragraph when the goal section has none" do
      text = "# T\n\nAn opening aside.\n\n## What we are trying to achieve\n\n1. only a list\n\n## Why\n\nNo.\n"
      expect(described_class.summary(text)).to eq("An opening aside.")
    end

    it "ignores a summary: that is not text" do
      expect(described_class.summary("---\nsummary: [a, b]\n---\n\nThe prose.\n")).to eq("The prose.")
    end

    it "is empty for a spec with no prose, or broken frontmatter" do
      expect([described_class.summary("# Title\n\n- a list\n"), described_class.summary("---\n: [\n---\nbody\n")]).to eq(["", ""])
    end
  end

  describe ".load" do
    let(:dir) { Dir.mktmpdir }

    it "reads spec.md from a plan folder" do
      File.write(File.join(dir, "spec.md"), "---\nstarts: planning\n---\n# T\n")
      expect(described_class.load(dir).starts).to eq(:planning)
    end

    it "is the default when there is no spec.md" do
      expect(described_class.load(dir)).to be_default
    end
  end

  describe "depends_on" do
    it "is nil when the key is absent" do
      expect(parse("starts: planning").depends_on).to be_nil
    end

    it "is empty when the key is present and empty" do
      expect(parse("depends_on: []").depends_on).to eq([])
    end

    it "is empty when the key is present with no value" do
      expect(parse("depends_on:").depends_on).to eq([])
    end

    it "keeps quoted canonical ordinals and reports no problem" do
      spec = parse('depends_on: ["034.00"]')

      expect(spec.depends_on).to eq(["034.00"])
      expect(spec.problems).to be_empty
    end

    it "normalises a bare NNN to NNN.00, sorted and unique" do
      expect(parse('depends_on: ["050", "034", "034.00"]').depends_on).to eq(%w[034.00 050.00])
    end

    it "drops a bare number YAML read as octal, and says so" do
      spec = parse("depends_on: [034]")

      expect(spec.depends_on).to eq([])
      expect(spec.problems).to contain_exactly(a_string_including("depends_on: 28"))
    end

    it "reads [none] as no dependencies, with no problem" do
      spec = parse("depends_on: [none]")

      expect(spec.depends_on).to eq([])
      expect(spec.problems).to be_empty
    end

    it "names [none] beside a plan number as a problem, and keeps the number" do
      spec = parse('depends_on: [none, "034.00"]')

      expect(spec.depends_on).to eq(["034.00"])
      expect(spec.problems).to contain_exactly(a_string_including("none cannot stand beside"))
    end

    {
      "starts: planning"               => false,
      "depends_on: []"                 => false,
      "depends_on: [none]"             => true,
      'depends_on: ["034.00"]'         => true,
      'depends_on: [none, "034"]'      => true,
      "depends_on: [soon]"             => false,
      'depends_on: ""'                 => false,
      "depends_on: [034]"              => false,
      'depends_on: ["soon", "041.00"]' => false
    }.each do |yaml, linked|
      it "is #{"not " unless linked}linked for #{yaml}" do
        expect(parse(yaml).linked?).to be(linked)
      end
    end

    it "drops a string that is not a plan number, and says so" do
      spec = parse('depends_on: ["soon", "041.00"]')

      expect(spec.depends_on).to eq(["041.00"])
      expect(spec.problems).to contain_exactly(a_string_including('"soon"'))
    end

    it "is not the default when only depends_on is set" do
      expect(parse("depends_on: []")).not_to be_default
    end
  end

  # M10: `how-to-verify:` leaves the frontmatter for a section of the body.
  describe ".migrate_how_to_verify" do
    def migrate(text) = described_class.migrate_how_to_verify(text)

    it "adds the section at the end when the spec has none, and keeps the other keys as written" do
      before = "---\nstarts: building # the short one\nhow-to-verify:\n  - bundle exec rspec\n  - just lint\n---\n# Title\n\n## Goal\n\nWork.\n"

      expect(migrate(before)).to eq(
        "---\nstarts: building # the short one\n---\n# Title\n\n## Goal\n\nWork.\n\n" \
        "## How to tell it's working?\n\n- bundle exec rspec\n- just lint\n"
      )
    end

    it "appends to the section the spec already has, before the next heading, and drops an emptied frontmatter" do
      before = "---\nhow-to-verify: run the CLI\n---\n# Title\n\n## How to tell it's working?\n\n- the page loads\n\n## Framing\n\nTwo ways.\n"

      expect(migrate(before)).to eq(
        "# Title\n\n## How to tell it's working?\n\n- the page loads\n- run the CLI\n\n## Framing\n\nTwo ways.\n"
      )
    end

    it "fills an empty section at the very end of the file" do
      expect(migrate("---\nhow-to-verify: [a]\n---\n# T\n\n## How to tell it's working?")).to eq("# T\n\n## How to tell it's working?\n\n- a\n")
    end

    it "leaves a spec without the key untouched" do
      ["# Plain\n", "---\nstarts: building\n---\n# T\n", "---\n: [\n---\n# Broken\n"].each do |text|
        expect(migrate(text)).to equal(text)
      end
    end

    # A regex took the blank line for the end of the entry and left `- b`
    # behind in the frontmatter, now under `starts:`.
    it "removes the whole list when a blank line separates its items" do
      before = "---\nhow-to-verify:\n  - a\n\n  - b\nstarts: building\n---\n# T\n"

      expect(migrate(before)).to eq("---\nstarts: building\n---\n# T\n\n## How to tell it's working?\n\n- a\n- b\n")
    end

    # A quoted key passed `meta.key?` but no regex removed it, so every
    # resync appended the checks again.
    it "removes a quoted key, and a second migration changes nothing" do
      ["\"how-to-verify\"", "'how-to-verify'"].each do |key|
        once = migrate("---\n#{key}: [a]\nstarts: building\n---\n# T\n")

        aggregate_failures do
          expect(once).to eq("---\nstarts: building\n---\n# T\n\n## How to tell it's working?\n\n- a\n")
          expect(migrate(once)).to equal(once)
        end
      end
    end

    it "leaves a flow-mapping frontmatter alone rather than cut a shared line" do
      text = "---\n{starts: building, how-to-verify: a}\n---\n# T\n"

      expect(migrate(text)).to equal(text)
    end

    # A `|` block keeps its lines; the section must too, and read them back
    # as one check.
    it "keeps a multi-line check as one item, and reads it back whole" do
      migrated = migrate("---\nhow-to-verify: |\n  run the CLI\n  check its output\n---\n# T\n")

      aggregate_failures do
        expect(migrated).to eq("# T\n\n## How to tell it's working?\n\n- run the CLI\n  check its output\n")
        expect(described_class.parse(migrated).how_to_verify).to eq(["run the CLI\ncheck its output"])
      end
    end

    it "reads the checks from the section once the key has moved" do
      migrated = migrate("---\nhow-to-verify:\n  - bundle exec rspec\n---\n# T\n")

      expect(described_class.parse(migrated).how_to_verify).to eq(["bundle exec rspec"])
    end

    it "reads both while a spec has the key and the section, without repeating an item" do
      text = "---\nhow-to-verify: [a, b]\n---\n# T\n\n## How to tell it's working?\n\nOpen the board.\n\n1. b\n* c\n"

      expect(described_class.parse(text).how_to_verify).to eq(["a", "b", "Open the board.", "c"])
    end
  end

  # Owner, 2026-10-14: the more specific how-to-test is, the better, and prose
  # can be specific too, so a paragraph is a check like any item.
  describe "the checks under `## How to tell it's working?`" do
    let(:heading) { "## How to tell it's working?" }

    def checks(section) = described_class.parse("# T\n\n#{heading}\n\n#{section}").how_to_verify

    it "reads each prose paragraph as one check, its lines as written" do
      expect(checks("Open the board.\nIt shows the plan in green.\n\nThen stop the run.\n\n## Next\n\nNot a check.\n"))
        .to eq(["Open the board.\nIt shows the plan in green.", "Then stop the run."])
    end

    it "keeps prose and items in document order" do
      expect(checks("Start the factory.\n\n- the board loads\n- a plan moves\n\nStop it with Ctrl-C.\n"))
        .to eq(["Start the factory.", "the board loads", "a plan moves", "Stop it with Ctrl-C."])
    end

    # Copied into plan.md as `- item`; a step's command must arrive with it.
    it "keeps a step's indented lines and fenced block with that step" do
      section = "- Run this:\n\n  ```bash\n  bin/setup\n\n  - not an item\n  ```\n- see green\n  in the board\n"

      expect(checks(section))
        .to eq(["Run this:\n```bash\nbin/setup\n\n- not an item\n```", "see green\nin the board"])
    end

    it "keeps a command's own indentation inside the fence" do
      expect(checks("- Run:\n  ```ruby\n  if ok\n    go\n  end\n  ```\n")).to eq(["Run:\n```ruby\nif ok\n  go\nend\n```"])
    end

    it "gives a fence outside any item to the paragraph before it" do
      expect(checks("Run the suite:\n\n```sh\njust test\n\n## not a heading\n```\n"))
        .to eq(["Run the suite:\n```sh\njust test\n\n## not a heading\n```"])
    end

    it "makes a fence with no paragraph before it a check of its own" do
      expect(checks("- a\n\n~~~~\njust lint\n~~~\n~~~~\n")).to eq(["a", "~~~~\njust lint\n~~~\n~~~~"])
    end

    it "reads back what list_item writes, one item per check" do
      originals = ["Open the board.\nIt is green.", "Run:\n```bash\nbin/setup\n\n- not an item\n```", "plain"]
      section = originals.map { described_class.list_item(it) }.join("\n")

      expect(checks("#{section}\n")).to eq(originals)
    end
  end
end
