# frozen_string_literal: true

module OpenLanes
  module Engine
    class Reviews
      # What a review round says on the plan's pull requests. A `gh` failure
      # is logged, never raised: the round is decided either way, and the
      # label is the decision's echo.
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

          # @return [String] e.g. "#12 CI pending"
          def to_s = "##{pr} #{reason}"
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
        # @return [Refusal, nil] why a passing label was refused
        def put(subject, labels)
          return if @review.nil?

          pulls(subject).each do |pull|
            refused = refusal(pull, labels) and return refused
          end
          nil
        rescue Error => e
          UI.log("could not label #{subject.feature.ordinal}: #{e.message}", level: :warn, plan: subject.feature.ordinal.to_s)
          nil
        end

        # @param subject [Plans::Subject]
        # @return [void] `review-in-progress` off every open pull request
        def finish(subject)
          return if @review.nil?

          pulls(subject).each { @review.finish(pr: it.url || it.number) }
          nil
        rescue Error => e
          UI.log("could not take #{Plans::ReviewLabel::IN_PROGRESS} off #{subject.feature.ordinal}: #{e.message}",
            level: :warn,
            plan:  subject.feature.ordinal.to_s)
        end

        private

        # @return [Array<Plans::PullRequest>]
        def pulls(subject) = subject.pull_requests.select(&:open?)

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
