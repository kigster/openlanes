# frozen_string_literal: true

module OpenLanes
  module Engine
    class Reviews
      # Says a decided round on the plan's pull requests, and answers what
      # the round came to once GitHub has had its say.
      #
      # A rejection is labelled and stands. A pass is checked against the
      # pull request first, and only goes on when all of this holds:
      #
      # - GitHub answered. One HTTP 502 read as "nothing refused" once
      #   approved a plan whose CI had just turned red, so a pass GitHub
      #   could not be asked about is held and asked again.
      # - The pull request is still open.
      # - Nobody put `review-rejected` on it since the round began. The
      #   round's start takes that label off, so one that is there was put
      #   on during it, and a person's rejection outranks the reviewers'
      #   pass as red CI does. It was once swapped for the passing label.
      # - A held pass was given on the head the pull request has now. A
      #   commit pushed while the verdict waited for CI was once approved
      #   unread, as soon as its own CI went green.
      # - CI is green: pending holds the pass, red turns it into a rejection.
      class Conclusion
        # @param labels [Labels]
        def initialize(labels)
          @labels = labels
        end

        # @param subject [Plans::Subject]
        # @param decision [Decision] decided, not pending
        # @param held [Hold::Held, nil] the round as it was held, when this
        #   is not the moment its last reviewer spoke
        # @return [Decision] what the pull request now says, or a held or
        #   reopened one that changed nothing
        def call(subject, decision, held: nil)
          return said(subject, decision) unless decision.approved?

          standing = @labels.standing(subject)
          return decision.held(standing) if standing.is_a?(Labels::Unasked)

          stopped = stopped(subject, decision, standing, held) and return stopped
          passed(subject, decision)
        end

        private

        # What the pull request itself says against the pass, before CI is asked.
        #
        # @return [Decision, nil]
        def stopped(subject, decision, standing, held)
          gone = standing.find { !it.open? } and return decision.held(Labels::Gone.new(pr: gone.pr))
          overruled = standing.find(&:rejected?) and return overruled(subject, decision, overruled)

          moved = moved(standing, held) and decision.reopened("##{moved.pr} has a new head since its review")
        end

        # Every verdict of the round, not only the last: each was given on
        # the head recorded beside it, and one whose head GitHub did not
        # say then was given on nobody knows what.
        #
        # @return [Vcs::Review::Standing, nil] the first pull request a
        #   verdict was not given on as it stands
        def moved(standing, held)
          return nil if held.nil?

          standing.find { |pull| held.heads.any? { it.nil? || it[pull.pr.to_s] != pull.head } }
        end

        # A person's label stays as it is; only `review-in-progress` comes
        # off, since nobody is reading the pull request any more.
        #
        # @return [Decision]
        def overruled(subject, decision, pull)
          @labels.finish(subject)
          opsec(subject, decision.rejected("##{pull.pr} carries #{Plans::ReviewLabel::REJECTED}"))
        end

        # @return [Decision]
        def passed(subject, decision)
          refused = @labels.put(subject, decision.verdict.labels) or return opsec(subject, decision)
          return decision.held(refused) if refused.unasked?
          return waiting(subject, decision, refused) if refused.pending?

          # Red: the reviewers judged code CI has failed.
          unput = @labels.put(subject, [Plans::ReviewLabel::REJECTED])
          unput&.unasked? ? decision.held(unput) : opsec(subject, decision.rejected(refused))
        end

        # Off, as between two groups of reviewers ({Reviews#paused}): nobody
        # is reading the pull request while it waits for CI.
        #
        # @return [Decision]
        def waiting(subject, decision, refused)
          @labels.finish(subject)
          decision.held(refused)
        end

        # A round that did not pass says so whatever CI says, and whatever
        # became of the label: the decision is the reviewers', and the label
        # its echo.
        #
        # @return [Decision]
        def said(subject, decision)
          @labels.put(subject, decision.verdict.labels)
          opsec(subject, decision)
        end

        # security-reviewer's own verdict, beside whatever the round came to.
        #
        # @return [Decision] the one given
        def opsec(subject, decision)
          @labels.put(subject, [decision.verdict.opsec].compact)
          decision
        end
      end
    end
  end
end
