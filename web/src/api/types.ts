// The wire contract between the engine (Ruby) and the page. Ruby's OpenLanes::Live::Snapshot builds exactly this shape,
// and spec/openlanes/live/snapshot_spec.rb checks it against web/src/api/fixtures/snapshot.json, so a field renamed on
// one side fails the other side's suite. Change both, and the fixture, together.

export type Iso = string; // ISO 8601 wall-clock time, UTC

/** One machine: this one, or another sharing the same Redis and repository (W26). */
export interface Node {
  id: string; // first 24 hex digits of SHA-256("username@hostname")
  user: string;
  host: string;
  ip: string | null;
  checkout: string; // the checkout's path, with $HOME shown as ~
  heartbeat_at: Iso;
  me: boolean;
}

export interface Station {
  key: string; // a Status key on StateMachine::SPINE, or "pr"
  label: string; // "New", "Researched", "Planning", "Building", "Building UI", "Review", "Pull request"
  agents: string[]; // agents whose `handles:` includes this station
}

export type Starts = "research" | "planning" | "building";

export interface Status {
  key: string; // Plans::STATUSES key
  emoji: string;
  label: string;
  note: string; // what the state means, for a tooltip
}

export type CarState = "running" | "done" | "failed" | "stuck";
export type Phase = "calm" | "warned" | "wrap_up" | "stopped" | "expired" | null;

/** One agent working on a plan: a Board::Row. */
export interface Car {
  key: string; // "<ordinal>/<agent>", the id commands address
  agent: string;
  adapter: string | null; // the CLI it runs on, "claude", "codex", "pi" (D13); null for one the engine does not know
  role: string;
  round: number;
  rounds: number;
  model: string; // full model id, e.g. "claude-sonnet-5-5"
  effort: string | null;
  state: CarState;
  phase: Phase;
  message: string; // its latest activity line
  history: string[]; // newest first, at most 50
  up: number; // tokens in
  down: number; // tokens out
  // Dollars this invocation has spent, from the adapter's rates. The engine always sends it; optional because an
  // older engine's board, read here as another machine's, has none, and that reads as not reported, never as $0.
  cost?: number;
  context: number | null; // tokens currently in context, when the adapter reports it
  context_limit: number | null;
  elapsed: number; // seconds
  remaining: number | null; // seconds before its timeout
  held: boolean; // a person asked it to hold for now
  // Its sub-agents running right now, by name (Task's subagent_type, else its description), oldest first. Empty
  // when it has none, and always for an adapter whose stream never says (codex, pi).
  subagents: string[];
  // Queued by set_model for its next round, until a round runs on it. The engine always sends it;
  // optional only until src/board/sample.ts (held by another agent) adds it to sampleCar.
  next_model?: string | null;
}

export interface PullRequest {
  number: number;
  url: string;
  state: "open" | "approved" | "merged" | "closed" | "rejected";
  ci: "pending" | "passing" | "failing" | null;
  merged_at: Iso | null;
}

/** One choice a question offers (D3), as Plans::Choices read it. A yes/no question is a) yes, b) no. */
export interface QuestionOption {
  letter: string; // "a", "b", …
  label: string; // the option, its recommended marker stripped
  recommended: boolean; // at most one per question
  answer: string; // what choosing it sends: "a) <label>", or the bare "yes" / "no"
}

/**
 * A request still without an answer: a question an agent wrote into blocked.md (B<n>, answered by A<n>), or the
 * harness asking for more time or another round for an agent that ran out (X<n>, E1), which offers only its options.
 * A cycle (C1) is asked on the lowest plan of a dependency cycle: its one option frees that plan, and words name another.
 */
export interface Question {
  id: string; // "<ordinal>/B<n>", "<ordinal>/X<n>", "<ordinal>/Q1" or "<ordinal>/C1"
  number: number;
  kind: "block" | "extension" | "quality" | "cycle"; // quality: R4's desired_codebase_quality, asked once per project
  heading: string;
  body: string; // Markdown
  // What the unblocker asked back when it could not act on the last answer, with that answer quoted; shown apart
  // from the question so neither hides the other. Absent from an older engine, and for a question never reopened.
  follow_up?: string | null; // Markdown
  agent: string | null; // who asked, when the ledger says
  owner: "technical" | "product"; // ⭕ or 🛑
  options: QuestionOption[] | null; // what the question offers to choose from (D3); null when it wants words
  held: boolean; // a person chose Hold blocked
  asked_at: Iso | null;
}

/**
 * Where one agent stood when its round ended early (LastKnownState in Ruby): its own `state resume` record, or the
 * harness's when it died first. Shown to a person; never an input to anything on the page.
 */
export interface LastKnown {
  agent: string;
  source: "agent" | "harness";
  at: Iso;
  round: number;
  status: string; // a ledger status: "Interrupted", "Needs input", ...
  next_step: string | null;
  note: string | null;
}

/**
 * A plan whose pull request was approved or merged during this run. The engine keeps sending it for the rest of the
 * run, so its row stays on the board at half height; after a restart it sends only the most recent one.
 */
export interface Finished {
  kind: "approved" | "merged"; // matches pr.state: "approved", or "merged" with merged_at set
  at: Iso;
}

/** Messages one agent sent another that the recipient has not acked yet. */
export interface UnackedMail {
  from: string;
  to: string;
  count: number;
  since: string; // the oldest one's timestamp, as the mailbox wrote it
}

/** One reviewer's verdict in the plan's latest review round, with the coding agent it ran on (plan 031, D13). */
export interface ReviewVote {
  agent: string; // "staff-reviewer", "security-reviewer", "design-reviewer"
  adapter: string | null; // the coding agent it ran on; null when its round recorded none
  verdict: "great" | "passed" | "rejected" | "slop";
  vulnerability: boolean; // security-reviewer rejected it for an exploitable hole
}

/** The latest arbitration ruling on a plan, as the live snapshot carries it (contract.md, `ruling`). */
export interface Ruling {
  at: Iso;
  kind: "cap" | "appeal" | "dispute" | "passed_check";
  pr: number | null;
  round: number | null;
  outcome: string; // cap: go|no_go; appeal: upheld|struck; dispute: the winner; passed_check: fair|too_harsh|too_lenient
  findings: { struck: string[]; critical: string[]; headings?: Record<string, string> }; // headings: a struck id's heading
  winner: string | null;
  reason: string;
  trigger: string;
  review?: number; // the round of staff-reviewer's review the ids belong to
}

/** A plan's estimated spend against budget.plan_usd; cap is null when no cap is set. */
export interface Spend {
  usd: number;
  cap: number | null;
  over: boolean;
  unpriced_runs: number;
}

export interface Plan {
  ordinal: string; // "004.00"
  title: string;
  slug: string;
  summary: string; // spec.md's first paragraph of prose, "" when it has none
  status: Status;
  starts: Starts;
  group: string; // lowest ordinal of its depends_on group; plans in no group name themselves
  station: string; // Station.key the plan is at
  up: number;
  down: number;
  cost: number; // dollars, from the adapter's rates
  started_at: Iso | null;
  elapsed: number; // seconds this plan has been worked on, this run
  cars: Car[];
  pr: PullRequest | null;
  finished: Finished | null; // null until its pull request is approved or merged
  questions: Question[];
  interrupted: { agent: string; at: Iso; note: string } | null;
  claimed_by: string | null; // Node.id holding the claim
  unacked: number; // mailbox messages nobody has acked; a warning only (D2)
  spend?: Spend | null; // estimated dollars against the plan cap; absent from an older engine
  rejections?: { count: number; max: number }; // reviewer rejections so far, against merge.max_rejections
  ruling?: Ruling | null; // the arbitrator's latest ruling, null when there is none
  arbitrating?: boolean; // the arbitrator is on this plan now
  reviews?: ReviewVote[]; // the latest review round's verdicts, in the order they were given; [] before any
  mail: UnackedMail[]; // the unacked messages, one per sender and recipient, oldest first
  last_known: LastKnown[]; // one per agent with a resume record, empty when none
  locked: { pid: number; host: string; started_at: Iso; foreign: boolean } | null; // the plan's lock, alive or not; foreign: held by another machine
}

export interface LogLine {
  at: Iso;
  source: string; // "engine", "api", "redis", or an agent's name
  level: "debug" | "info" | "warn" | "error";
  text: string;
  plan: string | null;
}

export interface ModelChoice {
  id: string;
  label: string; // "Sonnet 5.5"
  rates: { in: number; out: number } | null; // dollars per million tokens; null for a model nobody has priced
  context: number; // tokens the context window holds
  estimated?: boolean; // the rates are its tier's, not its own: Anthropic listed the model before anyone priced it here
}

/** What one coding CLI can do, as its adapter declares it. */
export interface AdapterCapabilities {
  compacts: boolean;
  resumes: boolean;
  enforces_tool_denial: boolean;
}

/** Whether one coding CLI can take an agent on this node right now, as its probe last found it (plan 040, D5). */
export interface AdapterAvailability {
  name: string; // "claude", "codex", "pi"
  available: boolean | null; // null until the first probe has answered
  reason: string | null; // why it is not available, for a person; null when it is
  models: ModelChoice[]; // most capable first; [] when not available
  checked_at: Iso | null;
  capabilities: AdapterCapabilities;
}

/** One phase a new plan walks, for the idea dialog's per-phase rows (plan 040, D10). */
export interface PhaseRow {
  phase: string; // the word spec.md `phases:` uses: "build", "review", ...
  toggle: string | null; // the frontmatter key that switches its agent off ("frontend"); null when nothing does
}

/** Set once the engine has recovered from a Redis outage this run (plan 022); absent or null otherwise. */
export interface Outage {
  started_at: Iso;
  ended_at: Iso;
  seconds: number;
  measured_by: "heartbeat" | "clock";
  reconciled_from: "redis" | "file" | null;
}

export interface Run {
  status: "running" | "wrapping_up" | "quitting" | "idle";
  started_at: Iso | null;
  up: number;
  down: number;
  cost: number;
  agents_working: number;
  jobs: number; // the run's concurrency limit, changed live by /concurrency
  chime?: boolean; // `chime:` in .openlanes.yml; absent from an older engine, which means on
  outage?: Outage | null; // optional: an engine older than plan 022 never sends it
}

/** What the engine publishes every tick, per node. The page's whole state. */
export interface Snapshot {
  seq: number; // increases with every published snapshot from this node
  at: Iso;
  node: Node;
  repo: string; // normalised GitHub URL, "github.com/owner/name"
  project: string; // the project's name for the header (W18)
  description: string | null;
  run: Run;
  stations: Station[];
  plans: Plan[]; // plans this node is working on
  backlog: Array<Pick<Plan, "ordinal" | "title" | "status" | "starts">>; // not complete, not claimed: for "Choose an existing plan"
  adapters: AdapterAvailability[]; // every adapter, in the engine's order (plan 040, D9)
  phases: Record<"research" | "planning" | "building", PhaseRow[]>; // what a new plan walks from each starts (D10)
  autocompact: number; // fraction of the context at which agents compact, 0.4 (W28)
  redis_url: string | null; // the Redis the engine keeps claims and run state in, userinfo redacted to ":***"
  log: LogLine[]; // the most recent lines, newest last
  bombs: Bomb[]; // plans halted on a 💣 question on this node, [] when none (plan 009)
  global_lock?: GlobalLock | null; // optional: an engine older than R6 never sends it; null when no refactor runs alone
  paused_clis?: PausedCli[]; // optional: an engine older than plan 065 never sends it, which reads as nothing paused
  set_aside?: SetAsidePlan[]; // optional: plans the engine stepped around (unreadable state.json, a start that raised); [] when none
}

/** A plan the engine has stepped around until its file is repaired or a wait runs out (issue 305). */
export interface SetAsidePlan {
  ordinal: string;
  reason: string;
  remedy: string;
  retry_at: Iso | null; // null when only a repair brings it back
}

/**
 * A coding CLI the engine stopped starting agents on: after an authentication failure, until its probe passes (plan 065),
 * or while an agent on it waits out a rate limit, until `until` (C13).
 */
export interface PausedCli {
  adapter: string; // claude, codex, pi, grok or gemini
  reason: string; // the CLI's own words, "OAuth session expired", or "paused for rate limit"
  since: Iso;
  until?: Iso; // only on a rate-limit pause: when it lifts by itself
}

/** The refactor running alone (R6): nothing new starts until it merges or its lock lapses. */
export interface GlobalLock {
  plan: string; // ordinal
  slug: string;
  title: string;
  taken_at: Iso | null; // null until the engine's next tick records it
  expires_at: Iso | null; // taken_at + ttl
  ttl: number; // seconds, refactor.lock_hours
  expired: boolean; // the lock lapsed: other plans start beside the refactor again
  waits_on: string[]; // ordinals still holding a branch before the refactor's build may start; [] once it has
}

/** A plan that sat blocked past its deadline: halted until someone responds, discusses, or resumes it anyway. */
export interface Bomb {
  plan: string; // ordinal
  slug: string;
  blocked_md: string; // blocked.md, Markdown
  blocked_since: Iso;
  resume_until: Iso | null; // set by resume_anyway: the halt is lifted until then
}

/** Everything the page shows: our snapshot plus every other node's, read-only. */
export interface Board {
  me: Snapshot;
  others: Snapshot[];
}

/**
 * A board as `GET /api/board` and the stream deliver it. `me` is null until this machine's engine first publishes
 * (`openlanes web` started before `openlanes run`, or the run's snapshot expired), so the page never assumes it is there.
 */
export interface WireBoard {
  me: Snapshot | null;
  others: Snapshot[];
  /** Per stream, from 1: only a `board` frame carries it, and a `board_delta` names it as its `base`. */
  version?: number;
}

/** One flattened part of the board: `node/<id>/<checkout>` (a snapshot without `plans`, plus `plan_order`) or `plan/<id>/<checkout>/<ordinal>`. */
export interface BoardEntry {
  key: string;
  value: Record<string, unknown>;
}

/** What changed since the board at `base`; applying it yields `version` (= base + 1). */
export interface BoardDelta {
  base: number;
  version: number;
  upsert: BoardEntry[];
  remove: string[];
}

/** `GET /api/plans/:ordinal/review` */
export interface ReviewFinding {
  id: string; // "F1"
  reviewer: string;
  severity: string | null;
  file: string | null;
  line: number | null;
  text: string;
  ruling: "accept" | "strike" | null;
}

export interface PlanReview {
  diff: { stat: string; patch: string; truncated: boolean };
  findings: ReviewFinding[];
}

export type CommandKind =
  | "answer" // payload: { question: "B2", text }
  | "hold_blocked" // payload: { question: "B2" }
  | "release_hold" // payload: { question: "B2" }
  | "resume" // after an interrupt; payload: { note? }
  | "discard" // plan-wide (W9)
  | "message" // payload: { text }
  | "hold"
  | "wrap_up" // also "stop after this step": the agent finishes its step, writes to disk, signs, and exits
  | "extend_time" // payload: { seconds } from 1 to 1200; plan and agent required
  | "rule_finding" // payload: { finding: "F1", verdict: "accept" | "strike" }
  | "compact" // now: stopped, its session compacted with claude --resume "/compact", then carried on in it; a fresh restart when it has no session id
  | "stop"
  | "stop_all" // every agent on this node
  | "set_model" // next round; payload: { model }
  | "switch_model" // now: as compact, carried on in the new model; a fresh restart on it when the session cannot be resumed; payload: { model }
  | "add_plan" // payload: { ordinal }
  | "create_plans" // payload: { idea }
  | "confirm_interview" // payload: { question: "1", turn }: writes the interview's decision as the answer
  | "respond" // a 💣 plan: answers its first open question in blocked.md; payload: { text }
  | "pause_discuss" // a 💣 plan: holds its running agents while the person talks it over with the copilot
  | "resume_anyway" // a 💣 plan: lifts the halt for 24 h
  | "stop_plan" // /stop: signals the plan's agents and takes it off the board; payload: {}
  | "restart_plan" // /restart: puts an idle plan back on the board; refused while it has an agent
  | "set_concurrency" // /concurrency: payload: { limit }, never kills a running agent
  | "set_chime" // the rail's ding box: payload: { on }, written to .openlanes.yml
  | "restart_web"; // Restart Control Room and /restart-web: the supervisor stops this page's server, rebuilds the page and starts it again

export interface Command {
  id: string; // ULID, minted by the page; also its idempotency key
  kind: CommandKind;
  plan: string | null; // ordinal
  agent: string | null; // agent name, for commands aimed at one car
  payload: Record<string, unknown>;
}

export interface Reply {
  id: string; // the command's id
  status: "accepted" | "refused" | "done";
  reason: string | null;
  at: Iso;
}

/** The copilot's model and running token totals (W17), shown in its header like a car's. */
export interface CopilotUsage {
  model: string | null; // null until the copilot has run
  up: number;
  down: number;
}

interface TurnBase {
  id: string; // the message's ULID; a reply's is that id, a dot and its place: "01J….1"
  text: string;
  at: Iso;
}

/** What the person said. */
export interface YouTurn extends TurnBase {
  from: "you";
  kind: "text";
  usage: null;
}

/** What the copilot said: words, a red card to confirm a command that cannot be undone, or a drafted answer. */
export type CopilotReply = TurnBase & { from: "copilot"; usage: CopilotUsage | null } & (
    | { kind: "text" }
    | { kind: "confirm"; command: Omit<Command, "id">; confirm: string; done: string } // confirm: the button; done: what the card says once accepted
    | { kind: "draft"; question: string; draft: string } // question: a Question.id, whose answer box the draft goes into
  );

/** One turn of the conversation, as `GET /api/copilot` and `event: copilot` deliver it. */
export type CopilotTurn = YouTurn | CopilotReply;

/** `GET /api/copilot`: the newest turns, oldest first, and the copilot's latest usage. */
export interface CopilotLog {
  turns: CopilotTurn[];
  usage: CopilotUsage;
}

/** `POST /api/copilot`'s body. */
export interface CopilotMessage {
  id: string;
  text: string;
}

/** One page in a chat between machines (plan 006): `id` is the page's own, kept in its session storage. */
export interface ChatParticipant {
  id: string;
  name: string; // what the person typed in the Name dialog
  machine: string; // the Node.id of the machine the page is on
  label: string; // that machine's "user@host"
  idle: boolean; // 60 s without touching the chat (D7)
}

/** An invite to a chat, open to every page on the invited machine until one answers or 60 s pass (D9). */
export interface ChatInvite {
  id: string; // UUID
  chat: string; // the chat's UUID
  from: ChatParticipant;
  machine: string; // the invited Node.id
  label: string; // the invited machine's "user@host"
  expires_at: Iso;
}

/** An invite this page sent and is still waiting on. */
export interface ChatOutgoing {
  id: string;
  machine: string;
  label: string;
}

/** `GET /api/chat?page=`: the chat this page is in, the invites open to its machine, the ones it waits on. */
export interface ChatState {
  chat: { id: string; me: ChatParticipant; participants: ChatParticipant[] } | null;
  invites: ChatInvite[];
  outgoing: ChatOutgoing[];
}

/** `event: chat` on the page's stream. Nothing is stored (D2): what is missed is gone. */
export type ChatEvent =
  | { kind: "joined" | "left" | "idle" | "back"; chat: string; who: ChatParticipant; participants: ChatParticipant[] }
  | { kind: "roster"; chat: string; participants: ChatParticipant[] }
  | { kind: "said"; chat: string; who: ChatParticipant; id: string; text: string; at: Iso }
  | { kind: "invited"; invite: ChatInvite }
  | { kind: "invite_closed"; invite: string; answer: "accepted" | "declined" | "expired" }
  | { kind: "declined" | "unanswered"; invite: string; machine: string; label: string };

/** What `POST /api/chat/say` answers: the message as sent. */
export interface ChatSaid {
  id: string;
  text: string;
  at: Iso;
  who: ChatParticipant;
}

// The app a plan builds, run by `openlanes project start` (plan 012). Ruby's OpenLanes::Apps::Status#to_h builds exactly
// this shape, and spec/openlanes/apps/status_spec.rb pins it.

export type AppState = "starting" | "ready" | "restarting" | "stopped" | "failed";

/** One process of a running app: `event: app`, or one entry of `event: apps`. */
export interface AppStatus {
  plan: string; // "012.00"
  branch: string;
  process: string; // its name in `.openlanes.yml` app.processes
  state: AppState;
  port: number;
  preview: boolean; // the process the Preview tab shows
  url: string; // "http://127.0.0.1:<port>/"
  framing: "frame" | "window" | null; // set on the preview process once it is ready
  reason: string | null; // why it failed
  at: Iso;
}

/** What the Preview tab's toolbar asks of the runner: `POST /api/apps/commands`. */
export interface AppCommand {
  plan: string;
  action: "restart" | "stop";
  target?: string | null; // "backend" (every process but the previewed one), a process name, or every process
}

// GET /api/dependencies (plan 056): every plan, archive included, and one edge per depends_on: entry.
export interface DependencyState {
  key: string; // a Plans::STATUSES key, in STATUSES order
  emoji: string;
  name: string;
  archived: boolean; // its plans live in an inactive subfolder (Tree::INACTIVE_DIRS); the graph starts with these off
}

export interface DependencyPlan {
  ordinal: string;
  title: string;
  state: string; // a DependencyState key
  summary: string | null;
  archived: boolean;
}

/** `from` is the dependency, `to` the dependent, so arrows run left to right. */
export interface DependencyEdge {
  from: string;
  to: string;
}

export interface DependencyGraph {
  states: DependencyState[];
  plans: DependencyPlan[];
  edges: DependencyEdge[];
}

/** One option of an interview question: lettered by its place, one of them the unblocker's recommendation. */
export interface InterviewOption {
  label: string;
  recommended: boolean;
}

/** One turn of the unblocker's interview about a question (contract.md, "InterviewTurn"). */
export interface InterviewTurn {
  id: string;
  from: "you" | "unblocker";
  kind: "text" | "question" | "decision";
  text: string;
  at: string;
  /**
   * The turn's place in the conversation: the id of its entry in the server's stream, `<milliseconds>-<n>`, which
   * only ever grows. The page draws by it and by nothing else: `at` is whole seconds and `id` is random, so two turns
   * of one reply cannot be told apart by those (issue 252).
   */
  seq: string;
  /** `question` turns only: 2 to 5, exactly one recommended. */
  options?: InterviewOption[];
  /** `decision` turns only: what Confirm writes to blocked.md as the answer. */
  answer?: string;
}

/** What `event: interview` carries: the turn, and which question's conversation it belongs to. */
export interface InterviewEvent {
  plan: string;
  number: number;
  turn: InterviewTurn;
}

/** One node of the JSON Schema GET /api/settings serves; only the keywords the form reads are typed. */
export interface SettingsSchemaNode {
  type?: string | string[];
  description?: string;
  default?: unknown;
  enum?: Array<string | number | boolean | null>;
  minimum?: number;
  properties?: Record<string, SettingsSchemaNode>;
}

export type SettingsValues = Record<string, unknown>;

/** GET /api/settings (plan 058, contract.md). */
export interface SettingsDocument {
  schema: SettingsSchemaNode;
  keys: string[];
  values: SettingsValues;
  defaults: SettingsValues;
  etag: string;
  /** The main checkout's branch; null when its HEAD is detached. */
  branch: string | null;
  /** The file a save writes, relative to the project root: `.openlanes/config.yml`, or the legacy `.openlanes.yml` on a project that still has it. */
  file: string;
}

export interface SettingsFieldError {
  path: string[];
  message: string;
}

export type SettingsRefusalKind = "not_on_main" | "dirty_config" | "cannot_fast_forward" | "stale_etag" | "push_failed" | "commit_failed" | "both_files";

/** PUT /api/settings, 200. */
export type SettingsSaveResult = { changed: false } | { changed: true; commit: string; etag: string };
