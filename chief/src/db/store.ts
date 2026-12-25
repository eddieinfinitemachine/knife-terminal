import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { DatabaseSync } from "node:sqlite";
import { parseMode } from "../config.js";
import { initSchema } from "./schema.js";
import type {
  AuditEntry,
  AuditOutcome,
  AutonomyPref,
  ChiefSnapshot,
  DecisionActionSpec,
  DecisionKind,
  DecisionProvenance,
  DecisionRecord,
  DecisionStatus,
  FileOverlapWarning,
  GoalKind,
  GoalRecord,
  GoalStatus,
  IntegrationStatus,
  JobEvent,
  JobEventType,
  ManagedThread,
  MergedBranchRecord,
  OperatingMode,
  PendingBranchRecord,
  ProjectIntegration,
  RuntimeKind,
  ThreadHost,
  ThreadState,
  WorktreeLease,
} from "../types.js";

type Row = Record<string, unknown>;

function parseJson<T>(raw: unknown): T | null {
  if (typeof raw !== "string" || !raw) return null;
  try {
    return JSON.parse(raw) as T;
  } catch {
    return null;
  }
}

function realpath(p: string): string {
  try {
    return fs.realpathSync(p);
  } catch {
    return path.resolve(p);
  }
}

/** True when `child` is `parent` or below it, after resolving links on both. */
export function isInside(child: string, parent: string): boolean {
  const c = realpath(child);
  const p = realpath(parent);
  return c === p || c.startsWith(p + path.sep);
}

export class ChiefStore {
  readonly db: DatabaseSync;

  constructor(dbPath: string) {
    if (dbPath !== ":memory:") {
      fs.mkdirSync(path.dirname(dbPath), { recursive: true });
    }
    this.db = new DatabaseSync(dbPath);
    initSchema(this.db);
  }

  close(): void {
    this.db.close();
  }

  // ─── KV & Mode ───

  getKv(key: string): string | null {
    const row = this.db.prepare("SELECT value FROM kv WHERE key = ?").get(key) as Row | undefined;
    return typeof row?.value === "string" ? row.value : null;
  }

  setKv(key: string, value: string): void {
    this.db
      .prepare(
        "INSERT INTO kv(key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value"
      )
      .run(key, value);
  }

  /** Writes only when the key is new. Returns false when another caller got there first. */
  insertKv(key: string, value: string): boolean {
    return Number(this.db.prepare("INSERT OR IGNORE INTO kv(key, value) VALUES (?, ?)").run(key, value).changes) === 1;
  }

  deleteKv(key: string): void {
    this.db.prepare("DELETE FROM kv WHERE key = ?").run(key);
  }

  listKv(prefix: string): Array<{ key: string; value: string }> {
    return this.db
      .prepare("SELECT key, value FROM kv WHERE substr(key, 1, ?) = ? ORDER BY key")
      .all(prefix.length, prefix) as Array<{ key: string; value: string }>;
  }

  getMode(fallback: OperatingMode = "shadow"): OperatingMode {
    return parseMode(this.getKv("mode")) ?? fallback;
  }

  setMode(mode: OperatingMode): void {
    this.setKv("mode", mode);
  }

  // ─── Threads ───

  private mapThread(row: Row): ManagedThread {
    return {
      id: String(row.id),
      nodeId: String(row.node_id),
      runtime: row.runtime as RuntimeKind,
      host: row.host as ThreadHost,
      nativeId: String(row.native_id),
      claudeConfigDir: row.claude_config_dir != null ? String(row.claude_config_dir) : null,
      knifeTabId: row.knife_tab_id != null ? Number(row.knife_tab_id) : null,
      goalId: row.goal_id != null ? String(row.goal_id) : null,
      projectKey: row.project_key != null ? String(row.project_key) : null,
      repoPath: row.repo_path != null ? String(row.repo_path) : null,
      gitBranch: row.git_branch != null ? String(row.git_branch) : null,
      title: String(row.title),
      state: row.state as ThreadState,
      autonomy: row.autonomy as AutonomyPref,
      isFocused: Number(row.is_focused) === 1,
      focusReleasedAt: row.focus_released_at != null ? Number(row.focus_released_at) : null,
      nudgeCount: Number(row.nudge_count),
      autoTurnCount: Number(row.auto_turn_count),
      lastProgressHash: row.last_progress_hash != null ? String(row.last_progress_hash) : null,
      lastScreenHash: row.last_screen_hash != null ? String(row.last_screen_hash) : null,
      lastChangeAt: Number(row.last_change_at),
      lastSummary: row.last_summary != null ? String(row.last_summary) : null,
      spawnedByChief: Number(row.spawned_by_chief) === 1,
      updatedAt: Number(row.updated_at),
    };
  }

  getThread(id: string): ManagedThread | null {
    const row = this.db.prepare("SELECT * FROM threads WHERE id = ?").get(id) as Row | undefined;
    return row ? this.mapThread(row) : null;
  }

  getThreadByGoal(goalId: string): ManagedThread | null {
    const row = this.db
      .prepare("SELECT * FROM threads WHERE goal_id = ? ORDER BY updated_at DESC LIMIT 1")
      .get(goalId) as Row | undefined;
    return row ? this.mapThread(row) : null;
  }

  registerSpawnedThread(input: {
    id: string;
    nodeId: string;
    runtime: RuntimeKind;
    nativeId: string;
    knifeTabId: number;
    goalId: string;
    projectKey?: string | null;
    repoPath: string;
    gitBranch: string;
    title: string;
    now: number;
  }): ManagedThread {
    this.db
      .prepare(
        `INSERT INTO threads (
          id, node_id, runtime, host, native_id, claude_config_dir, knife_tab_id,
          goal_id, project_key, repo_path, git_branch, title, state, autonomy, is_focused,
          focus_released_at, nudge_count, auto_turn_count, last_progress_hash,
          last_screen_hash, last_change_at, last_summary, spawned_by_chief, updated_at
        ) VALUES (?, ?, ?, 'knife-tab', ?, NULL, ?, ?, ?, ?, ?, ?, 'working', 'auto', 0, NULL, 0, 0, NULL, NULL, ?, 'Spawned by Chief', 1, ?)
        ON CONFLICT(id) DO UPDATE SET
          knife_tab_id = excluded.knife_tab_id,
          goal_id = excluded.goal_id,
          project_key = COALESCE(excluded.project_key, threads.project_key),
          repo_path = excluded.repo_path,
          git_branch = excluded.git_branch,
          spawned_by_chief = 1,
          updated_at = excluded.updated_at`
      )
      .run(
        input.id,
        input.nodeId,
        input.runtime,
        input.nativeId,
        input.knifeTabId,
        input.goalId,
        input.projectKey ?? null,
        input.repoPath,
        input.gitBranch,
        input.title,
        input.now,
        input.now
      );
    return this.getThread(input.id)!;
  }

  /**
   * When a spawned tab's native session/conversation ID is later learned via Knife hooks,
   * migrate the provisional `knife-tab-<id>` row so goalId + spawnedByChief stay attached.
   * Tab numbers are reused, so a session running somewhere else is never taken for the worker.
   */
  linkGoalToObservedTab(
    knifeTabId: number,
    observedThreadId: string,
    now: number,
    observedCwd: string | null = null
  ): void {
    const provisional = this.db
      .prepare(
        "SELECT id, goal_id, repo_path, spawned_by_chief FROM threads WHERE knife_tab_id = ? AND id <> ? AND spawned_by_chief = 1 LIMIT 1"
      )
      .get(knifeTabId, observedThreadId) as Row | undefined;
    if (!provisional) return;
    if (observedCwd && provisional.repo_path != null && !isInside(observedCwd, String(provisional.repo_path))) return;
    const goalId = provisional.goal_id != null ? String(provisional.goal_id) : null;
    this.db
      .prepare(
        "UPDATE threads SET goal_id = COALESCE(goal_id, ?), spawned_by_chief = 1, updated_at = ? WHERE id = ?"
      )
      .run(goalId, now, observedThreadId);
    this.db
      .prepare("UPDATE worktree_leases SET thread_id = ?, updated_at = ? WHERE thread_id = ?")
      .run(observedThreadId, now, String(provisional.id));
    this.db.prepare("DELETE FROM threads WHERE id = ?").run(String(provisional.id));
  }

  listThreads(includeStaleBeforeMs?: number): ManagedThread[] {
    const rows =
      includeStaleBeforeMs !== undefined
        ? (this.db
            .prepare("SELECT * FROM threads WHERE updated_at >= ? ORDER BY updated_at DESC")
            .all(includeStaleBeforeMs) as Row[])
        : (this.db.prepare("SELECT * FROM threads ORDER BY updated_at DESC").all() as Row[]);
    return rows.map((r) => this.mapThread(r));
  }

  /**
   * Upserts observed thread state while PRESERVING persistent user `autonomy`,
   * `is_focused`, `focus_released_at`, `goal_id`, `spawned_by_chief`, and counters.
   */
  upsertObservedThread(input: {
    id: string;
    nodeId: string;
    runtime: RuntimeKind;
    host: ThreadHost;
    nativeId: string;
    claudeConfigDir: string | null;
    knifeTabId: number | null;
    projectKey?: string | null;
    repoPath: string | null;
    gitBranch: string | null;
    title: string;
    state: ThreadState;
    lastProgressHash: string | null;
    lastScreenHash: string | null;
    lastSummary: string | null;
    now: number;
  }): ManagedThread {
    const existing = this.getThread(input.id);
    if (!existing) {
      this.db
        .prepare(
          `INSERT INTO threads (
            id, node_id, runtime, host, native_id, claude_config_dir, knife_tab_id,
            goal_id, project_key, repo_path, git_branch, title, state, autonomy, is_focused,
            focus_released_at, nudge_count, auto_turn_count, last_progress_hash,
            last_screen_hash, last_change_at, last_summary, spawned_by_chief, updated_at
          ) VALUES (?, ?, ?, ?, ?, ?, ?, NULL, ?, ?, ?, ?, ?, 'auto', 0, NULL, 0, 0, ?, ?, ?, ?, 0, ?)`
        )
        .run(
          input.id,
          input.nodeId,
          input.runtime,
          input.host,
          input.nativeId,
          input.claudeConfigDir,
          input.knifeTabId,
          input.projectKey ?? null,
          input.repoPath,
          input.gitBranch,
          input.title,
          input.state,
          input.lastProgressHash,
          input.lastScreenHash,
          input.now,
          input.lastSummary,
          input.now
        );
      return this.getThread(input.id)!;
    }

    const progressChanged =
      input.lastProgressHash !== null &&
      existing.lastProgressHash !== null &&
      input.lastProgressHash !== existing.lastProgressHash;
    const screenChanged =
      input.lastScreenHash !== null && input.lastScreenHash !== existing.lastScreenHash;
    const stateChanged = input.state !== existing.state;

    const nextNudge = progressChanged ? 0 : existing.nudgeCount;
    const nextAutoTurns = progressChanged ? 0 : existing.autoTurnCount;
    const nextChangeAt =
      progressChanged || screenChanged || stateChanged ? input.now : existing.lastChangeAt;

    this.db
      .prepare(
        `UPDATE threads SET
          host = ?,
          claude_config_dir = COALESCE(?, claude_config_dir),
          knife_tab_id = ?,
          project_key = COALESCE(?, project_key),
          repo_path = COALESCE(?, repo_path),
          git_branch = COALESCE(?, git_branch),
          title = ?,
          state = ?,
          nudge_count = ?,
          auto_turn_count = ?,
          last_progress_hash = COALESCE(?, last_progress_hash),
          last_screen_hash = COALESCE(?, last_screen_hash),
          last_change_at = ?,
          last_summary = COALESCE(?, last_summary),
          updated_at = ?
        WHERE id = ?`
      )
      .run(
        input.host,
        input.claudeConfigDir,
        input.knifeTabId,
        input.projectKey ?? null,
        input.repoPath,
        input.gitBranch,
        input.title,
        input.state,
        nextNudge,
        nextAutoTurns,
        input.lastProgressHash,
        input.lastScreenHash,
        nextChangeAt,
        input.lastSummary,
        input.now,
        input.id
      );

    return this.getThread(input.id)!;
  }

  setThreadAutonomy(threadId: string, autonomy: AutonomyPref, now = Date.now()): ManagedThread | null {
    this.db
      .prepare("UPDATE threads SET autonomy = ?, updated_at = ? WHERE id = ?")
      .run(autonomy, now, threadId);
    return this.getThread(threadId);
  }

  incrementThreadCounters(
    threadId: string,
    delta: { nudges?: number; autoTurns?: number },
    now = Date.now()
  ): void {
    this.db
      .prepare(
        `UPDATE threads
         SET nudge_count = nudge_count + ?,
             auto_turn_count = auto_turn_count + ?,
             last_change_at = ?,
             updated_at = ?
         WHERE id = ?`
      )
      .run(delta.nudges ?? 0, delta.autoTurns ?? 0, now, now, threadId);
  }

  /**
   * Updates transient focus tracking across Knife tabs WITHOUT ever overwriting `autonomy`.
   * - When `appActive` is true and `focusedTabId` matches a tab: `is_focused = 1, focus_released_at = NULL`.
   * - When a previously focused tab loses focus (another tab active OR `appActive === false`):
   *   `is_focused = 0, focus_released_at = now` (starting the 180s cooldown).
   */
  updateFocusState(focusedTabId: number | null, appActive: boolean, now = Date.now()): void {
    const activeTabId = appActive ? focusedTabId : null;
    const all = this.listThreads();
    for (const t of all) {
      if (t.knifeTabId === null) continue;
      const shouldFocus = activeTabId !== null && t.knifeTabId === activeTabId;
      if (shouldFocus) {
        if (!t.isFocused || t.focusReleasedAt !== null) {
          this.db
            .prepare("UPDATE threads SET is_focused = 1, focus_released_at = NULL WHERE id = ?")
            .run(t.id);
        }
      } else if (t.isFocused) {
        this.db
          .prepare("UPDATE threads SET is_focused = 0, focus_released_at = ? WHERE id = ?")
          .run(now, t.id);
      }
    }
  }

  pruneMissingKnifeTabs(liveKnifeTabIds: Set<number>, now = Date.now()): void {
    const all = this.listThreads();
    for (const t of all) {
      if (t.host === "knife-tab" && t.knifeTabId !== null && !liveKnifeTabIds.has(t.knifeTabId)) {
        this.db
          .prepare(
            "UPDATE threads SET knife_tab_id = NULL, is_focused = 0, state = 'done', updated_at = ? WHERE id = ?"
          )
          .run(now, t.id);
      }
    }
  }

  /**
   * Marks threads that disappeared from ALL runtime adapters (e.g., exited standalone `claude -p`
   * subagents or closed Codex/Agy sessions) as `done` so dead processes never linger as `working`.
   */
  reconcileMissingThreads(liveObservedIds: Set<string>): void {
    const all = this.listThreads();
    for (const t of all) {
      if (t.state === "done") continue;
      if (!liveObservedIds.has(t.id)) {
        this.db
          .prepare("UPDATE threads SET is_focused = 0, state = 'done' WHERE id = ?")
          .run(t.id);
      }
    }
  }

  // ─── Goals ───

  private mapGoal(row: Row): GoalRecord {
    return {
      id: String(row.id),
      title: String(row.title),
      prompt: String(row.prompt),
      projectKey: row.project_key != null ? String(row.project_key) : null,
      repoPath: row.repo_path != null ? String(row.repo_path) : null,
      preferredRuntime: row.preferred_runtime as "auto" | RuntimeKind,
      verifyCmd: row.verify_cmd != null ? String(row.verify_cmd) : null,
      allowAutoMerge: Number(row.allow_auto_merge) === 1,
      verifyRounds: Number(row.verify_rounds),
      criticRounds: Number(row.critic_rounds),
      status: row.status as GoalStatus,
      summary: row.summary != null ? String(row.summary) : null,
      prUrl: row.pr_url != null ? String(row.pr_url) : null,
      kind: row.kind as GoalKind,
      conversationId: row.conversation_id != null ? String(row.conversation_id) : null,
      requestId: row.request_id != null ? String(row.request_id) : null,
      sessionId: row.session_id != null ? String(row.session_id) : null,
      createdAt: Number(row.created_at),
      updatedAt: Number(row.updated_at),
    };
  }

  createGoal(input: {
    title?: string;
    prompt: string;
    projectKey?: string | null;
    repoPath?: string | null;
    preferredRuntime?: "auto" | RuntimeKind;
    verifyCmd?: string | null;
    allowAutoMerge?: boolean;
    kind?: GoalKind;
    conversationId?: string | null;
    requestId?: string | null;
    now?: number;
  }): GoalRecord {
    const id = `goal_${crypto.randomUUID().slice(0, 8)}`;
    const now = input.now ?? Date.now();
    const title = (input.title?.trim() || input.prompt.trim().split("\n")[0] || "Untitled goal").slice(0, 120);
    this.db
      .prepare(
        `INSERT INTO goals (
          id, title, prompt, project_key, repo_path, preferred_runtime, verify_cmd,
          allow_auto_merge, verify_rounds, critic_rounds, status, summary, pr_url,
          kind, conversation_id, request_id, created_at, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, 0, 0, 'queued', NULL, NULL, ?, ?, ?, ?, ?)`
      )
      .run(
        id,
        title,
        input.prompt.trim(),
        input.projectKey ?? null,
        input.repoPath ?? null,
        input.preferredRuntime ?? "auto",
        input.verifyCmd ?? null,
        input.allowAutoMerge ? 1 : 0,
        input.kind ?? "code",
        input.conversationId ?? null,
        input.requestId ?? null,
        now,
        now
      );
    return this.getGoal(id)!;
  }

  getGoal(id: string): GoalRecord | null {
    const row = this.db.prepare("SELECT * FROM goals WHERE id = ?").get(id) as Row | undefined;
    return row ? this.mapGoal(row) : null;
  }

  getGoalByRequestId(requestId: string): GoalRecord | null {
    const row = this.db.prepare("SELECT * FROM goals WHERE request_id = ?").get(requestId) as Row | undefined;
    return row ? this.mapGoal(row) : null;
  }

  getGoalByConversation(conversationId: string): GoalRecord | null {
    const row = this.db
      .prepare("SELECT * FROM goals WHERE conversation_id = ? ORDER BY created_at DESC, rowid DESC LIMIT 1")
      .get(conversationId) as Row | undefined;
    return row ? this.mapGoal(row) : null;
  }

  /** Every phone job that is not finished, oldest first. */
  listUnfinishedJobs(): GoalRecord[] {
    const rows = this.db
      .prepare(
        "SELECT * FROM goals WHERE conversation_id IS NOT NULL AND status IN ('queued','planning','running','verifying','needs_you') ORDER BY created_at"
      )
      .all() as Row[];
    return rows.map((r) => this.mapGoal(r));
  }

  listGoals(limit = 50): GoalRecord[] {
    const rows = this.db
      .prepare("SELECT * FROM goals ORDER BY updated_at DESC LIMIT ?")
      .all(limit) as Row[];
    return rows.map((r) => this.mapGoal(r));
  }

  updateGoal(
    id: string,
    patch: Partial<{
      status: GoalStatus;
      title: string;
      kind: GoalKind;
      sessionId: string | null;
      preferredRuntime: "auto" | RuntimeKind;
      projectKey: string | null;
      repoPath: string | null;
      verifyCmd: string | null;
      verifyRounds: number;
      criticRounds: number;
      summary: string | null;
      prUrl: string | null;
    }>,
    now = Date.now()
  ): GoalRecord | null {
    const existing = this.getGoal(id);
    if (!existing) return null;
    this.db
      .prepare(
        `UPDATE goals SET
          status = ?,
          title = ?,
          kind = ?,
          session_id = ?,
          preferred_runtime = ?,
          project_key = ?,
          repo_path = ?,
          verify_cmd = ?,
          verify_rounds = ?,
          critic_rounds = ?,
          summary = ?,
          pr_url = ?,
          updated_at = ?
        WHERE id = ?`
      )
      .run(
        patch.status ?? existing.status,
        patch.title ?? existing.title,
        patch.kind ?? existing.kind,
        patch.sessionId !== undefined ? patch.sessionId : existing.sessionId,
        patch.preferredRuntime ?? existing.preferredRuntime,
        patch.projectKey !== undefined ? patch.projectKey : existing.projectKey,
        patch.repoPath !== undefined ? patch.repoPath : existing.repoPath,
        patch.verifyCmd !== undefined ? patch.verifyCmd : existing.verifyCmd,
        patch.verifyRounds ?? existing.verifyRounds,
        patch.criticRounds ?? existing.criticRounds,
        patch.summary !== undefined ? patch.summary : existing.summary,
        patch.prUrl !== undefined ? patch.prUrl : existing.prUrl,
        now,
        id
      );
    return this.getGoal(id);
  }

  // ─── Phone job events ───

  addJobEvent(input: {
    conversationId: string;
    goalId: string | null;
    type: JobEventType;
    payload: Record<string, unknown>;
    now?: number;
  }): number {
    const res = this.db
      .prepare(
        "INSERT INTO job_events (conversation_id, goal_id, type, payload_json, created_at) VALUES (?, ?, ?, ?, ?)"
      )
      .run(input.conversationId, input.goalId, input.type, JSON.stringify(input.payload), input.now ?? Date.now());
    return Number(res.lastInsertRowid);
  }

  listJobEvents(after: number, limit = 200): JobEvent[] {
    const rows = this.db
      .prepare("SELECT * FROM job_events WHERE seq > ? ORDER BY seq LIMIT ?")
      .all(after, limit) as Row[];
    return rows.map((row) => ({
      seq: Number(row.seq),
      conversationId: String(row.conversation_id),
      goalId: row.goal_id != null ? String(row.goal_id) : null,
      type: row.type as JobEventType,
      payload: parseJson<Record<string, unknown>>(row.payload_json) ?? {},
      at: Number(row.created_at),
    }));
  }

  // ─── Decisions ───

  private mapDecision(row: Row): DecisionRecord {
    return {
      id: String(row.id),
      threadId: row.thread_id != null ? String(row.thread_id) : null,
      goalId: row.goal_id != null ? String(row.goal_id) : null,
      kind: row.kind as DecisionKind,
      title: String(row.title),
      detail: String(row.detail),
      proposedAction: row.proposed_action != null ? String(row.proposed_action) : null,
      actionJson: parseJson<DecisionActionSpec>(row.action_json),
      provenance: row.provenance as DecisionProvenance,
      status: row.status as DecisionStatus,
      resolution: row.resolution != null ? String(row.resolution) : null,
      createdAt: Number(row.created_at),
      resolvedAt: row.resolved_at != null ? Number(row.resolved_at) : null,
    };
  }

  createDecision(input: {
    threadId?: string | null;
    goalId?: string | null;
    kind: DecisionKind;
    title: string;
    detail: string;
    proposedAction?: string | null;
    actionJson?: DecisionActionSpec | null;
    provenance: DecisionProvenance;
    now?: number;
  }): DecisionRecord {
    // Deduplicate identical open decisions on the same thread + kind
    if (input.threadId) {
      const existing = this.db
        .prepare(
          "SELECT * FROM decisions WHERE thread_id = ? AND kind = ? AND status = 'open' LIMIT 1"
        )
        .get(input.threadId, input.kind) as Row | undefined;
      if (existing) {
        return this.mapDecision(existing);
      }
    }
    return this.insertDecision(input);
  }

  private insertDecision(input: Parameters<ChiefStore["createDecision"]>[0]): DecisionRecord {
    const id = `dec_${crypto.randomUUID().slice(0, 8)}`;
    const now = input.now ?? Date.now();
    this.db
      .prepare(
        `INSERT INTO decisions (
          id, thread_id, goal_id, kind, title, detail, proposed_action,
          action_json, provenance, status, resolution, created_at, resolved_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'open', NULL, ?, NULL)`
      )
      .run(
        id,
        input.threadId ?? null,
        input.goalId ?? null,
        input.kind,
        input.title,
        input.detail,
        input.proposedAction ?? null,
        input.actionJson ? JSON.stringify(input.actionJson) : null,
        input.provenance,
        now
      );
    return this.getDecision(id)!;
  }

  getDecision(id: string): DecisionRecord | null {
    const row = this.db.prepare("SELECT * FROM decisions WHERE id = ?").get(id) as Row | undefined;
    return row ? this.mapDecision(row) : null;
  }

  listOpenDecisionsForGoal(goalId: string): DecisionRecord[] {
    return this.listOpenDecisions().filter((d) => d.goalId === goalId);
  }

  listOpenDecisions(): DecisionRecord[] {
    const rows = this.db
      .prepare("SELECT * FROM decisions WHERE status = 'open' ORDER BY created_at DESC")
      .all() as Row[];
    return rows.map((r) => this.mapDecision(r));
  }

  resolveDecision(
    id: string,
    status: Exclude<DecisionStatus, "open">,
    resolution: string | null = null,
    now = Date.now()
  ): DecisionRecord | null {
    this.db
      .prepare("UPDATE decisions SET status = ?, resolution = ?, resolved_at = ? WHERE id = ?")
      .run(status, resolution, now, id);
    return this.getDecision(id);
  }

  /**
   * One open collision per checkout: updated in place while the same overlap lasts, whoever takes part.
   * A checkout whose overlap the owner dismissed stays quiet until that overlap ends.
   */
  upsertCollision(input: {
    checkoutPath: string;
    threadId: string;
    goalId: string | null;
    title: string;
    detail: string;
    tabId: number | null;
    now: number;
  }): DecisionRecord | null {
    const reopenWindowMs = 10 * 60_000;
    const row = this.db
      .prepare(
        `SELECT * FROM decisions WHERE kind = 'collision' AND json_extract(action_json, '$.dir') = ?
           AND json_extract(action_json, '$.type') <> 'retry_integration'
         ORDER BY (status = 'open') DESC, created_at DESC LIMIT 1`
      )
      .get(input.checkoutPath) as Row | undefined;
    const last = row ? this.mapDecision(row) : null;
    if (last && last.status === "dismissed" && this.getKv(`collision:${input.checkoutPath}`) === last.id) return null;

    const spec: DecisionActionSpec =
      input.tabId !== null
        ? { type: "focus_tab", tabId: input.tabId, dir: input.checkoutPath }
        : { type: "open_app", appName: "Knife Terminal", dir: input.checkoutPath };
    const reuse =
      last !== null &&
      (last.status === "open" || (last.status === "expired" && input.now - (last.resolvedAt ?? 0) < reopenWindowMs));
    let id: string;
    if (reuse) {
      id = last.id;
      this.db
        .prepare(
          "UPDATE decisions SET status = 'open', resolution = NULL, resolved_at = NULL, thread_id = ?, goal_id = ?, title = ?, detail = ?, action_json = ? WHERE id = ?"
        )
        .run(input.threadId, input.goalId, input.title, input.detail, JSON.stringify(spec), id);
    } else {
      id = this.insertDecision({
        ...input,
        kind: "collision",
        proposedAction: "Move one thread to an isolated git worktree or pause one session",
        actionJson: spec,
        provenance: "system_guard",
      }).id;
    }
    this.setKv(`collision:${input.checkoutPath}`, id);
    return this.getDecision(id);
  }

  /** Closes collision alerts whose overlap is over, including the per-session ones older builds left behind. */
  expireCollisionsExcept(activeCheckouts: Set<string>, now = Date.now()): number {
    let closed = 0;
    for (const d of this.listOpenDecisions()) {
      if (d.kind !== "collision" || d.actionJson?.type === "retry_integration") continue;
      if (d.actionJson?.dir && activeCheckouts.has(d.actionJson.dir)) continue;
      this.resolveDecision(d.id, "expired", "The overlap ended", now);
      closed++;
    }
    for (const { key } of this.listKv("collision:")) {
      if (!activeCheckouts.has(key.slice("collision:".length))) this.deleteKv(key);
    }
    return closed;
  }

  // ─── Worktree Leases ───

  createWorktreeLease(input: {
    repoPath: string;
    worktreePath: string;
    baseRef: string;
    branch: string;
    threadId?: string | null;
    goalId?: string | null;
    now?: number;
  }): WorktreeLease {
    const id = `wt_${crypto.randomUUID().slice(0, 8)}`;
    const now = input.now ?? Date.now();
    this.db
      .prepare(
        `INSERT INTO worktree_leases (
          id, repo_path, worktree_path, base_ref, branch, thread_id, goal_id, status, created_at, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, 'active', ?, ?)`
      )
      .run(
        id,
        input.repoPath,
        input.worktreePath,
        input.baseRef,
        input.branch,
        input.threadId ?? null,
        input.goalId ?? null,
        now,
        now
      );
    const row = this.db.prepare("SELECT * FROM worktree_leases WHERE id = ?").get(id) as Row;
    return this.mapLease(row);
  }

  private mapLease(row: Row): WorktreeLease {
    return {
      id: String(row.id),
      repoPath: String(row.repo_path),
      worktreePath: String(row.worktree_path),
      baseRef: String(row.base_ref),
      branch: String(row.branch),
      threadId: row.thread_id != null ? String(row.thread_id) : null,
      goalId: row.goal_id != null ? String(row.goal_id) : null,
      status: row.status as WorktreeLease["status"],
      createdAt: Number(row.created_at),
      updatedAt: Number(row.updated_at),
    };
  }

  getWorktreeLeaseByGoal(goalId: string): WorktreeLease | null {
    const row = this.db
      .prepare("SELECT * FROM worktree_leases WHERE goal_id = ? ORDER BY created_at DESC LIMIT 1")
      .get(goalId) as Row | undefined;
    return row ? this.mapLease(row) : null;
  }

  listWorktreeLeases(status?: WorktreeLease["status"]): WorktreeLease[] {
    const rows = status
      ? (this.db
          .prepare("SELECT * FROM worktree_leases WHERE status = ? ORDER BY created_at DESC")
          .all(status) as Row[])
      : (this.db.prepare("SELECT * FROM worktree_leases ORDER BY created_at DESC").all() as Row[]);
    return rows.map((r) => this.mapLease(r));
  }

  updateWorktreeLeaseStatus(id: string, status: WorktreeLease["status"], now = Date.now()): void {
    this.db
      .prepare("UPDATE worktree_leases SET status = ?, updated_at = ? WHERE id = ?")
      .run(status, now, id);
  }

  // ─── Audit Log (with partial unique applied action_key) ───

  hasAppliedAction(actionKey: string): boolean {
    const row = this.db
      .prepare("SELECT 1 AS hit FROM audit_log WHERE action_key = ? AND outcome = 'applied' LIMIT 1")
      .get(actionKey) as Row | undefined;
    return Boolean(row?.hit);
  }

  hasShadowLoggedAction(actionKey: string): boolean {
    const row = this.db
      .prepare(
        "SELECT 1 AS hit FROM audit_log WHERE action_key = ? AND outcome = 'shadow_logged' LIMIT 1"
      )
      .get(actionKey) as Row | undefined;
    return Boolean(row?.hit);
  }

  /**
   * Records an audit entry. Returns `null` if an `applied` entry with the same `actionKey`
   * already exists (idempotent guard against duplicate live execution across restarts).
   * `shadow_logged` entries NEVER block a subsequent `applied` entry with the same key.
   */
  recordAudit(input: {
    mode: OperatingMode;
    actionKey?: string | null;
    threadId?: string | null;
    goalId?: string | null;
    action: string;
    reason: string;
    payloadJson?: Record<string, unknown> | null;
    outcome: AuditOutcome;
    ts?: number;
  }): AuditEntry | null {
    const ts = input.ts ?? Date.now();
    try {
      const res = this.db
        .prepare(
          `INSERT INTO audit_log (ts, mode, action_key, thread_id, goal_id, action, reason, payload_json, outcome)
           VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`
        )
        .run(
          ts,
          input.mode,
          input.actionKey ?? null,
          input.threadId ?? null,
          input.goalId ?? null,
          input.action,
          input.reason,
          input.payloadJson ? JSON.stringify(input.payloadJson) : null,
          input.outcome
        );
      return {
        id: Number(res.lastInsertRowid),
        ts,
        mode: input.mode,
        actionKey: input.actionKey ?? null,
        threadId: input.threadId ?? null,
        goalId: input.goalId ?? null,
        action: input.action,
        reason: input.reason,
        payloadJson: input.payloadJson ?? null,
        outcome: input.outcome,
      };
    } catch (err: unknown) {
      const msg = err instanceof Error ? err.message : String(err);
      if (msg.includes("UNIQUE constraint failed") && input.outcome === "applied") {
        return null;
      }
      throw err;
    }
  }

  listAudit(limit = 50): AuditEntry[] {
    const rows = this.db
      .prepare("SELECT * FROM audit_log ORDER BY id DESC LIMIT ?")
      .all(limit) as Row[];
    return rows.map((row) => ({
      id: Number(row.id),
      ts: Number(row.ts),
      mode: row.mode as OperatingMode,
      actionKey: row.action_key != null ? String(row.action_key) : null,
      threadId: row.thread_id != null ? String(row.thread_id) : null,
      goalId: row.goal_id != null ? String(row.goal_id) : null,
      action: String(row.action),
      reason: String(row.reason),
      payloadJson: parseJson<Record<string, unknown>>(row.payload_json),
      outcome: row.outcome as AuditOutcome,
    }));
  }

  // ─── Project Integrations (Per-Project Chief) ───

  private mapProjectIntegration(
    row: Row,
    threads: ManagedThread[],
    openDecisions: DecisionRecord[]
  ): ProjectIntegration {
    const key = String(row.project_key);
    const projThreads = threads.filter((t) => t.projectKey === key);
    const projThreadIds = new Set(projThreads.map((t) => t.id));
    const openCount = openDecisions.filter(
      (d) =>
        (d.threadId !== null && projThreadIds.has(d.threadId)) ||
        d.actionJson?.projectKey === key
    ).length;

    return {
      projectKey: key,
      repoPath: String(row.repo_path),
      repoName: String(row.repo_name),
      baseRef: String(row.base_ref),
      integrationBranch: String(row.integration_branch),
      integrationWorktree: row.integration_worktree != null ? String(row.integration_worktree) : null,
      status: row.status as IntegrationStatus,
      mergedBranches: parseJson<MergedBranchRecord[]>(row.merged_branches_json) ?? [],
      pendingBranches: parseJson<PendingBranchRecord[]>(row.pending_branches_json) ?? [],
      overlapWarnings: parseJson<FileOverlapWarning[]>(row.overlap_warnings_json) ?? [],
      lastVerifyOutput: row.last_verify_output != null ? String(row.last_verify_output) : null,
      lastError: row.last_error != null ? String(row.last_error) : null,
      fixRounds: Number(row.fix_rounds),
      prUrl: row.pr_url != null ? String(row.pr_url) : null,
      activeThreadCount: projThreads.filter((t) => t.state !== "done").length,
      openDecisionCount: openCount,
      updatedAt: Number(row.updated_at),
    };
  }

  upsertProjectIntegration(input: {
    projectKey: string;
    repoPath: string;
    repoName: string;
    baseRef: string;
    integrationBranch?: string;
    integrationWorktree?: string | null;
    status?: IntegrationStatus;
    mergedBranches?: MergedBranchRecord[];
    pendingBranches?: PendingBranchRecord[];
    overlapWarnings?: FileOverlapWarning[];
    lastVerifyOutput?: string | null;
    lastError?: string | null;
    fixRounds?: number;
    prUrl?: string | null;
    now?: number;
  }): ProjectIntegration {
    const now = input.now ?? Date.now();
    const existing = this.getProjectIntegration(input.projectKey);
    if (!existing) {
      this.db
        .prepare(
          `INSERT INTO project_integrations (
            project_key, repo_path, repo_name, base_ref, integration_branch, integration_worktree,
            status, merged_branches_json, pending_branches_json, overlap_warnings_json,
            last_verify_output, last_error, fix_rounds, pr_url, updated_at
          ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`
        )
        .run(
          input.projectKey,
          input.repoPath,
          input.repoName,
          input.baseRef,
          input.integrationBranch ?? "chief/integrate",
          input.integrationWorktree ?? null,
          input.status ?? "idle",
          JSON.stringify(input.mergedBranches ?? []),
          JSON.stringify(input.pendingBranches ?? []),
          JSON.stringify(input.overlapWarnings ?? []),
          input.lastVerifyOutput ?? null,
          input.lastError ?? null,
          input.fixRounds ?? 0,
          input.prUrl ?? null,
          now
        );
      return this.getProjectIntegration(input.projectKey)!;
    }

    this.db
      .prepare(
        `UPDATE project_integrations SET
          repo_path = ?,
          repo_name = ?,
          base_ref = ?,
          integration_branch = ?,
          integration_worktree = ?,
          status = ?,
          merged_branches_json = ?,
          pending_branches_json = ?,
          overlap_warnings_json = ?,
          last_verify_output = ?,
          last_error = ?,
          fix_rounds = ?,
          pr_url = ?,
          updated_at = ?
        WHERE project_key = ?`
      )
      .run(
        input.repoPath || existing.repoPath,
        input.repoName || existing.repoName,
        input.baseRef || existing.baseRef,
        input.integrationBranch ?? existing.integrationBranch,
        input.integrationWorktree !== undefined ? input.integrationWorktree : existing.integrationWorktree,
        input.status ?? existing.status,
        JSON.stringify(input.mergedBranches ?? existing.mergedBranches),
        JSON.stringify(input.pendingBranches ?? existing.pendingBranches),
        JSON.stringify(input.overlapWarnings ?? existing.overlapWarnings),
        input.lastVerifyOutput !== undefined ? input.lastVerifyOutput : existing.lastVerifyOutput,
        input.lastError !== undefined ? input.lastError : existing.lastError,
        input.fixRounds !== undefined ? input.fixRounds : existing.fixRounds,
        input.prUrl !== undefined ? input.prUrl : existing.prUrl,
        now,
        input.projectKey
      );
    return this.getProjectIntegration(input.projectKey)!;
  }

  getProjectIntegration(projectKey: string): ProjectIntegration | null {
    const row = this.db
      .prepare("SELECT * FROM project_integrations WHERE project_key = ?")
      .get(projectKey) as Row | undefined;
    if (!row) return null;
    return this.mapProjectIntegration(row, this.listThreads(), this.listOpenDecisions());
  }

  listProjectIntegrations(threads?: ManagedThread[], openDecisions?: DecisionRecord[]): ProjectIntegration[] {
    const tList = threads ?? this.listThreads();
    const dList = openDecisions ?? this.listOpenDecisions();
    const rows = this.db
      .prepare("SELECT * FROM project_integrations ORDER BY updated_at DESC")
      .all() as Row[];
    return rows.map((r) => this.mapProjectIntegration(r, tList, dList));
  }

  // ─── Snapshot ───

  getSnapshot(opts: {
    knifeConnected: boolean;
    maxConcurrentSpawned: number;
    focusedTabId: number | null;
    knifeAppActive: boolean;
    defaultMode: OperatingMode;
    now?: number;
  }): ChiefSnapshot {
    const now = opts.now ?? Date.now();
    // Show all live (non-done) threads plus recently finished threads (within 30 min)
    const recentDoneCutoff = now - 30 * 60 * 1000;
    const threads = this.listThreads(now - 24 * 60 * 60 * 1000).filter(
      (t) => t.state !== "done" || t.updatedAt >= recentDoneCutoff
    );
    const decisions = this.listOpenDecisions();
    const projects = this.listProjectIntegrations(threads, decisions);
    const activeSpawnedCount = threads.filter(
      (t) => t.spawnedByChief && t.state !== "done" && t.state !== "idle"
    ).length;

    return {
      version: 1,
      ts: now,
      mode: this.getMode(opts.defaultMode),
      knifeConnected: opts.knifeConnected,
      maxConcurrentSpawned: opts.maxConcurrentSpawned,
      activeSpawnedCount,
      focusedTabId: opts.focusedTabId,
      knifeAppActive: opts.knifeAppActive,
      projects,
      goals: this.listGoals(30),
      threads,
      decisions,
      recentAudit: this.listAudit(40),
    };
  }
}
