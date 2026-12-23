# frozen_string_literal: true

module OpenLanes
  module Generate
    # The issues some plan already stands for, so a second run appends only
    # what is new. A plan claims an issue in one of two ways:
    #
    # - its spec.md frontmatter names it, as `issue:` (the url) or
    #   `issue-key:` (the reference, "#12" or "TAX-41"), which is what
    #   {Generator} writes. The key matters for Linear, whose urls carry the
    #   title and change when the issue is renamed;
    # - its `linear.md` lists it, which is what `openlanes linear import`
    #   writes. Without this, generating from Linear would bring every
    #   imported plan back as a second copy of itself.
    #
    # Every plan counts, the inactive subfolders included: an issue whose plan
    # was abandoned is still answered, and generating it again would undo
    # that decision.
    class Known
      # The frontmatter key holding the issue's url.
      URL_KEY = "issue"

      # The frontmatter key holding the issue's reference.
      REFERENCE_KEY = "issue-key"

      # Whether one plan folder's spec.md claims the issue: how {Generator}
      # checks that the claim it just wrote can be read back.
      #
      # @param dir [String] a plan folder
      # @param issue [OpenLanes::Generate::OpenIssue]
      # @return [Boolean]
      def self.claimed_by?(dir, issue)
        claims = spec_claims(dir)
        claims.include?(issue.url) && claims.include?(issue.reference)
      end

      # A spec.md whose frontmatter will not parse claims nothing, and says
      # so on STDERR: silently dropping the claim is how a plan gets appended
      # a second time.
      #
      # @param dir [String]
      # @return [Array<String>] the url and reference the spec records
      def self.spec_claims(dir)
        path = File.join(dir, "spec.md")
        return [] unless File.file?(path)

        meta = Frontmatter.split(File.read(path, encoding: "UTF-8")).first
        meta.values_at(URL_KEY, REFERENCE_KEY).compact.map(&:to_s)
      rescue Psych::Exception => e
        UI.box(:warn, "#{path} has frontmatter that is not valid YAML, so any issue it claims is not seen:\n#{e.message}")
        []
      end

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
      def add(issue) = claims.merge([issue.url, issue.reference])

      private

      # @return [Set<String>] urls and references
      def claims
        @claims ||= @tree.everything.features.each_with_object(Set.new) do |feature, set|
          set.merge(self.class.spec_claims(feature.path))
          OpenLanes::Linear::Issues.new(dir: feature.path).all.each do |issue|
            set << issue.identifier
            set << issue.url if issue.url
          end
        end
      end
    end
  end
end
