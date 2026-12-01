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
        # @return [Refusal, Unasked, nil] why a label did not go on; nil
        #   when every one did
        def put(subject, labels)
          return if @review.nil?

          pulls(subject).each do |pull|
            refused = refusal(pull, labels) and return refused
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

        # @param subject [Plans::Subject]
        # @return [void] `review-in-progress` off every open pull request
        def finish(subject)
          return if @review.nil?

          pulls(subject).each { @review.finish(pr: it.url || it.number) }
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

        # @param pull [Plans::PullRequest]
        # @param labels [Array<Plans::ReviewLabel>]
        # @return [Refusal, nil] why the first refused label was refused
        def refusal(pull, labels)
          labels.each do |label|
            result = @review.call(pr: pull.url || pull.number, label: label.name)
            return Refusal.new(pr: result.pr, reason: result.reason, ci: result.ci) if result.refused?
          end
          nil
        end
      end
    end
  end
end
