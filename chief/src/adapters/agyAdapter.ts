import { execFile } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { promisify } from "node:util";
import type { ChiefConfig, KnifeTabInfo, ObservedThread, ThreadState } from "../types.js";
import type { AdapterObserveContext, RuntimeAdapter } from "./adapter.js";
import { openExternalSqliteReadOnly, readFileTail } from "./sqliteRead.js";

const execFileAsync = promisify(execFile);

interface AgySummaryRow {
  conversation_id: string;
  title: string;
  preview: string;
  last_modified_time: string;
  workspace_uris: string;
  status: string;
  parent_conversation_id: string;
  not_fully_idle: number | boolean;
  running_children: number;
}

/**
 * Parses `lsof -F pn +d <presenceDir>` output into a Map<conversationId, pid>.
 * On macOS, `+d` lists open FDs for files directly inside the presence directory.
 */
export function parseLsofPresenceOutput(stdout: string): Map<string, number> {
  const active = new Map<string, number>();
  let currentPid: number | null = null;
  for (const line of stdout.split("\n")) {
    if (!line) continue;
    const tag = line[0];
    const val = line.slice(1);
    if (tag === "p") {
      const pid = Number.parseInt(val, 10);
      currentPid = Number.isFinite(pid) ? pid : null;
    } else if (tag === "n" && currentPid !== null && val.endsWith(".lock")) {
      const convId = path.basename(val, ".lock");
      if (convId) active.set(convId, currentPid);
    }
  }
  return active;
}

function parseWorkspaceUriToPath(raw: string): string | null {
  if (!raw) return null;
  // workspace_uris can be JSON array or comma/newline separated file:// URIs
  let candidate: string | null = null;
  try {
    const parsed = JSON.parse(raw) as unknown;
    if (Array.isArray(parsed) && typeof parsed[0] === "string") {
      candidate = parsed[0];
    }
  } catch {
    candidate = raw.split(/[\s,]+/)[0] ?? null;
  }
  if (!candidate) return null;
  if (candidate.startsWith("file://")) {
    try {
      return decodeURIComponent(new URL(candidate).pathname);
    } catch {
      return candidate.replace(/^file:\/\//, "");
    }
  }
  return candidate.startsWith("/") ? candidate : null;
}

function parseTimestampMs(raw: string, fallback: number): number {
  const ms = Date.parse(raw);
  return Number.isFinite(ms) ? ms : fallback;
}

export class AgyAdapter implements RuntimeAdapter {
  readonly nodeId = "local";
  readonly runtime = "agy" as const;
  private readonly config: ChiefConfig;
  private readonly enableLsof: boolean;

  constructor(config: ChiefConfig, opts: { enableLsof?: boolean } = {}) {
    this.config = config;
    this.enableLsof = opts.enableLsof ?? true;
  }

  private async scanActivePresenceLocks(): Promise<Map<string, number>> {
    if (!this.enableLsof || !fs.existsSync(this.config.agyPresenceDir)) {
      return new Map();
    }
    try {
      const { stdout } = await execFileAsync("lsof", ["-F", "pn", "+d", this.config.agyPresenceDir], {
        timeout: 2500,
        maxBuffer: 2 * 1024 * 1024,
        env: { ...process.env, PATH: this.config.augmentedPath },
      });
      return parseLsofPresenceOutput(stdout);
    } catch (err: unknown) {
      // lsof exits 1 when no files are open in the directory — normal case
      const stdout = (err as { stdout?: string })?.stdout;
      return typeof stdout === "string" && stdout ? parseLsofPresenceOutput(stdout) : new Map();
    }
  }

  private queryRecentSummaries(limit = 40): AgySummaryRow[] {
    const db = openExternalSqliteReadOnly(this.config.agyDbPath);
    if (!db) return [];
    try {
      // Exact query shape matching Knife's AgyTitles.swift (running children via conversation_summaries)
      const sql = `
        SELECT
          s.conversation_id,
          s.title,
          s.preview,
          s.last_modified_time,
          s.workspace_uris,
          s.status,
          s.parent_conversation_id,
          s.not_fully_idle,
          (SELECT COUNT(*) FROM conversation_summaries c
             WHERE c.parent_conversation_id = s.conversation_id
               AND c.status = 'CASCADE_RUN_STATUS_RUNNING') AS running_children
        FROM conversation_summaries s
        WHERE s.parent_conversation_id = ''
          AND s.killed = 0
        ORDER BY s.last_modified_time DESC
        LIMIT ?
      `;
      return db.prepare(sql).all(limit) as unknown as AgySummaryRow[];
    } catch {
      return [];
    } finally {
      db.close();
    }
  }

  async observe(ctx: AdapterObserveContext): Promise<ObservedThread[]> {
    const [activeLocks, summaries] = await Promise.all([
      this.scanActivePresenceLocks(),
      Promise.resolve(this.queryRecentSummaries(40)),
    ]);

    const summaryById = new Map<string, AgySummaryRow>();
    for (const row of summaries) {
      summaryById.set(row.conversation_id, row);
    }

    const knifeByConv = new Map<string, KnifeTabInfo>();
    const results: ObservedThread[] = [];
    const seenConvIds = new Set<string>();

    // 1. Knife-hosted Agy tabs
    for (const tab of ctx.knifeTabs) {
      const isAgy = tab.agents.includes("agy") || tab.agyConversation !== null;
      if (!isAgy) continue;
      const convId = tab.agyConversation ?? `knife-tab-${tab.id}`;
      if (tab.agyConversation) {
        knifeByConv.set(tab.agyConversation, tab);
        seenConvIds.add(tab.agyConversation);
      }

      const row = tab.agyConversation ? summaryById.get(tab.agyConversation) : undefined;
      const isRunningDb =
        row !== undefined &&
        (row.status === "CASCADE_RUN_STATUS_RUNNING" ||
          Number(row.running_children) > 0 ||
          Boolean(row.not_fully_idle));

      let state: ThreadState;
      if (tab.limited) state = "rate_limited";
      else if (tab.needsYou) state = "waiting_approval";
      else if (tab.askPending) state = "waiting_input";
      else if (tab.working || isRunningDb) state = "working";
      else if (tab.attention || tab.status === "ready") state = "done";
      else state = "idle";

      const screenText =
        state === "waiting_approval" || state === "waiting_input" || state === "working"
          ? await ctx.readTabScreen(tab.id)
          : null;

      const transcriptPath = tab.agyConversation
        ? path.join(this.config.agyBrainDir, tab.agyConversation, ".system_generated", "logs", "transcript.jsonl")
        : null;
      const tail = transcriptPath ? readFileTail(transcriptPath, 32_768) : null;

      results.push({
        nodeId: this.nodeId,
        runtime: "agy",
        host: "knife-tab",
        nativeId: convId,
        claudeConfigDir: null,
        knifeTabId: tab.id,
        repoPath: tab.cwd ?? (row ? parseWorkspaceUriToPath(row.workspace_uris) : null),
        gitBranch: null,
        title: row?.title || tab.title || convId.slice(0, 8),
        state,
        screenText,
        promptSnippet: row?.preview ? row.preview.slice(0, 300) : tab.activity,
        transcriptBytes: tail?.size ?? null,
        hasActiveWriter: true,
        lastSummary: row?.title || row?.preview?.slice(0, 140) || tab.activity || null,
        updatedAt: row ? parseTimestampMs(row.last_modified_time, ctx.now) : (tab.lastActivityMs ?? ctx.now),
      });
    }

    // 2. Standalone / recently active Agy conversations (active lock OR running OR updated within 6h)
    const cutoffMs = ctx.now - 6 * 60 * 60 * 1000;
    for (const row of summaries) {
      if (seenConvIds.has(row.conversation_id)) continue;
      const updatedAt = parseTimestampMs(row.last_modified_time, 0);
      const hasLock = activeLocks.has(row.conversation_id);
      const isRunning =
        row.status === "CASCADE_RUN_STATUS_RUNNING" ||
        Number(row.running_children) > 0 ||
        Boolean(row.not_fully_idle);

      if (!hasLock && !isRunning && updatedAt < cutoffMs) continue;

      const repoPath = parseWorkspaceUriToPath(row.workspace_uris);
      // Skip Chief's own headless brain calls and Knife internal helpers under ~/.knife
      if (repoPath && (repoPath === this.config.knifeDir || repoPath.startsWith(this.config.knifeDir + path.sep))) {
        continue;
      }

      const state: ThreadState = isRunning ? "working" : hasLock ? "idle" : "done";
      const transcriptPath = path.join(
        this.config.agyBrainDir,
        row.conversation_id,
        ".system_generated",
        "logs",
        "transcript.jsonl"
      );
      const tail = readFileTail(transcriptPath, 16_384);

      results.push({
        nodeId: this.nodeId,
        runtime: "agy",
        host: "standalone",
        nativeId: row.conversation_id,
        claudeConfigDir: null,
        knifeTabId: null,
        repoPath,
        gitBranch: null,
        title: row.title || row.preview.slice(0, 60) || row.conversation_id.slice(0, 8),
        state,
        promptSnippet: row.preview.slice(0, 300) || null,
        transcriptBytes: tail?.size ?? null,
        hasActiveWriter: hasLock || isRunning,
        lastSummary: row.preview.slice(0, 140) || null,
        updatedAt: updatedAt || ctx.now,
      });
    }

    return results;
  }
}
