# frozen_string_literal: true

require "fileutils"
require "tty-prompt"

module OpenLanes
  module CLI
    # `openlanes init` — make a directory a project: `.openlanes/config.yml` and `.plans/`.
    #
    # It decides its own root rather than searching for one, because it is
    # the command that creates what the search looks for.
    class Init < Base
      standalone!
      desc "Write .openlanes/config.yml at the project root and create the plans directory"

      option :project, desc: "Heading for INDEX.md and similar (default: the root's directory name)"
      option :starts,
        values: Plans::Spec::STARTS.map(&:to_s),
        desc:   "Where new plans start: research, planning or building (default: research)"
      option :frontend,
        type: :boolean,
        desc: "Whether plans have a front end; leave it out to let each plan decide"
      option :jobs, aliases: ["-j"], desc: "How many plans `openlanes run` works on at once (default: cores - 2)"
      option :quality,
        values: Config::QUALITIES.map(&:to_s),
        desc:   "desired_codebase_quality: high, standard or mvp (R4); asked on a terminal when left out"
      option :ci,
        values: OpenLanes::Setup::Architecture.values(:ci).map(&:to_s),
        desc:   "What checks pull requests: github_actions, circleci, jenkins, gitlab, buildkite, external or none " \
                "(-y default: what the folder runs)"
      option :merge_by, values: Config::MERGERS.map(&:to_s), desc: "Who merges a reviewed pull request (default: human)"
      option :reconfigure,
        type:    :boolean,
        default: false,
        desc:    "Ask again with the current answers as defaults; show the diff before writing"
      option :yes,
        type:    :boolean,
        default: false,
        aliases: ["-y"],
        desc:    "Ask nothing; take the flags and the defaults"
      dry_run_option "Write nothing; print the file that would be written"
      option :overwrite,
        type:    :boolean,
        default: false,
        desc:    "Replace an existing .openlanes/config.yml, which is otherwise kept"
      option :setup,
        type:    :boolean,
        default: true,
        desc:    "Run openlanes setup first when the machine is not ready; --no-setup skips the check"

      example [
        "                                   # ask for each value on a terminal",
        "-y --project 'Equilibris App'       # ask nothing",
        "-y --starts planning --no-frontend -j 4   # a command-line tool, four plans at once",
        "-y --ci github_actions --merge-by auto --quality mvp",
        "--reconfigure                       # ask again, show what changed",
        "-n                                  # show the file, write nothing"
      ]

      # @param options [Hash]
      # @return [void]
      def call(**options)
        quiet?(options)
        prepare(options)
        root = Project.init_root
        refuse_legacy(root)
        path = File.join(root, Config::FILE)
        plans = File.expand_path(options.fetch(:dir, OpenLanes::PLANS_DIR), root)
        reconfigure = options[:reconfigure] && File.file?(path)
        keep = File.file?(path) && !options[:overwrite] && !reconfigure

        config = if keep
                   Config.load(root)
                 else
                   settings(root, options, reconfigure ? Config.load(root) : Config.new)
                 end
        changes = reconfigure ? diff(root, path, config) : nil
        return preview(path, plans, config, keep, changes) if dry_run?(options)

        $stdout.write(changes) if changes
        return unless keep || confirmed?(root, path, config, options)

        write(root, path, config, options) unless keep
        FileUtils.mkdir_p(plans)
        decide(plans, config) unless keep
        puts path
        report(path, plans, keep, options)
        warn_off_branch(root, options)
      rescue OpenLanes::Error => e
        refuse(e.message, 65)
      end

      private

      # `openlanes setup`, but only when the machine is not ready, so a new
      # project goes setup, init, start in one go and a ready machine is
      # not made to wait on brew. A check that still fails is reported and
      # init carries on: the file it writes needs none of them. --no-setup
      # skips even the check, for a CI box or container that will never
      # run the factory and should not be made to run brew.
      #
      # @param options [Hash]
      # @return [void]
      def prepare(options)
        return if options[:setup] == false || machine.ready?

        UI.line("This machine is missing something openlanes needs; running openlanes setup first.")
        outcome = machine.call(dry_run: dry_run?(options))
        $stderr.write(OpenLanes::Setup.render(outcome.checks))
        warn("Still not ready: run each fix above, then openlanes setup.") unless outcome.ok?
      end

      # A named seam, so a spec can stand in for brew, gh and Redis.
      #
      # @return [OpenLanes::Setup::Machine]
      def machine = @machine ||= OpenLanes::Setup.machine

      # Every value, from its flag, else asked on a terminal, else the
      # current file under --reconfigure, else its default. The result is
      # parsed back as the file would be, so `init` cannot write a file
      # every other command then refuses.
      #
      # @param root [String]
      # @param options [Hash]
      # @param current [OpenLanes::Config]
      # @return [OpenLanes::Config]
      def settings(root, options, current)
        interview = OpenLanes::Setup.interview(root:,
          defaults: current,
          given:    given(options),
          terminal: terminal(options))
        draft = interview.call
        Config.parse(draft.to_yaml, path: File.join(root, Config::FILE))
      end

      # The flags typed, checked here because a spec or a script calling
      # {#call} skips dry-cli's own `values:` check.
      #
      # @param options [Hash]
      # @return [Hash{Symbol => Object}]
      def given(options)
        given = options.slice(:project, :starts).compact
        given[:frontend] = options[:frontend] if options.key?(:frontend)
        given[:jobs] = count(options[:jobs]) if options[:jobs]
        given[:ci] = member(:ci, options[:ci], OpenLanes::Setup::Architecture.values(:ci)) if options[:ci]
        given[:merge_by] = member(:merge_by, options[:merge_by], Config::MERGERS) if options[:merge_by]
        given[:desired_codebase_quality] = member(:quality, options[:quality], Config::QUALITIES) if options[:quality]
        given
      end

      # @return [Symbol]
      def member(flag, value, values)
        word = value.to_s.strip.downcase.to_sym
        return word if values.include?(word)

        refuse("--#{flag.to_s.tr("_", "-")} must be one of #{values.join(", ")}, not #{value.inspect}.", 64)
      end

      # The quality chosen, written down in `decisions.md` with every
      # option it was chosen from.
      #
      # @param plans [String]
      # @param config [OpenLanes::Config]
      # @return [void]
      def decide(plans, config)
        return if config.quality_unset?

        Engine::QualityQuestion.record(plans, config.desired_codebase_quality, by: "openlanes init")
      end

      # @param value [String, Integer, nil]
      # @return [Integer, nil]
      def count(value)
        return nil if value.nil? || value.to_s.strip.empty?
        return value.to_s.to_i if value.to_s.match?(/\A[1-9]\d*\z/)

        refuse("--jobs must be a whole number above zero, not #{value.inspect}.", 64)
      end

      # `.openlanes/config.yml`, `docs/decisions/stack.md` when the stack is known,
      # and a CI file for each provider openlanes scaffolds and the folder does
      # not already run. One list, so the diff, the confirm prompt and the
      # write cannot disagree about what is written.
      #
      # @return [Array<Array(String, String)>] absolute path, contents
      def outputs(root, path, config)
        stack = config.architecture_decisions&.stack
        files = [[path, config.to_yaml]]
        files << [File.join(root, OpenLanes::Setup::StackDocument::PATH), OpenLanes::Setup::StackDocument.new(stack).render] if stack && !stack.empty?
        scaffolds(root, config).select(&:runnable?).reject { File.exist?(File.join(root, it.path)) }
                               .each { files << [File.join(root, it.path), it.render] }
        files
      end

      # @return [Array<OpenLanes::Setup::CiScaffold>] one per wanted provider that
      #   openlanes can scaffold and the folder does not already run
      def scaffolds(root, config)
        decisions = config.architecture_decisions or return []
        running = OpenLanes::Setup.detect_ci(root).map(&:provider)
        (decisions.target.ci & (OpenLanes::Setup::CiScaffold.providers - running)).map do |provider|
          OpenLanes::Setup::CiScaffold.new(root, provider:, stack: decisions.stack)
        end
      end

      # A project still on the old file is moved, not initialised beside it:
      # two files would be refused by every command that followed.
      #
      # @param root [String]
      # @return [void]
      def refuse_legacy(root)
        legacy = File.join(root, Project::LEGACY_FILE)
        return unless File.file?(legacy)

        refuse("#{legacy} exists; run `#{Project::MOVE_COMMAND}` to move it to #{Config::FILE} first", 65)
      end

      # @return [void]
      def write(root, path, config, options)
        outputs(root, path, config).each do |file, contents|
          FileUtils.mkdir_p(File.dirname(file))
          File.write(file, contents)
        end
        return if quiet?(options) || scaffolds(root, config).all?(&:runnable?)

        warn("CI: #{OpenLanes::Setup::CiScaffold::NOTHING_TO_RUN}. Add lint and test recipes to the justfile, " \
             "or name the stack's language, and run openlanes init --reconfigure.")
      end

      # What --reconfigure would change, file by file, as removed and added
      # lines in file order.
      #
      # @return [String] "No changes." when nothing changes
      def diff(root, path, config)
        outputs(root, path, config).filter_map { |file, after|
          before = File.file?(file) ? File.read(file) : ""
          next if before == after

          ["--- #{file}", *line_diff(before.lines.map(&:chomp), after.lines.map(&:chomp))].join("\n")
        }.then { it.empty? ? "No changes.\n" : "#{it.join("\n\n")}\n" }
      end

      # The changed lines, in order, by longest common subsequence. A set
      # difference here once hid a moved line and a repeated key such as `by:`.
      #
      # @param old [Array<String>]
      # @param new [Array<String>]
      # @return [Array<String>] "- line" and "+ line"
      def line_diff(old, new)
        lcs = Array.new(old.size + 1) { Array.new(new.size + 1, 0) }
        old.size.downto(1) do |i|
          new.size.downto(1) do |j|
            lcs[i - 1][j - 1] = old[i - 1] == new[j - 1] ? lcs[i][j] + 1 : [lcs[i][j - 1], lcs[i - 1][j]].max
          end
        end
        walk_diff(old, new, lcs)
      end

      # @return [Array<String>]
      def walk_diff(old, new, lcs)
        i = j = 0
        lines = []
        while i < old.size || j < new.size
          if i < old.size && j < new.size && old[i] == new[j]
            i += 1
            j += 1
          elsif j < new.size && (i == old.size || lcs[i][j + 1] >= lcs[i + 1][j])
            lines << "+ #{new[j]}"
            j += 1
          else
            lines << "- #{old[i]}"
            i += 1
          end
        end
        lines
      end

      # Names every file the write would touch, not only `.openlanes/config.yml`.
      #
      # @param options [Hash]
      # @return [Boolean]
      def confirmed?(root, path, config, options)
        return true unless interactive?(options)

        files = outputs(root, path, config).map(&:first)
        $stderr.puts
        return true if prompt.select(OpenLanes::Setup::ProjectForm.wrap("Write #{files.join(", ")}?"), %w[YES NO]) == "YES"

        warn("Nothing was written.") unless quiet?(options)
        false
      end

      # Prompts only for a person at a terminal who did not say -y: a script
      # or a pipe gets the flags and the defaults, never a question it
      # cannot answer.
      #
      # @param options [Hash]
      # @return [Boolean]
      def interactive?(options) = !options[:yes] && tty?

      # @return [Boolean]
      def tty? = $stdin.tty? && $stderr.tty?

      # A named seam, so a spec can answer the questions.
      #
      # @param options [Hash]
      # @return [OpenLanes::Setup::ProjectForm::Terminal, nil] nil when nothing may be asked
      def terminal(options)
        return nil unless interactive?(options)

        OpenLanes::Setup::ProjectForm::Terminal.new(prompt:, extractor: OpenLanes::Setup.extractor)
      end

      # @return [TTY::Prompt]
      def prompt = @prompt ||= TTY::Prompt.new(output: $stderr)

      # @return [void]
      def preview(path, plans, config, keep, changes = nil)
        $stdout.write(changes || config.to_yaml)
        warn("Dry run — nothing was written.\n" \
             "#{keep ? "Would keep" : "Would write"} #{path}" \
             "#{"\nWould create #{plans}" unless File.directory?(plans)}\n\n" \
             "Re-run without --dry-run to apply.")
      end

      # @return [void]
      def report(path, plans, keep, options)
        return if quiet?(options)

        success("#{keep ? "Kept" : "Wrote"} #{path}#{" (--overwrite replaces it)" if keep}\n" \
                "Plans live in #{plans}\n\nNext: openlanes create <a few words>")
      end

      # `create` refuses off the default branch, and "Next: openlanes create"
      # just above would otherwise send a person on a feature branch, or in
      # a repository whose default branch git could not tell, straight into
      # that refusal (issue 307). Said here, with both ways out; nothing is
      # asked, because the branch is derived wherever it can be.
      #
      # @param root [String]
      # @param options [Hash]
      # @return [void]
      def warn_off_branch(root, options)
        mainline = OpenLanes::Vcs.mainline(root:)
        return if quiet?(options) || !mainline.repository? || mainline.on_branch?

        warn("Plans are created on #{mainline.branch}, and this checkout is on " \
             "#{mainline.current || "a detached HEAD"}.\n" \
             "Switch to #{mainline.branch} before openlanes create, or set default_branch:\n" \
             "in #{Config::FILE} if plans belong on another branch.")
      end
    end
  end
end
