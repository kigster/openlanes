# frozen_string_literal: true

module OpenLanes
  module Generate
    module Sources
      # One Linear team's open top-level issues. Sub-issues are left out: a
      # plan is a piece of work, and a sub-issue is a step inside one.
      class LinearIssues
        # @param team [String, nil] the team key, e.g. TAX
        # @param limit [Integer]
        # @param api [OpenLanes::Linear::API, nil] built from the container when nil
        # @raise [OpenLanes::Error] without a team, or with a malformed one,
        #   before anything reaches for a token
        def initialize(team:, limit: LIMIT, api: nil)
          raise Error, "--source linear needs the team to read: pass --team, e.g. --team TAX" if team.to_s.strip.empty?

          @key = OpenLanes::Linear.key!(team)
          @limit = limit
          @api = api
        end

        # @return [String]
        def label = "#{@key} issues in Linear"

        # @return [Array<OpenLanes::Generate::OpenIssue>]
        def issues
          rows = UI.spinning("Fetching open #{@key} issues from Linear") do
            api.open_issues(api.team(@key)[:id], first: @limit)
          end
          rows.map do |row|
            OpenIssue.new(reference: row["identifier"].to_s,
              title: row["title"].to_s,
              body: row["description"].to_s,
              url: row["url"].to_s)
          end
        end

        private

        # @return [OpenLanes::Linear::API]
        def api = @api ||= OpenLanes::Container["linear"]
      end
    end
  end
end
