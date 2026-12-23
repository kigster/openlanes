# frozen_string_literal: true

require "json"
require "tty/command"

module OpenLanes
  module Vcs
    # The `gh` CLI, wrapped thinly.
    #
    # It is a seam rather than a convenience: every example in the suite injects
    # a double here, so nothing in the tests reaches the network or a real
    # repository.
    class GitHub
      # Fields asked of `gh pr list`.
      FIELDS = %w[number title url headRefName files state isDraft mergedAt labels].freeze

      # A runner that runs every command in one directory. `gh` with no `-R`
      # asks the checkout it runs in which repository it means, and the
      # engine's working directory is the plans project, which `--root` can
      # point away from: label sync then wrote to the wrong repository.
      Rooted = Data.define(:command, :chdir) do
        def run(*argv, **) = command.run(*argv, chdir:, **)
        def run!(*argv, **) = command.run!(*argv, chdir:, **)
      end

      # @param command [TTY::Command] runner, injectable for tests
      # @param limit [Integer] how many pull requests to fetch
      # @param chdir [String, nil] the checkout `gh` runs in; nil means the
      #   current directory
      def initialize(command: TTY::Command.new(printer: :null), limit: 200, chdir: nil)
        @command = chdir ? Rooted.new(command:, chdir:) : command
        @limit = limit
      end

      # Every pull request, normalised into plain hashes.
      #
      # @param state [String] "open", "closed", "merged" or "all"
      # @return [Array<Hash>] `{number:, title:, url:, branch:, files:}`
      def pulls(state: "all")
        out = UI.spinning("Fetching pull requests from GitHub") {
          @command.run("gh",
            "pr",
            "list",
            "--state",
            state,
            "--limit",
            @limit.to_s,
            "--json",
            FIELDS.join(",")).out
        }

        # `gh` can exit 0 having printed NOTHING — most often when it cannot reach
        # the credential store, as in a non-interactive shell that has no keyring
        # access, or when GH_TOKEN is set to something invalid and shadows a
        # working login. Left alone this parses as a JSON error and reports as
        # "bad output", sending you to look at the wrong thing entirely.
        raise Error, no_output_message if out.to_s.strip.empty?

        JSON.parse(out).map { self.class.row(it) }
      rescue TTY::Command::ExitError, JSON::ParserError => e
        raise Error, "could not list pull requests via `gh`: #{e.message.lines.first.to_s.strip}"
      end

      # Fields asked of `gh issue list`.
      ISSUE_FIELDS = %w[number title body url].freeze

      # The open issues, oldest first, so plans generated from them keep the
      # order they were reported in. Past +limit+, `gh` keeps the newest.
      #
      # @param limit [Integer] the most issues to read
      # @return [Array<Hash>] `{"number", "title", "body", "url"}`
      # @raise [OpenLanes::Error] when `gh` fails or prints nothing
      def open_issues(limit: @limit)
        out = UI.spinning("Fetching open issues from GitHub") {
          @command.run("gh",
            "issue",
            "list",
            "--state",
            "open",
            "--limit",
            limit.to_s,
            "--json",
            ISSUE_FIELDS.join(",")).out
        }
        raise Error, no_output_message if out.to_s.strip.empty?

        JSON.parse(out).sort_by { it["number"].to_i }
      rescue TTY::Command::ExitError, JSON::ParserError, SystemCallError => e
        raise Error, "could not list issues via `gh`: #{e.message.lines.first.to_s.strip}"
      end

      # One pull request, normalised: the shape {#pulls} returns, shared by
      # {PullSnapshot} so a row reads the same whichever API it came from.
      #
      # @param pr [Hash] `gh pr list --json` fields, labels and files as arrays
      # @return [Hash] `{number:, title:, url:, branch:, files:, state:, open:, labels:}`
      def self.row(pr)
        {
          number: pr["number"],
          title:  pr["title"].to_s,
          url:    pr["url"],
          branch: pr["headRefName"].to_s,
          files:  Array(pr["files"]).map { |f| f["path"] }.compact,
          state:  state_label(pr),
          open:   pr["mergedAt"].nil? && pr["state"].to_s.upcase == "OPEN",
          labels: Array(pr["labels"]).map { |l| l["name"] }
        }
      end

      # Every open pull request with its labels and checks, one `gh api
      # graphql` call per hundred of them.
      #
      # @param repo [String, nil] "owner/name"; nil means the checkout's own
      # @param clock [#call] the time the snapshot is stamped with
      # @return [PullSnapshot]
      # @raise [OpenLanes::Error] when GitHub cannot be read
      def open_pull_snapshot(repo: nil, clock: -> { Time.now })
        owner, name = repo ? repo.split("/", 2) : %w[{owner} {repo}]
        pages = []
        cursor = nil
        loop do
          pages << JSON.parse(@command.run(*snapshot_page(owner, name, cursor)).out)
          break unless (cursor = PullSnapshot.next_cursor(pages.last))
        end
        PullSnapshot.parse(pages, taken_at: clock.call)
      rescue TTY::Command::ExitError, JSON::ParserError, SystemCallError => e
        raise Error, "could not read open pull requests: #{first_line(e)}"
      end

      # @return [String] the diagnosis for a silent `gh`
      def no_output_message
        <<~MESSAGE.strip
          `gh` produced no output and did not report an error.

          That is almost always authentication rather than an empty repository:

            - Check `gh auth status`. An invalid GH_TOKEN in the environment
              shadows a working keyring login and fails without saying so.

            - A non-interactive shell may have no access to the system keyring
              even when an interactive one does.

          Verify with: gh pr list --state all --limit 1
        MESSAGE
      end

      # Fields asked of `gh pr view`, which unlike `pr list` can be told about
      # one pull request in another repository.
      VIEW_FIELDS = %w[
        number title url headRefName headRefOid baseRefName mergeCommit state isDraft mergedAt body labels
        mergeStateStatus
      ].freeze

      # A reference to one pull request: a bare number, a `#`-prefixed number,
      # or a full URL to a GitHub pull request or a GitLab merge request.
      REF = %r{\A(?:\#?\d+|https?://\S+?/(?:pull|merge_requests)/\d+/?)\z}

      # Split and validate a `--prs` value before any of it reaches the network,
      # so a typo fails in a hundredth of a second with the offending token named
      # rather than after four round trips with a `gh` diagnostic.
      #
      # @param text [String] e.g. "12,15,18" or "https://…/pull/12, #15"
      # @return [Array<String>] references, in the order given, de-duplicated
      # @raise [OpenLanes::Error] on anything that is not a reference
      def self.parse_refs(text)
        refs = text.to_s.split(",").map(&:strip).reject(&:empty?)
        raise Error, "no pull requests given" if refs.empty?

        bad = refs.reject { |r| r.match?(REF) }
        unless bad.empty?
          raise Error, "not a pull request number or URL: #{bad.join(", ")}"
        end

        refs.uniq
      end

      # One pull request, by number or URL.
      #
      # @param ref [String] "12", "#12" or "https://github.com/o/r/pull/12"
      # @return [Hash] `{number:, title:, url:, branch:, head:, state:, open:, labels:, body:, merge_state:}`,
      #   the keys {#pulls} gives a row plus the body and GitHub's `mergeStateStatus`
      # @raise [OpenLanes::Error]
      def pull_request(ref)
        out = @command.run("gh", "pr", "view", ref.to_s, "--json", VIEW_FIELDS.join(",")).out
        raise Error, no_output_message if out.to_s.strip.empty?

        pr = JSON.parse(out)
        {
          number:       pr["number"],
          title:        pr["title"].to_s,
          url:          pr["url"].to_s,
          branch:       pr["headRefName"].to_s,
          head:         pr["headRefOid"].to_s,
          state:        self.class.state_label(pr),
          open:         pr["mergedAt"].nil? && pr["state"].to_s.upcase == "OPEN",
          labels:       Array(pr["labels"]).map { |l| l["name"] },
          body:         pr["body"].to_s,
          merge_state:  pr["mergeStateStatus"].to_s,
          base:         pr["baseRefName"].to_s,
          merge_commit: pr.dig("mergeCommit", "oid").to_s
        }
      rescue TTY::Command::ExitError, JSON::ParserError => e
        raise Error, "could not read pull request #{ref}: #{e.message.lines.first.to_s.strip}"
      end

      # What {#standing} asks for: enough to judge a verdict against, in
      # one call.
      STANDING_FIELDS = %w[number state mergedAt headRefOid labels statusCheckRollup].freeze

      # One pull request as a verdict is checked against it: whether it is
      # open, its head, its labels and its CI, in a single `gh pr view`.
      # Asked separately these were three processes a minute for every
      # plan waiting on CI ({Engine::Dispatcher::Rename::Held}). The checks
      # are mapped onto the buckets `gh pr checks` uses ({Buckets}), so
      # {CiGate.verdict} reads them as it reads {#checks}.
      #
      # @param ref [String] "12", "#12" or a pull request URL
      # @return [Hash] `{number:, open:, head:, labels:, checks:}`, checks as {#checks} gives them
      # @raise [OpenLanes::Error]
      def standing(ref)
        out = @command.run("gh", "pr", "view", ref.to_s, "--json", STANDING_FIELDS.join(",")).out
        raise Error, no_output_message if out.to_s.strip.empty?

        pr = JSON.parse(out)
        {
          number: pr["number"],
          open:   pr["mergedAt"].nil? && pr["state"].to_s.upcase == "OPEN",
          head:   pr["headRefOid"].to_s,
          labels: Array(pr["labels"]).map { |l| l["name"] },
          checks: Array(pr["statusCheckRollup"]).map { |c| rollup_check(c) }
        }
      rescue TTY::Command::ExitError, JSON::ParserError => e
        raise Error, "could not read pull request #{ref}: #{e.message.lines.first.to_s.strip}"
      end

      # Several pull requests, in the order asked for.
      #
      # @param refs [Array<String>]
      # @return [Array<Hash>]
      def pull_requests(refs)
        UI.stepping(refs, "Fetching pull requests") { |ref| ref }
        refs.map { |ref| pull_request(ref) }
      end

      # The pull request a branch merged through, newest first, for
      # `worktree prune` to ask whether a checkout's work landed.
      #
      # @param branch [String]
      # @return [Hash, nil] `{number:, base:, merge_commit:}`; nil when none merged
      def merged_pull_for(branch)
        out = @command.run("gh",
          "pr",
          "list",
          "--state",
          "merged",
          "--head",
          branch,
          "--limit",
          "1",
          "--json",
          "number,baseRefName,mergeCommit").out
        pr = JSON.parse(out.to_s.strip.empty? ? "[]" : out).first or return nil

        { number: pr["number"], base: pr["baseRefName"].to_s, merge_commit: pr.dig("mergeCommit", "oid").to_s }
      rescue TTY::Command::ExitError, JSON::ParserError => e
        raise Error, "could not list the pull requests of #{branch}: #{e.message.lines.first.to_s.strip}"
      end

      # `gh` speaks in enums; `pull-requests.md` speaks in the words the state
      # machine parses. Translate once, here, rather than at each call site.
      #
      # @param pr [Hash] a decoded `gh pr view` payload
      # @return [String] one of the labels in {PullRequests::STATES}
      def self.state_label(pr)
        return "Merged 🟣" if pr["mergedAt"]
        return "WIP 🟡" if pr["isDraft"]

        case pr["state"].to_s.upcase
        when "OPEN" then "Open 🟡"
        when "CLOSED" then "Closed 🔴"
        else "Unknown"
        end
      end

      # Change a pull request's title.
      #
      # @param number [Integer]
      # @param title [String]
      # @return [void]
      def retitle(number:, title:)
        @command.run("gh", "pr", "edit", number.to_s, "--title", title)
      rescue TTY::Command::ExitError => e
        raise Error, "could not retitle ##{number}: #{e.message.lines.first.to_s.strip}"
      end

      # Create a review label when the repository lacks it. Never `--force`:
      # this runs before every label swap, and recolouring is {LabelSync}'s
      # job, done once per run where the change is announced, not as a side
      # effect of labelling one pull request.
      #
      # @param label [Plans::ReviewLabel]
      # @param repo [String, nil] "owner/repo"; nil means the current checkout's
      # @return [void]
      # @raise [OpenLanes::Error]
      def ensure_label(label, repo: nil)
        @command.run("gh",
          "label",
          "create",
          label.name,
          "--color",
          label.colour,
          "--description",
          label.meaning,
          *repo_flag(repo))
      rescue TTY::Command::ExitError, SystemCallError => e
        return if e.message.match?(/already exists/i)

        raise Error, "could not create label #{label.name}: #{first_line(e)}"
      end

      # Every label the repository has, and its colour.
      #
      # @param repo [String, nil]
      # @return [Hash{String => String}] name to colour, lower-case hex without `#`
      # @raise [OpenLanes::Error]
      def label_colours(repo: nil)
        out = @command.run("gh", "label", "list", "--limit", "1000", "--json", "name,color", *repo_flag(repo)).out
        JSON.parse(out).to_h { [it["name"].to_s, it["color"].to_s.downcase] }
      # A machine without `gh` (a CI image, say) is a reason to skip the sync,
      # not to stop the run: {LabelSync}'s caller warns on Error.
      rescue TTY::Command::ExitError, JSON::ParserError, SystemCallError => e
        raise Error, "could not list labels: #{first_line(e)}"
      end

      # The open pull requests that carry one label, asked of GitHub rather
      # than of `pull-requests.md`, which only knows the plans' own.
      #
      # Every one of them, through the issues API with `--paginate`: `gh pr
      # list` stops at its `--limit`, and a migration that saw only the first
      # thousand would mark itself done with the rest still carrying the label.
      # The issues API lists pull requests among the issues; `pull_request` is
      # what tells them apart.
      #
      # @param name [String] the label
      # @param repo [String, nil]
      # @return [Hash{Integer => Array<String>}] each one's number, and every
      #   label it carries
      # @raise [OpenLanes::Error]
      def open_pulls_labelled(name, repo: nil) = pulls_labelled(name, state: "open", repo:)

      # As {#open_pulls_labelled}, for the pull requests in +state+. `closed`
      # is GitHub's word for merged and closed alike.
      #
      # @param name [String] the label
      # @param state [String] `open`, `closed` or `all`
      # @param repo [String, nil]
      # @return [Hash{Integer => Array<String>}]
      # @raise [OpenLanes::Error]
      def pulls_labelled(name, state:, repo: nil)
        out = @command.run("gh",
          "api",
          "--paginate",
          "-X",
          "GET",
          "repos/#{repo || "{owner}/{repo}"}/issues",
          "-f",
          "state=#{state}",
          "-f",
          "labels=#{name}",
          "-f",
          "per_page=100",
          "--jq",
          ".[] | select(.pull_request) | {number, labels: [.labels[].name]}").out
        out.each_line.reject { it.strip.empty? }.to_h do |line|
          pull = JSON.parse(line)
          [pull["number"], Array(pull["labels"])]
        end
      rescue TTY::Command::ExitError, JSON::ParserError, SystemCallError => e
        raise Error, "could not list pull requests labelled #{name}: #{first_line(e)}"
      end

      # When +name+ was last put on a pull request, read from its issue
      # events. A rejection is dated by this, not by anything openlanes
      # stored, so a fix pushed while the engine was down still reads as
      # after it (U1).
      #
      # @param number [Integer]
      # @param name [String] the label
      # @param repo [String, nil]
      # @return [Time, nil] nil when it was never put on
      # @raise [OpenLanes::Error]
      def labelled_at(number:, name:, repo: nil)
        out = @command.run("gh",
          "api",
          "--paginate",
          "repos/#{repo || "{owner}/{repo}"}/issues/#{number}/events",
          "--jq",
          %(.[] | select(.event == "labeled" and .label.name == #{name.to_s.to_json}) | .created_at)).out
        at = out.each_line.map(&:strip).reject(&:empty?).last
        at && Time.iso8601(at)
      rescue TTY::Command::ExitError, ArgumentError => e
        raise Error, "could not read the label history of ##{number}: #{first_line(e)}"
      end

      # The committer date of a pull request's head commit. A new commit, a
      # rebase and an amend all renew it, so a date after a rejection means
      # the fixes were pushed after it (U1).
      #
      # @param number [Integer]
      # @param repo [String, nil]
      # @return [Time, nil] nil when the pull request has no commits
      # @raise [OpenLanes::Error]
      def head_committed_at(number:, repo: nil)
        out = @command.run("gh", "pr", "view", number.to_s, "--json", "commits", *repo_flag(repo)).out
        at = Array(JSON.parse(out)["commits"]).last.to_h["committedDate"].to_s
        at.empty? ? nil : Time.iso8601(at)
      rescue TTY::Command::ExitError, JSON::ParserError, ArgumentError => e
        raise Error, "could not read the head commit of ##{number}: #{first_line(e)}"
      end

      # The commit a branch points at on GitHub. The conflict sweep compares it
      # between polls to learn that `main` moved, whoever moved it (U4).
      #
      # @param branch [String]
      # @param repo [String, nil]
      # @return [String] the SHA
      # @raise [OpenLanes::Error]
      def branch_head(branch:, repo: nil)
        sha = @command.run("gh", "api", "repos/#{repo || "{owner}/{repo}"}/commits/#{branch}", "--jq", ".sha").out.strip
        raise Error, "could not read the head of #{branch}: no SHA in the reply" if sha.empty?

        sha
      rescue TTY::Command::ExitError => e
        raise Error, "could not read the head of #{branch}: #{first_line(e)}"
      end

      # Give an existing label its colour and description back (R3). Only
      # {LabelSync} calls this, and only for the labels openlanes owns.
      #
      # @param label [Plans::ReviewLabel]
      # @param repo [String, nil]
      # @return [void]
      # @raise [OpenLanes::Error]
      def recolour_label(label, repo: nil)
        @command.run("gh",
          "label",
          "edit",
          label.name,
          "--color",
          label.colour,
          "--description",
          label.meaning,
          *repo_flag(repo))
      rescue TTY::Command::ExitError, SystemCallError => e
        raise Error, "could not recolour label #{label.name}: #{first_line(e)}"
      end

      # Give a repository label a new name, colour and description. Every
      # pull request that carries it keeps it, under the new name.
      #
      # @param from [String] the name the repository has
      # @param label [Plans::ReviewLabel] what it becomes
      # @param repo [String, nil]
      # @return [void]
      # @raise [OpenLanes::Error] when `gh` refuses
      def rename_label(from, label, repo: nil)
        @command.run("gh",
          "label",
          "edit",
          from,
          "--name",
          label.name,
          "--color",
          label.colour,
          "--description",
          label.meaning,
          *repo_flag(repo))
      rescue TTY::Command::ExitError, SystemCallError => e
        raise Error, "could not rename label #{from} to #{label.name}: #{first_line(e)}"
      end

      # Put one label on a pull request and take others off, in one edit.
      #
      # @param number [Integer]
      # @param repo [String, nil]
      # @param add [Plans::ReviewLabel]
      # @param also [Array<Plans::ReviewLabel>] labels added beside +add+ that
      #   are not verdicts, such as {Plans::ReviewLabel::OPENLANES}
      # @param remove [Array<String>] label names to take off
      # @param create_missing [Boolean] create +add+ on the repository first;
      #   false when the caller already has, once, for many pull requests
      # @return [Array<String>] the labels the pull request is left with
      # @raise [OpenLanes::Error]
      def swap_label(number:, add:, repo: nil, also: [], remove: [], create_missing: true)
        adding = [add, *also]
        adding.each { ensure_label(it, repo:) } if create_missing
        removing = remove.map(&:to_s) - adding.map(&:name)
        begin
          edit_labels(number, adding, removing, repo)
        rescue Error
          raise if removing.empty?

          # Removing a label the pull request does not carry fails the whole
          # edit (open question 6). Adding alone would leave any of `removing`
          # it does carry beside the new one, two verdicts at once, so ask what
          # is still there and take exactly that off. A second failure is real.
          edit_labels(number, adding, labels(number:, repo:) & removing, repo)
        end
        labels(number:, repo:)
      end

      # Take one label off, adding none: {#swap_label} always puts a verdict
      # on, which is wrong for a pull request whose own code was not judged.
      # The caller asks {#labels} first, since removing a label the pull
      # request does not carry fails the edit.
      #
      # @param number [Integer]
      # @param name [String] the label's name
      # @param repo [String, nil]
      # @return [void]
      # @raise [OpenLanes::Error]
      def remove_label(number:, name:, repo: nil) = edit_labels(number, [], [name.to_s], repo)

      # @param number [Integer]
      # @param repo [String, nil]
      # @return [Array<String>] label names on the pull request
      def labels(number:, repo: nil)
        out = @command.run("gh", "pr", "view", number.to_s, "--json", "labels", *repo_flag(repo)).out
        Array(JSON.parse(out)["labels"]).map { |l| l["name"] }
      rescue TTY::Command::ExitError, JSON::ParserError => e
        raise Error, "could not read labels of ##{number}: #{first_line(e)}"
      end

      # Post one conversation comment. The engine, not verifier, says why a
      # verification failed: only the engine has the SHA the screenshot link
      # needs, because only the engine pushes.
      #
      # @param number [Integer]
      # @param body [String]
      # @param repo [String, nil]
      # @return [void]
      def comment(number:, body:, repo: nil)
        @command.run("gh", "pr", "comment", number.to_s, "--body", body, *repo_flag(repo))
      rescue TTY::Command::ExitError => e
        raise Error, "could not comment on ##{number}: #{first_line(e)}"
      end

      # The whole diff of one pull request, as `gh pr diff` prints it. Asked
      # once per review round, for the packet every reviewer reads
      # ({Execution::ReviewPacket}), not once per reviewer.
      #
      # @param number [Integer]
      # @param repo [String, nil]
      # @return [String] a unified diff
      # @raise [OpenLanes::Error]
      def diff(number:, repo: nil)
        @command.run("gh", "pr", "diff", number.to_s, *repo_flag(repo)).out.to_s
      rescue TTY::Command::ExitError => e
        raise Error, "could not read the diff of ##{number}: #{first_line(e)}"
      end

      # @param number [Integer]
      # @param repo [String, nil]
      # @return [Array<Hash>] `{name:, bucket:}`, bucket as `gh` reports it
      def checks(number:, repo: nil)
        # `gh pr checks` exits non-zero when a check failed or is pending, and
        # the JSON it printed is still the answer, so its status is no verdict.
        result = @command.run!("gh", "pr", "checks", number.to_s, "--json", "name,state,bucket", *repo_flag(repo))
        out = result.out.to_s
        if out.strip.empty?
          return [] if result.success? || result.err.to_s.match?(/no checks reported/i)

          raise Error, "could not read checks of ##{number}: #{result.err.to_s.lines.first.to_s.strip}"
        end

        JSON.parse(out).map { |c| { name: c["name"].to_s, bucket: c["bucket"].to_s } }
      rescue JSON::ParserError => e
        raise Error, "could not read checks of ##{number}: #{e.message.lines.first.to_s.strip}"
      end

      # CI on a branch's tip, `main` above all (R5): a pull request green on
      # its own head still lands on whatever `main` is, so a red `main` holds
      # every merge. Check runs and commit statuses both, mapped onto the
      # buckets `gh pr checks` uses, so {CiGate.verdict} reads them alike.
      # CircleCI reports statuses only: reading check runs alone saw no CI on
      # `main` and held every merge, and missed a red status beside a green run.
      #
      # @param branch [String]
      # @param repo [String, nil]
      # @return [Array<Hash>] `{name:, bucket:}`
      # @raise [OpenLanes::Error] when GitHub cannot be read
      def branch_checks(branch:, repo: nil)
        commit = "repos/#{repo || "{owner}/{repo}"}/commits/#{branch}"
        runs = JSON.parse(@command.run("gh", "api", "#{commit}/check-runs").out)["check_runs"]
        statuses = JSON.parse(@command.run("gh", "api", "#{commit}/status").out)["statuses"]
        Array(runs).map { |c| { name: c["name"].to_s, bucket: bucket_of(c) } } +
          Array(statuses).map { |s| { name: s["context"].to_s, bucket: status_bucket(s) } }
      rescue TTY::Command::ExitError, JSON::ParserError => e
        raise Error, "could not read checks of #{branch}: #{first_line(e)}"
      end

      # Merge one pull request, as the engine does on deploy-assessor's `auto`
      # (P4). A merge commit, which is how this repository's history reads;
      # the branch is left alone, since the plan's worktree still has it
      # checked out. Agents never reach this: `gh pr merge` is ungrantable.
      #
      # @param number [Integer]
      # @param head [String] the head commit CI was read for; GitHub refuses
      #   the merge once the branch has moved past it
      # @param repo [String, nil]
      # @return [void]
      # @raise [OpenLanes::Error] when GitHub refuses, a conflict among the reasons
      def merge(number:, head:, repo: nil)
        @command.run("gh", "pr", "merge", number.to_s, "--merge", "--match-head-commit", head, *repo_flag(repo))
      rescue TTY::Command::ExitError => e
        raise Error, "could not merge ##{number}: #{first_line(e)}"
      end

      # Rebase a pull request's branch onto its base on GitHub's side (P5),
      # for a sibling built from a branch no worktree of this run holds.
      #
      # @param number [Integer]
      # @param repo [String, nil]
      # @return [void]
      # @raise [OpenLanes::Error] when the rebase conflicts or GitHub refuses
      def update_branch(number:, repo: nil)
        @command.run("gh", "pr", "update-branch", number.to_s, "--rebase", *repo_flag(repo))
      rescue TTY::Command::ExitError => e
        raise Error, "could not rebase ##{number} onto its base: #{first_line(e)}"
      end

      # @param number [Integer]
      # @param repo [String, nil]
      # @return [Array<Hash>] `{author:, body:, url:}`, conversation comments then reviews
      def review_comments(number:, repo: nil)
        out = @command.run("gh", "pr", "view", number.to_s, "--json", "comments,reviews", *repo_flag(repo)).out
        data = JSON.parse(out)
        (Array(data["comments"]) + Array(data["reviews"])).filter_map do |c|
          next if c["body"].to_s.strip.empty?

          { author: c.dig("author", "login").to_s, body: c["body"].to_s, url: c["url"].to_s }
        end
      rescue TTY::Command::ExitError, JSON::ParserError => e
        raise Error, "could not read comments of ##{number}: #{first_line(e)}"
      end

      # @param url [String] a pull request URL
      # @return [String, nil] "owner/repo", or nil when the URL is not GitHub's
      def self.repo_of(url) = url.to_s[%r{github\.com/([^/]+/[^/]+)/pull/}, 1]

      # The number a pull request reference names: the `/pull/N` segment of a
      # URL, or a bare or `#`-prefixed number. Never "the trailing digits",
      # which read `…/pull/7#issuecomment-1234` as #1234 and relabel a
      # different pull request.
      #
      # @param ref [String, Integer] "12", "#12" or a pull request URL
      # @return [Integer]
      # @raise [OpenLanes::Error] when `ref` names no pull request
      def self.number_of(ref)
        text = ref.to_s.strip
        found = text[%r{\Ahttps?://\S+?/(?:pull|merge_requests)/(\d+)(?:[/?#]\S*)?\z}, 1] || text[/\A#?(\d+)\z/, 1]
        raise Error, "not a pull request number or URL: #{ref}" unless found

        found.to_i
      end

      # @return [Boolean] whether `gh` is installed and authenticated
      def available?
        @command.run!("gh", "auth", "status").success?
      end

      private

      def repo_flag(repo) = repo ? ["-R", repo] : []

      # @return [Array<String>] the `gh api graphql` argv for one snapshot page
      def snapshot_page(owner, name, cursor)
        argv = ["gh", "api", "graphql", "-f", "query=#{PullSnapshot::QUERY}", "-F", "owner=#{owner}", "-F", "name=#{name}"]
        cursor ? argv + ["-f", "after=#{cursor}"] : argv
      end

      def bucket_of(run) = Buckets.check_run(run["status"], run["conclusion"])

      def status_bucket(status) = Buckets.status(status["state"])

      # One entry of `statusCheckRollup`: a check run, or a commit status,
      # which carries a `context` and a `state` and no `status`.
      def rollup_check(check)
        return { name: check["context"].to_s, bucket: status_bucket(check) } if check["__typename"] == "StatusContext"

        { name: check["name"].to_s, bucket: bucket_of(check) }
      end

      # The first line `gh` wrote to stderr, which is the one naming the problem.
      def first_line(error)
        stderr = error.message[/stderr: (.*)/, 1].to_s.strip
        stderr.empty? ? error.message.lines.first.to_s.strip : stderr
      end

      def edit_labels(number, adding, removing, repo)
        @command.run("gh",
          "pr",
          "edit",
          number.to_s,
          *adding.flat_map { ["--add-label", it.name] },
          *removing.flat_map { |r| ["--remove-label", r] },
          *repo_flag(repo))
      rescue TTY::Command::ExitError => e
        raise Error, "could not label ##{number}: #{first_line(e)}"
      end
    end
  end
end
