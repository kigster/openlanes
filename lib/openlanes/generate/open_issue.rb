# frozen_string_literal: true

require "yaml"

module OpenLanes
  module Generate
    # One open issue, whichever tracker it came from.
    #
    # @!attribute [r] reference
    #   @return [String] what a person calls it: "#12" on GitHub, "TAX-41" in Linear
    # @!attribute [r] title
    #   @return [String] as the tracker has it; its first {OpenIssue::FOLDER_WORDS} words
    #     name the plan folder
    # @!attribute [r] body
    #   @return [String] opens the plan's spec.md
    # @!attribute [r] url
    #   @return [String] recorded in spec.md as `issue:`, and how a later run
    #     knows this issue already has a plan
    OpenIssue = Data.define(:reference, :title, :body, :url) do
      # The markdown `openlanes create --from` reads: a short title in the
      # frontmatter, the issue's own words as the body, and a line back to the
      # issue that keeps its whole title.
      #
      # @return [String]
      def seed
        body_text = body.to_s.strip
        opening = body_text.empty? ? "" : "#{body_text}\n\n"
        "#{YAML.dump("title" => folder_title)}---\n\n#{opening}Generated from #{reference}, " \
          "\"#{title.strip}\": #{url}\n"
      end

      # An issue title is often a whole sentence, and a folder named after
      # all of it runs past ninety characters; a few words name it well
      # enough, and the seed keeps the rest.
      #
      # @return [String]
      def folder_title = title.split.first(self.class::FOLDER_WORDS).join(" ")

      # @return [String] one line, for the report
      def to_s = "#{reference} #{title}"
    end

    # How many words of an issue's title name its plan folder.
    OpenIssue::FOLDER_WORDS = 6
  end
end
