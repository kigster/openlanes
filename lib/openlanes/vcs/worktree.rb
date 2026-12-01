# frozen_string_literal: true

require "fileutils"
require "shellwords"

module OpenLanes
  module Vcs
    # A git worktree per plan, so agents working on different plans cannot
    # collide at all.
    #
    # A lock coordinates a shared tree; a worktree removes the sharing. That
    # matters more than it sounds for an agent loop: two agents editing one
    # checkout produce no git conflict — same branch, same files — so the last
    # writer simply wins and the loser's work vanishes with nothing anywhere to
    # say it happened.
    #
    # The branch carries the plan number (`<user>/NNN.MM-slug`), which is not
    # decoration: it is the first thing `resync prs` reads when deciding which
    # plan a pull request implements. Naming branches this way means the number
    # carries itself from worktree creation through to a merged pull request with
    # nobody having to remember it.
    class Worktree
      # `setup-worktree`, which copies in the ignored-but-required files a new
      # checkout does not get. It is the user's own script, not this gem's:
      # shelling out rather than reimplementing the rules here keeps one answer
      # to "what does a worktree need", usable from a shell on a machine that
      # has never run `bundle install`.
      SEEDER_NAME = "setup-worktree"

      # Names the seeder outright, ahead of every place {.seeder} searches.
      SEEDER_ENV = "OPENLANES_SETUP_WORKTREE"

      # Searched after `PATH`, where the user's own tooling keeps it.
      SEEDER_HOMES = %w[~/.claude/bin ~/.agents/bin].freeze

      class << self
        # The seeder to run, or nil when none is installed.
        #
        # It used to be `bin/setup-worktree` beside this file, which the gem
        # never shipped, so every installed run seeded nothing and said so
        # once per agent.
        #
        # @param env [Hash] the environment, for `PATH` and {SEEDER_ENV}
        # @return [String, nil] an executable path
        def seeder(env = ENV) = seeder_candidates(env).find { File.file?(it) && File.executable?(it) }

        # Every place {.seeder} looks, in order.
        #
        # @param env [Hash]
        # @return [Array<String>]
        def seeder_candidates(env = ENV)
          on_path = env.fetch("PATH", "").split(File::PATH_SEPARATOR).reject(&:empty?).map { File.join(it, SEEDER_NAME) }
          homes = SEEDER_HOMES.map { File.join(File.expand_path(it), SEEDER_NAME) }
          [env[SEEDER_ENV].to_s, *on_path, *homes].reject(&:empty?).uniq
        end

        # @return [String] where {.seeder} looks, for a person
        def seeder_search = "$#{SEEDER_ENV}, #{SEEDER_NAME} on PATH, #{SEEDER_HOMES.join(", ")}"

        # The main checkout of the repository +path+ is in, even when +path+
        # is itself a worktree. Worktrees live beside the main checkout, so a
        # command run from inside one and rooted there looks for
        # `<worktree>.worktrees` and finds nothing.
        #
        # @param path [String] any checkout of the repository
        # @return [String] the main checkout; +path+ when git cannot say
        def main_root(path)
          common = `git -C #{path.shellescape} rev-parse --path-format=absolute --git-common-dir 2>/dev/null`.strip
          common.empty? ? path : File.dirname(common)
        end
      end

      # One plan's isolated checkout.
      #
      # @!attribute [r] ordinal
      #   @return [OpenLanes::Plans::Ordinal]
      # @!attribute [r] branch
      #   @return [String]
      # @!attribute [r] path
      #   @return [String] absolute
      # @!attribute [r] created
      #   @return [Boolean] false when an existing worktree was reused
      Checkout = Data.define(:ordinal, :branch, :path, :created) do
        # @return [Boolean] whether the agent left anything behind
        def dirty? = !`git -C #{path.shellescape} status --porcelain 2>/dev/null`.strip.empty?

        # Whether the branch holds commits `origin` has not been sent: its tip
        # is not the tip of its tracking ref. A branch never pushed has no
        # tracking ref and is not unpushed, since publishing it is a pull
        # request's first push and belongs to {Publisher#publish}.
        #
        # @return [Boolean]
        def unpushed?
          seen = `git -C #{path.shellescape} rev-parse --verify --quiet #{"refs/remotes/origin/#{branch}".shellescape} 2>/dev/null`.strip
          !seen.empty? && seen != `git -C #{path.shellescape} rev-parse HEAD 2>/dev/null`.strip
        end

        # @return [String] the plans directory inside this checkout
        def plans_dir = File.join(path, OpenLanes::PLANS_DIR)

        # @return [Boolean] whether this round made it, rather than reusing one
        def created? = created
      end

      # @param root [String] the main repository
      # @param dir [String, nil] where worktrees go; defaults to a sibling
      # @param user [String] branch namespace
      # @param seeder [String, nil] the seeder to run; nil runs none
      # @param prewarm [#call, nil] given a checkout's path, installs what a
      #   worktree would otherwise install for itself; nil installs nothing
      # @param warmup [#call, nil] gives a checkout its dependencies; nil, the
      #   default, warms none, so only the {Vcs.worktree} facade installs for real
      def initialize(root:, dir: nil, user: ENV["USER"] || "agent", seeder: self.class.seeder, prewarm: Prewarm.new(root:),
        warmup: nil)
        @root = File.expand_path(root)
        @user = user
        @seeder = seeder
        @prewarm = prewarm
        @warmup = warmup
        @dir = File.expand_path(dir || default_dir)
      end

      # @return [String] the main repository
      attr_reader :root

      # @return [String] where worktrees are kept
      attr_reader :dir

      # @return [Boolean] whether root is a git repository at all
      def repository? = system("git", "-C", root, "rev-parse", "--git-dir", out: File::NULL, err: File::NULL)

      # Get, or create, the isolated checkout for one plan.
      #
      # The checkout is seeded before it is handed back, on both paths. `git
      # worktree add` brings every TRACKED file and nothing else, so an agent
      # given a bare one cannot run the suite it was told to keep green: a Rails
      # project dies on `MissingKeyError` because `config/credentials/*.key` is
      # gitignored. The agent then reports a broken checkout as a broken plan,
      # which is the worst failure this loop has, because the diagnosis points
      # at the code rather than at the tree.
      #
      # A reused worktree is seeded too. {#seed} only ever adds a missing file,
      # so running it again costs one fast subprocess and repairs the worktrees
      # that were created before any of this existed.
      #
      # Then it is pre-warmed ({Prewarm}): the main checkout's `node_modules`
      # are cloned in, so the agent does not open with a full install. That
      # too only adds what is missing, and is run on both paths for the same
      # reason.
      #
      # @param feature [OpenLanes::Plans::Feature]
      # @return [OpenLanes::Vcs::Worktree::Checkout]
      # @raise [OpenLanes::Error] when git refuses
      def checkout_for(feature)
        branch = branch_for(feature)
        path = path_for(feature)

        if File.directory?(path)
          furnish(path)
          return Checkout.new(ordinal: feature.ordinal, branch:, path:, created: false)
        end

        # git keeps a registration for a worktree whose directory was deleted by
        # hand, marks it `prunable`, and then refuses to create a new one at that
        # path. Anybody who has ever `rm -rf`d a worktree meets this, and the
        # error says only "already exists" about a directory that does not.
        forget_stale

        FileUtils.mkdir_p(dir)
        add(branch, path)
        furnish(path)
        Checkout.new(ordinal: feature.ordinal, branch:, path:, created: true)
      end

      # Bring a plan's checkout up to date with the default branch before an
      # agent runs in it, and say what happened in the progress log.
      #
      # @param checkout [OpenLanes::Vcs::Worktree::Checkout]
      # @param hold [String, nil] see {Refresh#call}
      # @return [OpenLanes::Vcs::Refresh::Outcome]
      def refresh(checkout, hold: nil)
        outcome = Refresh.new(path: checkout.path).call(hold:)
        UI.log(outcome.summary, plan: checkout.ordinal.to_s) unless outcome.kind == :current
        outcome
      end

      # Bring a plan's checkout to its branch as the remote has it, for a
      # reviewer about to read a pull request somebody pushed to: a fetch
      # and a fast-forward, and nothing pushed. Where {#refresh} rebases
      # onto the default branch, and its caller pushes the result, this only
      # ever receives. A checkout that cannot fast-forward (local commits,
      # or changes in the way) is left as it is and said: the reviewer's
      # packet still carries the pull request's diff.
      #
      # @param checkout [OpenLanes::Vcs::Worktree::Checkout]
      # @return [Symbol] `:current`, `:followed`, or `:behind` when it could
      #   not be brought up
      def follow(checkout)
        outcome = Refresh.follow(checkout.path, checkout.branch)
        ordinal = checkout.ordinal.to_s
        remote = "#{Refresh::REMOTE}/#{checkout.branch}"
        UI.log("worktree: fast-forwarded to #{remote}", plan: ordinal) if outcome == :followed
        UI.log("worktree: could not fast-forward to #{remote}; the review reads the checkout as it is", level: :warn, plan: ordinal) if outcome == :behind
        outcome
      end

      # Copy in the files git ignores and a new checkout therefore lacks: `.env`
      # and friends, and credential keys.
      #
      # Never fatal. A repository with no ignored files is perfectly normal, and
      # a plan is not worth abandoning over a seeding step, so this notes it and
      # carries on.
      #
      # The note goes to the progress log, never the terminal: this runs while
      # agents' spinner lines are live on STDERR, and a stray line lands in the
      # middle of them. The seeder's own output is silenced for the same reason. A suite that later dies on a missing key is explained
      # by the log line.
      #
      # @param path [String] the worktree to seed
      # @return [Boolean] whether the seeder ran and succeeded
      def seed(path)
        unless @seeder && File.executable?(@seeder)
          UI.log("worktree: no #{SEEDER_NAME} found (searched #{self.class.seeder_search}), " \
                 "so #{path} has no .env or credential keys",
            level: :warn)
          return false
        end

        return true if system(@seeder, "--quiet", path, out: File::NULL, err: File::NULL)

        UI.log("worktree: could not seed #{path}; its suite may fail on a missing key", level: :warn)
        false
      end

      # Give the checkout its dependencies from the shared cache ({Warmup}).
      # Never fatal, and logged rather than printed, for the reasons {#seed}
      # gives.
      #
      # @param path [String] the worktree to warm
      # @return [Warmup::Result, nil] nil when no warm-up is configured
      def warm(path)
        return nil unless @warmup

        @warmup.call(path, base: "#{Refresh::REMOTE}/#{DefaultBranch.resolve(root)}").tap do |result|
          result.failures.each do |kind, why|
            UI.log("worktree: could not warm #{kind} dependencies: #{why}; its agent installs them itself", level: :warn)
          end
        end
      end

      # @param feature [OpenLanes::Plans::Feature]
      # @return [String] e.g. "kig/002.00-tenancy-households"
      def branch_for(feature) = "#{@user}/#{feature.ordinal}-#{feature.slug}"

      # Every worktree this class manages, as git sees them.
      #
      # @return [Array<String>] absolute paths
      def list
        # Compare canonical paths. git reports resolved ones, and on macOS the
        # temp and home trees run through symlinks (/var -> /private/var), so a
        # raw string compare matches nothing and prune silently does nothing.
        mine = canonical(dir)

        `git -C #{root.shellescape} worktree list --porcelain 2>/dev/null`
          .lines(chomp: true)
          .filter_map { |l| l.delete_prefix("worktree ") if l.start_with?("worktree ") }
          .select { |p| canonical(p).start_with?(mine) }
      end

      # @param path [String]
      # @return [String] the symlink-resolved path, or the input when it is gone
      def canonical(path)
        File.realpath(path)
      rescue Errno::ENOENT
        path
      end

      # Remove worktrees the agents left untouched.
      #
      # An agent that ran and changed nothing has produced a checkout that is
      # pure cost: it looks like work in progress and is not. Dirty ones are
      # always kept — that is the output.
      #
      # @return [Array<String>] paths removed
      def prune
        list.select { |path| clean?(path) }.select { |path| remove(path) }
      end

      # @param path [String] a checkout
      # @return [String] the branch it has checked out; empty when detached
      def branch_of(path) = `git -C #{path.shellescape} branch --show-current 2>/dev/null`.strip

      # Every checkout of one plan: the one at {#path_for}, and any other
      # whose folder starts with the same ordinal. A folder-name parse that
      # once leaked the status into the slug (`018.00-018.00━━🟡━━❯x`) gave a
      # plan three checkouts, and only the ordinal finds all of them.
      #
      # @param feature [OpenLanes::Plans::Feature]
      # @return [Array<String>] absolute paths, as git lists them
      def checkouts_of(feature)
        prefix = "#{feature.ordinal}-"
        list.select { File.basename(it).start_with?(prefix) }
      end

      # Remove a checkout whose work is on the default branch, and its local
      # branch with it.
      #
      # A merged pull request ends a plan's worktree; left behind, they piled
      # up to forty-eight in one repository, each looking like work in
      # progress. Removal cannot be undone for anything that never left the
      # machine, so every condition below has to hold first, and a refusal
      # says which one failed and leaves the checkout exactly as it was.
      #
      # "On the default branch" is a tree comparison, never `git log
      # main..branch`: a squash merge rewrites every hash, so that log lists
      # every commit of a branch that landed whole. A stacked pull request
      # merged into its parent's branch reports MERGED too, which is why the
      # base is checked.
      #
      # @param path [String] a checkout from {#list}
      # @param merge_commit [String] the commit the pull request merged as
      # @param base [String] the branch the pull request merged into
      # @param default_branch [String]
      # @param held [#call, nil] path -> who holds a lock in it, or nil
      # @param dry_run [Boolean] check everything, remove nothing
      # @return [Retirement]
      def retire(path, merge_commit:, base:, default_branch: DefaultBranch.resolve(root), held: nil, dry_run: false)
        branch = branch_of(path)
        sha = `git -C #{path.shellescape} rev-parse HEAD 2>/dev/null`.strip
        refusal = retire_refusal(path, sha, merge_commit, base, default_branch, held)
        return Retirement.new(path:, branch:, sha:, removed: false, reason: refusal) if refusal
        return Retirement.new(path:, branch:, sha:, removed: false, reason: "would be removed: landed in #{merge_commit[0, 8]}") if dry_run
        return Retirement.new(path:, branch:, sha:, removed: false, reason: "git refused to remove it") unless remove(path)

        # -D, not -d: a squash-merged branch looks unmerged to -d. The tree
        # comparison above is the check that makes this safe.
        system("git", "-C", root, "branch", "-D", branch, out: File::NULL, err: File::NULL) unless branch.empty?
        Retirement.new(path:, branch:, sha:, removed: true, reason: "landed in #{merge_commit[0, 8]}")
      end

      # What {#retire} did with one checkout.
      #
      # @!attribute [r] path
      #   @return [String]
      # @!attribute [r] branch
      #   @return [String] empty for a detached checkout
      # @!attribute [r] sha
      #   @return [String] the branch's last commit, so it can be restored
      # @!attribute [r] removed
      #   @return [Boolean]
      # @!attribute [r] reason
      #   @return [String] why it was removed, or why not
      Retirement = Data.define(:path, :branch, :sha, :removed, :reason) do
        # @return [Boolean]
        def removed? = removed

        # @return [String] one line for the progress log
        def to_s
          name = File.basename(path)
          removed? ? "worktree #{name} removed (#{branch} was #{sha[0, 8]}): #{reason}" : "worktree #{name} kept: #{reason}"
        end
      end

      # Where one plan's checkout lives, whether or not it has been made.
      #
      # @param feature [OpenLanes::Plans::Feature]
      # @return [String]
      def path_for(feature) = File.join(dir, "#{feature.ordinal}-#{feature.slug}")

      # Throw away what has not been committed in one plan's checkout: every
      # change to a tracked file, and every untracked file that is not
      # ignored, so the seeded `.env` and keys stay. This is the reset behind
      # a person's discard (W9). Agents never commit, so everything a round
      # did is uncommitted, and the branch's own last commit is the base it
      # started from; going further back would drop work already published
      # behind an open pull request.
      #
      # It only ever runs inside a worktree this class manages. The main
      # checkout, or a directory git does not list as one of these
      # worktrees, is refused, because `reset --hard` there would take a
      # person's own work with it.
      #
      # @param feature [OpenLanes::Plans::Feature]
      # @return [Boolean] false when the plan has no checkout, so nothing to reset
      # @raise [OpenLanes::Error] when the path is not one of these worktrees,
      #   or git refuses
      def reset(feature)
        path = path_for(feature)
        return false unless File.directory?(path)

        mine = list.map { canonical(it) }
        unless mine.include?(canonical(path)) && canonical(path) != canonical(root)
          raise Error, "#{path} is not a worktree openlanes made, so it is not reset"
        end

        [%w[reset --hard --quiet], %w[clean -fd --quiet]].each do |args|
          next if system("git", "-C", path, *args, out: File::NULL, err: File::NULL)

          raise Error, "git #{args.first} failed in #{path}"
        end
        true
      end

      # Never `--force`: git refuses a checkout with uncommitted or untracked
      # work, and that refusal is the last guard against deleting it.
      # Ignored files, the seeded `.env` among them, do not count.
      #
      # @param path [String]
      # @return [Boolean] whether git removed it
      def remove(path)
        system("git", "-C", root, "worktree", "remove", path, out: File::NULL, err: File::NULL)
      end

      private

      # Everything a checkout needs that git did not bring: the ignored files
      # first, since an install script may read `.env`.
      #
      # @param path [String]
      # @return [void]
      def furnish(path)
        seed(path)
        @prewarm&.call(path)
        warm(path)
      end

      # Sibling of the repository, not inside it: a worktree under the repo shows
      # up in its own `git status` and in every glob anybody writes.
      #
      # @return [String]
      def default_dir = "#{@root}.worktrees"

      # Drop registrations whose directory is gone.
      #
      # @return [void]
      def forget_stale
        system("git", "-C", root, "worktree", "prune", out: File::NULL, err: File::NULL)
      end

      # @param path [String]
      # @return [Boolean]
      def clean?(path) = `git -C #{path.shellescape} status --porcelain 2>/dev/null`.strip.empty?

      # The first reason {#retire} must not remove a checkout, or nil.
      #
      # @return [String, nil]
      def retire_refusal(path, sha, merge_commit, base, default_branch, held)
        return "not a worktree openlanes manages" unless managed?(path)
        return "its pull request merged into #{base}, not #{default_branch}" unless base == default_branch
        return "it has uncommitted changes" unless clean?(path)

        holder = held&.call(path)
        return "#{holder} holds a lock in it" if holder
        return "merge commit #{merge_commit[0, 8]} is not in this repository, even after a fetch" unless commit?(merge_commit)

        "its branch has work that is not in #{merge_commit[0, 8]}" unless landed?(sha, merge_commit)
      end

      # @param path [String]
      # @return [Boolean] one of {#list}, and not the main checkout
      def managed?(path)
        here = canonical(path)
        here != canonical(root) && list.any? { canonical(it) == here }
      end

      # Present locally, fetching once if not: the engine merged it a moment
      # ago on GitHub, and nothing has fetched since.
      #
      # @param sha [String]
      # @return [Boolean]
      def commit?(sha)
        known = -> { system("git", "-C", root, "cat-file", "-e", "#{sha}^{commit}", out: File::NULL, err: File::NULL) }
        known.call || (system("git", "-C", root, "fetch", "--quiet", "origin", out: File::NULL, err: File::NULL) && known.call)
      end

      # The branch tip's tree is the merge commit's, or every file the branch
      # changed reads the same in the merge commit. The second covers a
      # default branch that moved on before the merge.
      #
      # @param sha [String] the branch tip
      # @param merge_commit [String]
      # @return [Boolean]
      def landed?(sha, merge_commit)
        tree = ->(ref) { `git -C #{root.shellescape} rev-parse #{"#{ref}^{tree}".shellescape} 2>/dev/null`.strip }
        return true if tree.call(sha) == tree.call(merge_commit)

        fork = `git -C #{root.shellescape} merge-base #{sha.shellescape} #{merge_commit.shellescape} 2>/dev/null`.strip
        return false if fork.empty?

        files = `git -C #{root.shellescape} diff --name-only #{fork.shellescape} #{sha.shellescape} 2>/dev/null`.lines(chomp: true)
        files.empty? || system("git", "-C", root, "diff", "--quiet", sha, merge_commit, "--", *files, out: File::NULL, err: File::NULL)
      end

      # A new branch starts from the freshly fetched default branch on
      # `origin`, not from whatever the main checkout has checked out: that
      # is often a branch of its own, or a `main` nobody has pulled in weeks,
      # and the plan's agent then builds against code that is not there.
      # Without such a remote branch it falls back to the main checkout's
      # HEAD, as it always did.
      #
      # @param branch [String]
      # @param path [String]
      # @return [void]
      def add(branch, path)
        exists = system("git", "-C", root, "show-ref", "--verify", "--quiet", "refs/heads/#{branch}")
        args = exists ? ["worktree", "add", path, branch] : ["worktree", "add", "-b", branch, path, *Refresh.fetch(root)]

        return if system("git", "-C", root, *args, out: File::NULL, err: File::NULL)

        raise Error, "could not create a worktree for #{branch} at #{path}"
      end
    end
  end
end
