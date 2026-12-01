# frozen_string_literal: true

module OpenLanes
  module Engine
    # A person's `review-rejected`, mailed with what they wrote to the agents
    # who fix it. The pull request watch sends it when it sees the label
    # ({PrOutcomes}), and so does a review round the label overruled
    # ({Reviews::Conclusion}): whichever notices first sends the plan back,
    # and the builder it starts needs the comments either way. Sent back by
    # the round alone, a builder once got "#7 carries review-rejected" and
    # nothing to act on.
    class RejectionMail
      # Who signs a mail carrying a person's review comments.
      SENDER = "github"

      # @param number [Integer]
      # @return [String] how every such mail about that pull request begins
      def self.prefix(number) = "PR ##{number} was labelled "

      # @param agents [Agents::Registry] who handles the state it goes back to
      def initialize(agents:)
        @agents = agents
      end

      # @param subject [Plans::Subject] the plan, wherever its folder is now
      # @param number [Integer] the pull request
      # @param comments [Array<Hash>] `{author:, body:, url:}`, see {Vcs::GitHub#review_comments}
      # @param to [Symbol] the state the plan goes back to
      # @return [Array<String>] who was mailed
      def call(subject, number:, comments:, to: :rejected)
        body = ["#{self.class.prefix(number)}#{Plans::ReviewLabel::REJECTED.name} on GitHub.", *quoted(comments)].join("\n\n")
        status = Plans::STATUS_BY_KEY.fetch(to)
        @agents.all.select { it.handles?(status) }.map(&:name).each do |name|
          Plans::Mailbox.new(dir: subject.feature.path).append(from: SENDER, to: name, body:)
        end
      end

      private

      def quoted(comments)
        return ["No comment was left; read the review on GitHub."] if comments.empty?

        comments.map { |c| "#{c[:author]} (#{c[:url]}):\n\n#{c[:body].strip}" }
      end
    end
  end
end
