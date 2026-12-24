# frozen_string_literal: true

module OpenLanes
  module Engine
    class Arbitration
      # What was counted toward `merge.max_rejections`, said twice: to the
      # arbitrator, who rules on it, and to the person a capped plan is
      # blocked for.
      #
      # The arbitrator was told only "rejected 2 of 2". When the two were
      # the harness's own send-backs over red CI there was no finding for it
      # to read, and its rule for a cap with nothing critical open is `go`.
      # The person was told to read the pull request, where the one thing to
      # do (write a `coverage:` section, say) sat in a comment.
      class CapNotes
        # What a person can do about a send-back, by what its note says.
        ADVICE = {
          /CI is red/i                                         => "CI is red on the pull request. Read the failing check (`gh pr checks <n>`): " \
                                                                  "when the code fails it, a) sends it to the builders; when CI itself is broken, mend that first.",
          /no longer rebases/i                                 => "The branch conflicts with the base branch. a) sends it to the builders to rebase and resolve.",
          /never reached the pull request/i                    => "Verification passed, and its evidence could not be committed or pushed. " \
                                                                  "Look at the plan's checkout for a stray file or a refused push before choosing a).",
          /\ACoverage is not declared|no `coverage:` section/i => :coverage
        }.freeze

        # @param rejections [Array<OpenLanes::Arbitration::Counter::Rejection>]
        def initialize(rejections)
          @rejections = rejections
        end

        # @return [String] for the arbitrator's brief
        def brief = ["Counted toward the cap, oldest first:", *lines].join("\n")

        # @return [String] Markdown for `blocked.md`
        def grounds
          ["What sent the plan back, counted toward `merge.max_rejections`:", lines.join("\n"), *advice].join("\n\n")
        end

        private

        # @return [Array<String>] one per rejection: when, who signed it, what it says
        def lines = @rejections.map { "- #{it.at.strftime("%Y-%m-%d %H:%M")} #{it.by}: #{it.note}" }

        # @return [Array<String>] one paragraph per kind of send-back found
        def advice
          ADVICE.select { |pattern, _| @rejections.any? { reason(it).match?(pattern) } }.values.uniq.map { it == :coverage ? coverage : it }
        end

        # @return [String] the note without the words every send-back carries
        def reason(rejection) = rejection.note.sub(/\A(sent back|rejected):\s*/i, "")

        # The section to write, as the builders were shown it, less its
        # closing line about the count.
        #
        # @return [String]
        def coverage = Verification::Outcome::SETUP.strip.split("\n\n")[0...-1].join("\n\n")
      end
    end
  end
end
