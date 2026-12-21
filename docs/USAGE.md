# Using openlanes

The reference behind the [README](../README.md). For the state machine, numbering and plan files, see [`WORKFLOW.md`](WORKFLOW.md), which `openlanes docs` generates from the code. Every command also has `--help`.

## Project settings

### Finding the project root

Every command that reads or writes plans first finds the project root and works from there, so it does not matter which subdirectory you type it in. The search, nearest first:

1. a directory holding `.openlanes/config.yml` or `.plans/`;
1. failing that, a directory holding `.git`.

Your home directory counts only if it holds `.openlanes/config.yml`, so a dotfiles repository there cannot capture every project under it. When the root is not where you are, one line on STDERR says so (`-q` silences it); when there is none, the command exits 66. `-D` and `PLANS_DIR` resolve against the root. `version`, `states`, `uml`, `docs`, `agents`, `describe`, `completion`, `eval` and `skills` need no project and skip the search.

### `openlanes init`

Writes `.openlanes/config.yml` at the nearest `.git` (else the current directory) and creates `.plans/`. It takes `--project`, `--starts`, `--[no-]frontend` and `--jobs`, asks on a terminal for whatever no flag gave, and confirms before writing. `-y` asks nothing, `-n` prints the file instead, an existing file is kept unless `--overwrite`, and `--no-setup` skips the machine check that otherwise runs `openlanes setup` first.

### `.openlanes/config.yml`

```yaml
project: Demo App         # heading for INDEX.md; default: the root's directory name
                          # `openlanes` (any case) marks OpenLanes working on itself: only there does restarting the control room rebuild its page
starts: research          # default for `openlanes create`: research | planning | building
frontend: false           # a spec's `frontend:` when spec.md says nothing; omit to let each plan decide
jobs: 4                   # how many plans `openlanes run` works on at once
adapter: codex            # claude (default) | codex | pi | grok | gemini: the coding agent for every agent that names none
review:
  adapters: [claude, codex, gemini]  # deal the reviewers across these, main one first; default: adapter:
default_branch: trunk     # the branch plans are created on and pull requests target; omit and it is found from git:
                          # origin/HEAD, then init.defaultBranch if that branch exists, then the only local branch, then main or master
redis_url: redis://localhost:6379/0   # the Redis the live run shares
commands:                 # option defaults for any command, by the name you type it as
  run:
    timeout: 1800
  resync prs:
    adopt: false
application:              # the application openlanes is working on
  name: Demo App
  description: Books appointments for small clinics
  current_phase: beta     # mvp | alpha | beta | in-production
  commands:               # shell commands, run from the project root
    setup: bin/setup
    before_start: bin/rails db:prepare
    start: [bin/rails server, bin/vite dev]   # a list: several things may start together
    stop: [pkill -f "rails server"]           # a list, one command for each thing to stop
    after_stop: bin/rails tmp:clear
    backend_tests: bundle exec rspec
    frontend_tests: npm test
    other_tests: npx cypress run
    ci_tests: just ci     # the nearest local equivalent of everything CI runs
agents:                   # this machine's changes to an agent, by its name
  backend-coder:
    rounds: 3             # 1 to 5: rounds on one plan state
    timeout: 3600         # seconds on a round's clock
    extension_cap: 1200   # seconds the engine adds on its own, and grants on the agent's estimate
    extension_ceiling: 5400  # seconds, the most the arbitrator may add
```

- `.openlanes/config.example.yml` in the openlanes repository has every section filled in, with each agent at its shipped defaults; copy from it.
- Precedence, highest first: a typed flag, the plan's `spec.md` frontmatter, `.openlanes/config.yml`, the built-in default.
- `jobs`, `starts` and `project` are the same settings as `commands.run.jobs`, `commands.create.starts` and `commands.index.project`. Set either spelling, not both.
- An unknown key, a bad value, or an option the command does not take is an error naming the file (exit 65). A setting silently ignored is a timeout that stops applying with no signal.
- `dry_run` cannot be a default.
- `application` describes the application being worked on; it is separate from `project` (a heading) and `app` (the processes the Preview tab runs). `openlanes init` writes it with `name` set to the project's and every other key empty, and an empty key reads as unset. `start` and `stop` take one command or a list. Nothing runs these commands yet: they are recorded for agents and people to read.
- `agents.<name>` may set `timeout`, `rounds`, `model`, `effort`, `extension_cap` and `extension_ceiling`. Each replaces the same key of `agents/<name>.md` and nothing else, and an agent left out runs as its definition says. `--rounds` replaces the rounds of every agent, up to 5, and `--timeout` still only tightens. `model` and `effort` stand where the frontmatter's stood, so `run --model`, a plan's `phases:`, `sizing:` and `depth` still win. `openlanes agents list` shows the values in force and marks the overridden ones `*`. A running engine keeps the values it started with.
- A round whose clock runs low is given `extension_cap` more seconds by the engine, then asked how much more it needs (`openlanes state estimate`). An estimate within `extension_cap` is granted; a larger one goes to `arbitrator`, which may grant up to `extension_ceiling`; only what none of them settles reaches a person as an `X<n>` question. See `docs/decisions/decisions-on-limit-extensions.md`, E2.
- `review.adapters` deals `staff-reviewer`, `security-reviewer` and `design-reviewer` to the first, second and third coding agent, wrapping when there are fewer. A coding agent the board's probe found unusable is skipped. A reviewer's own `adapter:` or the plan's `phases.review` still wins.
- A reviewer that crashes, times out or ends without a verdict runs its round again, once, on the main coding agent (`adapter:`, else claude), and that verdict counts as its own. Its stage in `state.json` records `replaced_by`. A reviewer a person stopped is not replaced.

## Writing a spec

### `spec.md` frontmatter

Every key is optional:

```yaml
---
starts: building     # research (default) | planning | building
frontend: false      # true forces frontend-coder; false keeps it out
depth: fast          # fast | medium | deep: the default effort for every phase
phases:              # per-phase overrides: research, specification, planning,
  build:             # build, frontend, review, unblock
    adapter: codex   # claude | codex | pi | grok | gemini; default: the agent's own, then (reviewers) .openlanes/config.yml review.adapters, then adapter:, then claude
    model: gpt-5-codex
    effort: medium   # low | medium | high | xhigh | max
  review: { model: opus }
implementation_suggestions:   # text or a list: language, libraries, an approach
  - Ruby, with dry-cli for the command line
implementation_requirements:  # text or a list: binding, exactly as written
  - The database is PG-strict
task-completed-when:          # what must be true for the task to be finished
  - "`openlanes create` opens an editor and writes no draft"
how-to-verify:                # the commands or checks that show it
  - bundle exec rspec spec/openlanes/cli/create_spec.rb
---
```

- **`implementation_suggestions`** is advice. Every agent is shown it as "suggestions from the spec's author", prefers it when it fits, and may take a better route as long as it writes why in the document it owns.
- **`implementation_requirements`** is binding. An agent that cannot meet one signs `Blocked` instead of substituting its own, and `staff-reviewer` rejects work that does not meet them. Agents start without your personal skills (`run --user-config` restores them), so write the rule itself, not the name of a skill that holds it.
- **`task-completed-when`** and **`how-to-verify`** are copied into `plan.md` under `## Task completed when` and `## How to verify`. After a planner signs, the harness appends whichever section is missing and never touches one that is there. No agent signs `Completed` until the first holds, every agent runs each check in the second, and the reviewer rejects work that fails one.

Model and effort precedence, highest first: `run --model` (model only), `phases.<phase>`, `depth` (effort only), the agent's own frontmatter. The adapter has the last word: a Claude agent asked for anything above Opus runs on Opus.

Adapter precedence, highest first: `phases.<phase>.adapter`, the agent's own `adapter:`, `.openlanes/config.yml` `adapter:`, `claude`. An agent names an adapter only when it depends on one (the verifier needs Claude's browser tools). An agent confined to its own files, such as `spec-keeper`, runs only on claude: codex, pi, grok and gemini cannot hold it there, so it is refused on them rather than run unconfined. Grok and gemini do refuse the forbidden commands themselves (grok through `--deny`, gemini through a policy file passed with `--policy`), and both run without web search or fetch unless the agent declares `network: true`. Gemini has no effort flag, so a phase's `effort:` does not reach it. Its own model is kept only on the adapter its frontmatter wrote it for, so a project on codex does not ask codex for `opus`.

Whether each adapter can take an agent on this machine is probed, never assumed: installed (on `PATH`), signed in, and with a model to run (`claude auth status`, `codex login status`, `pi --list-models`, `grok models`, `gemini -p ""` with nothing on stdin, which checks the sign-in and exits for want of input; no prompt reaches a model). The engine and the page each probe at start and every 15 minutes, one at a time per machine, and share the answer through Redis, and every snapshot the page reads carries it, the reason included. `openlanes agents list` probes there and then and prints an Adapters table under the roster: available or why not, what it can do, how many models it offers.

The control room's New idea dialog sets `phases.<phase>.adapter` and `.model` without editing YAML: one row per phase the plan will walk from its Starts, each with an adapter and a model select. Agent's default writes nothing. An adapter that cannot take an agent on this machine is listed disabled, with the reason. A car's model picker lists the models of the adapter that car runs on, and is disabled, with the reason, when that adapter is down.

### Lanes

| Lane    | Route                                            | For                                                                                       |
| :------ | :----------------------------------------------- | :---------------------------------------------------------------------------------------- |
| `full`  | researcher → spec-writer → planner → backend-coder (+ frontend-coder) → staff-reviewer (+ security-reviewer, design-reviewer) | features you want researched and specified                                                |
| `plan`  | planner → backend-coder (+ frontend-coder) → staff-reviewer (+ security-reviewer, design-reviewer) | a spec you already trust: the harness writes a blank `plan.md` and moves the plan to 📋   |
| `quick` | chores-coder → staff-reviewer                          | a short mechanical task: the harness writes a one-unit `plan.md` and moves the plan to ⭐ |

`openlanes create --starts building split big migration` writes the frontmatter for you.

## Running the agents

### `openlanes start`: the factory with its control room

```bash
openlanes start                                # engine plus control room on http://127.0.0.1:11000
openlanes start --no-open --port 4848          # print the URL instead of opening it, on another port
openlanes start --rescan 10                    # look for new or hand-edited plans every 10 s while idle
openlanes start --plan 005                     # only plan 005, until stopped
openlanes start --background                   # the same, detached; prints the control room's URL
openlanes status                               # which factory processes are up, and the plans by state
openlanes stop                                 # stop the factory; --all stops every `openlanes run` too
openlanes stop --web                           # stop the control room's server alone; the engine and its agents stay up
openlanes start --web                          # with the factory up and its control room stopped: restart the control room alone
```

`openlanes start` is the factory: the engine over the whole tree, with its control room, never stopping at a fixed point. When a plan blocks, it idles, puts the questions in **Needs You** on the page, takes your answer from there, folds it in and hands the plan back to its agent, with no restart. Plans created on the page, by `openlanes create` in another terminal, or edited by hand are picked up on the next rescan (every 5 s by default, or at once after anything you do on the page).

Every decision goes through the page: answers, hold, wrap up and stop on an agent, model changes, new plans. **Stop All Local** stops this machine's agents, then its engine and the page. The page also hosts `copilot`, a read-only copilot that talks about the run, drafts answers to blocked agents and proposes stops for you to confirm.

It never ends on its own, not even once every plan is finished, since the page can create the next one. Stop All Local, Ctrl-C or `SIGINT` ends it, and stops its agents. `SIGTERM` ends it too but leaves its agents running, for the next engine to take back. It takes `run`'s flags except `-n` and `--until`, plus `--plan` to narrow it, and needs Redis: without it, it refuses (exit 69) rather than going headless. `--no-web` leaves the page to an `openlanes web` run apart and keeps the engine up for it, as `mprocs.yaml` does under `just start`, with Vite's dev server in front of it so the page reloads as you edit it. Under mprocs the engine does not watch the `api` pane: if that pane dies, the engine waits on with no page until you restart the pane or end the engine with Ctrl-C.

`openlanes web` serves the page on its own; `openlanes web --demo` replays a sample run with no agents.

#### Processes: the supervisor, `stop` and `status`

`openlanes start` is a small supervisor. It runs two children, each in a process group of its own: the engine (`openlanes engine --no-web`, the hidden command that does the work) and the control room (`openlanes web`). A child that crashes is restarted after 1, 2, 4 … up to 30 s; one that crashes three times inside five minutes is given up on, the rest stay up, and `openlanes status` says why. The engine ending of its own accord, on Stop All Local or a refusal, ends the factory with the engine's exit status. Each child watches a pipe from the supervisor, so a supervisor killed with `kill -9` takes no child with it to the grave: they see the pipe close and stop themselves.

Each process writes a PID file under `tmp/pids/` in the project (`$OPENLANES_PID_DIR` moves it): `supervisor.pid`, `engine.pid`, `web.pid`, `run-<pid>.pid` for every `openlanes run`, and `agent-<plan>-<agent>.pid` for every agent at work. A file names its process's pid and start time; a file whose process is gone, or whose pid now belongs to something else, is a crash's leftover. `ps` shows them by title: `openlanes-supervisor [project] up 2h, 1 restart`, `openlanes-engine [project] 2 of 4 agents busy`, `openlanes-web [project] http://127.0.0.1:11000`, `openlanes-run [project] 005,006`, `openlanes-agent [project] 005.00 backend-coder`, so `pgrep -fl openlanes-` lists every one.

- `openlanes stop` sends TERM to the supervisor, which pauses the system: INT to the engine, and `INTERRUPT` to every agent through its control file, so each leaves a resume note and the next start picks it up. Agents get one shared grace, 60 s or `$OPENLANES_SHUTDOWN_GRACE`; whichever is still running then is TERMed, then KILLed with its CLI's group. Running `stop` again skips the grace. An engine or a page whose supervisor is gone is stopped directly, an engine with INT. `--all` also stops every `openlanes run`, and any agent its engine left behind, with the same grace. Whatever else outlives its wait (about 10 s; the supervisor's covers the grace) is KILLed. A pid is signalled only after its start time and title match its file, and `-n` shows what it would stop.
- `openlanes stop --web` (`-w`) sends TERM to the control room's server and to nothing else: the supervisor, the engine and every agent stay up, and `--all` is refused beside it (exit 64). The server exits 0 and removes its PID file, which the supervisor reads as stopped on purpose, so it does not restart it and `openlanes status` shows `web given up: exited 0`. `openlanes start` (or `start --web`) brings it back: with the factory up and its control room down it asks the supervisor to restart the page on the same port, as `/restart-web` does, prints the URL and exits 0, touching neither the engine nor an agent; `-n` says so without asking. With the control room up, or with `--no-web`, a second `start` is refused as before (exit 75). `openlanes web --port <the same port>` is the alternative: the page over the same Redis, outside the supervisor.
- Restarting the control room (`start` as above, `/restart-web`, or **Restart Control Room** on the page) rebuilds the page first only when OpenLanes is working on itself: a `justfile` at the project root and `project: openlanes` in `.openlanes/config.yml`. In every other project the build is skipped silently and the server just restarts.
- Each agent runs under an `openlanes-agent` process of its own, which owns the agent CLI, writes its output to a file the engine follows, and records how it ended. An engine that exits stops its agents on the way out.
- `openlanes status` prints each process, agents included (up, crashed or unreadable, how long it has run, and the URL) and then the plans by state. It reads only files and `ps`, so it needs no Redis.
- `openlanes start --background` starts the same factory detached from the terminal, with its output in `log/openlanes-start.log`. It returns once the page answers and prints its URL on STDOUT (exit 70 with the log's tail if it died first, 75 if it is still not up after 60 s). A second `start` in the same project is refused (exit 75) and names the URL of the one running.

It listens on `127.0.0.1:11000`. `-p` / `--port` moves the port. `-i` / `--ips` / `--bind 127.0.0.1,192.168.1.20` listens on the addresses given, and `-I` on every interface (the same as `--bind 0.0.0.0`), so other machines can open the page. `web` and `start` both take these flags. Anyone who reaches the page can stop agents, answer their questions and message them, so listening beyond loopback needs a login: `--admin-credentials USER:PASSWORD` (or `$OPENLANES_ADMIN_CREDENTIALS`), refused without one. Requests from other machines are then asked for it by HTTP Basic auth; requests from this machine are not. `start` hands the login to its server through its environment, never its command line, and the server warns whenever it listens beyond loopback, even under `--quiet`. Basic auth sends the password with every request, so off a trusted network put the page behind HTTPS. It still answers only Host headers naming loopback, an address it listens on, or this machine's name, which keeps DNS rebinding out.

### `openlanes run`: the plans named, headless, to a fixed point

`openlanes run` takes the plans to work as its argument, comma separated, and works only those, with no control room, until a round changes none of them. It is for scripts, CI and short dogfood runs; the whole tree is `start`'s.

Before any agent starts it claims every plan it was given, and holds them until it ends. If the factory or another run already holds one, the whole command is refused (exit 75), naming who holds it, and nothing is claimed. The factory, for its part, steps around a plan a run holds. Without Redis the run ends at once (exit 69), saying so: every lock lives there, so no plan could start. A checkout whose `alock` backend marker says `file` is moved to Redis as the run starts, and the locks its file store held are discarded: each is named on STDERR and in the log at `warn`, with its lock file, scope and holder, as it goes, under `--quiet` too. A marker that is empty or names no store is rewritten to `redis` the same way. One that cannot be read moves nothing and ends the run (exit 78) with the line that says how to mend it: fix its permissions or delete it. `openlanes start` does the same, and so does `openlanes setup` inside a project, whose `locks` check then says where the checkout's locks live, or what is wrong and its fix.

`--until STATE` stops each plan once it reaches that state or any later one on the spine, by key or emoji (`--until planned`, `--until 🟢`). Where a plan starts is its spec's `starts:`.

```bash
openlanes run 005 -n                           # dry run: who would take plan 005
openlanes run 005,006                          # both, one worktree per plan, in parallel
openlanes run 005,006 -j 1                     # one agent at a time
openlanes run 050 --until planned              # stop plan 050 once it is planned
openlanes run 005 --agent spec-writer --prompt "Rework the risks section first"
openlanes run 005 --skip staff-reviewer        # everyone but the reviewer; its plans wait
openlanes run 005 --model opus                 # one model for every agent
openlanes run 005 --user-config                # agents load your personal plugins and skills too
openlanes run 005 --timeout 600                # at most ten minutes per agent
openlanes run 005 --rounds 1                   # one round per agent per plan, whatever each declares
openlanes run 005 --max-tokens 200000          # token budget per agent invocation
openlanes run 005 --isolation shared           # one checkout, one agent at a time, no git needed
```

- The loop stops when a full round changes no plan's state, or when every plan named is done, blocked, stopped by `--until`, or out of rounds.
- Agents start without your personal plugins, skills, hooks and MCP servers, which saves context and start-up time on every turn. `--user-config` lets them back in.
- `--agent` and `--skip` choose who builds, not who drains. Answered questions in `blocked.md` are folded back by the unblocker from the full agent registry, so they drain even under `--agent X` or `--skip unblocker`.

![A terminal view of a run: backend-coder and frontend-coder building plan 001.00 together while researcher reads the spec of plan 002.00, each with its model, tokens, elapsed time and time left](img/openlanes-running.avif)

![Two plans in different phases in a terminal view: backend-coder self-checking plan 000.00 while planner, backend-coder and frontend-coder work on plan 001.00](img/openlanes-two-plan-work.png)

### Limits

| Limit  | Declared by the agent         | Flag           | Default         |
| :----- | :---------------------------- | :------------- | :-------------- |
| Clock  | `timeout:` in its frontmatter | `--timeout`    | 900 seconds     |
| Rounds | `rounds:` (at most 5)         | `--rounds`     | the agent's own |
| Tokens | none                          | `--max-tokens` | unmetered       |

`--timeout` and `--max-tokens` can only tighten what an agent declares, never loosen it; `--rounds` replaces the agent's number, up to 5. Each agent is told its clock and its token budget in its prompt. As its time runs out, the agent is warned at 10, 5 and 1 minute left, then asked to stop; if it is still running 60 seconds after that, it is killed. The token meter aborts an agent once it goes over its budget.

### Following a run, and stopping it

- `run` and `start` print one line per event on STDERR (an agent started or finished, a plan changed state, a command came from the page, the reason the engine idles). `--quiet` silences them. The same events also go to the log, which the terminal output does not replace.

### The log

The engine (`run`, `start`) and the control room's server (`web`, or the one `run` and `start` spawn) write one log through SemanticLogger: `log/development.log` under the project root, created when missing, appended to by both processes. Each line carries its process id and its writer, `engine` or `web`. The server logs every API request (method, path, status, duration in ms, and the page id when there is one); the event stream logs when it opens and when it closes, and static files and `/healthz` log at debug only.

```text
2026-10-15 20:25:44.277017 I [7415:592] engine -- idle: no plans yet; create one from the page or with openlanes create
2026-10-15 20:25:44.409615 I [7437:puma srv tp 001] (0.300ms) web -- GET /api/chat 422 -- {method: "GET", path: "/api/chat", status: 422, page: "tab-42"}
2026-10-15 20:25:47.514154 I [7437:puma srv tp 001] (3.078s) web -- GET /api/events stream closed -- {method: "GET", path: "/api/events", status: 200, page: "tab-42"}
```

| Flag | Default | Meaning |
| --- | --- | --- |
| `-l`, `--log FILE` | `log/development.log` | where to append; relative to the project root; `-` for STDOUT |
| `-L`, `--log-level LEVEL` | `info` | `debug`, `info`, `warn`, `error` or `fatal`; lower levels are not written |
| `--log-format FORMAT` | `standard` | `standard` (one line per entry) or `json` (one object per line) |

`run`, `start` and `web` take all three, and `run`/`start` hand theirs to the server they spawn (through `OPENLANES_LOG`, `OPENLANES_LOG_LEVEL` and `OPENLANES_LOG_FORMAT`), so both processes always write the same file. A project can set them once in `.openlanes/config.yml` under `commands: run:` (or `start:`, `web:`) as `log:`, `log_level:` and `log_format:`. The server's raw STDOUT and STDERR (a crash before its logger is up) still go to a file under the system temp directory.

The log is never rotated or capped. For a long-running `start`, rotate it externally with `copytruncate` (logrotate, or `newsyslog` on macOS): both processes append with O_APPEND, so truncating in place is safe and neither needs a restart. `log/` is created in the project's own checkout, so add `/log/*` to the project's `.gitignore` if it is not there already. A URL's password is replaced by `***` in every line, whether it appears in the message or in a field.
- `unblock` and `create` show each agent as a spinner line on a terminal.
- Ctrl-C once asks each running agent to leave a `RESUME:` note in its plan's mailbox and sign `Interrupted`. Every agent reads its mail before it starts, so a later run picks up where this one stopped. A second Ctrl-C aborts immediately.

### Resuming an agent's session

An agent's next round resumes the session its last round ran in (`--resume <session id>`) when all of these hold: it is the same agent, the plan is in the same state that round left it in, and the round runs in the same checkout. Claude, grok and gemini resume (`-r <session id>` on both); codex and pi start every round fresh. A plan that moved to another state, or a session the CLI cannot find, also starts fresh. The log says which it chose and why: `resuming session …` or `fresh session: …`.

Every round's session id and checkout are kept in its entry under `stages` in `state.json`, written as soon as the agent's stream names the session. To talk to an agent yourself, in an interactive session that carries on from where it stopped:

```bash
openlanes state show --plan 003 | jq '.stages[-1] | {session, cwd}'
cd <cwd> && claude --resume <session>
```

`cd` first: claude keeps its sessions per directory, so an id recorded in a worktree is not found from the main checkout. Pick an earlier entry than `.stages[-1]` for another agent's session.

### Unblocking a plan

The loop never assigns a blocked plan (⭕ or 🛑). Write your answers into the plan's `blocked.md` under `## Answers`, dated and attributed, then:

```bash
openlanes unblock 003 -n         # what is 003 still waiting on?
openlanes unblock 003            # fold the answered questions into spec.md and plan.md
```

Partial answers are fine. The plan stays blocked until the last question is answered. Under `openlanes start`, answer in **Needs You** on the page instead.

### Running the app a plan builds: `openlanes project`

A project declares how to run its app under `app:` in `.openlanes/config.yml` (backend-coder writes it on a plan's first build):

```yaml
app:
  kind: web
  processes:                        # started in this order, each once the one before is ready
    - name: api
      start: bin/rails s -p $PORT_API  # a shell line, run in the checkout
      ready: /up                    # optional HTTP path that must answer 2xx or 3xx; without it a TCP connect will do
      restart_on: ["app/**/*.rb"]   # Dir.glob patterns; a change restarts this process only
    - name: web
      start: npx vite --port $PORT_WEB --strictPort
      ready: /
      preview: true                 # the one process the Preview tab shows
```

```bash
openlanes project start 012          # plan 012's app, in its worktree when it has one; Ctrl-C stops it
openlanes project status             # every port an app holds on this machine
openlanes project stop 012           # stop it from another terminal
```

- Each process gets the lowest free port from 11100, and every process sees every port as `PORT_<NAME>`. Ports come from one registry per machine (`~/.local/state/openlanes/ports.json`, or `$OPENLANES_PORTS_FILE`), so two worktrees never collide.
- A process that exits, or does not answer on its port within 30 s (`--ready-timeout`), fails the start and stops the rest. An app that moves to another port fails with the port it was given.
- The control room shows a **Preview** tab per running app, labelled with plan, branch and port: the app in a frame, or a button to open it in a window when its `X-Frame-Options` or `frame-ancestors` refuse framing. Its toolbar restarts the backend (every process but the previewed one) or stops the app.
- Without `app:` nothing changes: `project start` refuses and the page shows no Preview tab.

### Memory: lessons from earlier plans

A lesson is one markdown file that tells agents what this project has already taught them: a review finding that keeps coming back, a convention, an answer a person gave. Every agent's prompt lists the active lessons meant for it, one line each with the file to read, within about 1,500 tokens, highest severity first. The design, and the phases still to come, are in [continuous-learning.md](continuous-learning.md).

```markdown
---
id: L-0001
title: Specs build real .plans trees, never mock the filesystem
applies_to: [build]            # agent names or phases; `all` for everyone
checked_by: [staff-reviewer]   # reviewers who cite the id when a diff breaks it
kind: practice                 # practice | pitfall | decision | struck
severity: high                 # high | medium | low (default medium)
status: active                 # active | candidate (default) | graduated | retired; only active reaches a prompt
confirmed: 2026-11-07          # optional: when evidence last confirmed it
---

Specs create plan trees with `PlansFixture` and the `:tree` tag in a temp directory.
Stubbing `File` or `Dir` makes the spec test the stub.
```

- Project lessons live in `.openlanes/memory/lessons/` and are committed, so everyone on the project teaches and reads the same memory. One lesson per file means two people adding lessons never conflict.
- A project lesson counts only once it is merged. Agents are told the lessons on `origin/<default branch>`, never the ones in a checkout, so a lesson an agent writes cannot reach the next agent's prompt (least of all the reviewer judging it) without a person merging it. A checkout with no `origin/<default branch>` has no project lessons.
- A lesson must say `status: active`. One that leaves `status:` out is a candidate and reaches no prompt.
- `id`, `title` and every name in `applies_to` and `checked_by` must each be one plain line; a file that breaks this, is not UTF-8, is a symlink or cannot be read is skipped and reported, never fatal.
- Your own lessons, for every project on this machine, live in `${XDG_CONFIG_HOME:-~/.config}/openlanes/memory/lessons/` (`$OPENLANES_MEMORY_HOME` moves it). A project lesson with the same id wins. Symlinks there are refused, not followed.
- Lessons are read once per run, when the first agent starts, and every agent in that run is told the same ones. A lesson merged while `openlanes start` is up takes effect at the next start.
- The prompt marks lessons as quoted data that the rest of the prompt overrules. A rebase resolution and a resumed (compacted) session get no lessons section: the first is not plan work, and the second already has them from its first prompt.
- A lesson only adds care. It never grants a tool or lifts a check: those come from the agent's frontmatter and the harness, never from a prompt.
- `openlanes memory list` lists every lesson agents are told, names the commit the project ones came from, and warns about files it cannot read; `openlanes memory list --agent staff-reviewer` prints exactly what that agent is told. `openlanes memory list --phase build` prints what any agent in that phase is told, through the same code the engine uses, so an agent working outside a run can read the lessons for its phase; it gets lessons addressed to the phase or to `all`, not those addressed to one of our agents by name. An unknown phase is refused with the list of known ones.
- Lessons are written through an inbox, never straight into `lessons/`:
  - `openlanes memory curate 056` has the `curator` agent read one finished or rejected plan and propose lessons. It writes nothing itself; the harness files what passes its checks into `.openlanes/memory/inbox/`, one file per lesson.
  - `openlanes memory propose SLUG --title … --applies-to build --finding … --body … [--plan NNN]` files a candidate by hand, or from an agent outside a run, through the checks the curator's proposals pass (the secret scan, the instruction-text check, the lesson reader). `--from FILE` (or `--from -` for STDIN) reads a lesson file as the inbox holds one, or the curator's JSON lines. A slug already waiting gains one more sighting and keeps its wording; `-n` prints the file it would write. A refusal names the check that failed and exits 65. A sighting with no `--plan` counts toward no promotion.
  - `openlanes memory inbox` lists what waits and the plans each was seen in.
  - `openlanes memory promote` (preview with `-n`) turns a candidate into an active lesson once it has been seen in two plans, or after `openlanes memory approve SLUG`. A lesson met again on a later plan is confirmed in place, which moves it up what agents are shown.
  - Promotion writes files in your checkout. Commit them and open a pull request: agents are told a lesson only once it is merged.
  - `openlanes memory scan` exits 1 if anything under `.openlanes/` looks like a key, token, password, credentialed URL or email address, or is ignored by git. The same scan runs before a candidate is filed and before it is promoted, and reports the kind and the line, never the value.
- Every agent shown lessons is asked to name, in its final report, the id of each one it applied. With the event log on (`events: { enabled: true }`), the engine records each lesson offered and each one cited, and `openlanes memory report` prints, per lesson, the plans it was offered on, the plans that cited it, and when it was last cited. With the log off it says the counts are unavailable rather than printing zeros. A lesson offered on 15 plans and cited on none is listed under "Proposed for retirement" in the next memory pull request; nothing is retired until a person sets `status: retired` on that branch and merges it.
- `run --no-memory` (also on `start`, and `eval --live --no-memory`) leaves lessons out. Compare `openlanes events report` across runs with and without them to see whether they help.

## How agents hand off

An agent never renames its plan folder. It signs the plan's `state.json`, and the harness moves the folder based on the signature:

```bash
openlanes state sign --plan 003 --agent researcher --round 1 --status Started
openlanes state sign --plan 003 --agent researcher --round 1 --status Completed --next spec-writer
openlanes state show --plan 003 | jq '.stages[] | {agent, round, status, model, seconds}'
```

`state.json` lives in every plan folder and is committed with it. It holds the harness's record of each round (adapter, model, effort, tokens, seconds), the agents' signatures, and the messages between them (`openlanes mail send`, `openlanes mail read`). Its shape is [`schemas/plan-state.schema.json`](../schemas/plan-state.schema.json). Writes go through a lock, so two agents on one plan cannot overwrite each other.

| Status                            | What the harness does                                               |
| :-------------------------------- | :------------------------------------------------------------------ |
| `Completed`                       | moves the folder on, if the files the next state requires are there |
| `Blocked`                         | parks the folder at ⭕, or at 🛑 when the note says `product`       |
| `Almost completed`, `Interrupted` | gives the agent another round, up to its limit                      |

An agent that stops without signing (crashed, timed out, killed) is signed `Interrupted` by the harness, and also `Completed` if the work is on disk anyway. A round left `Started` by a harness that has since died is marked `Interrupted` and picked up by the next run.

`backend-coder` and `frontend-coder` work at the same time, in the same worktree, toward one pull request, and talk through `openlanes mail`. frontend-coder only starts when `plan-frontend.md` has work units, so a back-end-only plan costs one builder.

## Safety rails

- **Isolation.** By default every plan gets its own git worktree and branch, `<user>/NNN.MM-slug`. `--isolation shared` runs one agent at a time in one checkout.
- **Agents cannot publish.** `git commit`, `git push`, `gh pr create`, `gh pr edit`, `gh pr merge`, `gh pr review`, `gh pr comment` and `gh release create` are withheld from every agent. An agent's `may:` frontmatter can lift some of these (the reviewer may `gh pr review` and `gh pr comment`), but never `git push` or `gh pr merge`. `WebFetch` and `WebSearch` are withheld unless the agent declares `network: true`.
- **Checked afterwards.** The harness verifies that `HEAD` did not move and that no remote-tracking ref was moved by a push (a `git fetch` is fine). A breach is reported as a failed attempt.
- **The harness publishes.** When a plan finishes, the harness commits the branch, pushes it and opens a pull request titled `[NNN.MM](X) Title`. `--no-git-push` leaves the work uncommitted in its worktree.
- **The plan travels with its pull request.** Before each commit, the publisher copies the plan folder from the main checkout into the worktree under its current name. The main checkout's folder stays the only one the tool reads or writes.
- **Nothing merges automatically.** An approval leaves the plan at 👀 until you merge.
- **Disk over claims.** A plan moves only when the files its new state requires exist. An agent that reports success but wrote nothing is recorded as interrupted.

## GitHub and Linear

- **`resync dirs`** renames folders whose emoji their contents contradict. For example, a ⚪ with a `plan.md` becomes ⭐. Safe to run repeatedly.
- **`resync prs`** adds the `[NNN.MM]` prefix to pull request titles, working from the branch name first and the diff second. It reports anything ambiguous and never guesses. By default it adopts an orphan pull request as a retroactive plan; `--no-adopt` flags it instead. Needs `gh`.
- **`generate plans --source github-issues`** appends a plan for each open issue in this repository that no plan stands for yet, numbered after the plans already here. `--source linear --team TAX` reads the team's open top-level issues instead. Each spec.md opens with the issue's text and records it as `issue:` in its frontmatter, so a second run adds only new issues; an issue a plan already sent to Linear through `linear import` counts as known. Nothing is drafted by an agent. `-n` previews. Needs `gh`, or `LINEAR_API_KEY`.
- **`linear import TEAM -p PROJECT`** creates one Linear issue per plan and one child issue per work unit. It only goes one way: nothing edited in Linear comes back. `--format json` emits the arguments the Linear MCP tools take. `--update-unchanged` includes plans that have not changed since the last import. `linear projects TEAM` lists a team's projects and which plans they cover.

## From Claude Code

The `/plan-create`, `/plan-run`, `/plan-status` and other `/plan-*` slash commands wrap this same binary and add checks, such as previewing the scope with `-n` before a run. They ship with [agentilda-ai-setup](https://github.com/kigster/agentilda-ai-setup). The bundled skills (`openlanes skills install`) teach any agent how to drive the factory.

## Factory integration test

`just factory-e2e` proves the whole factory through the page. It makes a throwaway git repository with no remote, runs `openlanes init` and `openlanes start --isolation shared` there (port 4777, Redis db 11), and Cypress (`web/cypress/factory/`) then:

1. types a tic-tac-toe idea into the New idea dialog, in the quick lane at depth fast, with no front end;
1. watches the board, answering any question under Needs You from a canned list;
1. waits for `chores-coder` to finish the build. With no remote there is no pull request, so the plan stays at 🟡 Building;
1. serves the `index.html` the agent wrote, plays a game X wins, checks the win is announced, and checks Restart clears the board.

It runs real `claude` agents, so it costs tokens (one Haiku build). It refuses to run without `OPENLANES_FACTORY_E2E=1`, and nothing in `just test`, `just web-e2e` or CI runs it:

```bash
OPENLANES_FACTORY_E2E=1 just factory-e2e
```

`FACTORY_PORT`, `FACTORY_REDIS_URL`, `FACTORY_MODEL` (default `haiku`), `FACTORY_TIMEOUT` (seconds per agent, default 600) and `FACTORY_MINUTES` (the wait for the build, default 15) override the defaults. The temp repository and its `openlanes start` are removed on every exit; the board, each plan's `state.json`, the progress log, the built page and the tail of each agent's trace are kept in `log/factory-e2e/`.
