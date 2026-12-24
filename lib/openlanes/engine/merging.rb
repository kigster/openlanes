# frozen_string_literal: true

module OpenLanes
  module Engine
    # What the engine does with a 🏁 Completed plan once deploy-assessor has ruled
    # (decisions P1 to P5).
    #
    # deploy-assessor only writes `plan.md` and signs a risk. Everything that
    # leaves the machine happens here: labelling each `ready-to-merge` pull
    # request with its risk, then `auto-merged` or `merge-manually`. Under
    # `merge.by: auto` the engine merges the ones that are green, whose
    # persisted risk is low, and that carry all of {Plans::ReviewLabel::MERGEABLE}
    # with no second label from the same family, one at a time, and rebases the
    # siblings left open onto `main` after each merge. Any other combination
    # of labels waits for a person. A rebase that raises leaves that sibling for a
    # person, and every other open sibling is still rebased or left in the
    # same pass, rather than retrying the merge on old green CI. A branch
    # GitHub still reports as `BEHIND` is never merged. Every step is asked of
    # GitHub as it stands, so {#advance} may be called on every poll and does
    # nothing twice. That is also how a sibling waits for CI on its rebased
    # head, and how a person's merge of a `merge-manually` pull request is
    # noticed in either mode.
    #
    # The plan reaches ✅ through {PrOutcomes}, once nothing is left open,
    # exactly as when a person merges the last pull request by hand.
    class Merging
      # The phase an agent definition declares to be the risk assessor. Its
      # Completed note carries the verdicts.
      PHASE = "completion"

      # The risks deploy-assessor may sign: how likely deploying the pull
      # request is to break production.
      RISKS = %w[low medium high].freeze

      # What a note that names no risk for a pull request comes to. No label
      # says it, so the pull request waits for a person.
      UNASSESSED = "unassessed"

      # The words deploy-assessor signed before it named a risk. Plans
      # assessed then still carry them in `state.json`.
      LEGACY = { "auto" => "low", "manual" => "medium" }.freeze

      # One risk, as the note may spell it: `low`, `risk-low`, `risk low`.
      WORD = /(?:risk[- ])?(?:#{(RISKS + LEGACY.keys).join("|")})/i

      # One risk, with or without the pull request it is for.
      VERDICT = /(?:risk[- ])?(#{(RISKS + LEGACY.keys).join("|")})(?:\s+#?(\d+))?/i

      # The only notes read at all: `low`, `high #13`, `low #12, medium #13`,
      # with at most one bare risk, first. Matched against the whole note,
      # because a scan found the `low` in "not low enough to merge" and would
      # have merged the plan.
      NOTE = /\A\s*#{VERDICT}(?:\s*,\s*#{WORD}\s+#?\d+)*\s*\z/i

      # How long a rebased sibling's zero checks still mean "CI has not
      # registered on the new head yet", as {Verification::Outcome::NO_CHECKS_GRACE}
      # does for the verification commit.
      NO_CHECKS_GRACE = Verification::Outcome::NO_CHECKS_GRACE

      # Who signs the comment carrying a rebase conflict.
      SENDER = "openlanes"

      # What one call did, for the log.
      #
      # @!attribute [r] note
      #   @return [String]
      # @!attribute [r] to
      #   @return [Symbol, nil] the state the folder moved to, nil when it stayed
      # @!attribute [r] merged
      #   @return [Boolean] whether the engine merged a pull request in this pass
      Result = Data.define(:note, :to, :merged) do
        def initialize(to: nil, merged: false, **rest) = super
      end

      class << self
        # The risk of each pull request, read off deploy-assessor's note. A
        # bare risk covers every pull request it does not name; a pull
        # request the note says nothing about, or a note that is missing or
        # not in the {NOTE} shape, is {UNASSESSED} (P4): a pull request left
        # for a person costs ten minutes, a wrong `low` can ship an outage.
        #
        # @param note [String, nil]
        # @param numbers [Array<Integer>] the `ready-to-merge` pull requests
        # @return [Hash{Integer => String}]
        def verdicts(note, numbers)
          return numbers.to_h { [it, UNASSESSED] } unless readable?(note)

          found = note.to_s.scan(VERDICT).map { |word, number| [risk(word), number&.to_i] }
          named = found.select(&:last).to_h { |word, number| [number, word] }
          bare = found.find { |_, number| number.nil? }&.first || UNASSESSED
          numbers.to_h { |n| [n, named.fetch(n, bare)] }
        end

        # @param word [String, nil] a risk as signed or as stored, {LEGACY} included
        # @return [String] one of {RISKS}, or {UNASSESSED}
        def risk(word)
          word = word.to_s.downcase
          word = LEGACY.fetch(word, word)
          RISKS.include?(word) ? word : UNASSESSED
        end

        # @param note [String, nil]
        # @return [Boolean] whether the note is in the {NOTE} shape
        def readable?(note) = note.to_s.match?(NOTE)
      end

      # @param github [Vcs::GitHub]
      # @param outcomes [PrOutcomes] records merges and rejections, and moves the folder
      # @param merge_by [#call, Symbol] {Config#merger}, read live
      # @param worktree [Vcs::Worktree, nil] where a plan's own branch is checked out
      # @param publisher [Vcs::Publisher, nil] pushes a rebased branch, with the lease
      # @param clock [#call]
      # @param held [#call, nil] path -> who holds an alock lock in it, or nil;
      #   a merged plan's checkout somebody holds is not retired
      # @param branch [String] the branch plans merge into, whose CI gates a merge
      def initialize(github:, outcomes:, merge_by:, worktree: nil, publisher: nil, clock: -> { Container["clock"].now }, held: nil,
        branch: Upkeep::DEFAULT_BRANCH)
        @branch = branch
        @github = github
        @outcomes = outcomes
        @merge_by = merge_by
        @worktree = worktree
        @publisher = publisher
        @clock = clock
        @held = held
      end

      # deploy-assessor signed, or its run ended without a signature: keep the
      # verdicts for this visit to 🏁, then act on them.
      #
      # @param subject [Plans::Subject] at 🏁
      # @param note [String, nil] deploy-assessor's Completed note; nil leaves every pull request unassessed
      # @return [Result]
      def assess(subject, note)
        numbers = subject.pull_requests.select(&:open?).map { number_of(it) }
        unless note.nil? || self.class.readable?(note)
          UI.log("#{Agents::Names::DEPLOY_ASSESSOR}'s note names no risk, so every pull request waits for a person: #{note.inspect}",
            level: :warn,
            plan:  subject.feature.ordinal.to_s)
        end
        Plans::PlanState.for(subject.feature.path).assess!(self.class.verdicts(note, numbers), at: @clock.call)
        advance(subject)
      end

      # @param subject [Plans::Subject]
      # @return [Boolean] whether deploy-assessor has ruled on this visit to 🏁, so
      #   nobody is to start it again
      def assessed?(subject) = subject.status.key == :completed && !record(subject).nil?

      # One pass over a 🏁 plan's pull requests. At most one merge per pass:
      # the siblings are rebased after it, and each must show green CI on
      # its new head before it merges in turn.
      #
      # @param subject [Plans::Subject] at 🏁, assessed
      # @return [Result]
      def advance(subject)
        record = record(subject) or return Result.new(note: "#{Agents::Names::DEPLOY_ASSESSOR} has not ruled yet")

        notes = []
        subject.pull_requests.select(&:open?).each do |pull|
          step = step(subject, pull, record)
          next unless step

          notes << step.note
          return Result.new(note: notes.join("; "), to: step.to, merged: step.merged) if step.to || step.merged
        end
        Result.new(note: notes.empty? ? "waiting on every pull request" : notes.join("; "))
      end

      # Retire the plan's worktree after a merge the watch noticed, the same
      # way {#advance} does when it sees the merge itself (#304).
      #
      # @param subject [Plans::Subject]
      # @param number [Integer]
      # @param live [Hash, String, nil] the pull request as read, or a ref
      # @return [void]
      def retire_merged(subject, number, live = nil) = retire(subject, number, live || number.to_s)

      # The plans whose checkouts wait on a rebase after a merge.
      #
      # @return [Array<String>] ordinals
      def pending_rebases = queued.keys

      # Rebase every queued checkout no agent is running in onto `main`, and
      # push the ones that moved. A busy checkout stays queued, so its
      # `HEAD` moves only between runs, before its next boundary snapshot.
      # A conflict is aborted and left for that plan's next round, whose own
      # pre-run rebase hands it to rebaser; uncommitted work is refused by
      # {Vcs::Refresh} and never touched.
      #
      # @param busy [Array<String>] ordinals with an agent running
      # @return [Array<String>] one line per checkout handled, for the log
      def rebase_queued(busy:)
        (queued.keys - busy).map do |ordinal|
          other = queued.delete(ordinal)
          rebase_checkout(other)
        rescue OpenLanes::Error => e
          "#{ordinal} not rebased onto main: #{e.message.lines.first.to_s.strip}"
        end
      end

      private

      # @param other [Plans::Subject]
      # @return [String]
      def rebase_checkout(other)
        feature = other.feature
        checkout = @worktree.checkout_for(feature)
        refresh = Vcs::Refresh.new(path: checkout.path)
        outcome = refresh.call
        ordinal = feature.ordinal.to_s
        if outcome.conflicted?
          refresh.abort!("conflicts after a merge to main")
          return "#{ordinal} conflicts with main in #{outcome.files.join(", ")}; its next round resolves it"
        end
        return "#{ordinal} not rebased: #{outcome.reason}" unless outcome.done?
        return "#{ordinal} already on main" if outcome.kind == :current
        # A branch with no pull request was never published, and a rebase
        # is no reason to publish it.
        return "#{ordinal} rebased onto main" unless other.pull_requests.any?(&:open?)

        @publisher.pushed!(checkout, "HEAD")
        "#{ordinal} rebased onto main"
      end

      # One pull request, one step along its machine.
      #
      # @return [Result, nil] nil when there is nothing to do for it now
      def step(subject, pull, record)
        number = number_of(pull)
        repo = Vcs::GitHub.repo_of(pull.url)
        live = @github.pull_request(pull.url || number.to_s)
        return settled_by_someone(subject, number, live[:state], live:) unless live[:open]

        machine = Plans::PullRequestMachine.new(pull, live[:labels])
        return nil unless machine.key == :ready_to_merge

        risk = self.class.risk(record.dig("verdicts", number.to_s))
        labels = assessed(number, repo, risk, live[:labels])
        why = blocked(risk, labels)
        return leave(machine, number, repo, why) if why
        return leave(machine, number, repo, "merge.by is #{merge_by}") unless merge_by == :auto

        merge(subject, machine, number, repo, record, live[:head], merge_state: live[:merge_state])
      end

      # Says deploy-assessor's risk on the pull request, beside its verdict.
      # {UNASSESSED} has no label: any leftover {Plans::ReviewLabel::RISK} is
      # from an earlier visit and must come off, or a stale `risk-low` would
      # still satisfy {Plans::ReviewLabel.unmergeable}.
      #
      # @param risk [String] one of {RISKS}, or {UNASSESSED}, which no label says
      # @param labels [Array<String>] what the pull request carries now
      # @return [Array<String>] what it carries afterwards
      def assessed(number, repo, risk, labels)
        label = Plans::ReviewLabel.beside("risk-#{risk}")
        return cleared_risk(number, repo, labels) if label.nil?
        return labels if labels.include?(label.name)

        @github.swap_label(number:, repo:, add: label, remove: Plans::ReviewLabel.displaced_by(label))
      end

      # @return [Array<String>] +labels+ without {Plans::ReviewLabel::RISK}
      def cleared_risk(number, repo, labels)
        stale = Plans::ReviewLabel::RISK.map(&:name) & labels.map(&:to_s)
        stale.each { @github.remove_label(number:, name: it, repo:) }
        labels - stale
      end

      # Why this pull request waits for a person. Labels after {#assessed}: a
      # pair of risks or of security verdicts is not a verdict, a missing
      # {Plans::ReviewLabel::MERGEABLE} name is not green to merge, and a
      # current stored risk that is not `low` is not either, even when a
      # leftover `risk-low` is still on the pull request.
      #
      # @param risk [String] one of {RISKS}, or {UNASSESSED}
      # @param labels [Array<String>] what the pull request carries after {#assessed}
      # @return [String, nil]
      def blocked(risk, labels)
        conflict = Plans::ReviewLabel.contradictory(labels)
        return "it carries #{conflict.join(" and ")}" unless conflict.empty?

        missing = Plans::ReviewLabel.unmergeable(labels)
        return "it lacks #{missing.join(", ")}" unless missing.empty?
        return "its current assessment is #{risk}" unless risk == "low"

        nil
      end

      # Merged or closed on GitHub, by the engine a moment ago or by a person
      # at any time, in either mode.
      #
      # @param state [String] as {Vcs::GitHub.state_label} words it
      # @param live [Hash, nil] the pull request as {Vcs::GitHub#pull_request} read it
      # @param ref [String, nil] how to read it when +live+ is nil
      # @return [Result]
      def settled_by_someone(subject, number, state, live: nil, ref: nil)
        kind = state.to_s.match?(/merged/i) ? :merged : :closed
        applied = @outcomes.apply(PrWatch::Outcome.new(plan: subject.feature.ordinal.to_s, pr: number, kind:))
        retire(subject, number, live || ref) if kind == :merged
        Result.new(note: "PR ##{number} #{kind}", to: applied&.to)
      end

      # A merged pull request ends its plan's worktree, once it is the
      # plan's last open one: a sibling still open is rebased in that
      # checkout after this merge. {Vcs::Worktree#retire} decides whether
      # each checkout's work really landed; this only says when to ask.
      # Never fatal: a checkout left behind costs disk, and a merge that
      # failed over one would cost the plan.
      #
      # @param pull [Hash, String, nil] the merged pull request as read, or a ref to read it by
      # @return [void]
      def retire(subject, number, pull)
        return if @worktree.nil? || pull.nil?
        return if fresh(subject).pull_requests.any? { it.open? && number_of(it) != number }

        ordinal = subject.feature.ordinal.to_s
        live = pull.is_a?(Hash) ? pull : @github.pull_request(pull)
        return if live[:merge_commit].to_s.empty?

        @worktree.checkouts_of(subject.feature).each do |path|
          UI.log(@worktree.retire(path, merge_commit: live[:merge_commit], base: live[:base], held: @held).to_s, plan: ordinal)
        end
      rescue OpenLanes::Error => e
        UI.log("worktree not retired: #{e.message.lines.first.to_s.strip}", level: :warn, plan: ordinal)
      end

      # @param comment [Boolean] post +why+ on the pull request, so a person
      #   looking at it sees why the engine stepped away
      # @return [Result]
      def leave(machine, number, repo, why, comment: false)
        machine.fire!(:leave_for_a_person)
        @github.swap_label(number:,
          repo:,
          add: Plans::ReviewLabel::MERGE_MANUALLY,
          remove: Plans::ReviewLabel.displaced_by(Plans::ReviewLabel::MERGE_MANUALLY))
        @github.comment(number:, repo:, body: why) if comment
        Result.new(note: "PR ##{number} #{Plans::ReviewLabel::MERGE_MANUALLY}: #{why}")
      end

      # Merge once CI is green on the head as it stands, then rebase the
      # siblings. A merge GitHub refuses is left for a person rather than
      # retried every poll. So is one with no CI at all: nobody watches this
      # merge, and no checks is no evidence. The merge names the head read
      # before the checks, so a push in between makes GitHub refuse it rather
      # than merge a head CI never saw. A branch behind `main`, or one that
      # conflicts with it, waits for {Upkeep} to bring it up to
      # date: CI on that head never saw the commit just merged.
      #
      # @param head [String, nil] the head commit, as read before the checks
      # @param merge_state [String, nil] GitHub's `mergeStateStatus`
      # @return [Result, nil]
      def merge(subject, machine, number, repo, record, head, merge_state: nil)
        ci = Vcs::CiGate.verdict(@github.checks(number:, repo:))
        ci = :registering if ci == :none && registering?(record, number)
        return Result.new(note: "PR ##{number} waits on CI before it merges") if %i[pending registering].include?(ci)
        return reject(subject, number, repo, "CI is red on PR ##{number} after its rebase onto main.") if ci == :red
        return leave(machine, number, repo, "no CI checks ran") if ci == :none
        return leave(machine, number, repo, "its head commit could not be read") if head.to_s.empty?
        # The conflict sweep owns a stale branch (U3, U4): it rebases a
        # `BEHIND` one on GitHub and hands a `DIRTY` one to rebaser.
        # Leaving either for a person, as this once did, stopped an `auto`
        # merge for good over a conflict an agent could resolve.
        return Result.new(note: "PR ##{number} waits on its branch being rebased onto main") if behind?(merge_state)
        return Result.new(note: "PR ##{number} waits on its conflicts with main being resolved") if dirty?(merge_state)
        return Result.new(note: "PR ##{number} waits on GitHub to work out whether it merges clean") if unknown?(merge_state)

        main = main_ci(repo)
        return Result.new(note: "PR ##{number} waits on CI on main, which is #{main}") unless main == :green

        begin
          @github.merge(number:, repo:, head:)
        rescue OpenLanes::Error => e
          return leave(machine, number, repo, e.message)
        end
        queue_other_plans(subject)
        machine.fire!(:merge_automatically)
        @github.swap_label(number:,
          repo:,
          add: Plans::ReviewLabel::AUTO_MERGED,
          remove: Plans::ReviewLabel.displaced_by(Plans::ReviewLabel::AUTO_MERGED))
        merged = settled_by_someone(subject, number, "Merged", ref: repo ? "https://github.com/#{repo}/pull/#{number}" : number.to_s)
        done = Result.new(note: "PR ##{number} #{Plans::ReviewLabel::AUTO_MERGED}", to: merged.to, merged: true)
        return done if merged.to

        rebased = rebase_siblings(fresh(subject), number)
        rebased ? rebased.with(note: "#{done.note}; #{rebased.note}", merged: true) : done
      end

      # Every pull request of the plan still open, onto `main` (P5). The
      # plan's own branch is rebased in its worktree and pushed with the
      # lease; a sibling from any other branch is rebased on GitHub's side.
      # A conflict still sends the plan to 🔴. Anything else that raises
      # (a refused push, a GitHub update that did not finish) leaves that
      # sibling for a person, and the walk continues: returning from the
      # first raise used to skip later siblings, which kept `ready-to-merge`
      # and the old green CI. GitHub's `BEHIND` is silent unless the base
      # requires branches to be up to date, so each sibling must be rebased
      # or left in this pass.
      #
      # @return [Result, nil] the rejection a conflict caused, or the leaves a
      #   rebase that raised caused; nil when every sibling rebased
      def rebase_siblings(subject, merged)
        notes = []
        subject.pull_requests.select(&:open?).each do |pull|
          number = number_of(pull)
          repo = Vcs::GitHub.repo_of(pull.url)
          why = rebase(subject, pull, number, repo)
          return reject(subject, number, repo, why) if why

          Plans::PlanState.for(subject.feature.path).rebased!(number, at: @clock.call)
        rescue OpenLanes::Error => e
          UI.log("rebase after merging ##{merged} not finished: #{e.message}",
            level: :warn,
            plan:  subject.feature.ordinal.to_s)
          notes << leave_unrebased(pull, number, repo, e.message).note
        end
        notes.empty? ? nil : Result.new(note: notes.join("; "))
      end

      # @return [Result]
      def leave_unrebased(pull, number, repo, error)
        live = @github.pull_request(pull.url || number.to_s)
        machine = Plans::PullRequestMachine.new(pull, live[:labels])
        leave(machine, number, repo, "rebase onto main failed: #{error}", comment: true)
      end

      # @param status [String, nil] GitHub's `mergeStateStatus`
      # @return [Boolean]
      def behind?(status) = status.to_s.upcase == "BEHIND"

      # @param status [String, nil] GitHub's `mergeStateStatus`
      # @return [Boolean] whether the merge would conflict
      def dirty?(status) = status.to_s.upcase == "DIRTY"

      # @param status [String, nil] GitHub's `mergeStateStatus`
      # @return [Boolean] whether GitHub is still computing it
      def unknown?(status) = status.to_s.upcase == "UNKNOWN"

      # CI on the base branch (R5). No checks at all reads as `:none`, which holds
      # the merge like red does: nobody watches it, and no checks is no
      # evidence `main` builds.
      #
      # @return [Symbol] as {Vcs::CiGate.verdict}
      def main_ci(repo) = Vcs::CiGate.verdict(@github.branch_checks(branch: @branch, repo:))

      # Every other plan whose checkout exists, to be rebased onto `main`
      # once no agent is running in it (R5). Never done here: a rebase moves
      # `HEAD`, and an agent's after-check would blame the agent for it.
      #
      # @return [void]
      def queue_other_plans(subject)
        return if @worktree.nil? || @publisher.nil?

        Plans::Tree.new(dir: File.dirname(subject.feature.path)).subjects.each do |other|
          next if other.feature.ordinal == subject.feature.ordinal || other.status.terminal?
          next unless File.directory?(@worktree.path_for(other.feature))

          queued[other.feature.ordinal.to_s] = other
        end
      end

      # @return [Hash{String => Plans::Subject}] checkouts waiting on a rebase, by plan
      def queued = @queued ||= {}

      # @return [String, nil] why the rebase failed, nil when it went through
      def rebase(subject, pull, number, repo)
        checkout = own_checkout(subject, pull) or return github_rebase(number, repo)

        refresh = Vcs::Refresh.new(path: checkout.path)
        outcome = refresh.call
        if outcome.conflicted?
          refresh.abort!("conflicts after a sibling merged")
          return "PR ##{number} no longer rebases onto #{outcome.base}: conflicts in #{outcome.files.join(", ")}."
        end
        # Skipped or refused locally (a dirty tree, no remote): GitHub can
        # still rebase the branch it holds, and says so if it conflicts.
        return github_rebase(number, repo) unless outcome.done?

        @publisher.pushed!(checkout, "HEAD") unless outcome.kind == :current
        nil
      end

      # The plan's own checkout, when it already exists and builds this
      # pull request. Never made here: a poll that minted a worktree per
      # 🏁 plan would leave one behind for every plan a person merges.
      #
      # @return [Vcs::Worktree::Checkout, nil]
      def own_checkout(subject, pull)
        return nil if @worktree.nil? || @publisher.nil? || !File.directory?(@worktree.path_for(subject.feature))

        checkout = @worktree.checkout_for(subject.feature)
        @publisher.branch_mismatch(pull, checkout) ? nil : checkout
      end

      # @return [String, nil]
      def github_rebase(number, repo)
        @github.update_branch(number:, repo:)
        nil
      rescue OpenLanes::Error => e
        "PR ##{number} no longer rebases onto main: #{e.message}"
      end

      # A conflict or red CI after a rebase: `review-rejected` on the pull
      # request, and the plan to 🔴 with the reason mailed to backend-coder and frontend-coder,
      # through {PrOutcomes} exactly as a person's rejection is. Unlike a
      # person's it is signed, so it counts toward `merge.max_rejections`: a
      # branch that came back red after every rebuild went to the builders
      # again each time, with nothing to stop it. Signed last, and only
      # when the plan moved: a label edit GitHub refuses raises, and the
      # poll that tries again must not count the same red CI twice.
      #
      # @return [Result]
      def reject(subject, number, repo, why)
        @github.swap_label(number:,
          repo:,
          add: Plans::ReviewLabel::REJECTED,
          remove: Plans::ReviewLabel.displaced_by(Plans::ReviewLabel::REJECTED))
        @github.comment(number:, repo:, body: why)
        comments = [{ author: SENDER, url: "", body: why }]
        applied = @outcomes.apply(PrWatch::Outcome.new(plan: subject.feature.ordinal.to_s, pr: number, kind: :rejected, comments:))
        OpenLanes::Arbitration.send_back!(subject, why:) if applied
        Result.new(note: "PR ##{number} back to the builders: #{why}", to: applied&.to)
      end

      # Whether a rebased sibling's push is recent enough that CI may not
      # have registered on its new head yet.
      #
      # @return [Boolean]
      def registering?(record, number)
        at = record.dig("rebased", number.to_s) or return false

        @clock.call - Time.iso8601(at) < NO_CHECKS_GRACE
      end

      # @return [Hash, nil]
      def record(subject) = Plans::PlanState.for(subject.feature.path).merge_risk

      # @return [Symbol]
      def merge_by = @merge_by.respond_to?(:call) ? @merge_by.call : @merge_by

      # @return [Integer]
      def number_of(pull) = Vcs::GitHub.number_of(pull.url || pull.number.to_s)

      # @return [Plans::Subject]
      def fresh(subject) = Plans::Tree.new(dir: File.dirname(subject.feature.path)).find(subject.feature.ordinal.to_s) || subject
    end
  end
end
