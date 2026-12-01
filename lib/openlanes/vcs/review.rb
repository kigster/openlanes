# frozen_string_literal: true

module OpenLanes
  module Vcs
    # Moves a pull request from one review label to the next (M3, R3).
    #
    # The only way a review label is set: `gh pr edit` stays forbidden to
    # agents (L3), so the CI rule below cannot be skipped by labelling by hand
    # from inside a round.
    class Review
      # What happened, or under a dry run what would have.
      Result = Data.define(:pr, :from, :to, :ci, :refused, :reason, :dry_run) do
        alias_method :refused?, :refused
        alias_method :dry_run?, :dry_run
      end

      # A pull request as GitHub has it now: what a verdict is checked
      # against before it is applied.
      #
      # @!attribute [r] pr
      #   @return [Integer] its number
      # @!attribute [r] open
      #   @return [Boolean]
      # @!attribute [r] head
      #   @return [String] its head commit, as the merge gate reads it
      # @!attribute [r] labels
      #   @return [Array<String>]
      # @!attribute [r] checks
      #   @return [Array<Hash>] `{name:, bucket:}`, as {GitHub#checks} gives them
      Standing = Data.define(:pr, :open, :head, :labels, :checks) do
        alias_method :open?, :open

        def initialize(checks: [], **rest) = super

        # @return [Boolean] whether it carries `review-rejected`
        def rejected? = labels.include?(Plans::ReviewLabel::REJECTED.name)

        # @return [Symbol] the {CiGate} verdict of its checks
        def ci = CiGate.verdict(checks)

        # @return [String, nil] why a passing label may not go on it now
        def blocked = BLOCKS[ci]
      end

      # Why CI keeps a passing label off, by {CiGate} verdict.
      BLOCKS = { red: "CI is red", pending: "CI pending" }.freeze

      # `github:` defaults to the container's client, so a caller may pass
      # its own and a spec may stub the key instead.
      include Deps["github"]

      # @param pr [String, Integer] "12", "#12" or a pull request URL
      # @param label [String] a {Plans::ReviewLabel} name
      # @param dry_run [Boolean] compute the result, write nothing
      # @param standing [Standing, nil] the pull request as it was just read;
      #   its labels and checks are then not asked for again
      # @return [Result]
      # @raise [OpenLanes::Error] on an unknown label or a reference naming no
      #   pull request, before any `gh` call
      def call(pr:, label:, dry_run: false, standing: nil) # rubocop:disable Naming/MethodParameterName -- `pr` is the contract with CLI::Review
        to, scope = target(label)
        number = GitHub.number_of(pr)
        repo = GitHub.repo_of(pr)

        standing ||= read(number, repo)
        from = standing.labels & scope
        ci = standing.ci
        reason = refusal(to, ci)
        result = Result.new(pr: number,
          from:,
          to: to.name,
          ci:,
          refused: !reason.nil?,
          reason: reason || (ci == :none ? NO_CHECKS : nil),
          dry_run:)
        return result if result.refused? || dry_run

        @github.swap_label(number:, repo:, add: to, remove: from & Plans::ReviewLabel.displaced_by(to))
        result
      end

      # @param pr [String, Integer]
      # @return [Standing]
      # @raise [OpenLanes::Error] when GitHub cannot be asked
      def standing(pr:) # rubocop:disable Naming/MethodParameterName -- as {#call}
        row = @github.standing(pr.to_s)
        Standing.new(pr: row[:number].to_i, open: row[:open], head: row[:head].to_s, labels: Array(row[:labels]), checks: Array(row[:checks]))
      end

      # What people wrote on the pull request: what a builder is sent when a
      # person's `review-rejected` sends the plan back.
      #
      # @param pr [String, Integer]
      # @return [Array<Hash>] `{author:, body:, url:}`, see {GitHub#review_comments}
      # @raise [OpenLanes::Error] when GitHub cannot be asked
      def comments(pr:) = @github.review_comments(number: GitHub.number_of(pr), repo: GitHub.repo_of(pr)) # rubocop:disable Naming/MethodParameterName -- as {#call}

      # Takes `review-in-progress` off, adding nothing: a group of reviewers
      # gave its verdict and no verdict label could say so, or the pull
      # request was merged or closed under them.
      #
      # @param pr [String, Integer]
      # @param standing [Standing, nil] as {#call}
      # @return [Boolean] whether the label was there to take off
      # @raise [OpenLanes::Error]
      def finish(pr:, standing: nil) # rubocop:disable Naming/MethodParameterName -- as {#call}
        number = GitHub.number_of(pr)
        repo = GitHub.repo_of(pr)
        name = Plans::ReviewLabel::IN_PROGRESS.name
        return false unless (standing || read(number, repo, checks: false)).labels.include?(name)

        @github.remove_label(number:, name:, repo:)
        true
      end

      # Zero checks, or only skipped ones, counts as green (open question 2),
      # said out loud.
      NO_CHECKS = "no CI checks ran; treated as green"

      private

      # Labels and checks, asked for one after the other: what {#call} and
      # {#finish} do when nobody handed them a {Standing}.
      #
      # @return [Standing] with no head, which neither reads
      def read(number, repo, checks: true)
        Standing.new(pr: number, open: true, head: "", labels: @github.labels(number:, repo:), checks: checks ? @github.checks(number:, repo:) : [])
      end

      # A verdict, or one of the assessments that sit beside it.
      #
      # @param name [String]
      # @return [Array(Plans::ReviewLabel, Array<String>)] the label, and the
      #   names it may replace: every verdict and assessment, or its own family
      # @raise [OpenLanes::Error] on an unknown label
      def target(name)
        beside = Plans::ReviewLabel.beside(name)
        return [beside, Plans::ReviewLabel.displaced_by(beside)] if beside

        [Plans::ReviewLabel.fetch(name), Plans::ReviewLabel.known + Plans::ReviewLabel::FAMILIES.flatten.map(&:name)]
      end

      # An assessment says what its assessor found, whatever CI says.
      #
      # @return [String, nil] why `to` may not be set now
      def refusal(label, verdict)
        return if !label.passing? || Plans::ReviewLabel.beside(label.name)

        BLOCKS[verdict]
      end
    end
  end
end
