# frozen_string_literal: true

module OpenLanes
  module Generate
    module Sources
      # The open issues of the GitHub repository this checkout belongs to,
      # read through `gh` as everything else on GitHub is.
      class GitHubIssues
        # @param team [String, nil] ignored: a repository has no teams
        # @param limit [Integer]
        # @param github [OpenLanes::Vcs::GitHub]
        def initialize(team: nil, limit: LIMIT, github: OpenLanes::Container["github"])
          _ = team
          @limit = limit
          @github = github
        end

        # @return [String]
        def label = "GitHub issues"

        # @return [Array<OpenLanes::Generate::OpenIssue>]
        def issues
          @github.open_issues(limit: @limit).map do |row|
            OpenIssue.new(reference: "##{row["number"]}",
              title: row["title"].to_s,
              body: row["body"].to_s,
              url: row["url"].to_s)
          end
        end
      end
    end
  end
end
