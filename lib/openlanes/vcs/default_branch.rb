# frozen_string_literal: true

require "open3"

module OpenLanes
  module Vcs
    # The repository's default branch: the one plans are created on, plan
    # branches start from and rebase onto, and pull requests target.
    #
    # Three classes each used to read `origin/HEAD` and fall back to the
    # constant `main` ({Lifecycle::Allocator}, {Refresh}, {Mainline}). A
    # repository with no origin, one made with `git init` and `remote add`,
    # or one git itself started on `master` has no `origin/HEAD`, so all
    # three answered `main` there: `create` refused every plan (issue 307),
    # and a run fetched and rebased onto a branch that did not exist. The
    # question is answered here and nowhere else, in this order:
    #
    # 1. `default_branch:` in `.openlanes/config.yml`, taken as written;
    # 2. `refs/remotes/origin/HEAD`, what a clone recorded;
    # 3. `git config init.defaultBranch`, when a local branch has that name;
    # 4. the only local branch, when there is exactly one;
    # 5. the first of {CONVENTIONAL} that exists locally;
    # 6. {FALLBACK}.
    #
    # Everything is read from local state: no fetch, and no question asked
    # of a person when git already knows.
    class DefaultBranch
      # The remote whose HEAD names the default branch.
      REMOTE = "origin"

      # What git has called a first branch, newest name first. Tried only
      # when several local branches leave nothing else to tell them apart.
      CONVENTIONAL = %w[main master].freeze

      # The answer when the repository gives none: outside git, or among
      # several branches none of which is conventionally named.
      FALLBACK = "main"

      class << self
        # @param path [String] any checkout of the repository
        # @param configured [#call] path -> the branch the project names, or nil
        # @return [String] e.g. "main"
        def resolve(path, configured: method(:configured)) = new(path:, configured:).name

        # `default_branch:` as the project's file has it. The file is read
        # from the primary checkout, where `init` writes it, because a linked
        # worktree holds it only once it is committed; and reread only when
        # it changes, because a run asks on every tick. A file that cannot
        # be parsed names no branch: every command refuses such a file on
        # its own way in, and the tick must not die of it. That answer is
        # remembered like any other, so a broken file costs one parse for
        # each time it is edited, not one for each tick.
        #
        # @param path [String] any checkout of the repository
        # @return [String, nil] nil when the file is missing, cannot be
        #   parsed, or names none
        def configured(path)
          root = Project.main_checkout(path) || path
          file = Project.config_path(root)
          key = [file, File.file?(file) && File.mtime(file)]
          return @configured.last if @configured&.first == key

          (@configured = [key, named_in(root)]).last
        end

        private

        # @param root [String] the primary checkout
        # @return [String, nil]
        def named_in(root)
          Config.load(root).default_branch
        rescue OpenLanes::Error
          nil
        end
      end

      # @param path [String] any checkout of the repository
      # @param configured [#call] path -> the branch the project names, or nil
      def initialize(path:, configured: self.class.method(:configured))
        @path = path.to_s
        @configured = configured
      end

      # @return [String] the default branch, never empty
      def name = @configured.call(@path) || remote_head || initial || only || conventional || FALLBACK

      private

      # @return [String, nil] what `origin/HEAD` points at
      def remote_head
        prefix = "refs/remotes/#{REMOTE}/"
        git("symbolic-ref", "--quiet", "#{prefix}HEAD")&.delete_prefix(prefix)
      end

      # `init.defaultBranch` is what `git init` would call a new repository's
      # first branch, on this machine. It says nothing of a repository made
      # elsewhere, so it counts only when this one has a branch of that name.
      #
      # @return [String, nil]
      def initial = git("config", "--get", "init.defaultBranch").then { it if locals.include?(it) }

      # @return [String, nil] the local branch, when there is exactly one
      def only = (locals.first if locals.one?)

      # @return [String, nil]
      def conventional = CONVENTIONAL.find { locals.include?(it) }

      # Before the first commit no branch exists under `refs/heads`, yet HEAD
      # already names the one that commit will create: `git init`, `init`,
      # `create` is the order a new project goes in.
      #
      # @return [Array<String>] every local branch's name
      def locals
        @locals ||= begin
          born = git("for-each-ref", "--format=%(refname:short)", "refs/heads").to_s.lines.map(&:chomp)
          born.empty? ? [git("symbolic-ref", "--quiet", "--short", "HEAD")].compact : born
        end
      end

      # @param args [Array<String>]
      # @return [String, nil] stripped STDOUT; nil when git failed, said
      #   nothing, or is not installed
      def git(*)
        out, status = Open3.capture2("git", "-C", @path, *, err: File::NULL)
        out.strip.then { it if status.success? && !it.empty? }
      rescue SystemCallError
        nil
      end
    end
  end
end
