# frozen_string_literal: true

require "shellwords"

module OpenLanes
  module Execution
    # What one agent is told on one plan: its own definition, then the facts
    # of this invocation, the ledger it signs, its budgets, its control file,
    # its partner's mailbox and the boundary it works inside.
    #
    # Built here rather than in {Executor} so that starting a process and
    # deciding what to say to it are two jobs in two places. Every number in
    # it (seconds, tokens, the commands withheld) is handed in by the
    # executor that enforces it, so the prompt and the enforcement cannot
    # disagree.
    class Prompt
      # This checkout's own executable, named in every command the agent is
      # told to run. A bare `openlanes` resolves through the agent's PATH to
      # whatever release is installed, which can predate `state sign`.
      EXECUTABLE = File.expand_path("../../../exe/openlanes", __dir__)

      # Most journal entries a prompt carries, newest kept. The journal goes
      # into every round that starts a session, and a resumed one carries the
      # entries its session lacks ({JournalWindow}), so it is paid for in
      # tokens: at {Plans::Journal::TEXT_LIMIT} characters an
      # entry, 40 is at most about 5k tokens, small beside the agent's own
      # definition. The newest are the ones kept because a later entry wins
      # over an earlier one, so what is cut is what was most likely already
      # overturned or done; the prompt says how many were cut and how to read
      # them.
      JOURNAL_LIMIT = 40

      # Where {#review_brief} lives, under an agents directory. Outside the
      # registry's `*.md` glob, so it is never read as an agent.
      REVIEW_BRIEF = %w[shared review.md].freeze

      # @param agent [OpenLanes::Agents::Agent]
      # @param subject [OpenLanes::Plans::Subject]
      # @param root [String] the checkout the agent works in
      # @param profile [OpenLanes::Agents::Profile]
      # @param round [Integer]
      # @param successor [String, nil] who the agent names on its `next:`
      # @param partners [Array<OpenLanes::Agents::Agent>]
      # @param control [String, nil] the control file, when there is one
      # @param instructions [String] what `run --prompt` typed
      # @param max_tokens [Integer, nil] the enforced token budget
      # @param seconds [Integer, nil] the enforced clock
      # @param denied [Array<String>] commands withheld
      # @param granted [Array<String>] commands lifted for this agent
      # @param rebase [OpenLanes::Vcs::Refresh::Outcome, nil] a rebase stopped
      #   on conflicts, which this invocation resolves instead of working the plan
      # @param max_rejections [#call] `merge.max_rejections`, told to a reviewer
      # @param packet [String] a reviewer's {ReviewPacket}, already built
      # @param memory [String] the project's lessons for this agent, from
      #   {Memory.section}; empty with `--no-memory` or when none is for it
      # @param resume [String, nil] the session this round carries on, which
      #   decides how much of the journal it is sent ({JournalWindow})
      # @param brief [String] a section the caller adds, placed after the lessons
      def initialize(agent:, subject:, root:, profile:, round: 1, successor: nil, partners: [], control: nil,
        instructions: "", max_tokens: nil, fresh_budget: false, seconds: nil, denied: [], granted: [], rebase: nil,
        max_rejections: -> { Config.current.max_rejections }, packet: "", memory: "", resume: nil, brief: "")
        @memory = memory.to_s
        @brief = brief.to_s
        @rebase = rebase
        @resume = resume
        @packet = packet.to_s
        @max_rejections = max_rejections
        @agent = agent
        @subject = subject
        @root = root
        @profile = profile
        @round = round
        @successor = successor
        @partners = partners
        @control = control
        @instructions = instructions.to_s.strip
        @max_tokens = max_tokens
        @fresh_budget = fresh_budget
        @seconds = seconds
        @denied = denied
        @granted = granted
      end

      # @return [String]
      def to_s
        return resolution if @rebase

        # The packet goes first: it is the one part every reviewer of a round
        # shares byte for byte, so only ahead of each reviewer's own
        # definition can it be a prompt-cache prefix they have in common.
        @packet + <<~PROMPT
          #{agent.prompt}#{review_brief}

          ---

          ## This invocation

          Plan folder    : #{subject.feature.path}
          Plan number    : #{subject.feature.ordinal}
          Current state  : #{subject.status.emoji} #{subject.status.label}
          Repository root: #{root}

          #{"The folder's name is not currently justified: #{subject.violation}" if subject.violation}
          #{snapshot_note}
          #{operator_instructions}#{@memory}#{@brief}#{requirements_section}#{review_section}#{completion_section}#{suggestions_section}#{journal_section}#{ledger_section(agent, subject, round:, successor:)}#{budget_section}#{time_budget_section(agent)}#{control_section(control, agent, subject)}#{questions_section}#{mailbox_section(agent, subject, partners)}
          ## Boundary — enforced, not requested

          You may read anything, and write source, tests and the plan's own
          markdown.

          #{withheld_preamble(profile)}

          #{@denied.map { |c| "  #{c}" }.join("\n")}
          #{granted_section}
          The harness checks afterwards that HEAD has not moved, and a round that
          moved it is reported as a failure and rolled into the report. A prompt
          is a request; a check is a guarantee.

          Claim each directory or file before you write it, and release it when
          that write is done. Name yourself on every call, since `alock` would
          otherwise sign with a fingerprint your sub-agents share; give each
          sub-agent its own suffix, e.g. `AGENT_ID=#{agent.name}-schema`:

              AGENT_ID=#{agent.name} alock acquire <path> "<why>"
              AGENT_ID=#{agent.name} alock release <path>

          A refused `acquire` means another agent holds it: work on something
          else, never write it anyway. Before your closing signature, run
          `AGENT_ID=#{agent.name} alock release-all`.
        PROMPT
      end

      # A reviewer's cap and the findings the arbitrator struck (M6, M8):
      # staff-reviewer once hard-coded "2", and a struck finding raised again would
      # count a rejection the arbitrator already voided. staff-reviewer numbers from
      # F1 in every review, so a bare id would ban a different finding next
      # round: each is named with the review it came from and its heading.
      #
      # @return [String] empty for any agent outside the review phase
      def review_section
        return "" unless agent.phase.to_s == "review"

        struck = Plans::PlanState.for(subject.feature.path).rulings.flat_map { struck_findings(it) }.uniq
        <<~TEXT
          ## Rejection cap

          `merge.max_rejections` is #{review_cap}: sign `rejected N/#{review_cap}`, where N counts this rejection.
          You run as `#{profile}`: name that model, and the company that makes it, in your review's opening line.
          #{struck.empty? ? "No finding has been struck." : "Struck by the arbitrator, never to be raised again, whatever id it would carry now:\n#{struck.map { "- #{it}" }.join("\n")}"}

        TEXT
      end

      # The brief every reviewer shares (plan 031, D8): written once, in
      # `shared/review.md` beside the agent's own file, or the bundled one
      # where a project's agents carry none.
      #
      # @return [String] empty for any agent outside the review phase
      def review_brief
        return "" unless agent.phase.to_s == "review"

        path = [File.join(File.dirname(agent.path.to_s), *REVIEW_BRIEF), File.join(Agents::Registry::DEFAULT_DIR, *REVIEW_BRIEF)]
               .find { File.file?(it) }
        path ? "\n\n#{File.read(path, encoding: "UTF-8").strip}" : ""
      end

      # @param ruling [Hash] one entry of `state.json`'s `rulings`
      # @return [Array<String>] "F2 of review round 3: lib/a.rb:10 …"
      def struck_findings(ruling)
        headings = ruling.dig("findings", "headings") || {}
        Array(ruling.dig("findings", "struck")).map do |id|
          from = ruling["review"] ? "#{id} of review round #{ruling["review"]}" : "#{id} of the review struck at #{ruling["at"]}"
          headings[id] ? "#{from}: #{headings[id]}" : from
        end
      end

      # @return [Integer]
      def review_cap
        @max_rejections.call
      rescue Error
        Config::DEFAULT_MAX_REJECTIONS
      end

      # What an agent resolving a stopped rebase is told. Its own definition
      # comes first, for who it is and what it builds, and so its own
      # "a rebase stopped" section is read; everything after says this
      # invocation is not plan work. No ledger section: a signature here would
      # be read as this round's verdict on the plan, which it is not. No
      # lessons either, on purpose: they are about how to do plan work, and
      # resolving conflicts asks only that both sides' intent survive.
      #
      # @return [String]
      def resolution
        base = @rebase.base
        files = @rebase.files.map { "  #{it}" }.join("\n")
        denied = @denied.map { "  #{it}" }.join("\n")
        stop = "Your control file is #{control}. Read it between steps: STOP means stage what you resolved and end your turn now."
        <<~PROMPT
          #{agent.prompt}

          ---

          ## This invocation: resolve a stopped rebase, and nothing else

          Plan folder    : #{subject.feature.path}
          Plan number    : #{subject.feature.ordinal}
          Repository root: #{root}

          The harness rebased this plan's branch onto `#{base}`, so the plan builds
          on current code, and the rebase stopped on conflicts in:

          #{files}

          This is not plan work. Do not work your plan's units, do not sign the
          ledger, and do not write `blocked.md`: a conflict is never a question
          for a person. Do exactly this:

          1. Read what the branch is for (`spec.md` and `plan.md` in the plan
             folder), the commit being replayed (`git show REBASE_HEAD`), and what
             landed upstream (`git log --oneline -20 #{base}`).
          1. Resolve every conflict marker in the files above, keeping the intent
             of both sides. Where they genuinely contradict each other, favour what
             landed on `#{base}` and adapt the branch's change to it.
          1. Record each judgement call, one line per file, with its reason, under
             `## Rebase decisions` in the plan folder's `plan.md`, so a reviewer
             sees what was chosen and why.
          1. Run the tests that cover the files you changed.
          1. `git add` each file you resolved, then end your turn.

          Never run `git rebase` (`--continue`, `--skip`, `--abort`), `git commit`,
          or anything else that moves HEAD (`git reset`, `git switch`, `git merge`,
          `git cherry-pick`, `git checkout <branch>`). The harness continues the
          rebase after you end; if the next commit conflicts too, you are invoked
          again for it.

          If you cannot resolve a file, or the tests fail because of the merge and
          you cannot fix that, leave the file conflicted (`git checkout -m -- <path>`
          puts the markers back) and end your turn. The harness then hands the
          rebase on, or aborts it, which restores the branch exactly.

          #{stop if control}

          ## Boundary — enforced, not requested

          #{withheld_preamble(profile)}

          #{denied}

          The harness checks afterwards that HEAD has not moved. Claim each file
          before you write it, naming yourself:

              AGENT_ID=#{agent.name} alock acquire <path> "<why>"
              AGENT_ID=#{agent.name} alock release-all
        PROMPT
      end

      # What a compacted agent is told when its session is resumed (W28). Its
      # own instructions survive in the compacted summary; what it needs is
      # to know that the INTERRUPT it just obeyed is over, and that the
      # session it is in is the same one. No lessons section, on purpose: the
      # session's first prompt carried them, and the run's snapshot has not
      # changed since, so repeating them would only spend the budget twice.
      #
      # @return [String]
      def continuation
        plans_dir = File.dirname(subject.feature.path)
        <<~PROMPT
          Your context was just compacted at a person's request. This is the same
          session and the same round on plan #{subject.feature.ordinal}.

          The INTERRUPT you were sent was only to pause you for the compaction.
          It is over: do not end your turn because of it. Read your resume record,

              #{cli} state show --dir "#{plans_dir}" --plan #{subject.feature.ordinal} | jq '."last-known-state"."#{agent.name}"'

          then carry on from its exact next step, as your original instructions
          say, and sign your ledger when the work is done, as before. If you had
          already finished and signed Completed, end your turn now.

          #{"Your control file is still #{control}, now empty. Keep polling it between steps." if control}
        PROMPT
      end

      private

      attr_reader :agent, :subject, :root, :profile, :round, :successor, :partners, :control

      # In a worktree the repository root holds its own `.plans`, a snapshot
      # the publisher refreshes for the pull request. An agent that edited or
      # signed it would be writing to a copy the next publish throws away.
      #
      # @return [String, nil]
      def snapshot_note
        return nil if File.expand_path(subject.feature.path).start_with?("#{File.expand_path(root)}/")

        "The plan lives only at the plan folder above. Any `.plans` under the repository root is a\n" \
          "snapshot the harness overwrites when it publishes: never read the plan from it or write to it."
      end

      # Only a CLI that actually refuses the commands may be described as
      # refusing them.
      #
      # @param profile [OpenLanes::Agents::Profile]
      # @return [String]
      def withheld_preamble(profile)
        if profile.adapter.enforces_tool_denial?
          "These are withheld from you, not merely discouraged — `#{profile.adapter.executable}` is\n" \
            "invoked with them disallowed:"
        else
          "You must not run these. `#{profile.adapter.executable}` cannot withhold them, so the\n" \
            "check below is what catches a run that does:"
        end
      end

      # The one paragraph every agent gets, identically, about the ledger. It
      # lives here rather than in seven definition files so the wording cannot
      # drift between agents, and so the names, the round and the successor are
      # the harness's facts rather than the agent's guesses.
      #
      # @param agent [OpenLanes::Agents::Agent]
      # @param subject [OpenLanes::Plans::Subject]
      # @param round [Integer]
      # @param successor [String, nil]
      # @return [String]
      def ledger_section(agent, subject, round:, successor:)
        sign = "#{cli} state sign --dir \"#{File.dirname(subject.feature.path)}\" --plan #{subject.feature.ordinal} " \
               "--agent #{agent.name} --round #{round}"
        handoff = successor ? " --next #{successor}" : ""
        <<~SECTION

          ## The ledger - sign at the start and at the end

          You sign this plan's `state.json`, through the command below. Never
          edit `state.json` by hand: the command takes a lock, so you and an
          agent working beside you cannot overwrite each other. Run it by the
          path given, not as a bare `openlanes`: the one on your PATH may be an
          older release without these commands, and wherever your instructions
          say `openlanes`, they mean `#{cli}`. Before you do any work:

              #{sign} --status Started

          When you finish:

              #{sign} --status Completed#{handoff}

          Sign `Completed` only if your assignment is genuinely done. Otherwise
          #{ledger_otherwise} The harness
          renames the plan folder and starts the next agent from these
          signatures; you never rename the folder yourself.
        SECTION
      end

      # `Blocked` is only a real move from {Plans::StateMachine::BLOCKABLE}.
      # Offering it to a reviewer or the verifier was a signature the machine
      # then refused, which stranded the plan (issue 297).
      #
      # @return [String]
      def ledger_otherwise
        if blockable?
          <<~LINE.chomp
            use `--status "Almost completed"`, `Interrupted` or `Blocked`, with no
            `--next`. Where your instructions say to sign `Blocked, round N
            (technical)` or `Completed, round N (great)`, pass the words in
            parentheses as `--note technical` or `--note great`.
          LINE
        else
          <<~LINE.chomp
            use `--status "Almost completed"` or `Interrupted`, with no
            `--next`. Where your instructions say to sign `Completed, round N
            (great)`, pass the words in parentheses as `--note great`.
          LINE
        end
      end

      # @return [Boolean] whether this plan's state can become ⭕
      def blockable? = Plans::StateMachine.edge?(subject.status.key, :blocked)

      # The journal (M2): how to keep it, and what it already holds. Said to
      # every agent, identically, for the same reason as the ledger. What it
      # holds is put here by the harness, not left for the agent to look up,
      # so reading it is enforced rather than requested. A resumed session
      # known to hold the earlier entries gets {#journal_since} instead; one
      # that may have compacted the round that wrote them gets all of this.
      #
      # @return [String]
      def journal_section
        window = journal_window
        return journal_since(window) if window&.resumed?

        <<~SECTION

          ## Your journal - record as you go, read before you start

          Keep a journal of this plan, for yourself in later rounds. Record each
          of these the moment it happens, not at the end, so a round that is
          killed still leaves everything you printed:

            todo      work you have found that still needs doing
            done      work you have finished
            decision  a choice you made, and why
            question  something you stopped to ask a person
            override  a decision that overturns an earlier entry, with its number
            note      anything else you must not forget

          Write nothing to a file and run no command for it. Print each entry in
          your reply, as one line of JSON on a line of its own; the harness reads
          your output and keeps it in `state.json`:

              #{Plans::Journal.line("decision", "Store money as integer cents, as the API already does")}
              #{Plans::Journal.line("override", "Store money as BigDecimal: the spec's B1 answer needs fractions", overrides: 3)}

          Entries are numbered from 1 across all your rounds on this plan, as
          listed below, and a later entry wins over an earlier one. Keep each to
          one line under #{Plans::Journal::TEXT_LIMIT} characters.
          #{journal_so_far}
        SECTION
      end

      # @return [OpenLanes::Execution::JournalWindow, nil] nil when
      #   state.json cannot be read, which {#journal_so_far} then says
      def journal_window
        JournalWindow.for(Plans::PlanState.for(subject.feature.path), agent: agent.name, resume: @resume)
      rescue OpenLanes::Error
        nil
      end

      # The journal section of a round that resumes a session already holding
      # the instructions and the entries up to +window.since+: one line in
      # place of the instructions, and only the entries written since.
      #
      # @param window [OpenLanes::Execution::JournalWindow]
      # @return [String]
      def journal_since(window)
        shown = window.entries.last(JOURNAL_LIMIT)
        cut = window.entries.size - shown.size
        held = window.since.zero? ? "your journal, empty so far" : "your journal and its entries 1 to #{window.since}"
        added = if shown.empty?
                  "Nothing has been added to it since."
                else
                  "Added since, #{cut.zero? ? "all" : "the newest #{shown.size}"} of it:\n" \
                    "#{journal_lines(shown, window.numbered).join("\n")}#{"\n#{journal_omitted(cut)}" if cut.positive?}"
                end
        <<~SECTION

          ## Your journal - carry on

          This session already holds how to keep #{held}: keep printing each entry as one line of JSON, as before; the next is number #{window.total + 1}.
          #{added}
        SECTION
      end

      # @return [String]
      def journal_so_far
        numbered = JournalWindow.for(Plans::PlanState.for(subject.feature.path), agent: agent.name).numbered
        return "\nYour journal on this plan is empty: this is your first round to keep one.\n" if numbered.empty?

        shown = numbered.last(JOURNAL_LIMIT)
        cut = numbered.size - shown.size
        lines = journal_lines(shown, numbered)
        "\nRead your journal so far before you do anything else. Do not redo what it says is done;\n" \
          "check the files it names rather than taking it on trust.\n#{lines.join("\n")}\n#{journal_omitted(cut) if cut.positive?}"
      rescue OpenLanes::Error
        "\nYour journal could not be read: state.json is not valid JSON.\n"
      end

      # Said wherever the prompt carries fewer entries than it should, on a
      # fresh start and on a resume alike: on a resume the entries cut are
      # ones the session has never been sent, so they need the pointer most.
      #
      # @param cut [Integer] entries left out, at least one
      # @return [String]
      def journal_omitted(cut)
        "\n#{cut} earlier entr#{cut == 1 ? "y is" : "ies are"} not shown; read them with\n\n    " \
          "#{cli} state show --dir \"#{File.dirname(subject.feature.path)}\" --plan #{subject.feature.ordinal} " \
          "| jq '.memory.\"#{agent.name}\"'\n"
      end

      # The entries of +shown+ under a heading per journal round, each marked
      # when a later entry anywhere in the journal overturned it.
      #
      # @param shown [Array] of {JournalWindow#numbered}
      # @param numbered [Array] the whole journal, for the overrides
      # @return [Array<String>]
      def journal_lines(shown, numbered)
        overridden = numbered.each_with_object({}) { |(_, n, e), map| map[e.overrides] = n if e.overrides }
        shown.chunk_while { |a, b| a.first.equal?(b.first) }.flat_map do |group|
          round = group.first.first
          ["", "  Journal round #{round.number}#{" (#{round.state})" if round.state}:",
           *group.map { |_, n, e| "    #{n}. #{journal_line(e)}#{"  (overridden by #{overridden[n]})" if overridden[n]}" }]
        end
      end

      # @param entry [OpenLanes::Plans::Journal::Entry]
      # @return [String]
      def journal_line(entry)
        label = case entry.kind
                when "override" then entry.overrides ? "override of #{entry.overrides}" : "override"
                when "question" then entry.ref ? "question #{entry.ref}" : "question"
                else entry.kind
                end
        answer = entry.answer ? " -> answered: #{entry.answer}" : ""
        "[#{label}] #{entry.text}#{answer}"
      end

      # The section `run --max-tokens` adds. Stating the number is what lets
      # the agent finish before it, rather than discovering the cap by dying
      # on it with half a file written.
      #
      # @return [String]
      def budget_section
        return "" unless @max_tokens&.positive?

        "\n## Token budget — #{@max_tokens} tokens, enforced\n\n" \
          "This invocation is aborted once its total spend (#{spend}, " \
          "sub-agents included) crosses #{@max_tokens} tokens. Budget the work: " \
          "plan what fits, write results to disk as you go, and finish — or " \
          "write a handoff note into the plan folder — before the meter runs " \
          "out. Anything unwritten at the cap is lost.\n"
      end

      # @return [String] the executable, quoted for a shell
      def cli = Shellwords.escape(EXECUTABLE)

      # @return [String] what the budget counts
      def spend = @fresh_budget ? "new input plus output; cache reads are free" : "input plus output"

      # The section describing the advisory clock this invocation runs against,
      # stated in the prompt so an agent can pace itself. The number is
      # whatever {#timeout_for} will actually enforce, so the prompt and the
      # clock can never disagree — an agent whose prose names its own figure
      # goes stale the first time someone passes `--timeout`, and stale is
      # worse than silent.
      #
      # @param agent [OpenLanes::Agents::Agent]
      # @return [String]
      def time_budget_section(agent)
        seconds = @seconds
        return "" unless seconds&.positive?

        minutes = (seconds / 60.0).round
        "\n## Time budget - #{seconds} seconds\n\n" \
          "You have about #{minutes} minute#{"s" unless minutes == 1} of wall clock. The control " \
          "file below tells you how it is going: `WARN: 10 minutes left`, `WARN: 5 minutes left`, " \
          "`WRAP_UP: 1 minute left, write to disk now`, then `STOP`. Sixty seconds after STOP " \
          "the process is killed, and anything unwritten is lost. Write each result to disk as " \
          "you reach it, and sign your closing ledger entry before anything else once you see " \
          "WRAP_UP.#{concurrency_advice(agent)}\n"
      end

      # Only worth saying to an agent that can actually do it. Telling an agent
      # without `Task` to parallelise is telling it to feel bad about a tool it
      # was not given.
      #
      # @param agent [OpenLanes::Agents::Agent]
      # @return [String]
      def concurrency_advice(agent)
        return "" unless agent.allowed_tools.include?("Task")

        " Where the work divides into parts that do not read each other's output, run them " \
          "as one wave of concurrent sub-agents rather than in series: the wave costs one " \
          "part's wall clock, and the series costs the sum of all of them."
      end

      # Two agents on one plan are two processes. Naming the partner and the
      # exact commands is what replaced guessing the partner's session from
      # every Claude session on the machine.
      #
      # @param agent [OpenLanes::Agents::Agent]
      # @param subject [OpenLanes::Plans::Subject]
      # @param partners [Array<OpenLanes::Agents::Agent>]
      # @return [String]
      def mailbox_section(agent, subject, partners)
        return "" if partners.empty?

        plans_dir = File.dirname(subject.feature.path)
        plan = subject.feature.ordinal
        names = partners.map { |p| "`#{p.name}`" }
        who = names.size == 1 ? "Your partner on this plan is #{names.first}" : "Your partners on this plan are #{names.join(" and ")}"

        <<~SECTION

          ## Mailbox - poll it between steps

          #{who}. You share one worktree and one branch, but not a process, so
          the only way to reach each other is the plan's mailbox, kept in the
          plan's `state.json`. Use the commands; never edit the file by hand.

          Read it before each significant step and whenever you finish a unit:

              #{cli} mail read --dir "#{plans_dir}" --plan #{plan} --for #{agent.name}

          Pass `--after N`, with the number of the last message you have read,
          to see only what is new. Right after reading a message addressed to
          you, ack it by its number, so the page stops warning that it is
          unread:

              #{cli} mail ack --dir "#{plans_dir}" --plan #{plan} --for #{agent.name} N

          Write to it when you land an interface your
          partner is waiting on, when you amend the contract, when you need
          something from their half, and when you finish:

              #{cli} mail send --dir "#{plans_dir}" --plan #{plan} --from #{agent.name} --to #{partners.first.name} "what you need them to know"

          Every message is appended with a number and a timestamp and never
          edited, so a person can read the exchange after the round. A question
          your partner has not answered within a few steps is not a reason to
          stop: write your assumption into contract.md and carry on.
        SECTION
      end

      # The section a control file adds. Present on every invocation, because
      # the advisory clock writes into it whether or not anyone is watching.
      #
      # INTERRUPT is what makes a restart after Ctrl-C safe: the agent that
      # was cut off leaves a resume record (`state resume`, plan 003) for
      # whoever picks the plan up, and every agent is told to read it first,
      # so the next run resumes from it rather than redoing work already on
      # disk. A record, not a mail: fixed fields the next round can act on,
      # and the harness writes one itself when the agent could not.
      #
      # @param control [String, nil]
      # @param agent [OpenLanes::Agents::Agent]
      # @param subject [OpenLanes::Plans::Subject]
      # @return [String]
      def control_section(control, agent, subject)
        return "" if control.nil?

        plans_dir = File.dirname(subject.feature.path)
        plan = subject.feature.ordinal
        <<~SECTION

          ## Control file — poll it between steps

              #{control}

          Read this file before each significant step. Empty means carry on.
          A line starting WARN: tells you how much time is left. WRAP_UP: means
          finish the essential remainder now. STOP means write what you have,
          sign your ledger entry, and end your turn.

          A line starting ESTIMATE: means your time is nearly out and the
          harness wants to give you more without waking a person. Do not stop
          and do not wrap up: say how many more minutes the work needs, and
          what for, then carry on at once.

              #{cli} state estimate --dir "#{plans_dir}" --plan #{plan} --agent #{agent.name} --minutes 20 --why "two units left: B3 and its specs"

          Be honest rather than modest: #{(agent.extension_cap / 60.0).round} minutes or less is
          granted as asked, more is put to the arbitrator, and nothing is
          granted twice. The file says `WARN: N minutes left, time was
          extended` once the time is yours; until it does, keep working.

          PAUSE means the run lost touch with the machines it shares work with.
          Finish the write you are in, start nothing new, and wait: reread this
          file every thirty seconds until it says anything other than PAUSE.
          Your time does not run while you wait. RESUME means carry on from
          where you paused.

          HOLD means a person wants to say something to you. Finish the write
          you are in, then read your mail and wait for their next message
          before you do anything else; check every thirty seconds:

              #{cli} mail read --dir "#{plans_dir}" --plan #{plan} --for #{agent.name}

          INTERRUPT means the operator pressed Ctrl-C and the run will be started
          again later. Start nothing new. Finish the write you are in the middle
          of, so no file is left half-written, then leave a resume record for
          whoever runs next — most likely you — saying what is done, what is
          not, the exact next step and the files you touched:

              #{cli} state resume --dir "#{plans_dir}" --plan #{plan} --agent #{agent.name} --round #{round} --done "A,B" --remaining "C" --next-step "..." --files "x.rb,y.rb"

          Then sign `--status Interrupted`, with no `--next`, and
          end your turn.

          Before you start, check for such a record from an earlier run, and
          read your mail, where a person may have left a RESUME note:

              #{cli} state show --dir "#{plans_dir}" --plan #{plan} | jq '."last-known-state"."#{agent.name}"'
              #{cli} mail read --dir "#{plans_dir}" --plan #{plan} --for #{agent.name}

          If there is a record, continue from its next step and do not redo what
          it says is done; check the files it names rather than taking it on
          trust. A record whose source is "harness" was written for you after
          you were stopped: it holds only what the harness saw.
        SECTION
      end

      # How to write a question in `blocked.md` so a person can answer it
      # with one click (D3): context, then lettered options, one recommended.
      # The page draws a button per option and always adds a text box, so an
      # agent that writes the shape gets buttons, and one that does not gets
      # only the box. Said once here, for every agent that writes
      # `blocked.md`, rather than in each definition, so the shape cannot
      # drift between them. {Plans::Choices} reads it, and still reads the
      # W30 yes/no mark in files written before.
      #
      # It also says a question stands alone. An agent mid-plan writes "B1 is
      # applied" and "A13 builds on it" as if the reader shared its journal;
      # the person meets the card cold and answers "what is B1?", which the
      # broker cannot fold, so the plan stays blocked on its own shorthand.
      #
      # @return [String] empty for an agent whose definition never mentions
      #   `blocked.md`, and for the agent that drains it
      def questions_section
        return "" unless agent.prompt.include?("blocked.md") && !agent.handles.include?(:blocked)

        <<~SECTION

          ## Questions in blocked.md: context, then lettered options

          Write every question for a person in one shape: a short context
          paragraph saying what you need decided and why, then the options,
          each on its own line, lettered `a)`, `b)`, `c)`, with exactly one
          marked `(Recommended)`:

              ## B2 Where the second machine comes from

              The chat spec needs someone on the other end, and steps 2 to 4 wait on it.

              a) A second demo process on another port, started by just web-e2e. (Recommended)
              b) The demo answers its own invites. Fewer processes, but the test covers a fake.
              c) Narrow the spec to steps 1 and 5 and cover the rest in the Ruby suite.

          The person reads each question alone, on a card, days later, with
          none of your context: not the plan, not your journal, not the other
          questions. So the heading and the context must make sense to someone
          who has read nothing else:

          - The heading names the decision in plain words, not a label.
          - The context says what the plan is building, what you found, and
            what stops until this is decided.
          - Never point at something by its label alone. `B1`, `A9`, `D2`,
            `U3` and "the earlier answer" mean nothing on the card, and one
            label often means two things in one plan. Say what it is, in
            words, every time: not "B1 is applied", but "The suite now
            ignores this checkout's `.openlanes/config.yml`, as you decided earlier".
          - Each option says what happens if it is picked.

          A yes/no question is `a) yes` and `b) no`. Do not add an option for
          "something else": the page always offers "Type something instead".

          The person answers with a button, and the answer reaches you as the
          letter and the option, e.g. `b) The demo answers its own invites. …`,
          or as the bare word `yes` or `no`; anything else is their own words.
          A question with no sensible options is a context paragraph alone, and
          gets a text box.
        SECTION
      end

      # How the spec's author says the task is finished, and how to tell. The
      # harness copies both into plan.md after the planner signs; saying so
      # here keeps a planner from burying them in a paraphrase, and gives the
      # builder and the reviewer the same two lists to hold the work to.
      #
      # @return [String] empty when the spec says neither
      def completion_section
        spec = Plans::Spec.for(subject)
        return "" if spec.completed_when.empty? && spec.how_to_test.empty?

        lists = [["The task is finished when", spec.completed_when], ["How to test it", spec.how_to_test]]
        body = lists.reject { |_, items| items.empty? }.map do |title, items|
          "#{title}:\n\n#{items.map { Plans::Spec.list_item(it) }.join("\n")}\n"
        end

        "\n## Completion criteria — from the spec's author\n\n" \
          "Do not sign Completed until the first list holds, and run each check in the second. " \
          "If you write plan.md, copy both lists into it verbatim, under `## Task completed when` and " \
          "`#{Lifecycle::Completion::HOW_TO_TEST}`; the harness adds them if you do not. A reviewer rejects work that fails a check.\n\n" \
          "#{body.join("\n")}"
      end

      # What the spec's author requires, if they said. The opposite of
      # {#suggestions_section}: an agent that weighs a requirement against its
      # own taste will sometimes decide against it, so this states that there
      # is nothing to weigh, and gives it the one honest way out, which is to
      # stop and say so. A reviewer is told to hold the work to them.
      #
      # {Checks} appends the one requirement no spec states: the suite and the
      # linters pass. It goes last, after the author's own.
      #
      # @return [String] empty when the spec requires nothing and the agent
      #   changes no code
      def requirements_section
        requirements = Plans::Spec.for(subject).requirements
        requirements += [Checks.requirement(root)] if Checks.apply_to?(agent)
        return "" if requirements.empty?

        "\n## Implementation requirements\n\n" \
          "These are requirements, not suggestions. Do exactly what each one says; do not substitute, " \
          "weaken or reinterpret one, and do not decide you know better. #{requirements_way_out}" \
          "A reviewer rejects work that does not meet them.\n\n" \
          "#{requirements.map { |item| "- #{item}" }.join("\n")}\n"
      end

      # Status validation will not accept a Blocked signature without a
      # `## B<n>` in `blocked.md`. Telling the agent to write the reason "in
      # the document you own" produced exactly that refused signature.
      #
      # @return [String]
      def requirements_way_out
        return "" unless blockable?

        "If you cannot meet one, stop and write `blocked.md` with a `## B1` question " \
          "naming which requirement and why, then sign Blocked with `--note technical`. "
      end

      # What the spec's author would build it with, if they said. Labelled as
      # a suggestion in so many words, because an agent handed a language and
      # a library list as an order will follow it into a dead end rather than
      # say the route is wrong; handed as advice, it can take a better one and
      # write the reason in the document it owns. The signature note is
      # read by the harness for keywords, so it is no place for prose.
      #
      # @return [String] empty when the spec suggests nothing
      def suggestions_section
        suggestions = Plans::Spec.for(subject).suggestions
        return "" if suggestions.empty?

        "\n## Implementation suggestions — from the spec's author\n\n" \
          "These are suggestions, not requirements: a language, libraries, an approach the author " \
          "had in mind. Prefer them when they fit. If you find a better route, take it and write why " \
          "in the document you own, not in the signature note.\n\n#{suggestions.map { |item| "- #{item}" }.join("\n")}\n"
      end

      # The section `run --prompt` adds, labelled as coming from the person who
      # started the run so the agent can tell a one-off steer from its own
      # standing definition.
      #
      # @return [String]
      def operator_instructions
        return "" if @instructions.empty?

        "\n## Operator instructions — this invocation only\n\n#{@instructions}\n"
      end

      # Spelled out in the prompt as well as withheld at the tool layer, because
      # an agent that does not know it has been granted something does not use
      # it — and `staff-reviewer` silently never approving anything looks
      # exactly like `staff-reviewer` approving nothing worth approving.
      #
      # @return [String]
      def granted_section
        return "" if @granted.empty?

        "\nYou may run these, which most agents may not:\n\n#{@granted.map { |c| "  #{c}" }.join("\n")}\n"
      end
    end
  end
end
