# frozen_string_literal: true

module OpenLanes
  # Plans made from work that is already written down somewhere else.
  #
  # A team that tracks its work in GitHub issues or Linear has the topics of
  # its plans already; typing each one into `openlanes create` is busywork.
  # `openlanes generate plans --source …` reads the open issues and appends a
  # plan for each one that no plan stands for yet, numbered after the plans
  # already here.
  #
  # The direction is one-off and inward. Once a plan exists, the folder is the
  # truth, as everywhere else: a later run never edits or renumbers it, and an
  # issue that changes afterwards does not change the plan.
  #
  # A plan folder is named from the first words of the issue title; the
  # whole title stays in spec.md.
  #
  # Pieces, in the order a run uses them:
  #
  #   {Sources}   reads the open issues from one tracker, as {OpenIssue}s
  #   {Known}     says which issues a plan already stands for
  #   {Generator} appends a plan for each of the rest
  module Generate
    # @param name [String] one of {Sources::NAMES}
    # @param team [String, nil] the Linear team key; required for `linear`
    # @param limit [Integer] the most issues to read
    # @return [#issues, #label] the source
    # @raise [OpenLanes::Error] for an unknown name, or `linear` without a team
    def self.source(name, team: nil, limit: Sources::LIMIT) = Sources.build(name, team:, limit:)

    # @param tree [OpenLanes::Plans::Tree]
    # @param source [#issues]
    # @param dry_run [Boolean] decide everything, write nothing
    # @return [OpenLanes::Generate::Generator]
    def self.plans(tree:, source:, dry_run: false) = Generator.new(tree:, source:, dry_run:)
  end
end
