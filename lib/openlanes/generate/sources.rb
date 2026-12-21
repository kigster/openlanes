# frozen_string_literal: true

module OpenLanes
  module Generate
    # The trackers a plan can be generated from. Each source answers two
    # questions: what it is called in a sentence ({#label}), and which issues
    # are open ({#issues}, an array of {OpenIssue}).
    module Sources
      # The names `--source` accepts, mapped to the class that reads each.
      REGISTRY = {
        "github-issues" => "GitHubIssues",
        "linear"        => "LinearIssues"
      }.freeze

      # @return [Array<String>]
      NAMES = REGISTRY.keys.freeze

      # The most issues one run reads.
      LIMIT = 200

      # @param name [String]
      # @param team [String, nil]
      # @param limit [Integer]
      # @return [#issues, #label]
      # @raise [OpenLanes::Error]
      def self.build(name, team:, limit:)
        klass = REGISTRY[name.to_s] or
          raise Error, "#{name.inspect} is not a source. Choose one of: #{NAMES.join(", ")}"

        const_get(klass).new(team:, limit:)
      end
    end
  end
end
