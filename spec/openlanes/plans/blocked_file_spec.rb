# frozen_string_literal: true

RSpec.describe OpenLanes::Plans::BlockedFile do
  let(:text) do
    <<~MD
      # Blocked

      ## B1 Budget

      Seven units will not fit.

      ## A1

      Split them.

      ## B2 Rebase

      Should I rebase first?
    MD
  end

  describe ".bodies" do
    it "reads each question up to the next heading or answer" do
      expect(described_class.bodies(text)).to eq(1 => "\nSeven units will not fit.\n\n", 2 => "\nShould I rebase first?\n")
    end
  end

  describe ".wrap" do
    it "puts fallback under B1 when the file is empty" do
      md = described_class.wrap("  \n", fallback: "researcher signed Blocked without a `## B<n>` question.")
      expect(described_class.bodies(md)[1]).to include("researcher signed Blocked")
    end

    it "keeps a leftover heading as text so it does not end B1" do
      md = described_class.wrap("## Question 1\n\nWhich vendor?\n", fallback: "unused")
      question = described_class.bodies(md)[1]

      aggregate_failures do
        expect(question).to include("Which vendor?")
        expect(question).to include("Question 1")
        expect(md).not_to match(/^## Question 1/)
      end
    end

    it "demotes every heading in the wrapped body, not only the first" do
      md = described_class.wrap("## Question 1\n\nWhich?\n### Notes\nmore\n", fallback: "x")
      question = described_class.bodies(md)[1]

      aggregate_failures do
        expect(question).to include("Which?")
        expect(question).to include("Notes")
        expect(question).to include("more")
      end
    end

    it "demotes a heading that is the whole file, with no trailing newline" do
      md = described_class.wrap("## Question 1", fallback: "x")
      expect(described_class.bodies(md)[1]).to include("Question 1")
    end

    it "drops an empty heading marker rather than leaving a nested heading" do
      md = described_class.wrap("## \n\nWhich vendor?", fallback: "x")
      expect(described_class.bodies(md)[1]).to include("Which vendor?")
    end
  end

  describe ".answers" do
    it "reads each answer up to the next question" do
      expect(described_class.answers(text)).to eq(1 => "\nSplit them.\n\n")
    end

    it "keeps the words on the answer's heading, which is often the whole decision" do
      answers = described_class.answers("## B2. Revocation\n\n## A2. Retain, do not delete\n\nDecided by Alan Turing.\n")
      expect(answers).to eq(2 => "Retain, do not delete\n\nDecided by Alan Turing.\n")
    end

    it "reads an answer that is only its heading" do
      expect(described_class.answers("## B1 Vendor\n## **A1.** Acme\n")).to eq(1 => "Acme\n")
    end

    it "keeps an answer's own leading punctuation, which can reverse it" do
      answers = described_class.answers("## B1 Offset\n## A1. -1\n## B2 Flag\n## A2: --no-delete\n## B3 Pick\n## A3 - Retain\n")
      expect(answers).to eq(1 => "-1\n", 2 => "--no-delete\n", 3 => "Retain\n")
    end

    it "keeps a heading inside an answer, and stops at the next question" do
      answers = described_class.answers("## B1 Store\n\n## A1\n\n### Database\nUse Postgres\n\n## B2 Next\n\nWhat?\n")
      expect(answers).to eq(1 => "\n### Database\nUse Postgres\n\n")
    end

    it "still ends a question's body at any heading" do
      expect(described_class.bodies("## B1 Store\n\nWhich?\n### Notes\nmore\n")).to eq(1 => "\nWhich?\n")
    end
  end

  describe ".replace" do
    it "rewrites one body and leaves the headings and the answer alone" do
      expect(described_class.replace(text, 1, "Fit?\n\na) Split (Recommended)\nb) Wait")).to eq(<<~MD)
        # Blocked

        ## B1 Budget

        Fit?

        a) Split (Recommended)
        b) Wait

        ## A1

        Split them.

        ## B2 Rebase

        Should I rebase first?
      MD
    end

    it "rewrites the last question in the file" do
      expect(described_class.replace(text, 2, "New")).to end_with("## B2 Rebase\n\nNew\n")
    end

    it "gives a heading at the very end a line of its own" do
      expect(described_class.replace("## B1 Rebase?", 1, "Body")).to eq("## B1 Rebase?\n\nBody\n")
    end

    it "is nil for a question the file does not hold" do
      expect(described_class.replace(text, 3, "x")).to be_nil
    end
  end

  describe ".follow_ups" do
    it "reads the question apart from the follow-ups put back with it, newest first" do
      body = "> **You answered:** b\n>\n> why\n\nContext.\n\n> **Answer not accepted:** a) Ship\n>\n> why\n\n> a quote of the agent's own\n\na) Ship\nb) Wait\n"

      expect(described_class.follow_ups(body)).to eq(
        ["Context.\n\n> a quote of the agent's own\n\na) Ship\nb) Wait",
         ["> **You answered:** b\n>\n> why", "> **Answer not accepted:** a) Ship\n>\n> why"]]
      )
    end

    it "is the body and nothing else for a question never reopened" do
      expect(described_class.follow_ups("Should I rebase first?\n")).to eq(["Should I rebase first?", []])
    end
  end

  describe ".reject" do
    it "takes the answer out and puts the note at the top of its question" do
      expect(described_class.reject(text, 1, "> Not accepted")).to eq(<<~MD)
        # Blocked

        ## B1 Budget

        > Not accepted

        Seven units will not fit.

        ## B2 Rebase

        Should I rebase first?
      MD
    end

    it "keeps the options at the end of the body, where the page reads them" do
      file = "## B1 Fit?\n\na) Split\nb) Wait\n\n## A1\n\nRebase onto main\n"
      expect(described_class.reject(file, 1, "> No")).to eq("## B1 Fit?\n\n> No\n\na) Split\nb) Wait\n")
    end

    it "leaves only the newest follow-up above the question, however often it is reopened" do
      file = "## B1 Fit?\n\n> **You answered:** hm\n>\n> **unblocker asks:** Which?\n\nSeven units.\n\na) Split\nb) Wait\n\n## A1\n\nyes\n"

      expect(described_class.reject(file, 1, "> **You answered:** yes\n>\n> **unblocker asks:** Yes to which?"))
        .to eq("## B1 Fit?\n\n> **You answered:** yes\n>\n> **unblocker asks:** Yes to which?\n\nSeven units.\n\na) Split\nb) Wait\n")
    end

    it "is nil for a question with no answer" do
      expect(described_class.reject(text, 2, "x")).to be_nil
    end
  end
end
