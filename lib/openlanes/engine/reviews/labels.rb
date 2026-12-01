# frozen_string_literal: true

module OpenLanes
  module Engine
    class Reviews
      # What a review round says on the plan's pull requests, and what they
      # say back. A `gh` failure is logged, never raised, and answered as an
      # {Unasked}: nil means the label went on, and "GitHub did not answer"
      # read as nil once approved a plan over red CI on a single HTTP 502.
      class Labels
        # Why a passing label did not go on a pull request.
        #
        # @!attribute [r] pr
        #   @return [Integer] the pull request's number
        # @!attribute [r] reason
        #   @return [String] as {Vcs::Review} says it
        # @!attribute [r] ci
        #   @return [Symbol] the {Vcs::CiGate} verdict that refused it
        Refusal = Data.define(:pr, :reason, :ci) do
          # CI has not answered yet, which is no answer about the code: the
          # verdict waits for it, where red CI rejects.
          #
          # @return [Boolean]
          def pending? = ci == :pending

          # @return [Boolean]
          def unasked? = false

          # @return [String] e.g. "#12 CI pending"
          def to_s = "##{pr} #{reason}"
        end

        # GitHub could not be asked, or did not answer: nothing is known
        # about the pull request, so nothing is concluded from it.
        #
        # @!attribute [r] reason
        #   @return [String] the first line of what `gh` said
        Unasked = Data.define(:reason) do
          # @return [Boolean]
          def pending? = false

          # @return [Boolean]
          def unasked? = true

          # @return [String]
          def to_s = "GitHub could not be asked (#{reason})"
        end

        # A pull request the plan records as open is not open on GitHub.
        #
        # @!attribute [r] pr
        #   @return [Integer]
        Gone = Data.define(:pr) do
          # @return [Boolean]
          def pending? = false

          # @return [Boolean]
          def unasked? = false

          # @return [String]
          def to_s = "##{pr} is no longer open on GitHub"
        end

        # A pull request got a new head under a passing review, and CI has
        # not answered for that head yet. Nobody reads it again until CI
        # has: a branch pushed to in a loop once cost a whole review round
        # per push.
        #
        # @!attribute [r] pr
        #   @return [Integer]
        Moved = Data.define(:pr) do
          # @return [Boolean] false: the wait is for a review, not a label
          def pending? = false

          # @return [Boolean]
          def unasked? = false

          # @return [String]
          def to_s = "##{pr} has a new head, which is reviewed once its CI has run"
        end

        # @param review [Vcs::Review, nil] nil in a run that publishes
        #   nothing, which has no pull request to label
        def initialize(review)
          @review = review
        end

        # Puts +labels+ on every open pull request of +subject+, stopping at
        # the first refusal.
        #
        # @param subject [Plans::Subject]
        # @param labels [Array<Plans::ReviewLabel>]
        # @param standing [Array<Vcs::Review::Standing>] the pull requests as
        #   {#standing} just read them, which are then not read again
        # @return [Refusal, Unasked, nil] why a label did not go on; nil
        #   when every one did
        def put(subject, labels, standing: [])
          return if @review.nil?

          pulls(subject).each do |pull|
            refused = refusal(pull, labels, known(pull, standing)) and return refused
          end
          nil
        rescue Error => e
          unasked(subject, "could not label", e)
        end

        # Each open pull request as GitHub has it now.
        #
        # @param subject [Plans::Subject]
        # @return [Array<Vcs::Review::Standing>, Unasked]
        def standing(subject)
          return [] if @review.nil?

          pulls(subject).map { @review.standing(pr: it.url || it.number) }
        rescue Error => e
          unasked(subject, "could not read the pull requests of", e)
        end

        # @param subject [Plans::Subject]
        # @return [Hash{String => String}, nil] the head of each open pull
        #   request, by number; nil when there is none, or GitHub did not say
        def heads(subject)
          standing = standing(subject)
          standing.to_h { [it.pr.to_s, it.head] } unless standing.is_a?(Unasked) || standing.empty?
        end

        # What people wrote on one pull request.
        #
        # @param subject [Plans::Subject]
        # @param number [Integer]
        # @return [Array<Hash>, Unasked] see {Vcs::Review#comments}
        def comments(subject, number)
          pull = pulls(subject).find { number_of(it) == number }
          @review.comments(pr: pull&.url || number)
        rescue Error => e
          unasked(subject, "could not read the comments on ##{number} of", e)
        end

        # @param subject [Plans::Subject]
        # @param standing [Array<Vcs::Review::Standing>] as {#put}
        # @return [void] `review-in-progress` off every open pull request
        def finish(subject, standing: [])
          return if @review.nil?

          pulls(subject).each { @review.finish(pr: it.url || it.number, standing: known(it, standing)) }
          nil
        rescue Error => e
          unasked(subject, "could not take #{Plans::ReviewLabel::IN_PROGRESS} off", e)
          nil
        end

        private

        # @return [Array<Plans::PullRequest>]
        def pulls(subject) = subject.pull_requests.select(&:open?)

        # @return [Unasked] logged
        def unasked(subject, what, error)
          ordinal = subject.feature.ordinal.to_s
          UI.log("#{what} #{ordinal}: #{error.message}", level: :warn, plan: ordinal)
          Unasked.new(reason: error.message.lines.first.to_s.strip)
        end

        # @return [Integer]
        def number_of(pull) = pull.number.to_s.delete("#").to_i

        # @return [Vcs::Review::Standing, nil] +pull+ as it was just read
        def known(pull, standing) = standing.find { it.pr == number_of(pull) }

        # @param pull [Plans::PullRequest]
        # @param labels [Array<Plans::ReviewLabel>]
        # @param standing [Vcs::Review::Standing, nil]
        # @return [Refusal, nil] why the first refused label was refused
        def refusal(pull, labels, standing)
          labels.each do |label|
            result = @review.call(pr: pull.url || pull.number, label: label.name, standing:)
            return Refusal.new(pr: result.pr, reason: result.reason, ci: result.ci) if result.refused?

            # The label just changed what the pull request carries.
            standing = nil
          end
          nil
        end
      end
    end
  end
end
