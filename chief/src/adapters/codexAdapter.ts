import path from "node:path";
import type { ChiefConfig, KnifeTabInfo, ObservedThread, ThreadState } from "../types.js";
import type { AdapterObserveContext, RuntimeAdapter } from "./adapter.js";
import { openExternalSqliteReadOnly, readFileTail } from "./sqliteRead.js";

interface CodexThreadRow {
  id: string;
  rollout_path: string;
  updated_at: number;
  updated_at_ms: number | null;
  cwd: string;
  title: string;
  name: string | null;
  preview: string;
  git_branch: string | null;
  approval_mode: string;
  sandbox_policy: string;
  source: string;
}

export function parseCodexRolloutTail(tailText: string): {
  state: ThreadState | null;
  promptSnippet: string | null;
  pendingToolName: string | null;
  pendingToolCommand: string | null;
} {
  const lines = tailText.split("\n").filter(Boolean);
  let state: ThreadState | null = null;
  let promptSnippet: string | null = null;
  let pendingToolName: string | null = null;
  let pendingToolCommand: string | null = null;

  for (let i = lines.length - 1; i >= Math.max(0, lines.length - 40); i--) {
    try {
      const rec = JSON.parse(lines[i]) as Record<string, unknown>;
      const type = String(rec.type ?? "");
      const payload = (rec.payload ?? rec) as Record<string, unknown>;
      const payloadType = String(payload.type ?? "");

      if (state === null) {
        if (payloadType === "approval_requested" || type === "approval_requested") {
          state = "waiting_approval";
          if (typeof payload.command === "string") pendingToolCommand = payload.command;
          pendingToolName = String(payload.tool ?? "CodexApproval");
        } else if (payloadType === "task_complete" || payloadType === "turn_completed") {
          state = "done";
        } else if (
          payloadType === "agent_reasoning" ||
          payloadType === "function_call" ||
          payloadType === "exec_command_begin"
        ) {
          state = "working";
        }
      }

      if (!promptSnippet && payloadType === "agent_message" && typeof payload.message === "string") {
        promptSnippet = payload.message.trim().slice(-300);
      }
      if (state !== null && promptSnippet) break;
    } catch {
      // Ignore partial line at tail offset
    }
  }
  return { state, promptSnippet, pendingToolName, pendingToolCommand };
}

export class CodexAdapter implements RuntimeAdapter {
  readonly nodeId = "local";
  readonly runtime = "codex" as const;
  private readonly config: ChiefConfig;

  constructor(config: ChiefConfig) {
    this.config = config;
  }

  private queryRecentThreads(cutoffEpochSec: number, limit = 40): CodexThreadRow[] {
    const dbPath = path.join(this.config.codexDir, "state_5.sqlite");
    const db = openExternalSqliteReadOnly(dbPath);
    if (!db) return [];
    try {
      const sql = `
        SELECT id, rollout_path, updated_at, updated_at_ms, cwd, title, name,
               preview, git_branch, approval_mode, sandbox_policy, source
        FROM threads
        WHERE archived = 0
          AND updated_at >= ?
        ORDER BY updated_at DESC
        LIMIT ?
      `;
      return db.prepare(sql).all(cutoffEpochSec, limit) as unknown as CodexThreadRow[];
    } catch {
      return [];
    } finally {
      db.close();
    }
  }

  private queryQueuedThreadIds(): Set<string> {
    const dbPath = path.join(this.config.codexDir, "queue_1.sqlite");
    const db = openExternalSqliteReadOnly(dbPath);
    if (!db) return new Set();
    try {
      const rows = db.prepare("SELECT DISTINCT thread_id FROM queued_items").all() as Array<{
        thread_id?: string;
      }>;
      return new Set(rows.map((r) => String(r.thread_id ?? "")).filter(Boolean));
    } catch {
      return new Set();
    } finally {
      db.close();
    }
  }

  async observe(ctx: AdapterObserveContext): Promise<ObservedThread[]> {
    const cutoffSec = Math.floor((ctx.now - 24 * 60 * 60 * 1000) / 1000);
    const dbThreads = this.queryRecentThreads(cutoffSec, 40);
    const queuedIds = this.queryQueuedThreadIds();

    const knifeCodexTabs = ctx.knifeTabs.filter((t) => t.agents.includes("codex"));
    const claimedKnifeTabs = new Set<number>();
    const results: ObservedThread[] = [];

    // 1. Codex SQLite threads (Desktop + CLI), matched to Knife Codex tabs by cwd when open
    for (const row of dbThreads) {
      const updatedMs =
        typeof row.updated_at_ms === "number" && row.updated_at_ms > 0
          ? row.updated_at_ms
          : row.updated_at * 1000;

      const matchedTab: KnifeTabInfo | undefined = knifeCodexTabs.find(
        (t) => !claimedKnifeTabs.has(t.id) && t.cwd && row.cwd && t.cwd === row.cwd
      );
      if (matchedTab) claimedKnifeTabs.add(matchedTab.id);

      const tail = row.rollout_path ? readFileTail(row.rollout_path, 32_768) : null;
      const rolloutInfo = tail ? parseCodexRolloutTail(tail.text) : null;

      let state: ThreadState;
      if (matchedTab) {
        if (matchedTab.limited) state = "rate_limited";
        else if (matchedTab.needsYou) state = "waiting_approval";
        else if (matchedTab.askPending) state = "waiting_input";
        else if (matchedTab.working) state = "working";
        else if (matchedTab.attention) state = "done";
        else state = rolloutInfo?.state ?? "idle";
      } else if (rolloutInfo?.state === "waiting_approval") {
        state = "waiting_approval";
      } else if (queuedIds.has(row.id) || (rolloutInfo?.state === "working" && ctx.now - updatedMs < 120_000)) {
        state = "working";
      } else if (rolloutInfo?.state === "done" || ctx.now - updatedMs >= 120_000) {
        state = "done";
      } else {
        state = "idle";
      }

      const screenText =
        matchedTab && (state === "waiting_approval" || state === "waiting_input" || state === "working")
          ? await ctx.readTabScreen(matchedTab.id)
          : null;

      results.push({
        nodeId: this.nodeId,
        runtime: "codex",
        host: matchedTab ? "knife-tab" : "standalone",
        nativeId: row.id,
        claudeConfigDir: null,
        knifeTabId: matchedTab ? matchedTab.id : null,
        repoPath: row.cwd || matchedTab?.cwd || null,
        gitBranch: row.git_branch,
        title: row.name || row.title || (row.cwd ? path.basename(row.cwd) : row.id.slice(0, 8)),
        state,
        screenText,
        promptSnippet: rolloutInfo?.promptSnippet ?? (row.preview ? row.preview.slice(0, 300) : null),
        pendingToolName: rolloutInfo?.pendingToolName ?? null,
        pendingToolCommand: rolloutInfo?.pendingToolCommand ?? null,
        transcriptBytes: tail?.size ?? null,
        hasActiveWriter: state === "working",
        lastSummary: row.preview ? row.preview.slice(0, 140) : row.title || null,
        updatedAt: updatedMs,
      });
    }

    // 2. Any Knife Codex tab not yet matched in state_5.sqlite
    for (const tab of knifeCodexTabs) {
      if (claimedKnifeTabs.has(tab.id)) continue;
      const state: ThreadState = tab.limited
        ? "rate_limited"
        : tab.needsYou
          ? "waiting_approval"
          : tab.askPending
            ? "waiting_input"
            : tab.working
              ? "working"
              : tab.attention
                ? "done"
                : "idle";
      results.push({
        nodeId: this.nodeId,
        runtime: "codex",
        host: "knife-tab",
        nativeId: `knife-tab-${tab.id}`,
        claudeConfigDir: null,
        knifeTabId: tab.id,
        repoPath: tab.cwd,
        gitBranch: null,
        title: tab.title || (tab.cwd ? path.basename(tab.cwd) : `Tab ${tab.id}`),
        state,
        promptSnippet: tab.activity,
        hasActiveWriter: true,
        lastSummary: tab.activity,
        updatedAt: tab.lastActivityMs ?? ctx.now,
      });
    }

    return results;
  }
}
