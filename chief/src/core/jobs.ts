import { execFileSync } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import {
  buildTurn,
  headlessEnv,
  parseTurn,
  pickClaudeConfigDir,
  processStart,
  readTurnFiles,
  signalGroup,
  startDetached,
} from "../adapters/headless.js";
import type { ChiefStore } from "../db/store.js";
import type {
  ChiefConfig,
  DecisionRecord,
  GoalRecord,
  JobEvent,
  JobEventType,
  ManagedThread,
  OpenQuestion,
  OperatingMode,
  RuntimeKind,
} from "../types.js";
import type { ChiefBrain } from "./brain.js";
import { resolveRepoCheckout } from "./gitGuard.js";
import { buildBrief, canUseChief, followUp, INTERRUPTED, reportRules } from "./jobBrief.js";
import {
  CONFIDENT,
  guessKind,
  mustAskWhichProject,
  projectFromAnswer,
  readManifest,
  runtimeFromText,
  titleFrom,
  type JobPlan,
} from "./jobPlanner.js";
import { plainText, problemWithResult, toLine, toResultText, type PhoneLink } from "./jobText.js";
import { shellQuote } from "./shellParse.js";
import {
  classifyToolCall,
  fingerprintToolCall,
  renderExact,
  type GateActionKind,
  type GateContext,
} from "./toolGate.js";

/**
 * Work handed to Chief from the phone. The spec's `job.*` requests come in here, and everything the phone hears
 * goes out as `job_events`. Questions, errands and all Codex/agy jobs run headless; Claude code jobs run in a
 * Knife tab through the normal goal flow (`JobHost`).
 *
 * Working state lives in `kv`: `job:<goalId>` (JobState), `msg:<goalId>:<messageId>` (JobMessage) and
 * `request:<requestId>` (goal id, which makes submitting idempotent).
 */
export interface JobHost {
  mode(): OperatingMode;
  /** Workers running for goals that did not come from the phone; they share the same limit. */
  otherWorkers(): number;
  /** Opens a Claude worker for a planned code job in its own worktree. */
  dispatchCode(goal: GoalRecord): Promise<boolean>;
  /** Gives a code job's Claude worker another message: in its open tab, or by resuming its session. */
  continueCode(goal: GoalRecord, text: string): Promise<boolean>;
  /** Makes the worktree for a code job that runs headless. */
  prepareHeadlessCode(goal: GoalRecord): string;
  /** Verifies and reviews finished code. */
  verify(goal: GoalRecord): Promise<void>;
  resolveDecision(id: string, resolution: string, replyText?: string): Promise<unknown>;
  pressEnter(thread: ManagedThread): Promise<boolean>;
  closeWorker(goal: GoalRecord): Promise<void>;
  changed(): void;
}

export interface JobServiceDeps {
  config: ChiefConfig;
  store: ChiefStore;
  brain: ChiefBrain;
  host: JobHost;
  nowFn?: () => number;
  /** The command that runs this CLI, for the hook. Tests point it elsewhere. */
  cli?: string[];
  pollMs?: number;
  /** How long a held call waits for his answer before the worker is told to end its turn. */
  waitMs?: number;
  /** The `ps` that says whether an agent is alive. Tests make it fail. */
  ps?: string;
}

interface JobState {
  token: string;
  planned: boolean;
  /** He named the project (or it was given), so it is not questioned. */
  projectFixed: boolean;
  projectName: string | null;
  headless: boolean;
  cwd: string | null;
  configDir: string | null;
  turn: number;
  turnStartedAt: number | null;
  pid: number | null;
  pidStart: string | null;
  /** The agent session exists and can be resumed. */
  hasSession: boolean;
  retried: boolean;
  /** Messages for the worker, delivered when its current turn ends. */
  queue: string[];
  /** Everything he said, for starting over on another target. */
  said: string[];
  context: string;
  done: { text: string; links: PhoneLink[]; images: string[]; failed: boolean } | null;
  doneRejected: boolean;
  needsVerify: boolean;
  /** Tab workers: the safety hook has reported in, and when the last message was typed. */
  gateReadyAt: number | null;
  deliveredAt: number | null;
  sawWorking: boolean;
  briefTyped: boolean;
  toldWaiting: boolean;
  lastProgressAt: number;
  heldNote: string | null;
}

export interface JobMessage {
  id: string;
  goalId: string;
  type: "ask" | "project" | "approval" | "decision" | "pull_request";
  title: string;
  choices: string[];
  status: "open" | "approved" | "declined" | "answered" | "expired" | "used";
  answer: string | null;
  turn: number;
  at: number;
  projects?: Array<{ name: string; path: string }>;
  decisionId?: string;
  screenHash?: string | null;
  exact?: string;
  actionKind?: GateActionKind;
  /** Null for an approval asked for by hand: it then only covers a call whose exact text is the same. */
  fingerprint?: string | null;
  usedBy?: string;
  /** `chief job approve` has told the worker yes; asking again is a new request. */
  told?: boolean;
}

/** What the hook and the worker's command need to know, in a file only this user can read. */
export interface JobFile {
  jobId: string;
  token: string;
  socketPath: string;
  kind: GoalRecord["kind"];
  homeDir: string;
  knifeDir: string;
  chiefBin: string;
  chiefRoot: string;
  ownRoots: string[];
  waitMs: number;
}

export interface GateAnswer {
  decision: "allow" | "deny";
  reason: string;
}

const PROGRESS_EVERY_MS = 20_000;
const TURN_LIMIT_MS = 2 * 3_600_000;
const SETTLE_MS = 30_000;
const PR_YES = "Open a draft PR";
const PR_NO = "Not now";
const ACTIVE = new Set(["queued", "planning", "running", "verifying", "needs_you"]);
const packageRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..");

export class JobService {
  private readonly config: ChiefConfig;
  private readonly store: ChiefStore;
  private readonly brain: ChiefBrain;
  private readonly host: JobHost;
  private readonly nowFn: () => number;
  private readonly cli: string[];
  private readonly pollMs: number;
  readonly waitMs: number;
  private readonly ps: string;
  private readonly inFlight = new Map<string, Promise<void>>();
  private readonly waiters = new Map<string, Set<() => void>>();
  private timer: NodeJS.Timeout | null = null;
  private stopped = false;

  constructor(deps: JobServiceDeps) {
    this.config = deps.config;
    this.store = deps.store;
    this.brain = deps.brain;
    this.host = deps.host;
    this.nowFn = deps.nowFn ?? (() => Date.now());
    const dist = path.join(packageRoot, "dist", "cli.js");
    this.cli = deps.cli ?? [process.execPath, fs.existsSync(dist) ? dist : path.join(packageRoot, "bin", "chief.mjs")];
    this.pollMs = deps.pollMs ?? 500;
    this.waitMs = deps.waitMs ?? 540_000;
    this.ps = deps.ps ?? "/bin/ps";
  }

  // ─── Requests ───

  static handles(method: string): boolean {
    return method.startsWith("job.");
  }

  async handle(method: string, params: Record<string, unknown>): Promise<unknown> {
    switch (method) {
      case "job.submit":
        return this.submit(params);
      case "job.answer":
        return this.answer(params);
      case "job.retarget":
        return this.retarget(params);
      case "job.stop":
        return this.stopJob(params);
      case "job.preview":
        return this.preview(params);
      case "job.events":
        return this.events(params);
      // From the worker, with its own token
      case "job.done":
      case "job.ask":
      case "job.note":
      case "job.hello":
      case "job.approve":
      case "job.gate": {
        const goal = this.authorise(params);
        if (method === "job.done") return this.workerDone(goal, params);
        if (method === "job.ask") return this.workerAsk(goal, params);
        if (method === "job.note") return this.workerNote(goal, params);
        if (method === "job.approve") return this.workerApprove(goal, params);
        if (method === "job.gate") return this.gate(goal, params);
        this.patch(goal.id, { gateReadyAt: this.nowFn() });
        return { ok: true };
      }
      default:
        throw new Error(`Unknown method: ${method}`);
    }
  }

  submit(params: Record<string, unknown>): { goalId: string; duplicate: boolean } {
    const requestId = required(params, "requestId");
    const conversationId = required(params, "conversationId");
    const text = required(params, "text");
    const now = this.nowFn();
    const runtime = asRuntime(params.runtime);
    const projectPath = params.projectPath ? this.checkFolder(String(params.projectPath)) : null;

    // One transaction, so two callers (or a retry across a restart) cannot both create the job
    this.store.db.exec("BEGIN IMMEDIATE");
    let goal: GoalRecord;
    let fresh = false;
    try {
      const known = this.store.getKv(`request:${requestId}`) ?? this.store.getGoalByRequestId(requestId)?.id;
      if (known) {
        this.store.db.exec("COMMIT");
        return { goalId: known, duplicate: true };
      }
      const existing = this.store.getGoalByConversation(conversationId);
      if (existing) {
        goal = existing;
      } else {
        fresh = true;
        goal = this.store.createGoal({
          title: titleFrom(text),
          prompt: text,
          repoPath: projectPath,
          preferredRuntime: runtime ?? runtimeFromText(text) ?? "auto",
          kind: guessKind(text),
          conversationId,
          requestId,
          now,
        });
        this.save(goal.id, {
          ...blankState(),
          projectFixed: projectPath !== null,
          said: [text],
          context: contextText(params.context),
        });
      }
      this.store.insertKv(`request:${requestId}`, goal.id);
      this.store.db.exec("COMMIT");
    } catch (err) {
      this.store.db.exec("ROLLBACK");
      throw err;
    }
    if (!fresh) this.hear(goal, text);
    this.host.changed();
    this.kick();
    return { goalId: goal.id, duplicate: false };
  }

  /** A new message in a conversation Chief already knows. */
  private hear(goal: GoalRecord, text: string): void {
    const state = this.state(goal.id);
    this.patch(goal.id, { said: [...state.said, text] });
    // Speaking while a question is open answers it. An approval is never given this way.
    const open = this.openMessages(goal.id).filter((m) => m.type !== "approval").pop();
    if (open && open.type !== "pull_request") {
      this.applyAnswer(goal, open, text);
      return;
    }
    if (open) void this.closeMessage(open, "expired");
    this.tellWorker(goal.id, text);
  }

  /** Queues a message for the worker; it goes out now if the worker is free. */
  private tellWorker(goalId: string, text: string): void {
    const goal = this.store.getGoal(goalId)!;
    this.patch(goalId, { queue: [...this.state(goalId).queue, text], retried: false });
    this.store.updateGoal(goalId, { verifyRounds: 0, criticRounds: 0 }, this.nowFn());
    if (!["planning", "running", "verifying"].includes(goal.status) && !this.inFlight.has(goalId))
      this.store.updateGoal(goalId, { status: "queued" }, this.nowFn());
  }

  answer(params: Record<string, unknown>): { ok: boolean } {
    const goal = this.goalFor(params);
    const message = this.message(goal.id, required(params, "messageId"));
    if (!message) throw new Error("Unknown message for this conversation");
    if (message.status !== "open") return { ok: true };

    if (message.type === "approval") {
      // Only an explicit yes or no counts, never words
      if (typeof params.approved !== "boolean") throw new Error("An approval needs approved: true or false");
      this.settleApproval(goal, message, params.approved);
    } else {
      const said = [params.choice, params.text].find((v): v is string => typeof v === "string" && v.trim() !== "");
      if (!said) throw new Error("An answer needs a choice or text");
      this.applyAnswer(goal, message, said.trim());
    }
    this.host.changed();
    this.kick();
    return { ok: true };
  }

  private settleApproval(goal: GoalRecord, message: JobMessage, approved: boolean): void {
    const waiting = (this.waiters.get(message.id)?.size ?? 0) > 0;
    this.closeMessage(message, approved ? "approved" : "declined", approved ? "Approved" : "Declined");
    if (message.decisionId) {
      this.track(goal.id, () => this.settleScreenApproval(goal, message, approved));
    } else if (!waiting) {
      this.tellWorker(
        goal.id,
        approved
          ? `He approved this, once and exactly as shown. Make the same call again now, unchanged:\n${message.exact}`
          : `He declined "${message.title}". Do not do it, in this or any other way. Finish without it and say what was left out.`
      );
    }
  }

  /** An approval for a prompt on a tab's screen: Enter goes in only if that same prompt is still showing. */
  private async settleScreenApproval(goal: GoalRecord, message: JobMessage, approved: boolean): Promise<void> {
    const dec = this.store.getDecision(message.decisionId!);
    const thread = dec?.threadId ? this.store.getThread(dec.threadId) : null;
    if (!dec || dec.status !== "open") return;
    if (!approved) {
      this.store.resolveDecision(dec.id, "dismissed", "Declined", this.nowFn());
      this.tellWorker(goal.id, `He declined "${message.title}". Do not do it, in this or any other way.`);
      return;
    }
    const same = thread !== null && thread.state === "waiting_approval" && thread.lastScreenHash === message.screenHash;
    const pressed = same && (await this.host.pressEnter(thread));
    this.store.resolveDecision(dec.id, pressed ? "approved" : "expired", pressed ? "Approved" : "The prompt had changed", this.nowFn());
    if (!pressed) this.progress(goal, "That changed before your approval arrived, so nothing was run.");
  }

  private applyAnswer(goal: GoalRecord, message: JobMessage, said: string): void {
    this.closeMessage(message, "answered", said);
    if (message.type === "project") {
      const project = projectFromAnswer(said, message.projects ?? [], readManifest(this.config.knifeDir), this.nowFn());
      if (!project) {
        this.askWhichProject(goal, message.projects ?? [], `I don't know a project called "${toLine(said, 60).replace(/[.]$/, "")}". Which one is it?`);
        return;
      }
      this.store.updateGoal(goal.id, { repoPath: project.path, status: "queued" }, this.nowFn());
      this.patch(goal.id, { projectFixed: true });
      return;
    }
    if (message.type === "pull_request" || message.type === "decision") {
      this.track(goal.id, () => this.settleDecision(goal, message, said));
      return;
    }
    this.tellWorker(goal.id, `His answer to "${message.title}": ${said}`);
  }

  private async settleDecision(goal: GoalRecord, message: JobMessage, said: string): Promise<void> {
    const dec = this.store.getDecision(message.decisionId!);
    if (!dec || dec.status !== "open") return;
    const yes = said.toLowerCase() === (message.choices[0] ?? "").toLowerCase() || /^(yes|yep|yeah|sure|ok|okay|do it|go ahead)\b/i.test(said);
    if (message.type === "pull_request") {
      if (!yes) {
        await this.host.resolveDecision(dec.id, "dismissed", "Not now");
        return;
      }
      try {
        await this.host.resolveDecision(dec.id, "approve");
        const url = this.store.getGoal(goal.id)?.prUrl;
        this.emit(goal, "result", {
          text: "The draft pull request is open.",
          links: url ? [{ title: "Pull request", url }] : [],
          images: [],
          ok: true,
        });
      } catch {
        this.emit(goal, "result", { text: "The draft pull request couldn't be opened. The work is safe on your Mac.", links: [], images: [], ok: false });
      }
      return;
    }
    if (dec.kind === "verify_failed") {
      if (yes || !message.choices.includes(said)) {
        this.store.resolveDecision(dec.id, "approved", said, this.nowFn());
        this.store.updateGoal(goal.id, { verifyRounds: 0, criticRounds: 0 }, this.nowFn());
        this.tellWorker(goal.id, `The checks on your work still fail:\n${dec.detail.slice(0, 1500)}\n${yes ? "Try again." : `He says: ${said}`}`);
      } else {
        this.store.resolveDecision(dec.id, "dismissed", said, this.nowFn());
        this.finish(goal, { text: "This didn't pass its checks, so I left it as it is.", links: [], images: [], failed: true });
      }
      return;
    }
    if (dec.kind === "circuit_breaker" && !yes && message.choices.includes(said)) {
      this.store.resolveDecision(dec.id, "dismissed", said, this.nowFn());
      await this.stopWork(goal);
      this.emit(goal, "stopped", { text: "Stopped." });
      return;
    }
    this.store.resolveDecision(dec.id, "edited", said, this.nowFn());
    this.tellWorker(goal.id, dec.kind === "circuit_breaker" && yes ? "Keep going." : said);
  }

  async retarget(params: Record<string, unknown>): Promise<{ ok: boolean }> {
    const goal = this.goalFor(params);
    const runtime = asRuntime(params.runtime);
    const projectPath = params.projectPath ? this.checkFolder(String(params.projectPath)) : null;
    if (!runtime && !projectPath) throw new Error("Nothing to change: give a projectPath or a runtime");
    const before = this.state(goal.id);
    await this.stopWork(goal);
    this.save(goal.id, {
      ...blankState(),
      token: before.token,
      turn: before.turn,
      said: before.said,
      context: before.context,
      lastProgressAt: before.lastProgressAt,
      projectFixed: projectPath !== null || (before.projectFixed && goal.repoPath !== null) || goal.repoPath !== null,
    });
    this.store.updateGoal(
      goal.id,
      {
        status: "queued",
        sessionId: null,
        summary: null,
        verifyCmd: null,
        verifyRounds: 0,
        criticRounds: 0,
        projectKey: projectPath ? null : goal.projectKey,
        repoPath: projectPath ?? goal.repoPath,
        preferredRuntime: runtime ?? goal.preferredRuntime,
      },
      this.nowFn()
    );
    this.host.changed();
    this.kick();
    return { ok: true };
  }

  async stopJob(params: Record<string, unknown>): Promise<{ ok: boolean }> {
    const goal = this.goalFor(params);
    if (!ACTIVE.has(goal.status) && this.state(goal.id).queue.length === 0) return { ok: true };
    await this.stopWork(goal);
    this.emit(goal, "stopped", { text: "Stopped." });
    this.host.changed();
    return { ok: true };
  }

  /** Ends the worker and everything waiting on it. The session and the worktree stay, so a follow-up can resume. */
  private async stopWork(goal: GoalRecord): Promise<void> {
    const state = this.state(goal.id);
    this.store.updateGoal(goal.id, { status: "cancelled" }, this.nowFn());
    this.patch(goal.id, { queue: [], pid: null, pidStart: null, turnStartedAt: null, needsVerify: false, heldNote: null, done: null });
    this.expireMessages(goal.id);
    for (const d of this.store.listOpenDecisionsForGoal(goal.id)) this.store.resolveDecision(d.id, "expired", "Stopped", this.nowFn());
    if (state.pid !== null) {
      const pid = state.pid;
      signalGroup(pid, "SIGTERM");
      setTimeout(() => signalGroup(pid, "SIGKILL"), 5000).unref();
    }
    if (goal.kind === "code" && !state.headless) await this.host.closeWorker(goal);
  }

  async preview(params: Record<string, unknown>): Promise<{
    kind: string;
    projectPath: string | null;
    projectName: string | null;
    runtime: RuntimeKind;
    confidence: number;
  }> {
    const plan = await this.brain.planJob({ text: required(params, "text"), context: "", entries: readManifest(this.config.knifeDir) });
    const { kind, projectPath, projectName, runtime, confidence } = plan;
    return { kind, projectPath, projectName, runtime: kind === "errand" ? "claude" : runtime, confidence };
  }

  events(params: Record<string, unknown>): { events: JobEvent[]; last: number } {
    const after = Number(params.after ?? 0);
    if (!Number.isFinite(after) || after < 0) throw new Error("after must be a sequence number");
    const limit = Math.min(500, Math.max(1, Math.trunc(Number(params.limit ?? 200)) || 200));
    const events = this.store.listJobEvents(after, limit);
    return { events, last: events.at(-1)?.seq ?? after };
  }

  // ─── The worker's own command ───

  private authorise(params: Record<string, unknown>): GoalRecord {
    const goal = this.store.getGoal(String(params.jobId ?? ""));
    const token = Buffer.from(String(params.token ?? ""));
    const mine = Buffer.from(goal ? (this.peek(goal.id)?.token ?? "") : "");
    if (!goal || mine.length === 0 || token.length !== mine.length || !crypto.timingSafeEqual(token, mine))
      throw new Error("This job's token is not valid");
    if (goal.status === "cancelled") throw new Error("This job was stopped. End your turn.");
    return goal;
  }

  private workerDone(goal: GoalRecord, params: Record<string, unknown>): { ok: boolean; message?: string } {
    const text = required(params, "text");
    const problem = problemWithResult(text);
    if (problem && !this.state(goal.id).doneRejected) {
      this.patch(goal.id, { doneRejected: true });
      return { ok: false, message: `${problem} Say it again: outcome first, at most two short sentences, plain words.` };
    }
    const links = (Array.isArray(params.links) ? params.links : []).flatMap((raw) => {
      const [title, url] = splitLink(String(raw));
      return /^https?:\/\//.test(url) ? [{ title, url }] : [];
    });
    const images = (Array.isArray(params.images) ? params.images : []).map(String).filter((p) => path.isAbsolute(p) && fs.existsSync(p));
    this.patch(goal.id, { done: { text, links, images, failed: params.failed === true } });
    return { ok: true };
  }

  private workerAsk(goal: GoalRecord, params: Record<string, unknown>): { ok: boolean; messageId: string } {
    const text = required(params, "text");
    const choices = (Array.isArray(params.choices) ? params.choices : []).map((c) => toLine(String(c), 60).replace(/\.$/, "")).filter(Boolean).slice(0, 5);
    return { ok: true, messageId: this.ask(goal, text, choices, { type: "ask" }).id };
  }

  private workerNote(goal: GoalRecord, params: Record<string, unknown>): { ok: boolean } {
    this.progress(goal, required(params, "text"));
    return { ok: true };
  }

  private async workerApprove(goal: GoalRecord, params: Record<string, unknown>): Promise<{ status: "approved" | "declined" | "waiting" }> {
    const exact = required(params, "exact");
    const title = required(params, "title");
    const waitMs = typeof params.waitMs === "number" ? params.waitMs : this.waitMs;
    // Asking again for the same text joins the open request, or reads an answer that came meanwhile
    const same = this.messages(goal.id).filter((m) => m.type === "approval" && m.fingerprint === null && m.exact === exact);
    let message = same.find((m) => m.status === "open" || (m.status === "approved" && !m.told));
    message ??= this.askApproval(goal, { title, exact, actionKind: asActionKind(params.kind), fingerprint: null });
    if (message.status === "open") await this.waitFor(message.id, waitMs);
    const answered = this.message(goal.id, message.id)!;
    const { status } = answered;
    if (status === "approved") this.saveMessage({ ...answered, told: true });
    return { status: status === "approved" ? "approved" : status === "open" ? "waiting" : "declined" };
  }

  private gateContext(goal: GoalRecord, cwd: string): GateContext {
    const file = this.jobFile(goal);
    return { kind: file.kind, cwd, homeDir: file.homeDir, ownRoots: file.ownRoots, knifeDir: file.knifeDir, chiefBin: file.chiefBin, chiefRoot: file.chiefRoot };
  }

  /** Holds a call that needs approval until it is approved for exactly this content, and lets it through once. */
  private async gate(goal: GoalRecord, params: Record<string, unknown>): Promise<GateAnswer> {
    const tool = required(params, "tool");
    const input = (params.input && typeof params.input === "object" ? params.input : {}) as Record<string, unknown>;
    const cwd = required(params, "cwd");
    const callId = String(params.callId ?? "");
    const deadline = Date.now() + this.waitMs;

    for (;;) {
      if (this.store.getGoal(goal.id)?.status === "cancelled") return { decision: "deny", reason: "This job was stopped. End your turn." };
      const verdict = classifyToolCall(tool, input, this.gateContext(goal, cwd));
      if (verdict.decision === "pass") return { decision: "allow", reason: "" };
      if (verdict.decision === "deny") return { decision: "deny", reason: verdict.reason ?? "Not allowed from a phone job." };

      // Read again on every pass: an attached file may have changed while he was deciding
      const fingerprint = fingerprintToolCall(tool, input, cwd, this.config.homeDir);
      const exact = renderExact(tool, input, cwd, this.config.homeDir);
      const covers = (m: JobMessage) =>
        m.type === "approval" && (m.fingerprint === fingerprint || (m.fingerprint === null && m.exact?.trim() === exact.trim()));
      const mine = this.messages(goal.id).filter(covers);

      if (callId && mine.some((m) => m.status === "used" && m.usedBy === callId)) return { decision: "allow", reason: "Approved" };
      const approved = mine.find((m) => m.status === "approved");
      if (approved) {
        this.saveMessage({ ...approved, status: "used", usedBy: callId });
        return { decision: "allow", reason: "Approved by Eddie, once" };
      }
      if (mine.some((m) => m.status === "declined" && m.turn === this.state(goal.id).turn))
        return { decision: "deny", reason: "He declined this. Do not do it in any other way; finish without it and say what was left out." };

      const open =
        mine.find((m) => m.status === "open") ??
        this.askApproval(goal, { title: verdict.title ?? "Go ahead?", exact, actionKind: verdict.actionKind ?? "other", fingerprint });
      const left = deadline - Date.now();
      if (left <= 0)
        return { decision: "deny", reason: "He has not answered yet. End your turn now without trying again; you will be woken with his answer." };
      await this.waitFor(open.id, left);
    }
  }

  // ─── Messages that wait for him ───

  private askApproval(
    goal: GoalRecord,
    a: { title: string; exact: string; actionKind: GateActionKind; fingerprint: string | null; decisionId?: string; screenHash?: string | null }
  ): JobMessage {
    const message = this.newMessage(goal, { type: "approval", ...a, title: toLine(a.title, 80) || "Go ahead?" });
    this.emit(goal, "approval", { messageId: message.id, title: message.title, exact: a.exact, actionKind: a.actionKind });
    return message;
  }

  private ask(goal: GoalRecord, text: string, choices: string[], extra: Partial<JobMessage> & Pick<JobMessage, "type">): JobMessage {
    const message = this.newMessage(goal, { title: toLine(text, 400), choices, ...extra });
    this.emit(goal, "question", { messageId: message.id, text: message.title, choices });
    return message;
  }

  private askWhichProject(goal: GoalRecord, projects: Array<{ name: string; path: string }>, text = "Which project is this for?"): void {
    this.store.updateGoal(goal.id, { status: "needs_you", summary: "Waiting to hear which project this is for." }, this.nowFn());
    this.ask(goal, text, projects.map((p) => p.name), { type: "project", projects });
  }

  private newMessage(goal: GoalRecord, m: Partial<JobMessage> & Pick<JobMessage, "type" | "title">): JobMessage {
    const message: JobMessage = {
      choices: [],
      status: "open",
      answer: null,
      turn: this.state(goal.id).turn,
      at: this.nowFn(),
      ...m,
      id: `m_${crypto.randomUUID()}`,
      goalId: goal.id,
    };
    this.saveMessage(message);
    return message;
  }

  private saveMessage(m: JobMessage): void {
    this.store.setKv(`msg:${m.goalId}:${m.id}`, JSON.stringify(m));
  }

  private message(goalId: string, id: string): JobMessage | null {
    const raw = this.store.getKv(`msg:${goalId}:${id}`);
    return raw ? (JSON.parse(raw) as JobMessage) : null;
  }

  private messages(goalId: string): JobMessage[] {
    return this.store
      .listKv(`msg:${goalId}:`)
      .map((r) => JSON.parse(r.value) as JobMessage)
      .sort((a, b) => a.at - b.at);
  }

  private openMessages(goalId: string): JobMessage[] {
    return this.messages(goalId).filter((m) => m.status === "open");
  }

  /** For the snapshot. Messages about a decision are left out: the snapshot has the decision itself. */
  openQuestions(): OpenQuestion[] {
    return this.store.listUnfinishedJobs().flatMap((goal) =>
      this.openMessages(goal.id)
        .filter((m) => !m.decisionId)
        .map((m) => ({
          goalId: goal.id,
          conversationId: goal.conversationId!,
          messageId: m.id,
          type: m.type === "approval" ? ("approval" as const) : ("question" as const),
          text: m.title,
          choices: m.choices,
          exact: m.exact ?? null,
        }))
    );
  }

  /** Ends what is still open, and approvals that were given but never used. */
  private expireMessages(goalId: string): void {
    for (const m of this.messages(goalId)) if (m.status === "open" || m.status === "approved") this.closeMessage(m, "expired", m.answer);
  }

  private closeMessage(m: JobMessage, status: JobMessage["status"], answer: string | null = null): void {
    this.saveMessage({ ...m, status, answer });
    for (const wake of [...(this.waiters.get(m.id) ?? [])]) wake();
  }

  private waitFor(messageId: string, ms: number): Promise<void> {
    return new Promise((resolve) => {
      const set = this.waiters.get(messageId) ?? new Set();
      this.waiters.set(messageId, set);
      const finish = () => {
        clearTimeout(timer);
        set.delete(finish);
        if (set.size === 0) this.waiters.delete(messageId);
        resolve();
      };
      const timer = setTimeout(finish, ms);
      timer.unref();
      set.add(finish);
    });
  }

  // ─── Running ───

  /** Picks up jobs left behind by a restart, exactly once each. */
  async start(): Promise<void> {
    this.stopped = false;
    for (const goal of this.store.listUnfinishedJobs()) {
      const state = this.state(goal.id);
      if (goal.status === "planning") {
        if (goal.kind === "code" && !state.headless && state.briefTyped) this.store.updateGoal(goal.id, { status: "running" });
        else {
          // Nothing reached a worker yet: clear up a half-opened one and begin again
          if (goal.kind === "code" && !state.headless) await this.host.closeWorker(goal);
          this.store.updateGoal(goal.id, { status: "queued" });
        }
      } else if (goal.status === "verifying") {
        this.store.updateGoal(goal.id, { status: "running" });
        if (state.headless) this.patch(goal.id, { needsVerify: true });
      }
    }
    this.kick();
  }

  stop(): void {
    this.stopped = true;
    if (this.timer) clearTimeout(this.timer);
    this.timer = null;
  }

  kick(): void {
    if (this.stopped) return;
    if (this.timer) clearTimeout(this.timer);
    this.timer = setTimeout(() => {
      this.timer = null;
      void this.pump();
    }, 0);
  }

  /** Waits for work already started. For tests and shutdown. */
  async settle(): Promise<void> {
    while (this.inFlight.size > 0) await Promise.all(this.inFlight.values());
  }

  running(): number {
    return this.store.listUnfinishedJobs().filter((g) => g.status === "running" || g.status === "planning").length;
  }

  /** One pass over every unfinished job. Called on each tick, and more often while a headless turn runs. */
  async pump(): Promise<void> {
    if (this.stopped) return;
    const mode = this.host.mode();
    let polling = false;
    let running = this.running() + this.host.otherWorkers();

    for (const goal of this.store.listUnfinishedJobs()) {
      const state = this.state(goal.id);
      if (state.heldNote && this.nowFn() - state.lastProgressAt >= PROGRESS_EVERY_MS) this.progress(goal, state.heldNote);
      // Decided before the next line, or a check that is still under way would end the polling
      if (goal.status === "running" && state.headless) polling = true;
      if (this.inFlight.has(goal.id)) continue;

      if (goal.status === "needs_you" && state.queue.length > 0) {
        // Said while the work was being checked
        this.store.updateGoal(goal.id, { status: "queued" }, this.nowFn());
        this.kick();
        continue;
      }
      if (goal.status === "queued") {
        if (mode === "shadow") {
          if (!state.toldWaiting) {
            this.patch(goal.id, { toldWaiting: true });
            this.progress(goal, "Chief is only watching right now, so this is waiting. Turn on Jobs on your Mac to start it.");
          }
          continue;
        }
        if (running >= this.config.maxConcurrentSpawned) continue;
        running++;
        this.track(goal.id, () => this.launch(goal.id));
      } else if (goal.status === "running" && state.headless) {
        if (state.needsVerify) {
          this.track(goal.id, async () => {
            this.patch(goal.id, { needsVerify: false });
            await this.host.verify(this.store.getGoal(goal.id)!);
          });
        } else {
          this.track(goal.id, () => this.checkTurn(goal.id));
        }
      }
    }
    this.syncDecisions();
    if (polling && !this.timer && !this.stopped) {
      this.timer = setTimeout(() => {
        this.timer = null;
        void this.pump();
      }, this.pollMs);
      this.timer.unref();
    }
  }

  private track(goalId: string, work: () => Promise<void>): void {
    const before = this.inFlight.get(goalId) ?? Promise.resolve();
    const run: Promise<void> = before
      .then(work)
      .catch((err: unknown) => {
        const goal = this.store.getGoal(goalId);
        if (goal && ACTIVE.has(goal.status)) this.fail(goal, err instanceof Error ? err.message : String(err));
      })
      .finally(() => {
        if (this.inFlight.get(goalId) !== run) return;
        this.inFlight.delete(goalId);
        // A message that arrived meanwhile
        const goal = this.store.getGoal(goalId);
        if (goal?.status === "queued") this.kick();
      });
    this.inFlight.set(goalId, run);
  }

  private async launch(goalId: string): Promise<void> {
    let goal = this.store.updateGoal(goalId, { status: "planning" }, this.nowFn())!;
    let state = this.state(goalId);

    if (state.planned && (state.hasSession || (goal.kind === "code" && !state.headless && state.briefTyped))) {
      await this.deliver(goal);
      return;
    }
    if (!state.planned) {
      const plan = await this.plan(goal, state);
      if (this.store.getGoal(goalId)?.status !== "planning") return; // stopped while planning
      if (!state.projectFixed && mustAskWhichProject(plan)) {
        this.askWhichProject(goal, plan.choices);
        return;
      }
      goal = this.applyPlan(goal, plan);
      state = this.state(goalId);
    }
    const delivered = this.state(goalId).queue.length;
    if (goal.kind === "code" && !state.headless) {
      this.patch(goalId, { queue: [] });
      if (!(await this.host.dispatchCode(goal))) {
        const now = this.store.getGoal(goalId)!;
        if (ACTIVE.has(now.status) || now.status === "failed") this.fail(now, now.summary ?? "");
      }
      return;
    }
    if (goal.kind === "code") this.patch(goalId, { cwd: this.host.prepareHeadlessCode(goal) });
    const extra = state.said.slice(1).map((s) => `He added: ${s}`).join("\n");
    await this.startTurn(
      this.store.getGoal(goalId)!,
      buildBrief({
        kind: goal.kind,
        runtime: goal.preferredRuntime as RuntimeKind,
        jobId: goal.id,
        chief: this.writeShim(),
        request: [state.said[0] ?? goal.prompt, extra].filter(Boolean).join("\n"),
        context: state.context,
        projectName: state.projectName,
      }),
      delivered
    );
  }

  private async plan(goal: GoalRecord, state: JobState): Promise<JobPlan> {
    const entries = readManifest(this.config.knifeDir);
    const plan = await this.brain.planJob({ text: state.said.join("\n") || goal.prompt, context: state.context, entries });
    if (state.projectFixed && goal.repoPath) {
      const name = entries.find((e) => e.path === goal.repoPath)?.name ?? path.basename(goal.repoPath);
      return { ...plan, projectPath: goal.repoPath, projectName: name, confidence: 1 };
    }
    // A weak guess about a project it may not need is dropped, not acted on
    return plan.kind !== "code" && plan.confidence < CONFIDENT && plan.choices.length === 0
      ? { ...plan, projectPath: null, projectName: null }
      : plan;
  }

  private applyPlan(goal: GoalRecord, plan: JobPlan): GoalRecord {
    let kind = plan.kind;
    // A folder without git has nothing to branch or review: the change is made in place, as an errand
    if (kind === "code" && !resolveRepoCheckout(plan.projectPath, this.config.augmentedPath)) kind = "errand";
    const wanted = goal.preferredRuntime === "auto" ? plan.runtime : goal.preferredRuntime;
    const runtime = kind === "errand" ? "claude" : wanted;
    const updated = this.store.updateGoal(
      goal.id,
      { kind, title: plan.title, repoPath: plan.projectPath, preferredRuntime: runtime },
      this.nowFn()
    )!;
    this.patch(goal.id, {
      planned: true,
      headless: kind !== "code" || runtime !== "claude",
      projectName: plan.projectName,
      cwd: kind === "code" ? null : (plan.projectPath ?? this.config.homeDir),
    });
    this.emit(updated, "started", {
      projectName: plan.projectName,
      projectPath: plan.projectPath,
      runtime,
      kind,
      title: plan.title,
    });
    if (wanted !== runtime) this.progress(updated, "Claude is doing this one: only Claude can be held back before it sends or deletes something.");
    return updated;
  }

  /** Hands the worker what is waiting for it. */
  private async deliver(goal: GoalRecord): Promise<void> {
    const state = this.state(goal.id);
    const delivered = state.queue.length;
    const text = state.queue.join("\n\n");
    if (!text) {
      this.store.updateGoal(goal.id, { status: "needs_you" }, this.nowFn());
      return;
    }
    // He is moving on, so an old "ready to review" no longer stands
    for (const d of this.store.listOpenDecisionsForGoal(goal.id)) {
      if (d.kind === "ready_to_review" || d.kind === "verify_failed") this.store.resolveDecision(d.id, "expired", "Followed up", this.nowFn());
    }
    for (const m of this.openMessages(goal.id)) if (m.type === "pull_request" || m.type === "decision") this.closeMessage(m, "expired");
    this.patch(goal.id, { done: null, doneRejected: false });
    const runtime = goal.preferredRuntime as RuntimeKind;
    const message = followUp(text, runtime, goal.id, this.writeShim());
    if (state.headless) {
      await this.startTurn(goal, message, delivered);
      return;
    }
    this.store.updateGoal(goal.id, { status: "running" }, this.nowFn());
    this.markDelivered(goal.id);
    if (!(await this.host.continueCode(this.store.getGoal(goal.id)!, message))) {
      this.fail(goal, "The worker could not be reopened");
      return;
    }
    this.patch(goal.id, { queue: this.state(goal.id).queue.slice(delivered) });
  }

  /** `delivered`: how many queued messages the prompt already contains. */
  private async startTurn(goal: GoalRecord, prompt: string, delivered: number): Promise<void> {
    const runtime = goal.preferredRuntime as RuntimeKind;
    let state = this.state(goal.id);
    if (runtime === "claude" && !state.hasSession) {
      goal = this.store.updateGoal(goal.id, { sessionId: crypto.randomUUID() }, this.nowFn())!;
      state = this.patch(goal.id, { configDir: await pickClaudeConfigDir(this.config) });
      if (this.store.getGoal(goal.id)?.status === "cancelled") return;
    }
    const turn = state.turn + 1;
    // Written before the process exists: after a crash here, a missing .out file proves it never ran
    this.patch(goal.id, {
      turn,
      turnStartedAt: this.nowFn(),
      pid: null,
      pidStart: null,
      done: null,
      doneRejected: false,
      queue: this.state(goal.id).queue.slice(delivered),
    });
    this.store.updateGoal(goal.id, { status: "running", summary: null }, this.nowFn());
    const base = this.turnBase(goal.id, turn);
    const jobFile = this.writeJobFile(goal);
    const pid = startDetached({
      base,
      cwd: state.cwd ?? this.config.homeDir,
      env: headlessEnv(this.config, state.configDir, this.workerEnv(goal)),
      command: buildTurn({
        runtime,
        kind: goal.kind,
        sessionId: goal.sessionId,
        resume: state.hasSession,
        prompt,
        cwd: state.cwd ?? this.config.homeDir,
        settings: JSON.stringify(this.hookSettings(jobFile)),
        agyModel: this.config.agyModel,
        lastMessageFile: `${base}.last`,
      }),
    });
    if (pid === null) throw new Error("The agent could not be started");
    this.patch(goal.id, { pid });
    this.patch(goal.id, { pidStart: (await processStart(pid, this.ps)) ?? null });
    this.kick();
  }

  private async checkTurn(goalId: string): Promise<void> {
    const goal = this.store.getGoal(goalId);
    const state = this.state(goalId);
    if (!goal || goal.status !== "running" || state.turnStartedAt === null) return;
    const base = this.turnBase(goalId, state.turn);
    let files = readTurnFiles(base);
    if (!files) {
      const start = state.pid === null ? null : await processStart(state.pid, this.ps);
      if (start === undefined) return; // can't tell: look again next time, never call a working agent dead
      if (start !== null && (state.pidStart === null || start === state.pidStart)) {
        if (state.pidStart === null) this.patch(goalId, { pidStart: start });
        if (this.nowFn() - state.turnStartedAt <= TURN_LIMIT_MS) return;
        signalGroup(state.pid!, "SIGKILL");
        this.finish(goal, { text: "This didn't finish. It ran for two hours, so I stopped it.", links: [], images: [], failed: true });
        return;
      }
      files = readTurnFiles(base); // it may have ended between the two looks
    }
    if (this.store.getGoal(goalId)?.status !== "running") return;
    if (!files) {
      this.recoverTurn(goal, state, fs.existsSync(`${base}.out`));
      return;
    }

    let last = "";
    try {
      last = fs.readFileSync(`${base}.last`, "utf8");
    } catch {
      // Codex only
    }
    const runtime = goal.preferredRuntime as RuntimeKind;
    const out = parseTurn(runtime, files.stdout, last, files.exitCode);
    if (out.sessionId) this.store.updateGoal(goalId, { sessionId: out.sessionId }, this.nowFn());
    const now = this.patch(goalId, { pid: null, pidStart: null, turnStartedAt: null, hasSession: state.hasSession || out.sessionId !== null });

    const question = !canUseChief(runtime) ? /^QUESTION:\s*([\s\S]+)$/m.exec(out.text)?.[1] : undefined;
    if (question) this.ask(goal, question, [], { type: "ask" });
    if (now.queue.length > 0 && now.hasSession) {
      // He said more while it worked. What it finished is still worth telling him, unless the turn only ended to ask him something.
      const asked = this.messages(goalId).some((m) => m.turn === now.turn && (m.type === "ask" || m.type === "approval"));
      if (now.done || (out.ok && !asked)) this.emitResult(goal, now.done ?? { text: out.text, links: [], images: [], failed: false });
      this.store.updateGoal(goalId, { status: "queued" }, this.nowFn());
      return;
    }
    if (this.openMessages(goalId).length > 0) {
      this.store.updateGoal(goalId, { status: "needs_you", summary: "Waiting for your answer." }, this.nowFn());
      return;
    }
    if (goal.kind === "code" && out.ok) {
      this.patch(goalId, { done: now.done ?? { text: out.text, links: [], images: [], failed: false }, needsVerify: true });
      return;
    }
    this.finish(goal, now.done ?? { text: out.text || "The agent stopped without an answer.", links: [], images: [], failed: !out.ok });
  }

  /** The turn's process is gone and left no exit code: a restart of the Mac, or something killed it. */
  private recoverTurn(goal: GoalRecord, state: JobState, ran: boolean): void {
    if (ran && state.retried) {
      this.finish(goal, { text: "This didn't finish. It was cut off twice.", links: [], images: [], failed: true });
      return;
    }
    const started = goal.preferredRuntime === "claude" && this.claudeSessionExists(goal.sessionId, state.configDir);
    this.patch(goal.id, {
      retried: ran || state.retried,
      pid: null,
      pidStart: null,
      turnStartedAt: null,
      hasSession: state.hasSession || started,
      // Without a session to resume, launch() writes the brief again from what he said
      queue: state.hasSession || started ? [ran ? INTERRUPTED : (state.said.at(-1) ?? goal.prompt), ...state.queue] : state.queue,
    });
    this.store.updateGoal(goal.id, { status: "queued" }, this.nowFn());
  }

  private claudeSessionExists(sessionId: string | null, configDir: string | null): boolean {
    if (!sessionId) return false;
    const projects = path.join(configDir ?? path.join(this.config.homeDir, ".claude"), "projects");
    try {
      return fs.readdirSync(projects).some((d) => fs.existsSync(path.join(projects, d, `${sessionId}.jsonl`)));
    } catch {
      return false;
    }
  }

  private fail(goal: GoalRecord, why: string): void {
    this.store.recordAudit({
      mode: this.host.mode() === "shadow" ? "shadow" : "live",
      goalId: goal.id,
      action: "job_failed",
      reason: why.slice(0, 500) || "Phone job failed",
      outcome: "failed",
      ts: this.nowFn(),
    });
    const state = this.state(goal.id);
    const began = state.turn > 0 || state.briefTyped;
    this.finish(goal, { text: `This didn't ${began ? "finish" : "start"}. Something went wrong on your Mac; try again in a moment.`, links: [], images: [], failed: true });
  }

  /** Ends the job and tells him. */
  private finish(goal: GoalRecord, done: NonNullable<JobState["done"]>): void {
    this.store.updateGoal(goal.id, { status: done.failed ? "failed" : "done", summary: toResultText(done.text, !done.failed).text }, this.nowFn());
    this.emitResult(goal, done);
    this.expireMessages(goal.id);
    this.host.changed();
  }

  private emitResult(goal: GoalRecord, done: NonNullable<JobState["done"]>): void {
    const { text, links } = toResultText(done.text, !done.failed);
    const all = [...done.links, ...links.filter((l) => !done.links.some((d) => d.url === l.url))].slice(0, 5);
    this.patch(goal.id, { done: null, heldNote: null });
    this.emit(goal, "result", { text, links: all, images: done.images, ok: !done.failed });
  }

  // ─── Code jobs in a tab, called by the orchestrator ───

  isPhoneJob(goal: GoalRecord | null): goal is GoalRecord & { conversationId: string } {
    return goal !== null && goal.conversationId !== null;
  }

  usesTab(goal: GoalRecord): boolean {
    return !this.state(goal.id).headless;
  }

  /** What to do with a phone job's worker this tick, before the usual rules look at it. */
  watch(goal: GoalRecord, thread: ManagedThread): "leave" | "verify" | "usual" {
    if (this.inFlight.has(goal.id) || goal.status !== "running") return "leave";
    let state = this.state(goal.id);
    if (state.headless) return "leave";
    if (thread.state === "working" && !state.sawWorking) state = this.patch(goal.id, { sawWorking: true });
    if (!thread.nativeId.startsWith("knife-tab-") && goal.sessionId !== thread.nativeId)
      this.store.updateGoal(goal.id, { sessionId: thread.nativeId }, this.nowFn());

    const waiting = this.openMessages(goal.id).length > 0;
    const quiet = thread.state === "done" || thread.state === "idle" || (thread.state === "waiting_input" && waiting);
    // Knife still shows the last turn as finished for a moment after new text is typed
    const settled = state.sawWorking || this.nowFn() - (state.deliveredAt ?? 0) >= SETTLE_MS;
    if (quiet && settled && state.queue.length > 0) {
      this.track(goal.id, () => this.deliver(this.store.getGoal(goal.id)!));
      return "leave";
    }
    if (waiting) return "leave";
    if (thread.state === "done") return settled ? "verify" : "leave";
    return "usual";
  }

  /** A worker's tab is gone. Its work is checked if there is any. */
  workerGone(goal: GoalRecord): boolean {
    const state = this.state(goal.id);
    return !this.inFlight.has(goal.id) && !state.headless && state.briefTyped && this.openMessages(goal.id).length === 0;
  }

  markDelivered(goalId: string): void {
    this.patch(goalId, { deliveredAt: this.nowFn(), sawWorking: false, briefTyped: true });
  }

  /** A code job that ended without changing anything, or that its worker says failed, needs no review. */
  finishWithoutReview(goal: GoalRecord, commits: number, clean: boolean): boolean {
    const { done } = this.state(goal.id);
    if (!done || !(done.failed || (commits === 0 && clean))) return false;
    this.finish(goal, done);
    return true;
  }

  finishUnfinished(goal: GoalRecord): void {
    this.finish(goal, { text: "This didn't finish. Its window on your Mac was closed.", links: [], images: [], failed: true });
  }

  /** For a headless code job, the fix goes in as another turn. */
  sendFix(goal: GoalRecord, text: string): void {
    this.patch(goal.id, { queue: [text, ...this.state(goal.id).queue] });
    this.store.updateGoal(goal.id, { status: "queued" }, this.nowFn());
  }

  /** Puts the safety hook into a worktree before Claude opens there, and keeps it out of the job's commits. */
  prepareWorktree(goal: GoalRecord, worktree: string): void {
    this.patch(goal.id, { cwd: worktree, gateReadyAt: null });
    const jobFile = this.writeJobFile(this.store.getGoal(goal.id)!);
    const dir = path.join(worktree, ".claude");
    const file = path.join(dir, "settings.local.json");
    fs.mkdirSync(dir, { recursive: true });
    let current: Record<string, unknown> = {};
    try {
      current = JSON.parse(fs.readFileSync(file, "utf8")) as Record<string, unknown>;
    } catch {
      // None yet
    }
    const env = { ...((current.env as Record<string, string>) ?? {}), ...this.workerEnv(goal) };
    fs.writeFileSync(file, JSON.stringify({ ...current, ...this.hookSettings(jobFile, true), env }, null, 2), { mode: 0o600 });
    this.keepOutOfGit(worktree, ".claude/settings.local.json");
  }

  /** The file holds the job's token, so it must never reach a commit. Only local git state changes, never the repo's files. */
  private keepOutOfGit(worktree: string, file: string): void {
    const git = (...args: string[]): string | null => {
      try {
        return execFileSync("git", args, {
          cwd: worktree,
          encoding: "utf8",
          timeout: 10_000,
          stdio: ["ignore", "pipe", "ignore"],
          env: { ...process.env, PATH: this.config.augmentedPath },
        }).trim();
      } catch {
        return null;
      }
    };
    if (git("ls-files", "--error-unmatch", file) !== null) {
      if (git("update-index", "--skip-worktree", file) === null) throw new Error("The safety settings could not be kept out of git");
      return;
    }
    if (git("check-ignore", "-q", file) !== null) return;
    const exclude = git("rev-parse", "--path-format=absolute", "--git-path", "info/exclude");
    if (!exclude) throw new Error("The safety settings could not be kept out of git");
    fs.mkdirSync(path.dirname(exclude), { recursive: true });
    const before = fs.existsSync(exclude) ? fs.readFileSync(exclude, "utf8") : "";
    fs.writeFileSync(exclude, `${before}${before && !before.endsWith("\n") ? "\n" : ""}/${file}\n`);
  }

  /** The hook has run in the worker's session, so its calls are being checked. */
  gateIsReady(goalId: string): boolean {
    return this.state(goalId).gateReadyAt !== null;
  }

  codeBrief(goal: GoalRecord, brief: string): string {
    const state = this.state(goal.id);
    const extra = state.said.slice(1).map((s) => `He added: ${s}`).join(" ");
    return [
      "Eddie sent this from his phone by voice, so names may be misspelled. He is away from the Mac.",
      brief,
      extra,
      state.context ? `Earlier in the conversation: ${state.context}` : "",
      reportRules("claude", goal.id, this.writeShim()),
    ]
      .filter(Boolean)
      .join("\n");
  }

  // ─── What Chief raises about a phone job ───

  /** Turns decisions into messages for the phone, and notices when one was settled on the Mac instead. */
  syncDecisions(): void {
    for (const dec of this.store.listOpenDecisions()) {
      if (!dec.goalId || this.store.getKv(`dec:${dec.id}`) !== null) continue;
      const goal = this.store.getGoal(dec.goalId);
      if (!this.isPhoneJob(goal)) continue;
      this.store.setKv(`dec:${dec.id}`, goal.id);
      this.announce(goal, dec);
    }
    for (const goal of this.store.listUnfinishedJobs()) {
      for (const m of this.openMessages(goal.id)) {
        if (!m.decisionId || this.inFlight.has(goal.id)) continue;
        if (this.store.getDecision(m.decisionId)?.status === "open") continue;
        this.closeMessage(m, "answered", "Answered on the Mac");
        this.progress(goal, "Answered on your Mac.");
      }
    }
  }

  private announce(goal: GoalRecord, dec: DecisionRecord): void {
    const link = { type: "decision" as const, decisionId: dec.id };
    const thread = dec.threadId ? this.store.getThread(dec.threadId) : null;
    switch (dec.kind) {
      case "collision":
        if (dec.actionJson?.type !== "retry_integration") this.progress(goal, "Another session is working in the same folder.");
        return;
      case "ready_to_review": {
        const done = this.state(goal.id).done;
        this.emitResult(goal, done ?? { text: goal.summary ?? "The change is ready to review.", links: [], images: [], failed: false });
        if (this.hasRemote(goal.repoPath)) this.ask(goal, "Open a draft pull request?", [PR_YES, PR_NO], { ...link, type: "pull_request" });
        return;
      }
      case "verify_failed":
        if (dec.actionJson?.type === "retry_integration") return;
        this.ask(goal, "The change is made, but it doesn't pass its checks. Try again?", ["Try again", "Leave it"], link);
        return;
      case "circuit_breaker":
        this.ask(goal, "This seems stuck. Keep going?", ["Keep going", "Stop it"], link);
        return;
      case "hard_stop":
      case "approval_required": {
        const exact = dec.proposedAction ?? dec.detail;
        if (thread?.state === "waiting_approval" && exact) {
          this.askApproval(goal, { title: "Allow this?", exact, actionKind: "other", fingerprint: `decision:${dec.id}`, decisionId: dec.id, screenHash: thread.lastScreenHash });
          return;
        }
        this.ask(goal, plainText(dec.detail).text || "It needs your word to go on.", [], link);
        return;
      }
      default:
        this.ask(goal, plainText(dec.detail).text || dec.title, [], link);
    }
  }

  private hasRemote(repoPath: string | null): boolean {
    const info = resolveRepoCheckout(repoPath, this.config.augmentedPath);
    return info !== null && info.projectKey !== info.mainRepoPath;
  }

  // ─── Events and state ───

  private emit(goal: GoalRecord, type: JobEventType, payload: Record<string, unknown>): void {
    this.store.addJobEvent({ conversationId: goal.conversationId!, goalId: goal.id, type, payload, now: this.nowFn() });
  }

  /** At most one line per 20 seconds; the newest one waits its turn. */
  private progress(goal: GoalRecord, raw: string): void {
    const text = toLine(raw);
    if (!text) return;
    const state = this.state(goal.id);
    const now = this.nowFn();
    if (now - state.lastProgressAt < PROGRESS_EVERY_MS) {
      this.patch(goal.id, { heldNote: text });
      return;
    }
    this.patch(goal.id, { lastProgressAt: now, heldNote: null });
    this.emit(goal, "progress", { text });
  }

  private peek(goalId: string): JobState | null {
    const raw = this.store.getKv(`job:${goalId}`);
    return raw ? ({ ...blankState(), ...(JSON.parse(raw) as JobState) } as JobState) : null;
  }

  private state(goalId: string): JobState {
    return this.peek(goalId) ?? this.save(goalId, blankState());
  }

  private save(goalId: string, state: JobState): JobState {
    this.store.setKv(`job:${goalId}`, JSON.stringify(state));
    return state;
  }

  private patch(goalId: string, change: Partial<JobState>): JobState {
    return this.save(goalId, { ...this.state(goalId), ...change });
  }

  private goalFor(params: Record<string, unknown>): GoalRecord {
    const goal = this.store.getGoalByConversation(required(params, "conversationId"));
    if (!goal) throw new Error("Unknown conversation");
    return goal;
  }

  private checkFolder(raw: string): string {
    const dir = path.resolve(raw.replace(/^~(?=\/|$)/, this.config.homeDir));
    if (!fs.existsSync(dir) || !fs.statSync(dir).isDirectory()) throw new Error("That project folder is not on this Mac");
    return dir;
  }

  // ─── Files a worker needs ───

  private jobDir(goalId: string): string {
    const dir = path.join(this.config.knifeDir, "phone-jobs", goalId);
    fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
    return dir;
  }

  private turnBase(goalId: string, turn: number): string {
    return path.join(this.jobDir(goalId), `turn-${turn}`);
  }

  private get shimPath(): string {
    return path.join(this.config.knifeDir, "phone-jobs", "bin", "chief");
  }

  /** A `chief` command workers can run by one short path, whatever their PATH is. */
  private writeShim(): string {
    const body = `#!/bin/sh\nexec ${this.cli.map(shellQuote).join(" ")} "$@"\n`;
    const file = this.shimPath;
    let current = "";
    try {
      current = fs.readFileSync(file, "utf8");
    } catch {
      // First use
    }
    if (current !== body) {
      fs.mkdirSync(path.dirname(file), { recursive: true, mode: 0o700 });
      fs.writeFileSync(file, body, { mode: 0o700 });
    }
    return shellQuote(file);
  }

  private jobFile(goal: GoalRecord): JobFile {
    const state = this.state(goal.id);
    return {
      jobId: goal.id,
      token: state.token,
      socketPath: this.config.socketPath,
      kind: goal.kind,
      homeDir: this.config.homeDir,
      knifeDir: this.config.knifeDir,
      chiefBin: this.shimPath,
      chiefRoot: packageRoot,
      ownRoots: goal.kind === "code" && state.cwd ? [state.cwd] : [],
      waitMs: this.waitMs,
    };
  }

  private writeJobFile(goal: GoalRecord): string {
    const file = path.join(this.jobDir(goal.id), "job.json");
    fs.writeFileSync(file, JSON.stringify(this.jobFile(goal), null, 2), { mode: 0o600 });
    return file;
  }

  private workerEnv(goal: GoalRecord): Record<string, string> {
    // Longer than the wait for an answer, or Claude would cut `chief job approve` off first
    const bash = String(this.waitMs + 60_000);
    return {
      CHIEF_JOB_ID: goal.id,
      CHIEF_JOB_TOKEN: this.state(goal.id).token,
      CHIEF_SOCK: this.config.socketPath,
      CHIEF_JOB_WAIT_MS: String(this.waitMs),
      BASH_DEFAULT_TIMEOUT_MS: bash,
      BASH_MAX_TIMEOUT_MS: bash,
    };
  }

  /**
   * Claude Code lets a call through when its hook crashes or times out, so the command turns every failure into a
   * refusal (exit 2) and its own wait ends well before the timeout.
   */
  private hookSettings(jobFile: string, hello = false): Record<string, unknown> {
    const run = [...this.cli, "job", "hook", "--file", jobFile].map(shellQuote).join(" ");
    const timeout = Math.ceil(this.waitMs / 1000) + 300;
    const hook = (command: string) => [{ hooks: [{ type: "command", command, timeout }] }];
    return {
      disableAllHooks: false,
      hooks: {
        PreToolUse: hook(`${run} || { echo 'Chief could not check this call, so it was not run.' >&2; exit 2; }`),
        ...(hello ? { SessionStart: hook(`${run} --hello`) } : {}),
      },
    };
  }
}

function blankState(): JobState {
  return {
    token: crypto.randomBytes(24).toString("hex"),
    planned: false,
    projectFixed: false,
    projectName: null,
    headless: false,
    cwd: null,
    configDir: null,
    turn: 0,
    turnStartedAt: null,
    pid: null,
    pidStart: null,
    hasSession: false,
    retried: false,
    queue: [],
    said: [],
    context: "",
    done: null,
    doneRejected: false,
    needsVerify: false,
    gateReadyAt: null,
    deliveredAt: null,
    sawWorking: false,
    briefTyped: false,
    toldWaiting: false,
    lastProgressAt: 0,
    heldNote: null,
  };
}

function required(params: Record<string, unknown>, key: string): string {
  const v = params[key];
  if (typeof v !== "string" || !v.trim()) throw new Error(`${key} is required`);
  return v.trim();
}

function asRuntime(raw: unknown): RuntimeKind | null {
  return raw === "claude" || raw === "agy" || raw === "codex" ? raw : null;
}

function asActionKind(raw: unknown): GateActionKind {
  const kinds: GateActionKind[] = ["send", "deploy", "spend", "merge", "delete", "schema", "other"];
  return kinds.find((k) => k === raw) ?? "other";
}

function splitLink(raw: string): [string, string] {
  const i = raw.lastIndexOf("|");
  return i < 0 ? ["Link", raw.trim()] : [raw.slice(0, i).trim() || "Link", raw.slice(i + 1).trim()];
}

function contextText(raw: unknown): string {
  if (!Array.isArray(raw)) return "";
  return raw
    .map((c) => c as { role?: unknown; text?: unknown })
    .filter((c) => typeof c.text === "string" && c.text.trim())
    .map((c) => `${c.role === "chief" ? "Chief" : "Eddie"}: ${String(c.text).trim()}`)
    .join("\n")
    .slice(-4000);
}
