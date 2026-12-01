# frozen_string_literal: true

module OpenLanes
  module Engine
    class Reviews
      # Says a decided round on the plan's pull requests, and answers what
      # the round came to once GitHub has had its say.
      #
      # A rejection is labelled and stands. A pass is checked against the
      # pull request first, read once ({Labels#standing}: open or not, head,
      # labels and CI in one `gh` call), and only goes on when all of this
      # holds:
      #
      # - GitHub answered. One HTTP 502 read as "nothing refused" once
      #   approved a plan whose CI had just turned red, so a pass GitHub
      #   could not be asked about is held and asked again.
      # - The pull request is still open.
      # - Nobody put `review-rejected` on it since the round began. The
      #   round's start takes that label off, so one that is there was put
      #   on during it, and a person's rejection outranks the reviewers'
      #   pass as red CI does. It was once swapped for the passing label.
      #   What that person wrote goes to the builders with it.
      # - CI is not red, which turns the pass into a rejection.
      # - Every verdict of the round was given on the head the pull request
      #   has now, whether the round is concluded as its last reviewer
      #   speaks or after a wait. A commit pushed between two reviewers, or
      #   while the verdict waited for CI, was once approved unread. Such a
      #   round is reopened, but only once CI has answered for the new
      #   head: until then it is held, so a head that keeps moving costs
      #   one round per head CI settled on, not one per push.
      # - CI is green: pending holds the pass.
      class Conclusion
        # @param labels [Labels]
        # @param mail [#call] `(subject, pr, comments) -> Array<String>`,
        #   sends a person's comments to the builders and names them
        def initialize(labels, mail:)
          @labels = labels
          @mail = mail
        end

        # @param subject [Plans::Subject]
        # @param decision [Decision] decided, not pending
        # @param ballots [Ballots] the verdicts the decision was made from
        # @return [Decision] what the pull request now says, or a held or
        #   reopened one that changed nothing
        def call(subject, decision, ballots)
          return said(subject, decision) unless decision.approved?

          standing = @labels.standing(subject)
          return decision.held(standing) if standing.is_a?(Labels::Unasked)

          Pass.new(labels: @labels, mail: @mail, subject:, decision:, standing:).call(ballots)
        end

        private

        # A round that did not pass says so whatever CI says, and whatever
        # became of the label: the decision is the reviewers', and the label
        # its echo.
        #
        # @return [Decision]
        def said(subject, decision)
          @labels.put(subject, decision.verdict.labels)
          @labels.put(subject, [decision.verdict.opsec].compact)
          decision
        end

        # One passing round against its pull requests as they were just read.
        #
        # @!attribute [r] labels
        #   @return [Labels]
        # @!attribute [r] mail
        #   @return [#call] see {Conclusion#initialize}
        # @!attribute [r] subject
        #   @return [Plans::Subject]
        # @!attribute [r] decision
        #   @return [Decision] approved
        # @!attribute [r] standing
        #   @return [Array<Vcs::Review::Standing>]
        Pass = Data.define(:labels, :mail, :subject, :decision, :standing) do
          # @param ballots [Ballots]
          # @return [Decision]
          def call(ballots) = stopped || judged(moved(ballots), standing.find { it.ci == :pending })

          private

          # What the pull request itself says against the pass.
          #
          # @return [Decision, nil]
          def stopped
            gone = standing.find { !it.open? } and return decision.held(Labels::Gone.new(pr: gone.pr))
            person = standing.find(&:rejected?) and return overruled(person)
            red = standing.find { it.ci == :red } and return failed(red)

            nil
          end

          # @param moved [Vcs::Review::Standing, nil] a pull request not
          #   every verdict was given on as it stands
          # @param pending [Vcs::Review::Standing, nil] one CI still runs on
          # @return [Decision]
          def judged(moved, pending)
            return waiting(moved ? Labels::Moved.new(pr: moved.pr) : refusal(pending)) if pending
            return decision.reopened("##{moved.pr} has a new head since its review") if moved

            refused = put(decision.verdict.labels) or return opsec(decision)
            decision.held(refused)
          end

          # Every verdict of the round, not only the last. One whose head
          # nobody could read is first given the head there is now
          # ({Ballots#adopt!}), so an unknown head never starts a reviewer.
          #
          # @return [Vcs::Review::Standing, nil]
          def moved(ballots)
            now = standing.to_h { [it.pr.to_s, it.head] }
            adopted = ballots.adopt!(now)
            said("head not read as #{adopted.join(", ")} reviewed; taken as it is now") unless adopted.empty?
            standing.find { |pull| ballots.heads.any? { it[pull.pr.to_s] != pull.head } }
          end

          # A person's label stays as it is; only `review-in-progress` comes
          # off, since nobody is reading the pull request any more.
          #
          # @return [Decision]
          def overruled(pull)
            comments = labels.comments(subject, pull.pr)
            return decision.held(comments) if comments.is_a?(Labels::Unasked)

            labels.finish(subject, standing:)
            opsec(decision.rejected(["##{pull.pr} carries #{Plans::ReviewLabel::REJECTED}", *mailed(pull, comments)].join("; ")))
          end

          # @return [String, nil] who was sent what the person wrote
          def mailed(pull, comments)
            names = mail.call(subject, pull.pr, comments)
            "mailed #{names.join(", ")}" unless names.empty?
          end

          # Red: the reviewers judged code CI has failed.
          #
          # @return [Decision]
          def failed(pull)
            unput = put([Plans::ReviewLabel::REJECTED])
            unput&.unasked? ? decision.held(unput) : opsec(decision.rejected(refusal(pull)))
          end

          # Off, as between two groups of reviewers ({Reviews#paused}): nobody
          # is reading the pull request while it waits for CI.
          #
          # @return [Decision]
          def waiting(reason)
            labels.finish(subject, standing:)
            decision.held(reason)
          end

          # security-reviewer's own verdict, beside whatever the round came to.
          #
          # @return [Decision] the one given
          def opsec(decision)
            labels.put(subject, [decision.verdict.opsec].compact)
            decision
          end

          # @return [Labels::Refusal, Labels::Unasked, nil]
          def put(names) = labels.put(subject, names, standing:)

          # @return [Labels::Refusal] what CI says against +pull+
          def refusal(pull) = Labels::Refusal.new(pr: pull.pr, reason: pull.blocked, ci: pull.ci)

          def said(note)
            ordinal = subject.feature.ordinal.to_s
            UI.log(note, level: :warn, plan: ordinal)
          end
        end
      end
    end
  end
end
