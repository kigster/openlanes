# frozen_string_literal: true

module OpenLanes
  module Generate
    # The issues some plan already stands for, so a second run appends only
    # what is new. A plan claims an issue in one of two ways:
    #
    # - its spec.md frontmatter names it as `issue:`, which is what
    #   {Generator} writes;
    # - its `linear.md` lists it, which is what `openlanes linear import`
    #   writes. Without this, generating from Linear would bring every
    #   imported plan back as a second copy of itself.
    #
    # Every plan counts, the inactive subfolders included: an issue whose plan
    # was abandoned is still answered, and generating it again would undo
    # that decision.
    class Known
      # @param tree [OpenLanes::Plans::Tree]
      def initialize(tree)
        @tree = tree
      end

      # @param issue [OpenLanes::Generate::OpenIssue]
      # @return [Boolean]
      def include?(issue) = claims.include?(issue.url) || claims.include?(issue.reference)

      # Remember an issue a plan was just made for.
      #
      # @param issue [OpenLanes::Generate::OpenIssue]
      # @return [void]
      def add(issue) = claims << issue.url

      private

      # @return [Set<String>] urls and Linear identifiers
      def claims
        @claims ||= @tree.everything.features.each_with_object(Set.new) do |feature, set|
          spec_claim(feature.path)&.then { set << it }
          OpenLanes::Linear::Issues.new(dir: feature.path).all.each do |issue|
            set << issue.identifier
            set << issue.url if issue.url
          end
        end
      end

      # @param dir [String]
      # @return [String, nil] the spec's `issue:`
      def spec_claim(dir)
        path = File.join(dir, "spec.md")
        return unless File.file?(path)

        Frontmatter.split(File.read(path, encoding: "UTF-8")).first["issue"]&.to_s
      rescue Psych::Exception
        nil
      end
    end
  end
end
