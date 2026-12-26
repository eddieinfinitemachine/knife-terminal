import { execFileSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { RuntimeActionExecutor } from "../adapters/actions.js";
import type { RuntimeAdapter } from "../adapters/adapter.js";
import { parseMode } from "../config.js";
import { isInside, type ChiefStore } from "../db/store.js";
import type { KnifeClient } from "../ipc/knifeClient.js";
import type {
  AutonomyPref,
  ChiefConfig,
  ChiefSnapshot,
  DecisionRecord,
  GoalRecord,
  ManagedThread,
  ObservedThread,
  OperatingMode,
  RuntimeKind,
} from "../types.js";
import { ChiefBrain, slugifyBranch } from "./brain.js";
import {
  CheckoutCache,
  allocateGoalWorktree,
  detectCheckoutCollisions,
  removeCleanWorktree,
  resolveRepoCheckout,
} from "./gitGuard.js";
import { JobService, type JobServiceDeps } from "./jobs.js";
import { evaluateDeterministicPolicy, isFocusProtected, validateBrainProposal } from "./policy.js";
import {
  buildCombinedPrBody,
  detectSiblingFileOverlaps,
  ensureIntegrationWorktree,
  mergeBranchIntoIntegration,
  resetIntegrationWorktree,
} from "./projectIntegrator.js";
import { classifyThreadState } from "./stateMachine.js";
import {
  discoverRepoHarness,
  readRepoRulesExcerpt,
  runDeterministicVerify,
} from "./verifyGate.js";

export interface OrchestratorDeps {
  config: ChiefConfig;
  store: ChiefStore;
  knife: KnifeClient;
  adapters: RuntimeAdapter[];
  brain?: ChiefBrain;
  actions?: RuntimeActionExecutor;
  onSnapshot?: (snapshot: ChiefSnapshot) => void;
  nowFn?: () => number;
  /** Override readiness polling timings in tests */
  spawnPollMs?: number;
  spawnMaxPolls?: number;
  /** Enable/disable automatic brain triage & goal dispatch (defaults true when brain is provided) */
  enableBrain?: boolean;
  /** Overrides for the phone-job service in tests */
  jobs?: Partial<Pick<JobServiceDeps, "cli" | "pollMs" | "waitMs" | "ps">>;
}

const PROMPT_READY_PATTERN = /(❯|>\s*$|claude>|codex>|agy>|ask anything|type a message)/im;
const TRUST_PROMPT_PATTERN = /(trust\s+this\s+folder|do\s+you\s+trust\s+the\s+files|yes,\s*proceed)/i;

function isSameRepo(a: string, b: string | null): boolean {
  return b !== null && isInside(a, b);
}

export class ChiefOrchestrator {
  private readonly config: ChiefConfig;
  private readonly store: ChiefStore;
  private readonly knife: KnifeClient;
  private readonly adapters: RuntimeAdapter[];
  private readonly brain: ChiefBrain;
  private readonly actions: RuntimeActionExecutor;
  private readonly onSnapshot?: (snapshot: ChiefSnapshot) => void;
  private readonly nowFn: () => number;
  private readonly spawnPollMs: number;
  private readonly spawnMaxPolls: number;
  private readonly enableBrain: boolean;
  readonly jobs: JobService;

  private timer: NodeJS.Timeout | null = null;
  private tickInFlight = false;
  private pendingWake = false;
  private knifeConnected = false;
  private focusedTabId: number | null = null;
  private knifeAppActive = false;
  private goalsInFlight = new Set<string>();
  private readonly checkouts: CheckoutCache;

  constructor(deps: OrchestratorDeps) {
    this.config = deps.config;
    this.store = deps.store;
    this.knife = deps.knife;
    this.adapters = deps.adapters;
    this.brain = deps.brain ?? new ChiefBrain({ config: deps.config, store: deps.store, nowFn: deps.nowFn });
    this.actions = deps.actions ?? new RuntimeActionExecutor({ config: deps.config, knife: deps.knife });
    this.onSnapshot = deps.onSnapshot;
    this.nowFn = deps.nowFn ?? (() => Date.now());
    this.spawnPollMs = deps.spawnPollMs ?? 1000;
    this.spawnMaxPolls = deps.spawnMaxPolls ?? 30;
    this.enableBrain = deps.enableBrain ?? true;
    this.checkouts = new CheckoutCache(this.config.augmentedPath);
    this.jobs = new JobService({
      config: this.config,
      store: this.store,
      brain: this.brain,
      nowFn: deps.nowFn,
      ...deps.jobs,
      host: {
        mode: () => this.mode(),
        otherWorkers: () => this.countWorkers((g) => !this.jobs.isPhoneJob(g)),
        dispatchCode: (goal) => this.dispatchGoal(goal),
        continueCode: (goal, text) => this.continueCode(goal, text),
        prepareHeadlessCode: (goal) => this.prepareHeadlessCode(goal),
        verify: (goal) => this.verifyHeadless(goal),
        resolveDecision: (id, resolution, replyText) =>
          this.handleRpc("decision.resolve", { decisionId: id, resolution, replyText }),
        pressEnter: async (thread) => (await this.actions.sendToThread(thread, { kind: "key", value: "enter" })).ok,
        closeWorker: (goal) => this.closeWorker(goal),
        changed: () => this.onSnapshot?.(this.getSnapshot()),
      },
    });
  }

  start(): void {
    if (this.timer) return;
    void this.jobs.start().then(() => this.tick());
    this.timer = setInterval(() => {
      void this.tick();
    }, this.config.pollIntervalMs);
  }

  stop(): void {
    this.jobs.stop();
    if (this.timer) {
      clearInterval(this.timer);
      this.timer = null;
    }
  }

  wake(): void {
    if (this.tickInFlight) {
      this.pendingWake = true;
      return;
    }
    void this.tick();
  }

  private mode(): OperatingMode {
    return this.store.getMode(this.config.defaultMode);
  }

  /** How the audit log records an action taken now: `jobs` acts as live on what it acts on. */
  private actingMode(): "shadow" | "live" {
    return this.mode() === "shadow" ? "shadow" : "live";
  }

  /**
   * The mode that applies to one thread. In `jobs`, only a worker sitting in the worktree Chief made for its goal
   * is acted on; everything else is watched exactly as in `shadow`.
   */
  effectiveMode(mode: OperatingMode, thread: Pick<ManagedThread, "goalId" | "repoPath">): "shadow" | "live" {
    if (mode !== "jobs") return mode;
    if (!thread.goalId || !thread.repoPath) return "shadow";
    const lease = this.store.getWorktreeLeaseByGoal(thread.goalId);
    return lease && isInside(thread.repoPath, lease.worktreePath) ? "live" : "shadow";
  }

  /** No folder, or one without git (a scratch folder, the home folder): not a project a job can branch from. */
  private needsProject(repoPath: string | null): boolean {
    return !resolveRepoCheckout(repoPath, this.config.augmentedPath);
  }

  /** Goes the way his notes go: Chief works out which project it is for, or whether it needs one, and asks when unsure. */
  private submitUnplaced(text: string, runtime: RuntimeKind | "auto"): GoalRecord {
    const id = `screen-${randomUUID()}`;
    const { goalId } = this.jobs.submit({ requestId: id, conversationId: id, text, runtime });
    return this.store.getGoal(goalId)!;
  }

  private countWorkers(include: (goal: GoalRecord | null) => boolean): number {
    return this.store
      .listThreads()
      .filter((t) => t.spawnedByChief && t.state !== "done" && t.state !== "idle")
      .filter((t) => include(t.goalId ? this.store.getGoal(t.goalId) : null)).length;
  }

  getSnapshot(): ChiefSnapshot {
    const snapshot = this.store.getSnapshot({
      knifeConnected: this.knifeConnected,
      maxConcurrentSpawned: this.config.maxConcurrentSpawned,
      focusedTabId: this.focusedTabId,
      knifeAppActive: this.knifeAppActive,
      defaultMode: this.config.defaultMode,
      now: this.nowFn(),
    });
    return { ...snapshot, questions: this.jobs.openQuestions() };
  }

  private loadKnownRepos(): Array<{ name: string; path: string; description?: string }> {
    const manifestPath = path.join(this.config.knifeDir, "manifest.json");
    const out: Array<{ name: string; path: string; description?: string }> = [];
    const seen = new Set<string>();
    try {
      const items = JSON.parse(fs.readFileSync(manifestPath, "utf8")) as Array<{
        name?: string;
        path?: string;
        description?: string;
      }>;
      if (Array.isArray(items)) {
        for (const p of items) {
          if (p.path && fs.existsSync(p.path) && !seen.has(p.path)) {
            seen.add(p.path);
            out.push({
              name: p.name || path.basename(p.path),
              path: p.path,
              description: p.description,
            });
          }
        }
      }
    } catch {
      // Optional manifest
    }
    for (const t of this.store.listThreads()) {
      if (t.repoPath && fs.existsSync(t.repoPath) && !seen.has(t.repoPath)) {
        seen.add(t.repoPath);
        out.push({ name: path.basename(t.repoPath), path: t.repoPath });
      }
    }
    return out;
  }

  async tick(): Promise<ChiefSnapshot> {
    if (this.tickInFlight) {
      this.pendingWake = true;
      return this.getSnapshot();
    }
    this.tickInFlight = true;
    try {
      const now = this.nowFn();
      const mode = this.mode();

      // 1. Poll Knife tabs & focus state
      const { connected, tabs } = await this.knife.listTabs();
      this.knifeConnected = connected;
      if (connected) {
        const focused = await this.knife.getFocused();
        if (focused) {
          this.focusedTabId = focused.tabId;
          this.knifeAppActive = focused.appActive;
        } else {
          const focusedTab = tabs.find((t) => t.focused);
          this.focusedTabId = focusedTab ? focusedTab.id : null;
          this.knifeAppActive = focusedTab !== undefined;
        }
      }

      // 2. Observe all 3 runtimes concurrently
      const observeCtx = {
        knifeTabs: tabs,
        knifeConnected: connected,
        now,
        readTabScreen: (tabId: number) => this.knife.readTab(tabId),
      };
      const perAdapter = await Promise.all(
        this.adapters.map(async (adapter) => {
          try {
            return await adapter.observe(observeCtx);
          } catch {
            return [] as ObservedThread[];
          }
        })
      );
      const observedAll = perAdapter.flat();
      const threadId = (o: ObservedThread) => `${o.nodeId}:${o.runtime}:${o.nativeId}`;
      await this.checkouts.load(observedAll.map((o) => o.repoPath ?? this.store.getThread(threadId(o))?.repoPath ?? null));

      // 3. Reconcile into durable SQLite threads & discover active projects
      const observedById = new Map<string, ObservedThread>();
      const upsertedThreads: ManagedThread[] = [];
      const activeProjects = new Map<
        string,
        { projectKey: string; repoPath: string; repoName: string; baseRef: string }
      >();

      for (const obs of observedAll) {
        const id = threadId(obs);
        observedById.set(id, obs);
        const prev = this.store.getThread(id);
        const classified = classifyThreadState(obs, prev, now, this.config.stallThresholdMs);

        const repoInfo = this.checkouts.get(obs.repoPath);
        const gitBranch = obs.gitBranch ?? repoInfo?.branch ?? null;
        const knifeTab = obs.knifeTabId !== null ? tabs.find((t) => t.id === obs.knifeTabId) : undefined;
        const projectKey = repoInfo?.projectKey ?? knifeTab?.repoGroupKey ?? null;

        if (repoInfo && projectKey) {
          if (!activeProjects.has(projectKey)) {
            activeProjects.set(projectKey, {
              projectKey,
              repoPath: repoInfo.mainRepoPath,
              repoName: knifeTab?.repoGroupName ?? repoInfo.projectName,
              baseRef: repoInfo.baseRef,
            });
          }
        }

        const saved = this.store.upsertObservedThread({
          id,
          nodeId: obs.nodeId,
          runtime: obs.runtime,
          host: obs.host,
          nativeId: obs.nativeId,
          claudeConfigDir: obs.claudeConfigDir,
          knifeTabId: obs.knifeTabId,
          projectKey,
          repoPath: obs.repoPath,
          gitBranch,
          title: obs.title,
          state: classified.state,
          lastProgressHash: classified.progressHash,
          lastScreenHash: classified.screenHash,
          lastSummary: obs.lastSummary,
          now,
        });
        if (obs.knifeTabId !== null) {
          this.store.linkGoalToObservedTab(obs.knifeTabId, id, now, obs.repoPath);
        }
        upsertedThreads.push(saved);
      }

      if (connected) {
        this.store.pruneMissingKnifeTabs(new Set(tabs.map((t) => t.id)), now);
        this.store.updateFocusState(this.focusedTabId, this.knifeAppActive, now);
      }
      this.store.reconcileMissingThreads(new Set(observedById.keys()));

      const currentThreads = upsertedThreads
        .map((t) => this.store.getThread(t.id))
        .filter((t): t is ManagedThread => t !== null);

      // 3b. Per-Project Chief: update project integration rows + live Sibling File-Overlap Radar
      for (const proj of activeProjects.values()) {
        const projThreads = currentThreads.filter((t) => t.projectKey === proj.projectKey);
        const overlaps = await detectSiblingFileOverlaps(projThreads, proj.baseRef, this.config.augmentedPath, (cwd) =>
          this.checkouts.get(cwd)
        );
        this.store.upsertProjectIntegration({
          projectKey: proj.projectKey,
          repoPath: proj.repoPath,
          repoName: proj.repoName,
          baseRef: proj.baseRef,
          overlapWarnings: overlaps,
          now,
        });

        // Proactively coordinate overlapping sibling workers (idempotent, respects focus & hands_off)
        if (overlaps.length > 0) {
          for (const warn of overlaps) {
            const ordered = warn.threads
              .map((wt) => projThreads.find((t) => t.id === wt.id))
              .filter((t): t is ManagedThread => Boolean(t));
            if (ordered.length < 2) continue;
            const target = ordered[ordered.length - 1];
            const sibling = ordered[0];
            if (
              target.autonomy === "hands_off" ||
              isFocusProtected(target, now, this.config.focusCooldownMs)
            ) {
              continue;
            }
            const overlapKey = `${proj.projectKey}:${warn.file}:${sibling.id}:${target.id}:overlap_notice`;
            const notice = `Heads up from Chief: sibling thread "${sibling.title}" (${sibling.gitBranch ?? sibling.runtime}) is also editing ${warn.file}. Keep interfaces backward-compatible and avoid unrelated changes there so chief/integrate merges cleanly.`;
            if (this.effectiveMode(mode, target) === "shadow") {
              if (!this.store.hasShadowLoggedAction(overlapKey)) {
                this.store.recordAudit({
                  mode: "shadow",
                  actionKey: overlapKey,
                  threadId: target.id,
                  goalId: target.goalId,
                  action: "overlap_notice",
                  reason: `[shadow] Would alert "${target.title}" about shared edits to ${warn.file} with "${sibling.title}"`,
                  outcome: "shadow_logged",
                  ts: now,
                });
              }
            } else if (!this.store.hasAppliedAction(overlapKey)) {
              await this.executeLiveAction(target, {
                action: "overlap_notice",
                actionKey: overlapKey,
                inputKind: "type",
                inputValue: notice,
                reason: `Coordinated sibling overlap on ${warn.file} (${sibling.title} ↔ ${target.title})`,
                now,
              });
            }
          }
        }
      }

      // 4. Git checkout collision guard: one alert per checkout, kept current, closed when the overlap ends
      const collisions = detectCheckoutCollisions(
        currentThreads.filter((t) => !observedById.get(t.id)?.isHelper),
        (cwd) => this.checkouts.get(cwd)
      );
      const collidingIds = new Set<string>();
      for (const col of collisions) {
        for (const t of col.pausedThreads) collidingIds.add(t.id);
        const paused = col.pausedThreads[0];
        const names = col.threads.map((t) => `${t.runtime} "${t.title}"`).join(", ");
        const decision = this.store.upsertCollision({
          checkoutPath: col.checkoutPath,
          threadId: paused.id,
          goalId: col.threads.find((t) => t.goalId !== null)?.goalId ?? null,
          title: `Checkout collision in ${path.basename(col.checkoutPath)}`,
          detail: `${col.threads.length} active sessions share checkout ${col.checkoutPath}: ${names}. Autopilot is paused on the newer ones to prevent file overwrites.`,
          tabId: col.pausedThreads.find((t) => t.knifeTabId !== null)?.knifeTabId ?? null,
          now,
        });
        const key = `${decision?.id}:collision_pause`;
        if (decision && !this.store.hasShadowLoggedAction(key) && !this.store.hasAppliedAction(key)) {
          const acting = this.effectiveMode(mode, paused);
          this.store.recordAudit({
            mode: acting,
            actionKey: key,
            threadId: paused.id,
            goalId: paused.goalId,
            action: "collision_pause",
            reason: `Shared git checkout ${col.checkoutPath}: ${names}`,
            outcome: acting === "shadow" ? "shadow_logged" : "applied",
            ts: now,
          });
        }
      }
      this.store.expireCollisionsExcept(new Set(collisions.map((c) => c.checkoutPath)), now);

      // 5. Evaluate deterministic policy + selective stateless brain per thread
      for (const thread of currentThreads) {
        if (collidingIds.has(thread.id)) continue;
        const obs = observedById.get(thread.id);
        if (!obs || obs.isHelper) continue;
        const goal = thread.goalId ? this.store.getGoal(thread.goalId) : null;
        const threadMode = this.effectiveMode(mode, thread);

        if (this.jobs.isPhoneJob(goal)) {
          // Shadow mode, or a session left behind by an earlier target
          if (threadMode === "shadow") continue;
          const next = this.jobs.watch(goal, thread);
          if (next === "leave") continue;
          if (next === "verify") {
            await this.runGoalVerification(goal, thread, "live", now);
            continue;
          }
        }

        // If a running Goal's worker reached `done`, trigger Verification Gate + Cross-Model Critic
        if (goal && goal.status === "running" && thread.state === "done" && !this.goalsInFlight.has(goal.id)) {
          await this.runGoalVerification(goal, thread, threadMode, now);
          continue;
        }

        const evaluation = evaluateDeterministicPolicy(
          thread,
          obs,
          now,
          {
            focusCooldownMs: this.config.focusCooldownMs,
            stallThresholdMs: this.config.stallThresholdMs,
            homeDir: this.config.homeDir,
          },
          goal
        );

        await this.applyPolicyEvaluation(threadMode, thread, obs, goal, evaluation, now);
      }

      if (connected) await this.checkMissingWorkers(currentThreads);

      // 6. Phase 3 Goal Scheduler: dispatch queued goals (never in `shadow`) under concurrency cap
      if (mode !== "shadow" && connected) {
        await this.scheduleQueuedGoals(now);
      }
      await this.jobs.pump();

      const snap = this.getSnapshot();
      this.onSnapshot?.(snap);
      return snap;
    } finally {
      this.tickInFlight = false;
      if (this.pendingWake) {
        this.pendingWake = false;
        setTimeout(() => void this.tick(), 50);
      }
    }
  }

  private async applyPolicyEvaluation(
    mode: "shadow" | "live",
    thread: ManagedThread,
    obs: ObservedThread,
    goal: GoalRecord | null,
    evaluation: ReturnType<typeof evaluateDeterministicPolicy>,
    now: number
  ): Promise<void> {
    if (evaluation.disposition === "skip") return;

    if (evaluation.disposition === "escalate") {
      this.escalateDecision(mode, thread, obs, evaluation, now);
      return;
    }

    if (evaluation.disposition === "needs_brain") {
      const triageKey = `${thread.id}:${thread.lastScreenHash ?? "none"}:triage`;
      if (mode === "shadow") {
        if (!this.store.hasShadowLoggedAction(triageKey)) {
          this.store.recordAudit({
            mode: "shadow",
            actionKey: triageKey,
            threadId: thread.id,
            goalId: thread.goalId,
            action: "triage_pending",
            reason: evaluation.reason,
            payloadJson: { snippet: (obs.promptSnippet ?? "").slice(0, 200) },
            outcome: "shadow_logged",
            ts: now,
          });
        }
        return;
      }

      if (!this.enableBrain) return;
      if (this.store.hasAppliedAction(`${thread.id}:${thread.lastScreenHash ?? "none"}:auto_reply`)) return;

      const currentPrompt = [obs.pendingToolCommand, obs.promptSnippet, obs.screenText]
        .filter(Boolean)
        .join("\n")
        .slice(0, 3000);
      const proposal = await this.brain.triagePrompt({
        thread,
        goal,
        repoRulesExcerpt: readRepoRulesExcerpt(thread.repoPath),
        recentContext: thread.lastSummary ?? "",
        currentPrompt,
      });

      const validated = validateBrainProposal(thread, proposal, currentPrompt, goal);
      if (validated.disposition === "escalate") {
        this.escalateDecision(mode, thread, obs, validated, now, "ai_drafted");
        return;
      }

      if (validated.disposition === "auto_execute" && validated.actionKey && validated.inputValue) {
        await this.executeLiveAction(thread, {
          action: "auto_reply",
          actionKey: validated.actionKey,
          inputKind: "type",
          inputValue: validated.inputValue,
          reason: validated.reason,
          now,
        });
      }
      return;
    }

    if (evaluation.disposition === "auto_execute" && evaluation.action && evaluation.actionKey) {
      if (mode === "shadow") {
        if (!this.store.hasShadowLoggedAction(evaluation.actionKey)) {
          this.store.recordAudit({
            mode: "shadow",
            actionKey: evaluation.actionKey,
            threadId: thread.id,
            goalId: thread.goalId,
            action: evaluation.action,
            reason: `[shadow] Would run: ${evaluation.reason}`,
            payloadJson: {
              inputKind: evaluation.inputKind,
              inputValue: evaluation.inputValue,
            },
            outcome: "shadow_logged",
            ts: now,
          });
        }
        return;
      }

      if (!evaluation.inputKind || !evaluation.inputValue) return;
      await this.executeLiveAction(thread, {
        action: evaluation.action,
        actionKey: evaluation.actionKey,
        inputKind: evaluation.inputKind,
        inputValue: evaluation.inputValue,
        reason: evaluation.reason,
        now,
      });
    }
  }

  private escalateDecision(
    mode: "shadow" | "live",
    thread: ManagedThread,
    obs: ObservedThread,
    evaluation: ReturnType<typeof evaluateDeterministicPolicy>,
    now: number,
    provenanceOverride?: "hard_stop" | "ai_drafted" | "system_guard"
  ): void {
    const kind = evaluation.escalationKind ?? "product_call";
    const defaultSpec =
      evaluation.actionSpec ??
      (thread.knifeTabId !== null
        ? evaluation.proposedAction
          ? { type: "tab_type" as const, tabId: thread.knifeTabId, text: evaluation.proposedAction }
          : { type: "focus_tab" as const, tabId: thread.knifeTabId }
        : thread.runtime === "codex" && evaluation.proposedAction
          ? { type: "codex_queue" as const, nativeId: thread.nativeId, text: evaluation.proposedAction, dir: thread.repoPath ?? undefined }
          : thread.runtime === "agy" && evaluation.proposedAction
            ? { type: "agy_send" as const, nativeId: thread.nativeId, text: evaluation.proposedAction, dir: thread.repoPath ?? undefined }
            : undefined);

    this.store.createDecision({
      threadId: thread.id,
      goalId: thread.goalId,
      kind,
      title: `${thread.title} — ${kind.replace(/_/g, " ")}`,
      detail: obs.pendingToolCommand ?? obs.promptSnippet ?? evaluation.reason,
      proposedAction: evaluation.proposedAction ?? null,
      actionJson: defaultSpec ?? null,
      provenance: kind === "hard_stop" ? "hard_stop" : (provenanceOverride ?? "system_guard"),
      now,
    });
    const escKey = `${thread.id}:${thread.lastScreenHash ?? "none"}:escalate:${kind}`;
    if (!this.store.hasShadowLoggedAction(escKey) && !this.store.hasAppliedAction(escKey)) {
      this.store.recordAudit({
        mode,
        actionKey: escKey,
        threadId: thread.id,
        goalId: thread.goalId,
        action: "escalate",
        reason: evaluation.reason,
        payloadJson: { kind, hardStopCategory: evaluation.hardStopCategory ?? null },
        outcome: mode === "shadow" ? "shadow_logged" : "applied",
        ts: now,
      });
    }
  }

  private async executeLiveAction(
    thread: ManagedThread,
    params: {
      action: string;
      actionKey: string;
      inputKind: "key" | "type";
      inputValue: string;
      reason: string;
      now: number;
    }
  ): Promise<boolean> {
    if (this.store.hasAppliedAction(params.actionKey)) return false;

    const result = await this.actions.sendToThread(thread, {
      kind: params.inputKind,
      value: params.inputValue,
    });

    this.store.recordAudit({
      mode: "live",
      actionKey: params.actionKey,
      threadId: thread.id,
      goalId: thread.goalId,
      action: params.action,
      reason: result.ok ? params.reason : `${params.reason} — FAILED: ${result.message}`,
      payloadJson: {
        inputKind: params.inputKind,
        inputValue: params.inputValue,
        message: result.message,
      },
      outcome: result.ok ? "applied" : "failed",
      ts: params.now,
    });

    if (result.ok) {
      this.store.incrementThreadCounters(
        thread.id,
        {
          nudges: params.action === "nudge" ? 1 : 0,
          autoTurns: 1,
        },
        params.now
      );
    }
    return result.ok;
  }

  // ─── Phase 3: Goal Scheduler, Spawn Readiness, Verification Gate & Cross-Model Critic ───

  private async scheduleQueuedGoals(now: number): Promise<void> {
    const busy = this.countWorkers((g) => !this.jobs.isPhoneJob(g)) + this.jobs.running();
    let availableSlots = Math.max(0, this.config.maxConcurrentSpawned - busy);
    if (availableSlots <= 0) return;

    const queued = this.store
      .listGoals(30)
      .filter((g) => g.status === "queued" && !this.jobs.isPhoneJob(g) && !this.goalsInFlight.has(g.id))
      .reverse(); // FIFO

    for (const goal of queued) {
      if (availableSlots <= 0) break;
      availableSlots--;
      await this.dispatchGoal(goal, now);
    }
  }

  async dispatchGoal(goal: GoalRecord, now = this.nowFn()): Promise<boolean> {
    if (this.goalsInFlight.has(goal.id)) return false;
    this.goalsInFlight.add(goal.id);
    try {
      this.store.updateGoal(goal.id, { status: "planning" }, now);
      const harnessPreview = goal.repoPath ? discoverRepoHarness(goal.repoPath) : null;
      const plan = await this.brain.planGoal({
        goal,
        knownRepos: this.loadKnownRepos(),
        verifyHint: harnessPreview?.verifySkillPath
          ? `repo verify skill (${path.relative(goal.repoPath!, harnessPreview.verifySkillPath)})`
          : (harnessPreview?.verifyCmd ?? null),
        policyDocs: harnessPreview?.policyDocs ?? [],
      });

      if (!plan) {
        this.store.updateGoal(goal.id, {
          status: "needs_you",
          summary: "Chief could not tell which project this is for.",
        }, now);
        this.store.createDecision({
          goalId: goal.id,
          kind: "product_call",
          title: `Which project is "${goal.title}" for?`,
          detail: "Chief could not tell which project this is for.",
          provenance: "system_guard",
          now,
        });
        return false;
      }

      const harness = discoverRepoHarness(plan.repoPath);
      const effectiveVerifyCmd = goal.verifyCmd ?? harness.verifyCmd;

      // Always allocate an isolated chief/<slug> worktree off real baseRef
      const leaseInfo = allocateGoalWorktree({
        repoPath: plan.repoPath,
        slug: plan.branchSlug,
        worktreesDir: this.config.worktreesDir,
        augmentedPath: this.config.augmentedPath,
      });
      const phone = this.jobs.isPhoneJob(goal);
      if (phone) this.jobs.prepareWorktree(goal, leaseInfo.worktreePath);

      const tabId = await this.knife.openAgent({
        runtime: plan.runtime,
        dir: leaseInfo.worktreePath,
        activate: false, // Background tab: never steals focus from deep work
      });
      if (tabId === null) {
        this.store.updateGoal(goal.id, {
          status: "failed",
          summary: "Knife did not answer, so no agent was started.",
        }, now);
        return false;
      }

      const repoInfo = resolveRepoCheckout(plan.repoPath, this.config.augmentedPath);
      const projectKey = goal.projectKey ?? repoInfo?.projectKey ?? plan.repoPath;
      const projectName = repoInfo?.projectName ?? path.basename(plan.repoPath);

      const provisionalId = `local:${plan.runtime}:knife-tab-${tabId}`;
      this.store.registerSpawnedThread({
        id: provisionalId,
        nodeId: "local",
        runtime: plan.runtime,
        nativeId: `knife-tab-${tabId}`,
        knifeTabId: tabId,
        goalId: goal.id,
        projectKey,
        repoPath: leaseInfo.worktreePath,
        gitBranch: leaseInfo.branch,
        title: goal.title,
        now,
      });

      this.store.createWorktreeLease({
        repoPath: leaseInfo.repoPath,
        worktreePath: leaseInfo.worktreePath,
        baseRef: leaseInfo.baseRef,
        branch: leaseInfo.branch,
        threadId: provisionalId,
        goalId: goal.id,
        now,
      });

      this.store.upsertProjectIntegration({
        projectKey,
        repoPath: leaseInfo.repoPath,
        repoName: projectName,
        baseRef: leaseInfo.baseRef,
        now,
      });

      this.store.updateGoal(
        goal.id,
        {
          status: "running",
          projectKey,
          repoPath: leaseInfo.repoPath,
          verifyCmd: effectiveVerifyCmd,
          summary: `Running on ${plan.runtime} in ${leaseInfo.branch}`,
        },
        now
      );

      // Deliver Goal brief only after `tab read` readiness polling confirms prompt is ready
      const delivered = phone
        ? await this.deliverToPhoneWorker(goal, tabId, this.jobs.codeBrief(goal, plan.brief))
        : await this.waitForPromptAndDeliverBrief(tabId, plan.brief);
      this.store.recordAudit({
        mode: this.actingMode(),
        threadId: provisionalId,
        goalId: goal.id,
        action: "spawn",
        reason: delivered
          ? `Spawned ${plan.runtime} worker in ${leaseInfo.branch} (tab ${tabId}) and delivered brief`
          : `Spawned ${plan.runtime} worker in ${leaseInfo.branch} (tab ${tabId}); brief delivery timed out`,
        payloadJson: { worktreePath: leaseInfo.worktreePath, branch: leaseInfo.branch, baseRef: leaseInfo.baseRef },
        outcome: delivered ? "applied" : "failed",
        ts: this.nowFn(),
      });
      if (phone && !delivered) await this.closeWorker(goal);
      return delivered;
    } catch (err: unknown) {
      this.store.updateGoal(
        goal.id,
        {
          status: "failed",
          summary: `No agent was started: ${err instanceof Error ? err.message : String(err)}`,
        },
        this.nowFn()
      );
      return false;
    } finally {
      this.goalsInFlight.delete(goal.id);
    }
  }

  /** Types to a phone job's worker only once its safety hook has reported in; without it nothing is typed. */
  private async deliverToPhoneWorker(goal: GoalRecord, tabId: number, text: string): Promise<boolean> {
    const ok = await this.waitForPromptAndDeliverBrief(tabId, text, () => {
      if (!this.jobs.gateIsReady(goal.id)) return false;
      this.jobs.markDelivered(goal.id);
      return true;
    });
    return ok;
  }

  /** The tab a goal's worker sits in, checked against its worktree because Knife reuses tab numbers. */
  private async workerTab(goal: GoalRecord): Promise<number | null> {
    const thread = this.store.getThreadByGoal(goal.id);
    const lease = this.store.getWorktreeLeaseByGoal(goal.id);
    if (!thread || thread.knifeTabId === null || !lease) return null;
    const { tabs } = await this.knife.listTabs();
    const tab = tabs.find((t) => t.id === thread.knifeTabId);
    return tab?.cwd && isInside(tab.cwd, lease.worktreePath) ? tab.id : null;
  }

  private async closeWorker(goal: GoalRecord): Promise<void> {
    const tabId = await this.workerTab(goal);
    if (tabId === null) return;
    await this.knife.keyTab(tabId, "esc");
    await this.knife.closeTab(tabId);
  }

  private async continueCode(goal: GoalRecord, text: string): Promise<boolean> {
    const lease = this.store.getWorktreeLeaseByGoal(goal.id);
    if (!lease || !fs.existsSync(lease.worktreePath)) return this.dispatchGoal(goal);
    this.store.updateWorktreeLeaseStatus(lease.id, "active", this.nowFn());
    const open = await this.workerTab(goal);
    if (open !== null) return this.knife.typeTab(open, text);

    const thread = this.store.getThreadByGoal(goal.id);
    this.jobs.prepareWorktree(goal, lease.worktreePath);
    const tabId = await this.knife.openAgent({
      runtime: "claude",
      dir: lease.worktreePath,
      resumeId: goal.sessionId ?? undefined,
      claudeConfigDir: thread?.claudeConfigDir ?? null,
      activate: false,
    });
    if (tabId === null) return false;
    this.store.registerSpawnedThread({
      id: `local:claude:knife-tab-${tabId}`,
      nodeId: "local",
      runtime: "claude",
      nativeId: `knife-tab-${tabId}`,
      knifeTabId: tabId,
      goalId: goal.id,
      projectKey: goal.projectKey,
      repoPath: lease.worktreePath,
      gitBranch: lease.branch,
      title: goal.title,
      now: this.nowFn(),
    });
    return this.deliverToPhoneWorker(goal, tabId, goal.sessionId ? text : this.jobs.codeBrief(goal, goal.prompt));
  }

  private prepareHeadlessCode(goal: GoalRecord): string {
    const existing = this.store.getWorktreeLeaseByGoal(goal.id);
    if (existing && existing.status === "active" && isSameRepo(existing.repoPath, goal.repoPath) && fs.existsSync(existing.worktreePath))
      return existing.worktreePath;
    const lease = allocateGoalWorktree({
      repoPath: goal.repoPath!,
      slug: slugifyBranch(goal.title),
      worktreesDir: this.config.worktreesDir,
      augmentedPath: this.config.augmentedPath,
    });
    this.store.createWorktreeLease({ ...lease, goalId: goal.id, now: this.nowFn() });
    this.store.updateGoal(goal.id, {
      projectKey: resolveRepoCheckout(goal.repoPath, this.config.augmentedPath)?.projectKey ?? goal.repoPath,
      verifyCmd: goal.verifyCmd ?? discoverRepoHarness(goal.repoPath!).verifyCmd,
    }, this.nowFn());
    return lease.worktreePath;
  }

  /** Codex and agy cannot commit from their sandbox, so Chief commits what they left before checking it. */
  private async verifyHeadless(goal: GoalRecord): Promise<void> {
    const lease = this.store.getWorktreeLeaseByGoal(goal.id);
    if (lease) {
      const git = (...args: string[]) =>
        execFileSync("git", args, {
          cwd: lease.worktreePath,
          encoding: "utf8",
          timeout: 30_000,
          stdio: ["ignore", "pipe", "pipe"],
          env: { ...process.env, PATH: this.config.augmentedPath },
        });
      if (git("status", "--porcelain").trim()) {
        git("add", "-A");
        git("commit", "-m", goal.title);
      }
    }
    await this.runGoalVerification(goal, null, "live");
  }

  /** A phone job whose tab was closed: check the work it left, or say it didn't finish. */
  private async checkMissingWorkers(current: ManagedThread[]): Promise<void> {
    for (const goal of this.store.listUnfinishedJobs()) {
      if (goal.kind !== "code" || goal.status !== "running" || !this.jobs.workerGone(goal)) continue;
      if (current.some((t) => t.goalId === goal.id) || (await this.workerTab(goal)) !== null) continue;
      const lease = this.store.getWorktreeLeaseByGoal(goal.id);
      const info = lease ? resolveRepoCheckout(lease.worktreePath, this.config.augmentedPath) : null;
      const base = lease ? resolveRepoCheckout(lease.repoPath, this.config.augmentedPath) : null;
      if (info?.headSha && base?.headSha && info.headSha !== base.headSha) await this.runGoalVerification(goal, null, "live");
      else this.jobs.finishUnfinished(goal);
    }
  }

  private async waitForPromptAndDeliverBrief(
    tabId: number,
    brief: string,
    mayType: () => boolean = () => true
  ): Promise<boolean> {
    for (let i = 0; i < this.spawnMaxPolls; i++) {
      const screen = await this.knife.readTab(tabId);
      if (screen) {
        if (TRUST_PROMPT_PATTERN.test(screen)) {
          await this.knife.keyTab(tabId, "enter");
        } else if (PROMPT_READY_PATTERN.test(screen) && mayType()) {
          return this.knife.typeTab(tabId, brief);
        }
      }
      if (this.spawnPollMs > 0) {
        await new Promise((r) => setTimeout(r, this.spawnPollMs));
      }
    }
    // Last-resort type attempt if prompt pattern wasn't matched verbatim
    if (!mayType()) return false;
    return this.knife.typeTab(tabId, brief);
  }

  async runGoalVerification(
    goal: GoalRecord,
    thread: ManagedThread | null,
    mode: "shadow" | "live",
    now = this.nowFn()
  ): Promise<void> {
    if (this.goalsInFlight.has(goal.id)) return;
    this.goalsInFlight.add(goal.id);
    const phone = this.jobs.isPhoneJob(goal);
    const workerRuntime = thread?.runtime ?? (goal.preferredRuntime === "auto" ? "claude" : goal.preferredRuntime);
    /** Sends the worker back to fix something. A phone job without an open tab gets it as its next turn. */
    const sendBack = async (text: string) => {
      if (phone && (!thread || !this.jobs.usesTab(goal))) this.jobs.sendFix(goal, text);
      else if (thread) {
        await this.actions.sendToThread(thread, { kind: "type", value: text });
        if (phone) this.jobs.markDelivered(goal.id);
      }
    };
    try {
      const lease = this.store.getWorktreeLeaseByGoal(goal.id);
      if (!lease) return;

      this.store.updateGoal(goal.id, { status: "verifying" }, now);

      // Step 1: Deterministic verify gate (clean tree, commits ahead of baseRef, verifyCmd)
      const verifyRes = await runDeterministicVerify({
        worktreePath: lease.worktreePath,
        baseRef: lease.baseRef,
        verifyCmd: goal.verifyCmd,
        augmentedPath: this.config.augmentedPath,
      });

      this.store.recordAudit({
        mode,
        threadId: thread?.id ?? null,
        goalId: goal.id,
        action: "verify",
        reason: verifyRes.passed
          ? `Deterministic verify passed (${verifyRes.commitCount} commits)`
          : `Deterministic verify failed: ${verifyRes.reasons[0]?.slice(0, 160)}`,
        outcome: verifyRes.passed ? "applied" : "failed",
        ts: now,
      });

      if (phone && this.store.getGoal(goal.id)?.status !== "verifying") return; // stopped meanwhile
      if (phone) {
        const clean = !verifyRes.reasons.some((r) => r.startsWith("Working tree is dirty"));
        if (this.jobs.finishWithoutReview(goal, verifyRes.commitCount, clean)) return;
      }

      if (!verifyRes.passed) {
        if (goal.verifyRounds < 2) {
          const nextRound = goal.verifyRounds + 1;
          this.store.updateGoal(goal.id, { status: "running", verifyRounds: nextRound }, now);
          const fixPrompt = `Chief verification failed (attempt ${nextRound}/2). Fix these issues, re-run verification, and commit cleanly:\n${verifyRes.reasons.join("\n")}`;
          await sendBack(fixPrompt);
          return;
        }
        // Exhausted 2 rounds: leave tab OPEN for live inspection + escalate verify_failed
        this.store.updateGoal(
          goal.id,
          { status: "needs_you", summary: "The work is done, but its checks still fail." },
          now
        );
        this.store.createDecision({
          threadId: thread?.id ?? null,
          goalId: goal.id,
          kind: "verify_failed",
          title: `${goal.title} — verify failed`,
          detail: verifyRes.reasons.join("\n\n"),
          proposedAction: "Inspect the open worker tab or retry verification",
          actionJson: {
            type: "retry_verify",
            tabId: thread?.knifeTabId ?? undefined,
            dir: lease.worktreePath,
            branch: lease.branch,
            baseRef: lease.baseRef,
            runtime: workerRuntime,
            nativeId: thread?.nativeId ?? goal.sessionId ?? undefined,
            claudeConfigDir: thread?.claudeConfigDir ?? null,
          },
          provenance: "system_guard",
          now,
        });
        return;
      }

      // Step 2: Independent cross-model critic pass (different runtime than worker!)
      const critic = await this.brain.reviewDiff({
        goal,
        workerRuntime,
        worktreePath: lease.worktreePath,
        baseRef: lease.baseRef,
        diffStat: verifyRes.diffStat,
        diffExcerpt: verifyRes.diffExcerpt,
        verifyOutput: verifyRes.verifyOutput,
      });

      if (phone && this.store.getGoal(goal.id)?.status !== "verifying") return;
      this.store.recordAudit({
        mode,
        threadId: thread?.id ?? null,
        goalId: goal.id,
        action: "critic",
        reason:
          critic.verdict === "clean"
            ? `Cross-model critic (${critic.criticRuntime}): clean`
            : `Cross-model critic (${critic.criticRuntime}) found ${critic.blockers.length} blocker(s)`,
        payloadJson: { verdict: critic.verdict, criticRuntime: critic.criticRuntime, blockers: critic.blockers },
        outcome: critic.verdict === "clean" ? "applied" : "blocked",
        ts: this.nowFn(),
      });

      if (critic.verdict === "needs_fix") {
        if (goal.criticRounds < 2) {
          const nextCritic = goal.criticRounds + 1;
          this.store.updateGoal(goal.id, { status: "running", criticRounds: nextCritic }, now);
          const feedback = `Independent ${critic.criticRuntime} code review found concrete blockers (round ${nextCritic}/2). Fix them, re-run verification, and commit:\n- ${critic.blockers.join("\n- ")}`;
          await sendBack(feedback);
          return;
        }
        // Exhausted 2 critic rounds: leave tab OPEN + escalate verify_failed
        this.store.updateGoal(
          goal.id,
          { status: "needs_you", summary: "The work is done, but the review still finds problems." },
          now
        );
        this.store.createDecision({
          threadId: thread?.id ?? null,
          goalId: goal.id,
          kind: "verify_failed",
          title: `${goal.title} — critic blockers remain`,
          detail: `Cross-model critic (${critic.criticRuntime}) blockers:\n- ${critic.blockers.join("\n- ")}`,
          actionJson: {
            type: "retry_verify",
            tabId: thread?.knifeTabId ?? undefined,
            dir: lease.worktreePath,
            branch: lease.branch,
            baseRef: lease.baseRef,
            runtime: workerRuntime,
            nativeId: thread?.nativeId ?? goal.sessionId ?? undefined,
            claudeConfigDir: thread?.claudeConfigDir ?? null,
          },
          provenance: "ai_drafted",
          now,
        });
        return;
      }

      // Step 3: Clean pass -> close Chief-spawned tab to reclaim MCP RAM while preserving worktree
      if (thread?.spawnedByChief && thread.knifeTabId !== null) {
        const closed = await this.knife.closeTab(thread.knifeTabId);
        this.store.recordAudit({
          mode,
          threadId: thread?.id ?? null,
          goalId: goal.id,
          action: "close",
          reason: closed
            ? `Closed finished Chief-spawned tab ${thread.knifeTabId} to reclaim MCP memory (worktree preserved)`
            : `Could not close tab ${thread.knifeTabId}`,
          outcome: closed ? "applied" : "failed",
          ts: this.nowFn(),
        });
      }

      // Step 4: Per-Project Integration Refinery — merge finished branch into `chief/integrate` and run combined verify!
      const repoInfo = resolveRepoCheckout(lease.repoPath, this.config.augmentedPath);
      const projectKey = goal.projectKey ?? thread?.projectKey ?? repoInfo?.projectKey ?? lease.repoPath;
      const projectName = repoInfo?.projectName ?? path.basename(lease.repoPath);
      const integNote = await this.integrateBranchIntoProject({
        projectKey,
        mainRepoPath: lease.repoPath,
        repoName: projectName,
        baseRef: lease.baseRef,
        branch: lease.branch,
        goalId: goal.id,
        goalTitle: goal.title,
        verifyCmd: goal.verifyCmd,
        mode,
        // A fix worker would run without the phone job's safety hook
        autoFix: !phone,
        now,
      });

      this.store.updateGoal(goal.id, { status: "needs_you", summary: critic.summary }, now);
      this.store.createDecision({
        threadId: thread?.id ?? null,
        goalId: goal.id,
        kind: "ready_to_review",
        title: `${path.basename(lease.repoPath)} — ready to review (${lease.branch})`,
        detail: `${verifyRes.diffStat}\nverify passed · cross-model critic (${critic.criticRuntime}): clean · ${integNote}\n\n${critic.summary}`,
        proposedAction: `Draft PR → ${lease.baseRef}: ${critic.prTitle}`,
        actionJson: {
          type: "create_pr",
          dir: lease.worktreePath,
          projectKey,
          branch: lease.branch,
          baseRef: lease.baseRef,
          prTitle: critic.prTitle,
          prBody: critic.prBody,
          runtime: workerRuntime,
          nativeId: thread?.nativeId ?? goal.sessionId ?? undefined,
          claudeConfigDir: thread?.claudeConfigDir ?? null,
        },
        provenance: "ai_drafted",
        now,
      });
    } finally {
      this.goalsInFlight.delete(goal.id);
      if (phone) this.jobs.kick();
    }
  }

  /**
   * Merges a verified idea branch into the project's shared `chief/integrate` worktree
   * and verifies the COMBINED result. On conflict or combined semantic break, spawns an
   * integration-fix worker (up to 2 rounds) in `live` mode or raises a project Decision card.
   */
  async integrateBranchIntoProject(input: {
    projectKey: string;
    mainRepoPath: string;
    repoName: string;
    baseRef: string;
    branch: string;
    goalId: string | null;
    goalTitle: string;
    verifyCmd: string | null;
    mode: "shadow" | "live";
    /** Open a worker to repair a failed merge (default true). */
    autoFix?: boolean;
    now?: number;
  }): Promise<string> {
    const now = input.now ?? this.nowFn();
    const existing = this.store.upsertProjectIntegration({
      projectKey: input.projectKey,
      repoPath: input.mainRepoPath,
      repoName: input.repoName,
      baseRef: input.baseRef,
      status: "merging",
      now,
    });

    const mergeRes = await mergeBranchIntoIntegration({
      mainRepoPath: input.mainRepoPath,
      baseRef: input.baseRef,
      branchToMerge: input.branch,
      goalTitle: input.goalTitle,
      worktreesDir: this.config.worktreesDir,
      integrationBranch: existing.integrationBranch,
      verifyCmdOverride: input.verifyCmd,
      abortOnConflict: input.mode === "shadow" || input.autoFix === false || existing.fixRounds >= 2,
      augmentedPath: this.config.augmentedPath,
    });

    if (mergeRes.status === "green") {
      const nextMerged = [
        ...existing.mergedBranches.filter((b) => b.branch !== input.branch),
        {
          branch: input.branch,
          goalId: input.goalId,
          title: input.goalTitle,
          headSha: mergeRes.headSha,
          mergedAt: now,
        },
      ];
      const nextPending = existing.pendingBranches.filter((b) => b.branch !== input.branch);
      this.store.upsertProjectIntegration({
        projectKey: input.projectKey,
        repoPath: input.mainRepoPath,
        repoName: input.repoName,
        baseRef: input.baseRef,
        integrationWorktree: mergeRes.integrationWorktree,
        status: "green",
        mergedBranches: nextMerged,
        pendingBranches: nextPending,
        lastVerifyOutput: mergeRes.verifyOutput,
        lastError: null,
        fixRounds: 0,
        now,
      });
      this.store.recordAudit({
        mode: input.mode,
        goalId: input.goalId,
        action: "integrate_merge",
        reason: `Merged ${input.branch} into ${mergeRes.integrationBranch} (${nextMerged.length} combined) — combined verify green`,
        outcome: "applied",
        ts: now,
      });
      return `integrated into ${mergeRes.integrationBranch} (${nextMerged.length} combined, green)`;
    }

    // Conflict or combined semantic verification failure
    const isConflict = mergeRes.status === "conflict";
    const nextPending = [
      ...existing.pendingBranches.filter((b) => b.branch !== input.branch),
      {
        branch: input.branch,
        goalId: input.goalId,
        title: input.goalTitle,
        reason: mergeRes.error ?? mergeRes.status,
      },
    ];

    if (input.mode === "live" && input.autoFix !== false && existing.fixRounds < 2) {
      const nextRound = existing.fixRounds + 1;
      const fixTabId = await this.knife.openAgent({
        runtime: "claude",
        dir: mergeRes.integrationWorktree,
        activate: false,
      });
      if (fixTabId !== null) {
        const fixBrief = isConflict
          ? `Chief Integration Fix (round ${nextRound}/2): Merging "${input.goalTitle}" (${input.branch}) into ${mergeRes.integrationBranch} hit merge conflicts in: ${mergeRes.conflictedFiles.join(", ")}. Preserve BOTH the previously merged ideas and this branch's behavior, resolve conflicts cleanly, run verification${input.verifyCmd ? ` (${input.verifyCmd})` : ""}, and commit the merge.`
          : `Chief Integration Fix (round ${nextRound}/2): Merging "${input.goalTitle}" (${input.branch}) into ${mergeRes.integrationBranch} succeeded textually but combined verification FAILED:\n${mergeRes.verifyOutput.slice(0, 1500)}\nFix the combined integration break while preserving all merged features, re-run verification, and commit.`;
        await this.waitForPromptAndDeliverBrief(fixTabId, fixBrief);
        this.store.upsertProjectIntegration({
          projectKey: input.projectKey,
          repoPath: input.mainRepoPath,
          repoName: input.repoName,
          baseRef: input.baseRef,
          integrationWorktree: mergeRes.integrationWorktree,
          status: "fixing",
          pendingBranches: nextPending,
          lastVerifyOutput: mergeRes.verifyOutput,
          lastError: mergeRes.error ?? null,
          fixRounds: nextRound,
          now,
        });
        this.store.recordAudit({
          mode: input.mode,
          goalId: input.goalId,
          action: "integrate_fix",
          reason: `Spawned integration-fix worker (tab ${fixTabId}, round ${nextRound}/2) for ${input.branch}: ${mergeRes.error}`,
          outcome: "applied",
          ts: now,
        });
        return `integration ${mergeRes.status} — auto-fixing in tab ${fixTabId}`;
      }
    }

    this.store.upsertProjectIntegration({
      projectKey: input.projectKey,
      repoPath: input.mainRepoPath,
      repoName: input.repoName,
      baseRef: input.baseRef,
      integrationWorktree: mergeRes.integrationWorktree,
      status: isConflict ? "conflict" : "failed",
      pendingBranches: nextPending,
      lastVerifyOutput: mergeRes.verifyOutput,
      lastError: mergeRes.error ?? null,
      now,
    });
    this.store.createDecision({
      goalId: input.goalId,
      kind: isConflict ? "collision" : "verify_failed",
      title: `${input.repoName} integration ${isConflict ? "conflict" : "break"} (${input.branch})`,
      detail: mergeRes.error ?? mergeRes.verifyOutput,
      proposedAction: `Open ${mergeRes.integrationBranch} worktree to resolve or retry integration`,
      actionJson: {
        type: "retry_integration",
        projectKey: input.projectKey,
        dir: mergeRes.integrationWorktree,
        branch: input.branch,
        baseRef: input.baseRef,
      },
      provenance: "system_guard",
      now,
    });
    return `integration ${mergeRes.status} (needs you)`;
  }

  /** Safe GC for worktrees marked `ready_for_gc` (refuses dirty worktrees, unlinks symlinked node_modules). */
  cleanupReadyWorktrees(): Array<{ worktreePath: string; removed: boolean; reason: string }> {
    const leases = this.store.listWorktreeLeases("ready_for_gc");
    const results: Array<{ worktreePath: string; removed: boolean; reason: string }> = [];
    for (const lease of leases) {
      const res = removeCleanWorktree({
        repoPath: lease.repoPath,
        worktreePath: lease.worktreePath,
        augmentedPath: this.config.augmentedPath,
      });
      if (res.removed) {
        this.store.updateWorktreeLeaseStatus(lease.id, "cleaned", this.nowFn());
      }
      results.push({ worktreePath: lease.worktreePath, ...res });
    }
    return results;
  }

  // ─── RPC Command Handlers ───

  async handleRpc(method: string, params: Record<string, unknown>): Promise<unknown> {
    if (JobService.handles(method)) return this.jobs.handle(method, params);
    const now = this.nowFn();
    switch (method) {
      case "snapshot":
        return this.getSnapshot();

      case "mode.set": {
        const mode = parseMode(params.mode) ?? "shadow";
        this.store.setMode(mode);
        const snap = this.getSnapshot();
        this.onSnapshot?.(snap);
        if (mode !== "shadow") this.wake();
        return { mode, snapshot: snap };
      }

      case "goal.create": {
        const prompt = String(params.prompt ?? "").trim();
        if (!prompt) throw new Error("prompt is required");
        const preferred =
          params.preferredRuntime === "claude" ||
          params.preferredRuntime === "agy" ||
          params.preferredRuntime === "codex"
            ? (params.preferredRuntime as RuntimeKind)
            : "auto";
        const projectKey = typeof params.projectKey === "string" && params.projectKey ? params.projectKey : null;
        let repoPath = typeof params.repoPath === "string" && params.repoPath ? params.repoPath : null;
        if (!repoPath && projectKey) {
          repoPath = this.store.getProjectIntegration(projectKey)?.repoPath ?? null;
        }
        if (this.needsProject(repoPath)) return this.submitUnplaced(prompt, preferred);
        const goal: GoalRecord = this.store.createGoal({
          title: typeof params.title === "string" ? params.title : undefined,
          prompt,
          projectKey,
          repoPath,
          preferredRuntime: preferred,
          allowAutoMerge: Boolean(params.allowAutoMerge),
          now,
        });
        this.store.recordAudit({
          mode: this.actingMode(),
          goalId: goal.id,
          action: "goal_queued",
          reason: `Goal queued: ${goal.title}`,
          outcome: "applied",
          ts: now,
        });
        const snap = this.getSnapshot();
        this.onSnapshot?.(snap);
        if (this.mode() !== "shadow") this.wake();
        return goal;
      }

      case "goal.batchCreate": {
        const promptsRaw = Array.isArray(params.prompts) ? params.prompts : [];
        const prompts = promptsRaw.map((p) => String(p ?? "").trim()).filter(Boolean);
        if (prompts.length === 0) throw new Error("prompts array is required");
        const preferred =
          params.preferredRuntime === "claude" ||
          params.preferredRuntime === "agy" ||
          params.preferredRuntime === "codex"
            ? (params.preferredRuntime as RuntimeKind)
            : "auto";
        const projectKey = typeof params.projectKey === "string" && params.projectKey ? params.projectKey : null;
        let repoPath = typeof params.repoPath === "string" && params.repoPath ? params.repoPath : null;
        if (!repoPath && projectKey) {
          repoPath = this.store.getProjectIntegration(projectKey)?.repoPath ?? null;
        }
        const created: GoalRecord[] = [];
        for (const p of prompts) {
          if (this.needsProject(repoPath)) {
            created.push(this.submitUnplaced(p, preferred));
            continue;
          }
          const g = this.store.createGoal({
            prompt: p,
            projectKey,
            repoPath,
            preferredRuntime: preferred,
            now,
          });
          created.push(g);
        }
        this.store.recordAudit({
          mode: this.actingMode(),
          action: "goal_batch_queued",
          reason: `Queued ${created.length} concurrent ideas${projectKey ? ` for ${path.basename(projectKey)}` : ""}`,
          outcome: "applied",
          ts: now,
        });
        const snap = this.getSnapshot();
        this.onSnapshot?.(snap);
        if (this.mode() !== "shadow") this.wake();
        return created;
      }

      case "project.openIntegration": {
        const projectKey = String(params.projectKey ?? "");
        const proj = this.store.getProjectIntegration(projectKey);
        if (!proj) throw new Error(`Unknown project ${projectKey}`);
        const wt = ensureIntegrationWorktree({
          mainRepoPath: proj.repoPath,
          baseRef: proj.baseRef,
          worktreesDir: this.config.worktreesDir,
          integrationBranch: proj.integrationBranch,
          augmentedPath: this.config.augmentedPath,
        });
        this.store.upsertProjectIntegration({
          projectKey: proj.projectKey,
          repoPath: proj.repoPath,
          repoName: proj.repoName,
          baseRef: proj.baseRef,
          integrationWorktree: wt.worktreePath,
          now,
        });
        const tabId = await this.knife.openAgent({
          runtime: "claude",
          dir: wt.worktreePath,
          activate: true,
        });
        this.onSnapshot?.(this.getSnapshot());
        return { ok: tabId !== null, tabId, worktreePath: wt.worktreePath };
      }

      case "project.createCombinedPr": {
        const projectKey = String(params.projectKey ?? "");
        const proj = this.store.getProjectIntegration(projectKey);
        if (!proj || !proj.integrationWorktree) {
          throw new Error(`No integration worktree ready for ${projectKey}`);
        }
        const prMeta = buildCombinedPrBody(proj);
        const res = await this.actions.executeDecisionAction({
          type: "create_pr",
          dir: proj.integrationWorktree,
          branch: proj.integrationBranch,
          baseRef: proj.baseRef,
          prTitle: prMeta.title,
          prBody: prMeta.body,
        });
        if (!res.ok) throw new Error(res.message);
        this.store.upsertProjectIntegration({
          projectKey: proj.projectKey,
          repoPath: proj.repoPath,
          repoName: proj.repoName,
          baseRef: proj.baseRef,
          prUrl: res.prUrl ?? proj.prUrl,
          now,
        });
        this.store.recordAudit({
          mode: this.actingMode(),
          action: "create_combined_pr",
          reason: res.message,
          outcome: "applied",
          ts: now,
        });
        this.onSnapshot?.(this.getSnapshot());
        return res;
      }

      case "project.resetIntegration": {
        const projectKey = String(params.projectKey ?? "");
        const proj = this.store.getProjectIntegration(projectKey);
        if (!proj) throw new Error(`Unknown project ${projectKey}`);
        if (proj.integrationWorktree) {
          resetIntegrationWorktree({
            worktreePath: proj.integrationWorktree,
            baseRef: proj.baseRef,
            augmentedPath: this.config.augmentedPath,
          });
        }
        const updated = this.store.upsertProjectIntegration({
          projectKey: proj.projectKey,
          repoPath: proj.repoPath,
          repoName: proj.repoName,
          baseRef: proj.baseRef,
          status: "idle",
          mergedBranches: [],
          pendingBranches: [],
          lastVerifyOutput: null,
          lastError: null,
          fixRounds: 0,
          prUrl: null,
          now,
        });
        this.onSnapshot?.(this.getSnapshot());
        return updated;
      }

      case "project.syncIntegration": {
        const projectKey = String(params.projectKey ?? "");
        const proj = this.store.getProjectIntegration(projectKey);
        if (!proj) throw new Error(`Unknown project ${projectKey}`);
        const mode = this.actingMode();
        const leases = this.store.listWorktreeLeases("active").filter((l) => {
          const info = resolveRepoCheckout(l.repoPath, this.config.augmentedPath);
          return info?.projectKey === projectKey;
        });
        const mergedSet = new Set(proj.mergedBranches.map((b) => b.branch));
        const results: string[] = [];
        for (const lease of leases) {
          if (mergedSet.has(lease.branch)) continue;
          const goal = lease.goalId ? this.store.getGoal(lease.goalId) : null;
          const note = await this.integrateBranchIntoProject({
            projectKey,
            mainRepoPath: proj.repoPath,
            repoName: proj.repoName,
            baseRef: proj.baseRef,
            branch: lease.branch,
            goalId: lease.goalId,
            goalTitle: goal?.title ?? lease.branch,
            verifyCmd: goal?.verifyCmd ?? null,
            mode,
            now,
          });
          results.push(`${lease.branch}: ${note}`);
        }
        this.onSnapshot?.(this.getSnapshot());
        return { ok: true, results };
      }

      case "goal.cancel": {
        const goalId = String(params.goalId ?? "");
        const updated = this.store.updateGoal(goalId, { status: "cancelled" }, now);
        const snap = this.getSnapshot();
        this.onSnapshot?.(snap);
        return updated;
      }

      case "thread.setAutonomy": {
        const threadId = String(params.threadId ?? "");
        const autonomy: AutonomyPref = params.autonomy === "hands_off" ? "hands_off" : "auto";
        const updated = this.store.setThreadAutonomy(threadId, autonomy, now);
        const snap = this.getSnapshot();
        this.onSnapshot?.(snap);
        return updated;
      }

      case "thread.focus": {
        const threadId = String(params.threadId ?? "");
        const thread = this.store.getThread(threadId);
        if (!thread) throw new Error(`Unknown thread ${threadId}`);
        if (thread.knifeTabId !== null) {
          const ok = await this.knife.focusTab(thread.knifeTabId);
          return { ok, tabId: thread.knifeTabId };
        }
        return { ok: false, reason: "Standalone thread has no Knife tab" };
      }

      case "thread.interrupt": {
        const threadId = String(params.threadId ?? "");
        const thread = this.store.getThread(threadId);
        if (!thread) throw new Error(`Unknown thread ${threadId}`);
        this.store.setThreadAutonomy(threadId, "hands_off", now);
        let message = "Paused in Chief (Hands-off)";
        if (thread.knifeTabId !== null) {
          const ok = await this.knife.keyTab(thread.knifeTabId, "ctrl-c");
          message = ok ? "Sent Ctrl-C and pinned Hands-off" : "Pinned Hands-off (Knife unreachable)";
        } else if (thread.runtime === "codex") {
          message = "Paused in Chief (Hands-off) — stop in Codex if still running";
        }
        this.store.recordAudit({
          mode: this.actingMode(),
          threadId,
          goalId: thread.goalId,
          action: "interrupt",
          reason: message,
          outcome: "applied",
          ts: now,
        });
        const snap = this.getSnapshot();
        this.onSnapshot?.(snap);
        return { ok: true, message };
      }

      case "decision.resolve": {
        const decisionId = String(params.decisionId ?? "");
        const resolutionKind = String(params.resolution ?? "dismissed");
        const replyText = typeof params.replyText === "string" ? params.replyText : null;
        const dec: DecisionRecord | null = this.store.getDecision(decisionId);
        if (!dec) throw new Error(`Unknown decision ${decisionId}`);

        if (resolutionKind === "take_over" && dec.threadId) {
          this.store.setThreadAutonomy(dec.threadId, "hands_off", now);
          const thread = this.store.getThread(dec.threadId);
          if (thread?.knifeTabId !== null && thread?.knifeTabId !== undefined) {
            await this.knife.focusTab(thread.knifeTabId);
          }
          const resolved = this.store.resolveDecision(decisionId, "dismissed", "Taken over by user", now);
          this.onSnapshot?.(this.getSnapshot());
          return resolved;
        }

        if (resolutionKind === "open_worktree") {
          const spec = dec.actionJson;
          if (spec) {
            await this.actions.executeDecisionAction({ ...spec, type: "open_worktree" });
          }
          return dec;
        }

        if (resolutionKind === "retry_verify" && dec.goalId) {
          const goal = this.store.getGoal(dec.goalId);
          const thread = this.store.getThreadByGoal(dec.goalId);
          this.store.resolveDecision(decisionId, "approved", "Retrying verification", now);
          if (goal && (thread || this.jobs.isPhoneJob(goal))) {
            this.store.updateGoal(goal.id, { verifyRounds: 0, criticRounds: 0 }, now);
            await this.runGoalVerification(
              this.store.getGoal(goal.id)!,
              thread,
              this.actingMode(),
              now
            );
          }
          this.onSnapshot?.(this.getSnapshot());
          return this.store.getDecision(decisionId);
        }

        if (resolutionKind === "approve" || resolutionKind === "edit") {
          const spec = dec.actionJson;
          let outcomeText = replyText ?? dec.proposedAction ?? "Approved";
          if (spec) {
            const effectiveSpec =
              // An answer he wrote is typed into the tab, also when Chief itself would only have opened it
              resolutionKind === "edit" && replyText && (spec.type === "tab_key" || spec.type === "focus_tab") && spec.tabId !== undefined
                ? { ...spec, type: "tab_type" as const }
                : spec;
            const res = await this.actions.executeDecisionAction(effectiveSpec, replyText);
            if (!res.ok) throw new Error(res.message);
            if (res.prUrl && dec.goalId) {
              this.store.updateGoal(dec.goalId, { status: "done", prUrl: res.prUrl }, now);
              const lease = this.store.getWorktreeLeaseByGoal(dec.goalId);
              if (lease) this.store.updateWorktreeLeaseStatus(lease.id, "ready_for_gc", now);
              outcomeText = res.prUrl;
            }
          }
          const resolved = this.store.resolveDecision(
            decisionId,
            resolutionKind === "edit" ? "edited" : "approved",
            outcomeText,
            now
          );
          this.onSnapshot?.(this.getSnapshot());
          return resolved;
        }

        if (dec.kind === "ready_to_review" && dec.goalId) {
          this.store.updateGoal(dec.goalId, { status: "done" }, now);
          const lease = this.store.getWorktreeLeaseByGoal(dec.goalId);
          if (lease) this.store.updateWorktreeLeaseStatus(lease.id, "ready_for_gc", now);
        }

        const resolved = this.store.resolveDecision(decisionId, "dismissed", replyText ?? "Dismissed", now);
        this.onSnapshot?.(this.getSnapshot());
        return resolved;
      }

      case "worktrees.gc": {
        return this.cleanupReadyWorktrees();
      }

      case "hook.event": {
        this.wake();
        return { ok: true };
      }

      case "focus.changed": {
        const tabId = typeof params.tabId === "number" ? params.tabId : null;
        const appActive = Boolean(params.appActive);
        this.focusedTabId = tabId;
        this.knifeAppActive = appActive;
        this.store.updateFocusState(tabId, appActive, now);
        this.onSnapshot?.(this.getSnapshot());
        return { ok: true };
      }

      default:
        throw new Error(`Unknown method: ${method}`);
    }
  }
}
