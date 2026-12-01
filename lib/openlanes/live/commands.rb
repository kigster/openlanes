# frozen_string_literal: true

require "json"
require "yaml"

module OpenLanes
  module Live
    # The engine's side of the command stream (W13). Called at the top of
    # every tick, on the loop thread, it reads what the page sent through the
    # `engine` consumer group, applies each command to the dispatcher, and
    # answers it.
    #
    # Delivery is at least once: a command is acknowledged only after it has
    # been applied, in the same `MULTI` that records its reply in `done` and
    # appends it to `replies`. A command whose id is already in `done` was
    # applied before the engine died, so it is acknowledged and its first
    # reply sent again, and nothing is applied twice.
    #
    # Each kind is one method, named in {HANDLERS}. A handler raises
    # {Refusal} with the reason a person will read; anything it returns is
    # a reason to show beside "done".
    class Commands
      # A command the engine will not apply, with the reason why.
      class Refusal < StandardError; end

      # Commands read per tick, so a flood cannot hold the loop.
      BATCH = 50

      # Seconds between sweeps of `done` for entries older than a day.
      SWEEP_EVERY = 600

      # Command kind to the method that applies it.
      HANDLERS = {
        "answer"            => :answer,
        "hold_blocked"      => :hold_blocked,
        "release_hold"      => :release_hold,
        "resume"            => :resume,
        "discard"           => :discard,
        "message"           => :message,
        "hold"              => :signal,
        "wrap_up"           => :signal,
        "compact"           => :compact,
        "stop"              => :signal,
        "stop_all"          => :stop_all,
        "set_model"         => :set_model,
        "switch_model"      => :switch_model,
        "add_plan"          => :add_plan,
        "create_plans"      => :create_plans,
        "respond"           => :respond,
        "pause_discuss"     => :pause_discuss,
        "confirm_interview" => :confirm_interview,
        "resume_anyway"     => :resume_anyway,
        "stop_plan"         => :stop_plan,
        "restart_plan"      => :restart_plan,
        "set_concurrency"   => :set_concurrency,
        "set_chime"         => :set_chime,
        "extend_time"       => :extend_time,
        "rule_finding"      => :rule_finding,
        "restart_web"       => :restart_web
      }.freeze

      # The most seconds one `extend_time` adds: the largest grant
      # {Engine::Extensions} offers when an agent asks for more time.
      MAX_EXTENSION = Engine::Extensions::CHOICES.values.flatten.map(&:seconds).max

      # How long "Resume anyway" lifts a 💣's halt.
      RESUME_FOR = 24 * 3600

      # Plans a person may not add to a run: there is nothing left to do.
      FINISHED = Snapshot::FINISHED

      # The copilot turn that answers a slash command: `"<id>.1"`, the turn
      # the page's "reading" waits for. {Web::Demo} writes the same one, so
      # the demo's copilot ends its wait as the engine's does.
      #
      # @param reply [OpenLanes::Live::Reply]
      # @return [OpenLanes::Live::Copilot::Turn]
      def self.echo_turn(reply)
        Copilot::Turn.new(id: "#{reply.id}.1",
          from: "copilot",
          kind: "text",
          text: [reply.status, reply.reason].compact.join(": "),
          at: reply.at)
      end

      # @param value [Object] the payload's `seconds`
      # @return [Integer] within 1 and {MAX_EXTENSION}
      # @raise [Refusal]
      def self.seconds!(value)
        return value if value.is_a?(Integer) && value.between?(1, MAX_EXTENSION)

        raise Refusal, "seconds must be a whole number from 1 to #{MAX_EXTENSION}, not #{value.inspect}"
      end

      # The finding a `rule_finding` names, once its verdict is one a person
      # may give. {Web::DemoBoard} asks the same question of its own list.
      #
      # @param findings [Array<OpenLanes::Plans::Findings::Finding>]
      # @param command [OpenLanes::Live::Command] a `rule_finding`
      # @return [OpenLanes::Plans::Findings::Finding] the one it names
      # @raise [Refusal] for an unknown verdict or finding
      def self.finding!(findings, command)
        Plans::Findings.verdict!(command["verdict"])
        Plans::Findings.find!(findings, command["finding"], plan: command.plan)
      rescue Plans::Findings::UnknownVerdict, Plans::Findings::NotFound => e
        raise Refusal, e.message
      end

      # The reply to more time on a clock, true to the seconds granted: a
      # grant under a minute says seconds, one that is not whole minutes says
      # so, rather than rounding 90 seconds down to "1 more minutes".
      #
      # @param agent [String]
      # @param seconds [Integer]
      # @return [String] e.g. "backend-coder has 10 more minutes"
      def self.more_time(agent, seconds)
        amount = if seconds < 60 then "#{seconds} more second#{"s" unless seconds == 1}"
                 elsif (seconds % 60).zero? then "#{seconds / 60} more minute#{"s" unless seconds == 60}"
                 else "#{format("%g", (seconds / 60.0).round(1))} more minutes"
                 end
        "#{agent} has #{amount}"
      end

      # @param store [OpenLanes::Live::Store, OpenLanes::Live::MemoryStore]
      # @param keys [OpenLanes::Live::Keys]
      # @param node [OpenLanes::Live::Node]
      # @param run_state [OpenLanes::Live::RunState]
      # @param record [OpenLanes::Live::RunRecord, nil] writes the run state
      #   in the same `MULTI` as each reply
      # @param claims [OpenLanes::Live::Claims, nil]
      # @param clock [Proc] wall time
      # @param restart_web [#call, nil] root in; the supervisor's pid once
      #   asked to restart the control room, nil when none runs
      # @param root [String] the project root: where this process is, since
      #   every project command moves there before it runs. Never the
      #   parent of the plans directory, which `-D docs/plans` puts a level
      #   down: `/restart-web` then looked for the supervisor's PID file
      #   under `docs/tmp/pids` and always found none (issue 253).
      def initialize(store:, keys:, node:, run_state: RunState.new, record: nil, claims: nil, clock: -> { Time.now },
        restart_web: nil, root: Dir.pwd)
        @store = store
        @keys = keys
        @node = node
        @run_state = run_state
        @record = record
        @claims = claims
        @clock = clock
        @restart_web = restart_web || Supervision.method(:restart_web)
        @root = root
        @ready = false
        @swept_at = nil
        @pending = {}
      end

      # Apply everything waiting: this consumer's unacknowledged commands
      # first, which a previous engine read and died on, then new ones.
      #
      # @param dispatcher [OpenLanes::Engine::Dispatcher]
      # @return [Array<OpenLanes::Live::Reply>] what was answered
      def call(dispatcher)
        prepare
        replies = collect
        entries = read("0").reject { @pending.key?(it.id) }
        entries += read(">") if entries.size < BATCH
        replies += entries.filter_map { |entry| handle(entry, dispatcher) }
        # Whatever a command changed is acted on this tick, not at the end
        # of an idle run's rescan interval.
        dispatcher.wake! unless entries.empty? && replies.empty?
        sweep
        replies
      rescue Unavailable => e
        UI.log("commands not read: #{e.message}")
        []
      end

      # @return [Proc] for {Engine::Dispatcher#before_tick}
      def to_proc = method(:call).to_proc

      private

      # @return [void]
      def prepare
        return if @ready

        @store.xgroup_create(@keys.commands, Keys::GROUP, from: "0")
        @ready = true
      end

      # A group that went with a Redis restarted empty is made again, and
      # the read tried once more; that it vanished once is no reason to stop
      # the engine, as it did (#59).
      #
      # @param id [String] "0" for this consumer's pending, ">" for new
      # @return [Array<OpenLanes::Live::Store::Entry>]
      def read(id)
        @store.xreadgroup(@keys.commands, Keys::GROUP, @node.name, id:, count: BATCH)
      rescue GroupMissing
        @ready = false
        prepare
        @store.xreadgroup(@keys.commands, Keys::GROUP, @node.name, id:, count: BATCH)
      end

      # Answer the commands whose work finished since the last tick. A
      # command still at work is neither answered nor acknowledged, so an
      # engine that dies meanwhile gets it again.
      #
      # @return [Array<OpenLanes::Live::Reply>]
      def collect
        @pending.select { |_, (_, _, work)| work.finished? }.map do |entry_id, (entry, id, work)|
          @pending.delete(entry_id)
          reply(entry, id, work.status, work.reason)
        end
      end

      # @param entry [OpenLanes::Live::Store::Entry]
      # @param dispatcher [OpenLanes::Engine::Dispatcher]
      # @return [OpenLanes::Live::Reply, nil] nil while the command is still at work
      def handle(entry, dispatcher)
        command = Command.parse(entry.fields["json"].to_s)
        if (first = @store.hget(@keys.done, command.id))
          return answer_again(entry, first)
        end

        # Said on the terminal and in the log: what a person asked for from
        # the page is part of the run's story, beside what the agents did.
        UI.log("from the page: #{command.kind.tr("_", " ")}", **{ plan: command.plan, agent: command.agent }.compact)
        status, reason = apply(command, dispatcher)
        return reply(entry, command.id, status, reason, echo: command.payload["source"] == "copilot") unless status == :pending

        @pending[entry.id] = [entry, command.id, reason]
        nil
      rescue Command::Invalid => e
        reply(entry, invalid_id(entry), "refused", e.message)
      end

      # @return [Array(String, String)] status and reason, or `:pending` and
      #   the work still under way
      def apply(command, dispatcher)
        reason = send(HANDLERS.fetch(command.kind), command, dispatcher)
        return [:pending, reason] if reason.respond_to?(:finished?)

        ["done", reason.is_a?(String) ? reason : nil]
      rescue Refusal, OpenLanes::Error => e
        ["refused", e.message]
      rescue StandardError => e
        UI.log("#{command.kind} failed: #{e.class}: #{e.message}", plan: command.plan)
        ["refused", "#{command.kind} failed: #{e.message}"]
      end

      # A command the copilot sent (a slash command, plan 020.00) is also
      # answered in the conversation, as turn `"<id>.1"`: that is the turn the
      # page's "reading" waits for, and the conversation keeps the outcome.
      # It is written in the same `MULTI`, so a redelivery, which
      # {#answer_again} handles, can never write it twice.
      #
      # @param echo [Boolean] whether to answer in the copilot stream too
      # @return [OpenLanes::Live::Reply]
      def reply(entry, id, status, reason, echo: false)
        reply = Reply.new(id:, status:, reason:, at: @clock.call)
        json = reply.to_json
        turn = Commands.echo_turn(reply) if echo
        EventBus.for(@store).transaction do |tx|
          tx.hset(@keys.done, id, json)
          tx.append(@keys.replies, { json: }, maxlen: Keys::REPLIES_LENGTH)
          tx.append(@keys.copilot, { json: turn.to_json }, maxlen: Keys::COPILOT_LENGTH) if turn
          tx.xack(@keys.commands, Keys::GROUP, entry.id)
          @record&.write(tx)
        end
        News.publish(store: @store, keys: @keys, kind: "reply")
        reply
      end

      # @return [OpenLanes::Live::Reply] the first reply, sent again
      def answer_again(entry, first)
        EventBus.for(@store).transaction do |tx|
          tx.append(@keys.replies, { json: first }, maxlen: Keys::REPLIES_LENGTH)
          tx.xack(@keys.commands, Keys::GROUP, entry.id)
        end
        News.publish(store: @store, keys: @keys, kind: "reply")
        data = JSON.parse(first)
        Reply.new(id: data["id"], status: data["status"], reason: data["reason"], at: Time.iso8601(data["at"]))
      end

      # A command too malformed to carry an id is answered under its stream
      # entry's id, so the reply still lands somewhere a person can see.
      #
      # @return [String]
      def invalid_id(entry)
        id = JSON.parse(entry.fields["json"].to_s)["id"].to_s
        id.match?(Command::ID) ? id : entry.id
      rescue JSON::ParserError, TypeError, NoMethodError
        entry.id
      end

      # Forget replies older than {Keys::DONE_TTL}; a command redelivered a
      # day late has bigger problems than being applied twice.
      #
      # @return [void]
      def sweep
        now = @clock.call
        return if @swept_at && now - @swept_at < SWEEP_EVERY

        @swept_at = now
        stale = @store.hgetall(@keys.done).reject { |_, json| (at = reply_time(json)) && now - at <= Keys::DONE_TTL }
        @store.hdel(@keys.done, *stale.keys)
      end

      # @param json [String] a reply in `done`
      # @return [Time, nil] when it was answered; nil for an entry nothing can
      #   read, which the sweep removes rather than letting it stop the sweep
      def reply_time(json)
        Time.iso8601(JSON.parse(json).fetch("at"))
      rescue JSON::ParserError, ArgumentError, TypeError, KeyError, NoMethodError
        nil
      end

      # ---- questions --------------------------------------------------------

      # `## A<n>` under the question, signed, for `unblocker` to fold in
      # (W10). The dispatcher hands the plan to the broker once every
      # question has an answer, and the plan leaves ⭕ when the file is
      # drained. The answer carries the command's id in a comment, so a
      # command applied again after a crash finds it and writes nothing.
      #
      # @return [String, nil]
      def answer(command, dispatcher)
        return extension(command, dispatcher) if command["question"].to_s.match?(/\AX\d+\z/i)
        return quality(command, dispatcher) if command["question"].to_s.casecmp?(Engine::QualityQuestion::NAME)
        return cycle(command, dispatcher) if command["question"].to_s.casecmp?(Engine::CycleQuestion::NAME)

        subject, question = question!(command, dispatcher)
        return nil if File.read(File.join(subject.feature.path, "blocked.md")).include?(marker(command))
        return "B#{question.number} already has an answer waiting" if question.answered

        write_answer(subject, question, command, dispatcher)
      end

      # @return [nil]
      def write_answer(subject, question, command, dispatcher)
        path = File.join(subject.feature.path, "blocked.md")
        File.open(path, "a") do |file|
          file.write("\n## A#{question.number}\n\n#{command["text"]}\n\n" \
                     "Answered by #{@node.user} on #{@clock.call.strftime("%Y-%m-%d")}\n#{marker(command)}\n")
        end
        @run_state.hold_question(question_id(subject, question), held: false)
        # The question has its answer, so a conversation about it is over,
        # whichever way the answer came: left open, its decision stayed
        # confirmable after the plan blocked again with a new B1 (issue 252).
        Interview.new(store: @store, keys: @keys, plan: command.plan, number: question.number).close
        dispatcher.wake!
        nil
      end

      # The decision a person confirmed at the end of the unblocker's
      # interview (plan 068), written as the answer to that question in
      # exactly the form {#answer} writes, so the drain folds it unchanged.
      # The interview is closed after: the question is answered, and a
      # second confirm, or one after a button answer, is refused. So is one
      # about a question that has since been drained and asked anew.
      #
      # @return [String, nil]
      def confirm_interview(command, dispatcher)
        subject, question = question!(command, dispatcher)
        return nil if File.read(File.join(subject.feature.path, "blocked.md")).include?(marker(command))
        raise Refusal, "this question already has an answer waiting" if question.answered

        interview = Interview.new(store: @store, keys: @keys, plan: command.plan, number: question.number)
        interview.about(Interview.topic(subject, question.number))
        decision = interview.decision(command["turn"]) or
          raise Refusal, "the interview has no decision #{command["turn"]} to confirm"
        write_answer(subject, question, command.with(payload: command.payload.merge("text" => decision.answer)), dispatcher)
        "answered: #{decision.answer}"
      end

      # An answer to the harness's request for more time or rounds (E1).
      # The page sends the chosen option, "b) Extend Time by 10 minutes";
      # only its letter counts, so there is nothing to parse but that.
      #
      # @return [String]
      def extension(command, dispatcher)
        subject = asked!(command, dispatcher)
        number = command["question"][1..].to_i
        letter = command["text"].to_s.strip[/\A([a-c])\)?(?:\s|\z)/i, 1] or
          raise Refusal, "X#{number} takes a), b) or c), not #{command["text"].to_s.strip[0, 40].inspect}"
        settled = dispatcher.answer_extension(subject, number, letter.downcase, by: @node.user) or
          raise Refusal, "#{command.plan} has no open request X#{number}"
        settled["grant"] == "live" ? Commands.more_time(settled["agent"], settled["seconds"]) : "#{settled["agent"]} gets one more round"
      end

      # R4's answer: a) high, b) standard or c) mvp, written into `.openlanes/config.yml` (U3).
      # Only the letter counts, as for {#extension}.
      #
      # @return [String]
      def quality(command, dispatcher)
        subject = asked!(command, dispatcher)
        name = Engine::QualityQuestion::NAME
        letter = command["text"].to_s.strip[/\A([a-c])\)?(?:\s|\z)/i, 1] or
          raise Refusal, "#{name} takes a), b) or c), not #{command["text"].to_s.strip[0, 40].inspect}"
        chosen = Engine::QualityQuestion.answer!(subject.feature.path, letter, by: @node.user, root: @root) or
          raise Refusal, "#{command.plan} has no open question #{name}"
        dispatcher.wake!
        "desired_codebase_quality: #{chosen} in #{Config::FILE}"
      end

      # The answer to a dependency cycle: the option's letter, which frees
      # the lowest plan on it, or the number of the plan to run next. That
      # plan's `depends_on:` loses its entries on the cycle, and the gate
      # lets it start.
      #
      # @return [String]
      def cycle(command, dispatcher)
        subject = asked!(command, dispatcher)
        fix = Engine::CycleQuestion.answer!(dispatcher.runner.tree, subject.feature.ordinal.to_s, command["text"]) or
          raise Refusal, "#{command.plan} has no open question #{Engine::CycleQuestion::NAME}"
        dispatcher.wake!
        fix.to_s
      rescue Engine::CycleQuestion::Invalid => e
        raise Refusal, e.message
      end

      # ---- bombs ------------------------------------------------------------

      # The 💣 notice's answer box (plan 009): the first open question with
      # no answer yet gets this one, in exactly the form {#answer} writes,
      # so the drain that clears a ⭕ clears the 💣 too.
      #
      # @return [String, nil]
      def respond(command, dispatcher)
        subject = bomb!(command, dispatcher)
        return nil if File.read(File.join(subject.feature.path, "blocked.md")).include?(marker(command))

        question = Lifecycle::Unblocker.questions(subject).reject(&:answered).first or
          raise Refusal, "every question #{command.plan} asks already has an answer waiting"
        write_answer(subject, question, command, dispatcher)
        "answered B#{question.number}"
      end

      # Pause and Discuss (N10): every agent on this machine holds, and the
      # page opens the copilot on the plan. No file changes.
      #
      # @return [String]
      def pause_discuss(command, dispatcher)
        bomb!(command, dispatcher)
        held = dispatcher.running.map(&:key).select { dispatcher.signal(it, Execution::Control::HOLD) }
        held.each { @run_state.hold_car(it, held: true) }
        "held #{held.size} agent#{"s" unless held.size == 1}; discuss #{command.plan} in the copilot"
      end

      # Resume anyway for {RESUME_FOR}: the halt this 💣 causes lapses on its
      # own, with no config edit to undo.
      #
      # @return [String]
      def resume_anyway(command, dispatcher)
        subject = bomb!(command, dispatcher)
        till = Plans::PlanState.for(subject.feature.path).resume_anyway!(till: @clock.call + RESUME_FOR)
        dispatcher.wake!
        "#{command.plan} halts nothing until #{till.utc.iso8601}"
      end

      # @return [OpenLanes::Plans::Subject] the plan, refused unless it is 💣
      def bomb!(command, dispatcher)
        subject = subject!(command, dispatcher)
        raise Refusal, "#{command.plan} is #{subject.status}, not a 💣" unless subject.status.key == :bomb

        subject
      end

      # @return [nil]
      def hold_blocked(command, dispatcher) = hold_question(command, dispatcher, held: true)

      # @return [nil]
      def release_hold(command, dispatcher) = hold_question(command, dispatcher, held: false)

      # @return [nil]
      def hold_question(command, dispatcher, held:)
        subject, question = question!(command, dispatcher)
        @run_state.hold_question(question_id(subject, question), held:)
        nil
      end

      # @return [Array(OpenLanes::Plans::Subject, OpenLanes::Lifecycle::Unblocker::Question)]
      def question!(command, dispatcher)
        subject = asked!(command, dispatcher)
        number = command["question"][/\AB?(\d+)\z/i, 1] or raise Refusal, "#{command["question"]} is not a question number like B2"
        question = Lifecycle::Unblocker.questions(subject).find { it.number == number.to_i } or
          raise Refusal, "#{command.plan} has no open question B#{number}"
        [subject, question]
      end

      # @return [String]
      def question_id(subject, question) = "#{subject.feature.ordinal}/B#{question.number}"

      # ---- agents -----------------------------------------------------------

      # The agent the plan's history says was interrupted is started again,
      # with the person's note waiting in its mailbox.
      #
      # @return [String]
      def resume(command, dispatcher)
        subject = subject!(command, dispatcher)
        last = Plans::PlanState.for(subject.feature.path).stages.rfind { it["status"] == "Interrupted" }
        agent = command.agent.to_s.empty? ? last&.fetch("agent", nil) : command.agent
        raise Refusal, "#{command.plan} has no interrupted agent to resume" unless agent

        note = command["note"].empty? ? "carry on from your last resume note" : command["note"]
        Plans::Mailbox.new(dir: subject.feature.path).append(from: "human",
          to: agent,
          body: "RESUME: #{note}",
          command: command.id)
        dispatcher.resume(subject.feature.ordinal, agent)
        dispatcher.runner.add_plan(subject.feature.ordinal)
        dispatcher.wake!
        "#{agent} resumes on #{command.plan} at its next turn"
      end

      # Plan-wide (W9): every agent on the plan stops, its worktree is reset,
      # and the folder goes back one state. The reply waits for all three.
      #
      # @return [OpenLanes::Engine::Dispatcher::Discard] still at work
      def discard(command, dispatcher)
        subject = subject!(command, dispatcher)
        dispatcher.discard(subject.feature.ordinal)
      end

      # A person's message, into the plan's mailbox, from `human` (W10). To
      # the agent named, or every agent working the plan when none is. Each
      # entry carries the command's id, so a command redelivered after the
      # engine died between the append and its reply appends nothing (W13).
      #
      # @return [nil]
      def message(command, dispatcher)
        subject = subject!(command, dispatcher)
        to = command.agent.to_s.empty? ? running_on(dispatcher, command.plan) : [command.agent]
        raise Refusal, "no agent named, and none is working #{command.plan}" if to.empty?

        mailbox = Plans::Mailbox.new(dir: subject.feature.path)
        to.each do |agent|
          mailbox.append(from: "human", to: agent, body: command["text"], command: command.id)
          @run_state.hold_car("#{command.plan}/#{agent}", held: false)
        end
        nil
      end

      # HOLD, WRAP_UP or STOP into one agent's control file.
      #
      # @return [nil]
      def signal(command, dispatcher)
        dispatcher.signal(command.car, Execution::Control::WORDS.fetch(command.kind)) or
          raise Refusal, "#{command.car} is not running"
        @run_state.hold_car(command.car, held: command.kind == "hold")
        nil
      end

      # More time on one running agent's clock, from its drawer. Capped at
      # the largest grant {Engine::Extensions} offers, so the page cannot
      # hand out more in one press than the harness would on request.
      #
      # @return [String]
      def extend_time(command, dispatcher)
        seconds = Commands.seconds!(command.payload["seconds"])
        dispatcher.extend(command.car, seconds) or raise Refusal, "#{command.car} is not running"
        Commands.more_time(command.agent, seconds)
      end

      # A person's accept or strike on one reviewer finding, from its plan
      # row: written as a ruling where the arbitrator's go, so a struck one
      # is never raised again and settles an appeal against it.
      #
      # @return [String]
      def rule_finding(command, dispatcher)
        subject = subject!(command, dispatcher)
        finding = Commands.finding!(Plans::Findings.for(subject.feature.path), command)
        Plans::Findings.rule!(subject.feature.path, finding, command["verdict"], by: @node.user)
        dispatcher.wake!
        "#{finding.id} #{command["verdict"]}"
      end

      # Stop All Local: every agent on this machine is told to stop, and once
      # they have gone the engine ends, and the control room with it. That is
      # the one way a run with its control room ends from the page; it never
      # ends on its own, since the page can always create more work.
      # Other machines keep running.
      #
      # @return [String]
      def stop_all(_command, dispatcher)
        Execution::Control.quit!
        count = dispatcher.running.size
        "stopping #{count} agent#{"s" unless count == 1} on #{@node.label}; " \
          "the engine and the control room shut down once they have gone"
      end

      # The model for the agent's next round on this plan (W24).
      #
      # @return [String]
      def set_model(command, dispatcher)
        id = model!(command, dispatcher)
        dispatcher.prefer_model(command.plan, command.agent, id) or
          raise Refusal, "this run's executor cannot change an agent's model"
        @run_state.choose_model(command.car, id)
        "#{command.agent} runs on #{id} from its next round"
      end

      # Compact the agent's session now (W28): it stops at its next step,
      # leaving a resume note, its session is compacted with `--resume`, and
      # it carries on in that session on the same model. Answered once the
      # continuation has started.
      #
      # @return [OpenLanes::Execution::Executor::Compaction] still at work
      # @raise [Refusal] when it cannot be compacted
      def compact(command, dispatcher)
        job = dispatcher.job(command.car) or raise Refusal, "#{command.car} is not running"
        adapter = dispatcher.adapter_for(job)
        raise Refusal, "#{adapter.name} cannot resume a session, so #{command.agent} cannot be compacted" unless adapter.compacts?
        return dispatcher.compact(command.car) if job.handle.session

        # Nothing is compacted, so the reply is a refusal, though the agent
        # still restarts in a fresh session, which is as compact as it gets.
        dispatcher.requeue(command.car)
        raise Refusal,
          "#{command.agent} has no session id yet, so it cannot be compacted: it stops at its next step " \
          "and restarts from its resume note in a fresh session"
      end

      # The model now (W27): the agent is stopped with a resume note, its
      # session compacted, and carried on in it on the new model (W28). An
      # agent whose session cannot be resumed is started again on the model
      # from its resume note instead, in a fresh session.
      #
      # @return [OpenLanes::Execution::Executor::Compaction, String]
      def switch_model(command, dispatcher)
        job = dispatcher.job(command.car) or
          raise Refusal, "#{command.car} is not running; use set_model for its next round"

        set_model(command, dispatcher)
        model = @run_state.model_for(command.car)
        adapter = dispatcher.adapter_for(job)
        return dispatcher.compact(command.car, model:) if adapter.compacts? && job.handle.session

        dispatcher.requeue(command.car)
        why = adapter.compacts? ? "it has no session id yet" : "#{adapter.name} cannot resume a session"
        "#{command.agent} stops at its next step and restarts on #{model} from its resume note " \
          "in a fresh session: #{why}"
      end

      # @return [String] the full model id
      def model!(command, dispatcher)
        subject = subject!(command, dispatcher)
        agent = dispatcher.runner.agents.find(command.agent) or raise Refusal, "no agent called #{command.agent}"
        adapter = dispatcher.adapter_of(agent, subject)
        return command["model"] if adapter.models.empty?

        entry = adapter.model_entry(command["model"]) or raise Refusal, "#{adapter.name} offers no model #{command["model"]}"
        # What the CLI will actually be asked for, after any ceiling, so the
        # reply and the run state never name a model that will not run.
        adapter.model(entry.id)
      end

      # ---- plans ------------------------------------------------------------

      # @return [String, nil]
      def add_plan(command, dispatcher)
        ordinal = Plans::Ordinal.parse(command["ordinal"]) or raise Refusal, "#{command["ordinal"]} is not a plan number"
        subject = dispatcher.runner.tree.reload.find(ordinal) or raise Refusal, "there is no plan #{ordinal}"
        raise Refusal, "#{ordinal} is #{subject.status}, with nothing left to do" if FINISHED.include?(subject.status.key)

        claim!(ordinal)
        dispatcher.runner.add_plan(ordinal)
        dispatcher.wake!
        nil
      end

      # The idea becomes a ⚪ plan whose spec.md opens with it, then joins the run.
      #
      # @return [String]
      def create_plans(command, dispatcher)
        tree = dispatcher.runner.tree
        idea = command["idea"]
        if (made = tree.reload.subjects.find { it.read("spec.md").to_s.include?(marker(command)) })
          return created(made.feature, dispatcher)
        end

        settings = idea_frontmatter(command.payload["frontmatter"])
        problems = Plans::Spec.from(settings).problems
        raise Refusal, "the plan's settings: #{problems.join("; ")}" unless problems.empty?

        path = Lifecycle.create(dir: tree.dir, words: Lifecycle::Creator.topic(idea)).either(
          ->(created) { created },
          ->(problem) { raise Refusal, "could not create the plan: #{problem}" }
        )
        feature = Plans::Feature.parse(path)
        seed = [idea, decisions(command.payload["decisions"]), marker(command)].compact.join("\n\n")
        brief = Lifecycle.brief(path:, title: feature.title, root: @root, seed:)
        brief.write_scaffold!
        brief.stamp!(settings)
        created(feature, dispatcher)
      end

      # The idea dialog's form (W19) as spec.md frontmatter, in
      # {Plans::Spec}'s vocabulary. It used to be sent and dropped, so a plan
      # the page asked for in the quick lane at depth fast ran the full lane
      # on every agent's default model. `auto` means "let the plan decide",
      # which is what leaving the key out already says, and `research` has
      # no key in spec.md to land in, so neither is written. Anything else
      # is passed through as typed, and {#create_plans} refuses what
      # {Plans::Spec#problems} names rather than write it.
      #
      # @param form [Hash, nil] `payload.frontmatter`, as the page sends it
      # @return [Hash{String => Object}] empty when there is nothing to say
      def idea_frontmatter(form)
        return {} unless form.is_a?(Hash)

        form = form.transform_keys(&:to_s)
        out = form.slice("starts", "frontend", "depth").each_with_object({}) do |(key, value), kept|
          text = value.to_s.strip
          next if text.empty? || text == "auto"

          kept[key] = key == "frontend" && %w[true false].include?(text) ? text == "true" : text
        end
        phases = phase_choices(form["phases"])
        phases.nil? || phases.empty? ? out : out.merge("phases" => phases)
      end

      # The dialog's per-phase rows (plan 040, D12): a phase left on its
      # agents' default sends blanks, which write nothing, so spec.md names
      # only what a person chose.
      #
      # @param rows [Hash, Object, nil] `frontmatter.phases`: phase to
      #   `adapter` and `model`
      # @return [Hash{String => Hash}, Object, nil] what is not a mapping,
      #   as sent, for {Plans::Spec} to name
      def phase_choices(rows)
        return rows unless rows.is_a?(Hash)

        rows.each_with_object({}) do |(phase, choice), out|
          next out[phase.to_s] = choice unless choice.is_a?(Hash)

          kept = choice.transform_keys(&:to_s).transform_values { it.to_s.strip }.reject { |_, v| v.empty? }
          out[phase.to_s] = kept unless kept.empty?
        end
      end

      # The interview's answers (M6) as a `## Decisions` section of the
      # spec, so the agents downstream find them made instead of blocking to
      # ask. A skipped interview sends none, and the spec is as it was.
      #
      # @param list [Array<Hash>, nil] `payload.decisions`: `question`, `answer`
      # @return [String, nil]
      def decisions(list)
        rows = Array(list).filter_map do |entry|
          next unless entry.is_a?(Hash)

          question, answer = entry.transform_keys(&:to_s).values_at("question", "answer").map { it.to_s.gsub(/\s+/, " ").strip }
          "- **#{question}** #{answer}" unless question.empty? || answer.empty?
        end
        "## Decisions\n\n#{rows.join("\n")}" unless rows.empty?
      end

      # @return [String]
      def created(feature, dispatcher)
        claim!(feature.ordinal)
        dispatcher.runner.add_plan(feature.ordinal)
        dispatcher.wake!
        "created #{feature.ordinal} #{feature.slug}"
      end

      # What a file written by a command carries, so the command applied a
      # second time finds its own work and does not repeat it (W13).
      #
      # @param command [OpenLanes::Live::Command]
      # @return [String]
      def marker(command) = "<!-- cmd:#{command.id} -->"

      # @return [void]
      def claim!(ordinal)
        return if @claims.nil? || @claims.claim(ordinal)

        raise Refusal, "#{ordinal} is being worked on #{holder_label(@claims.held_by(ordinal))}"
      end

      # @param holder [String, nil] a node name
      # @return [String] `user@host` when the holder's heartbeat says
      def holder_label(holder)
        json = holder && @store.hget(@keys.nodes, holder)
        json ? JSON.parse(json).values_at("user", "host").join("@") : "another machine"
      end

      # ---- lanes (plan 020.00) ----------------------------------------------

      # `/stop NNN`: every agent on the plan stops, and the plan leaves the board.
      #
      # @return [String]
      def stop_plan(command, dispatcher)
        ordinal = ordinal!(command)
        told = dispatcher.stop_plan(ordinal)
        told.each { @run_state.hold_car(it, held: false) }
        "stopped #{told.size} agent#{"s" unless told.size == 1} on #{ordinal} and took it off the board"
      end

      # `/restart NNN`: a lane that lost its agent is dispatched again.
      #
      # @return [String]
      def restart_plan(command, dispatcher)
        ordinal = ordinal!(command)
        dispatcher.restart_plan(ordinal)
        "#{ordinal} restarts at the next tick"
      end

      # `/restart-web` (plan 069.00): the supervisor that `openlanes start`
      # runs stops the control room, rebuilds its page (only where OpenLanes
      # works on itself, {Supervision::WebRebuild}) and starts it again.
      # The engine only asks; the page's server goes away and comes back,
      # and the new one reports how the build went.
      #
      # @return [String]
      def restart_web(_command, _dispatcher)
        pid = @restart_web.call(@root)
        raise Refusal, Supervision::RESTART_WEB_REFUSAL unless pid

        "restarting the control room: supervisor #{pid} stops it, rebuilds the page where the project is OpenLanes itself, " \
          "and starts it again; the page reconnects when it is back"
      end

      # The rail's "Ding when a question needs you" box, kept in
      # `.openlanes/config.yml` so it holds across reloads, browsers and restarts.
      # `on` is checked here and not in {Command::PAYLOAD}, whose test for a
      # missing field would take `false` for one.
      #
      # @return [String]
      def set_chime(command, _dispatcher)
        on = command.payload["on"]
        raise Refusal, "chime is true or false, not #{on.inspect}" unless [true, false].include?(on)

        Config.write_flag(@root, "chime", on)
        "chime: #{on} in #{Config::FILE}"
      end

      # `/concurrency N`. Lowering it stops nobody; the run waits for agents
      # to finish until it is under the new limit.
      #
      # @return [String]
      def set_concurrency(command, dispatcher)
        limit = command.payload["limit"]
        raise Refusal, "concurrency must be a whole number of at least 1, not #{limit.inspect}" unless limit.is_a?(Integer) && limit >= 1

        before = dispatcher.runner.jobs
        dispatcher.concurrency = limit
        @run_state.concurrency = limit
        over = dispatcher.running.size - limit
        wait = over.positive? ? "; the run waits for #{over} agent#{"s" unless over == 1} to finish" : ""
        "concurrency #{before} → #{limit}#{wait}"
      end

      # @return [String] the plan's ordinal, normalised
      def ordinal!(command)
        (Plans::Ordinal.parse(command.plan.to_s) or raise Refusal, "#{command.plan} is not a plan number").to_s
      end

      # ---- lookups ----------------------------------------------------------

      # A plan somebody may work on: the top level. One that aged out into
      # `deferred/` is on the board with its questions, so a command that
      # would work it is told why not, and what brings the plan back.
      #
      # @return [OpenLanes::Plans::Subject]
      def subject!(command, dispatcher)
        subject = asked!(command, dispatcher)
        return subject unless dispatcher.runner.tree.set_aside?(subject)

        raise Refusal, "#{command.plan} is set aside in deferred/: answer its open questions to bring it back first"
      end

      # The plan a question belongs to, which may have aged out into
      # `deferred/` with the question still open (issue 300). Only the
      # commands that answer or hold a question act on a plan there.
      #
      # @return [OpenLanes::Plans::Subject]
      def asked!(command, dispatcher)
        ordinal = Plans::Ordinal.parse(command.plan.to_s) or raise Refusal, "#{command.plan} is not a plan number"
        dispatcher.runner.tree.reload.locate(ordinal) or raise Refusal, "there is no plan #{command.plan}"
      end

      # @return [Array<String>] agents working the plan now
      def running_on(dispatcher, plan)
        dispatcher.running.filter_map { |job| job.task.agent.name if job.key.start_with?("#{plan}/") }
      end
    end
  end
end
