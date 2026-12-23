# frozen_string_literal: true

module OpenLanes
  module Plans
    # The bodies of the questions in `blocked.md`: the lines under each
    # `## Bn` heading, up to the next heading of any kind or the next `## An`;
    # and the answers under `## An`, which run to the next `Bn` or `An`.
    #
    # The page reads a body to show it and the engine reads one to rewrite it
    # into choices, so both find its edges here; two readers with two ideas
    # of where a question ends would rewrite text the page never showed.
    # Pure: text in, text out.
    module BlockedFile
      # Any Markdown heading, which ends the body of the question above it.
      HEADING = /^[ \t]{0,3}\#{1,6}[ \t]/

      # What sits between `A1` and the answer on its heading: a `.`, `:` or
      # `)`, the close of a bold `**A1.**`, or a dash with a space after it.
      # Only that, because the answer's own punctuation is part of it: `-1`
      # and `--no-delete` are decisions, and `1` and `no-delete` the opposite.
      SEPARATOR = /\A[ \t]*[.:)]?\**[ \t]*(?:[-–—][ \t]+)?/

      # A question or an answer heading, either of which ends an answer.
      BLOCK = Regexp.union(OPEN_BLOCK, ANSWER_BLOCK)

      # How a follow-up opens: the quote {Engine::Unblocking::Reopener} puts
      # back with a question whose answer could not be folded. "Answer not
      # accepted" is how it read before the broker lost the power to refuse,
      # and files written then are still on disk.
      FOLLOW_UP = /\A> \*\*(?:You answered|Answer not accepted):\*\*/

      module_function

      # A Blocked signature with no `B<n>` still needs one question the page
      # can show. Wrap +existing+ (or +fallback+ when that file is empty) as
      # `## B1`, with heading markers inside the body turned into bold so
      # {HEADING} does not end B1 at a leftover `## Question 1` (issue 297).
      #
      # @param existing [String] current blocked.md, which may be empty
      # @param fallback [String] used when existing is blank
      # @return [String]
      def wrap(existing, fallback:)
        source = existing.to_s.strip
        body = source.empty? ? fallback.to_s.strip : source
        "# Blocked\n\n## B1\n\n#{demote(body)}\n"
      end

      # @param text [String] the whole of blocked.md
      # @return [Hash{Integer => String}] each question's number to the
      #   lines under its heading; a number written twice keeps the last
      def bodies(text)
        lines = text.to_s.lines
        spans(lines).transform_values { |(from, to)| lines[from...to].join }
      end

      # The answers waiting under `## An` headings, by number, which is how
      # the harness copies each question and its answer into the asking
      # agent's journal (M3) before the broker drains them.
      #
      # An answer is often its heading: `## A2. Retain, do not delete`, with
      # only who decided under it. So the words after the number are part of
      # it. And it is a person's text, which the page writes verbatim, so a
      # heading inside it (`### Database`) is part of it too; only the next
      # question or answer ends it.
      #
      # @param text [String] the whole of blocked.md
      # @return [Hash{Integer => String}] each answer's number to its heading's
      #   words, if any, and the lines under it
      def answers(text)
        lines = text.to_s.lines
        spans(lines, ANSWER_BLOCK, ends: BLOCK).to_h do |number, (from, to)|
          title = lines[from - 1].sub(ANSWER_BLOCK, "").sub(SEPARATOR, "").strip
          [number, "#{"#{title}\n" unless title.empty?}#{lines[from...to].join}"]
        end
      end

      # +text+ with question +number+'s body replaced by +body+, its heading
      # and everything else as they were.
      #
      # @param text [String] the whole of blocked.md
      # @param number [Integer]
      # @param body [String]
      # @return [String, nil] nil when the file has no such question
      def replace(text, number, body)
        lines = text.to_s.lines
        from, to = spans(lines)[number]
        return nil unless from

        lines[from - 1] = "#{lines[from - 1].chomp}\n"
        section = ["\n", "#{body.strip}\n"]
        section << "\n" if to < lines.size
        (lines[0...from] + section + lines[to..]).join
      end

      # +text+ with answer +number+ taken out and +note+ put at the top of its
      # question's body, so the question is open again and says why.
      #
      # An answer the broker read and would not fold in otherwise sits under
      # its question for good: the page counts the question answered and
      # hides it, and the broker refuses it every time it is asked. Before
      # the options, because the page reads a body's options off its end.
      #
      # @param text [String] the whole of blocked.md
      # @param number [Integer]
      # @param note [String]
      # @return [String, nil] nil when the file has no such question or answer
      def reject(text, number, note)
        lines = text.to_s.lines
        from, to = spans(lines, ANSWER_BLOCK, ends: BLOCK)[number]
        return nil unless from && bodies(text).key?(number)

        reopened = (lines[0...(from - 1)] + lines[to..]).join
        asked, = follow_ups(bodies(reopened)[number])
        replace(reopened, number, "#{note.strip}\n\n#{asked}")
      end

      # A question as it was asked, and the follow-ups put back with it since,
      # newest first.
      #
      # Each reopening used to add its quote above the last one. After three
      # the card opened on a pile of quoted answers, the question was below
      # them, and an `a)` inside a quoted answer kept the options at its end
      # from being read as buttons (plan 056). So {reject} keeps only the
      # newest, and the page reads the question and the follow-up apart.
      #
      # @param body [String] one question's body
      # @return [Array(String, Array<String>)]
      def follow_ups(body)
        notes, asked = body.to_s.strip.split(/\n{2,}/).partition { it.match?(FOLLOW_UP) }
        [asked.join("\n\n"), notes]
      end

      # @param lines [Array<String>]
      # @param pattern [Regexp] {OPEN_BLOCK} for questions, {ANSWER_BLOCK}
      #   for answers; either kind of heading ends the other's body
      # @param ends [Regexp] what else ends a body: any heading, by default
      # @return [Hash{Integer => Array(Integer, Integer)}] each block's
      #   number to the first line under its heading and the line that ends it
      def spans(lines, pattern = OPEN_BLOCK, ends: HEADING)
        found = {}
        open = nil
        lines.each_with_index do |line, i|
          number = line[pattern, 1]
          if number || line.match?(ends) || line.match?(OPEN_BLOCK) || line.match?(ANSWER_BLOCK)
            found[open.first] = [open.last, i] if open
            open = number && [number.to_i, i + 1]
          end
        end
        found[open.first] = [open.last, lines.size] if open
        found
      end

      # Heading markers inside a wrapped body would match {HEADING} and end
      # B1 at the first leftover `## Question 1`. Bold is still text.
      #
      # @param text [String]
      # @return [String]
      def demote(text)
        text.to_s.lines.map do |line|
          next line unless line.match?(HEADING)

          nl = line.end_with?("\n") ? "\n" : ""
          indent = line[/^[ \t]{0,3}/]
          title = line.chomp.sub(/^[ \t]{0,3}\#{1,6}[ \t]+/, "").sub(/[ \t]+\#+\z/, "")
          title.empty? ? "#{indent}#{nl}" : "#{indent}**#{title}**#{nl}"
        end.join
      end
    end
  end
end
