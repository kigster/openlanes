# frozen_string_literal: true

require "fileutils"
require "open3"

module OpenLanes
  module Web
    # One save from the settings page (plan 058, B2, decision S1): write
    # `.openlanes/config.yml` in the main checkout, commit it alone and push the
    # default branch, so every worktree made or rebased afterwards reads the
    # new settings.
    #
    # Every refusal is decided before anything is written, so a refused save
    # leaves the file, HEAD and the default branch on `origin` as they were.
    # The push is the harness's, declared through
    # {Execution::Boundary.sanction} first, or an agent running at that
    # moment would be blamed for a moved remote branch.
    class SettingsSave
      # The remote a save is pushed to.
      REMOTE = Vcs::DefaultBranch::REMOTE

      # What the route answers: an HTTP status and its JSON body.
      Outcome = Data.define(:status, :body)

      # A guard that stopped the save.
      class Refused < StandardError
        # @return [String] e.g. "dirty_config"
        attr_reader :refusal

        # @param refusal [String]
        # @param reason [String]
        def initialize(refusal, reason)
          @refusal = refusal
          super(reason)
        end
      end

      # @param root [String] the main checkout
      # @param boundary [#sanction] {Execution::Boundary}, a seam for specs
      def initialize(root:, boundary: Execution::Boundary)
        @root = root
        @boundary = boundary
      end

      # @param values [Hash] the whole file, as the page has it
      # @param if_match [String] the etag the page read
      # @return [Outcome]
      def call(values:, if_match:)
        # Said first and as a refusal: reading the file raises in a root that
        # holds both, which used to surface as a 500 blaming git. The paths
        # are relative, so the reason carries no checkout path (F102).
        raise Refused.new("both_files", Project.both(*Settings::FILES)) if Settings.both?(@root)

        problems = Settings.validate(values, path: file)
        return Outcome.new(422, { errors: problems.map(&:to_json_hash) }) unless problems.empty?

        save(Settings.parse(values, path: file), if_match)
      rescue Refused => e
        Outcome.new(409, { refusal: e.refusal, reason: e.message })
      rescue Error => e
        failed(e)
      end

      private

      # @param config [Config] the parsed, valid values
      # @param if_match [String]
      # @return [Outcome]
      def save(config, if_match)
        guard!(if_match)
        return Outcome.new(200, { changed: false }) if unchanged?(config)

        fast_forward!
        Outcome.new(200, { changed: true, commit: land(config), etag: Settings.etag(@root) })
      end

      # Any other git failure: the server's log gets git's words, the
      # response a fixed sentence without the checkout's path (F102).
      #
      # @param error [OpenLanes::Error]
      # @return [Outcome]
      def failed(error)
        warn("settings save: #{error.message}")
        Outcome.new(500, { error: "git failed while saving #{file}; see the server log" })
      end

      # The S1 guards, cheapest first. None of them writes.
      #
      # @param if_match [String]
      # @return [void]
      def guard!(if_match)
        current = Settings.branch(@root)
        unless current == branch
          raise Refused.new("not_on_main", "the main checkout is on #{current || "a detached HEAD"}, not #{branch}")
        end
        raise Refused.new("dirty_config", "#{file} has uncommitted edits; commit or discard them first") if dirty?
        raise Refused.new("stale_etag", "#{file} changed since the page read it; reload") unless if_match == Settings.etag(@root)

        behind_remote!
      end

      # Fetches the default branch from `origin` and refuses unless the local
      # one can fast-forward to it. A local branch ahead of its remote is
      # refused too: the push would carry commits nobody asked the page to
      # publish.
      #
      # The fast-forward must not change the project file at either path.
      # Comparing only the path this checkout uses let a save into a root
      # with no config overwrite the legacy file the remote branch had just
      # added, with the page's defaults.
      #
      # @return [void]
      def behind_remote!
        _, ok = git("fetch", "-q", REMOTE, branch)
        raise Refused.new("cannot_fast_forward", "could not fetch #{REMOTE}/#{branch}") unless ok

        _, ancestor = git("merge-base", "--is-ancestor", "HEAD", "refs/remotes/#{REMOTE}/#{branch}")
        unless ancestor
          raise Refused.new("cannot_fast_forward",
            "#{branch} has commits #{REMOTE}/#{branch} does not; it cannot fast-forward")
        end
        newer = Settings::FILES.find { blob("HEAD", it) != blob("refs/remotes/#{REMOTE}/#{branch}", it) }
        raise Refused.new("stale_etag", "#{REMOTE}/#{branch} holds a newer #{newer}; pull and reload") if newer
      end

      # @param config [Config]
      # @return [Boolean] whether the file already says the same
      def unchanged?(config) = config.to_settings == Config.load(@root).to_settings

      # @return [void]
      def fast_forward!
        _, ok = git("merge", "-q", "--ff-only", "refs/remotes/#{REMOTE}/#{branch}")
        raise Refused.new("cannot_fast_forward", "#{branch} could not fast-forward to #{REMOTE}/#{branch}") unless ok
      end

      # Writes, commits the file alone, declares the push and pushes it.
      #
      # @param config [Config]
      # @return [String] the commit
      def land(config)
        commit!(config)
        @boundary.sanction(@root, REMOTE, branch)
        _, pushed = git("push", "-q", REMOTE, branch)
        unless pushed
          undo!
          raise Refused.new("push_failed", "#{REMOTE} refused the push; nothing was changed")
        end
        git!("rev-parse", "HEAD").strip
      end

      # Writes the file and commits it alone. A commit that fails (a hook,
      # gpg signing, an `index.lock` left by a concurrent save) puts the file
      # and the index back, so the next save is not refused as dirty_config.
      # The reason is fixed text: git's output names the checkout's path and
      # whatever a hook printed, and neither belongs in a response body.
      #
      # @param config [Config]
      # @return [void]
      def commit!(config)
        before = git!("rev-parse", "HEAD").strip
        Settings.write(@root, config.to_yaml)
        git!("add", "--", file)
        git!("commit", "-q", "-m", "Update #{file} from the settings page", "--", file)
      rescue Error
        git("reset", "-q", "--soft", before) if before
        restore!
        raise Refused.new("commit_failed", "git could not commit #{file}; nothing was changed")
      end

      # Takes back the commit {#land} made, and the file with it.
      #
      # @return [void]
      def undo!
        git!("reset", "-q", "--soft", "HEAD~1")
        restore!
      end

      # Puts the file and its index entry back as HEAD has them.
      #
      # @return [void]
      def restore!
        git("reset", "-q", "--", file)
        _, tracked = git("cat-file", "-e", "HEAD:#{file}")
        tracked ? git!("checkout", "-q", "HEAD", "--", file) : FileUtils.rm_f(File.join(@root, file))
      end

      # The branch a save lands on: the repository's default, read once and
      # before anything is written, so a save that itself changes
      # `default_branch:` still lands on the branch its guards checked. The
      # constant `main` refused every save in a repository on `master`
      # (issue 307).
      #
      # @return [String]
      def branch = @branch ||= Vcs.default_branch(@root)

      # @return [Boolean]
      def dirty? = !git!("status", "--porcelain", "--", file).strip.empty?

      # @param ref [String]
      # @param name [String] one of {Settings::FILES}
      # @return [String, nil] that file's blob at +ref+
      def blob(ref, name)
        out, ok = git("rev-parse", "-q", "--verify", "#{ref}:#{name}")
        ok ? out.strip : nil
      end

      # @return [String] the file this checkout has, relative to the root
      def file = Settings.file(@root)

      # @param args [Array<String>]
      # @return [Array(String, Boolean)]
      def git(*)
        out, status = Open3.capture2e("git", "-C", @root, *)
        [out, status.success?]
      end

      # @param args [Array<String>]
      # @return [String]
      # @raise [OpenLanes::Error]
      def git!(*args)
        out, ok = git(*args)
        raise Error, "git #{args.first} failed in #{@root}: #{out.strip}" unless ok

        out
      end
    end
  end
end
