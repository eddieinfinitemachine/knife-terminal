import { execFile } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { promisify } from "node:util";
import { buildClaudeEnv } from "../config.js";
import type {
  ChiefConfig,
  ClaudeAccountConfig,
  KnifeTabInfo,
  ObservedThread,
  ThreadState,
} from "../types.js";
import type { AdapterObserveContext, RuntimeAdapter } from "./adapter.js";
import { readFileTail } from "./sqliteRead.js";

const execFileAsync = promisify(execFile);

interface ClaudeSessionFile {
  pid?: number;
  sessionId?: string;
  cwd?: string;
  startedAt?: number;
  kind?: string;
  /** "cli" for a session someone opened; "sdk-cli" for `claude -p`. */
  entrypoint?: string;
  status?: string;
  name?: string;
}

interface ClaudeAgentJson {
  id?: string;
  pid?: number;
  cwd?: string;
  kind?: string;
  startedAt?: number;
  sessionId?: string;
  name?: string;
  status?: string;
  state?: string;
}

/** Usage polls and one-line helpers last seconds; anything older is a real background run worth showing. */
const HELPER_VISIBLE_AFTER_MS = 60_000;

function isPidAlive(pid: number | undefined): boolean {
  if (!pid || !Number.isInteger(pid) || pid <= 0) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

export function parseClaudeTranscriptTail(tailText: string): {
  lastSummary: string | null;
  pendingToolName: string | null;
  pendingToolCommand: string | null;
  promptSnippet: string | null;
} {
  const lines = tailText.split("\n").filter(Boolean);
  let lastSummary: string | null = null;
  let pendingToolName: string | null = null;
  let pendingToolCommand: string | null = null;
  let promptSnippet: string | null = null;

  for (let i = lines.length - 1; i >= Math.max(0, lines.length - 40); i--) {
    try {
      const rec = JSON.parse(lines[i]) as Record<string, unknown>;
      if (!lastSummary && rec.type === "ai-title" && typeof rec.aiTitle === "string") {
        lastSummary = rec.aiTitle;
      }
      const msg = rec.message as { role?: string; content?: unknown } | undefined;
      if (rec.type === "assistant" && msg && Array.isArray(msg.content)) {
        for (let b = msg.content.length - 1; b >= 0; b--) {
          const block = msg.content[b] as Record<string, unknown>;
          if (!pendingToolName && block.type === "tool_use" && typeof block.name === "string") {
            pendingToolName = block.name;
            const input = block.input as Record<string, unknown> | undefined;
            if (typeof input?.command === "string") pendingToolCommand = input.command;
            else if (typeof input?.prompt === "string") promptSnippet = input.prompt.slice(0, 300);
          }
          if (!promptSnippet && block.type === "text" && typeof block.text === "string" && block.text.trim()) {
            promptSnippet = block.text.trim().slice(-400);
          }
        }
      }
      if (pendingToolName && promptSnippet) break;
    } catch {
      // Partial first line from tail offset is normal
    }
  }
  return { lastSummary, pendingToolName, pendingToolCommand, promptSnippet };
}

function mapKnifeTabState(tab: KnifeTabInfo): ThreadState {
  if (tab.limited) return "rate_limited";
  if (tab.needsYou) return "waiting_approval";
  if (tab.askPending) return "waiting_input";
  if (tab.working || tab.status === "working") return "working";
  if (tab.attention || tab.status === "ready") return "done";
  return "idle";
}

function mapStandaloneState(raw: string | undefined): ThreadState {
  switch ((raw ?? "").toLowerCase()) {
    case "busy":
    case "running":
    case "working":
      return "working";
    case "blocked":
    case "waiting":
      return "waiting_input";
    case "done":
    case "completed":
      return "done";
    default:
      return "idle";
  }
}

export class ClaudeAdapter implements RuntimeAdapter {
  readonly nodeId = "local";
  readonly runtime = "claude" as const;
  private readonly config: ChiefConfig;
  private readonly enableAgentsCli: boolean;
  private lastAgentsPoll = 0;
  private cachedAgentsByAccount = new Map<string, ClaudeAgentJson[]>();

  constructor(config: ChiefConfig, opts: { enableAgentsCli?: boolean } = {}) {
    this.config = config;
    this.enableAgentsCli = opts.enableAgentsCli ?? true;
  }

  private async pollAgentsCli(account: ClaudeAccountConfig): Promise<ClaudeAgentJson[]> {
    try {
      const env = buildClaudeEnv(account.configDir, this.config.augmentedPath);
      const { stdout } = await execFileAsync("claude", ["agents", "--json"], {
        env,
        timeout: 4000,
        maxBuffer: 2 * 1024 * 1024,
      });
      const parsed = JSON.parse(stdout) as ClaudeAgentJson[];
      return Array.isArray(parsed) ? parsed : [];
    } catch {
      return this.cachedAgentsByAccount.get(account.id) ?? [];
    }
  }

  private readSessionFiles(account: ClaudeAccountConfig): ClaudeSessionFile[] {
    const dir = path.join(account.sessionsRoot, "sessions");
    if (!fs.existsSync(dir)) return [];
    const out: ClaudeSessionFile[] = [];
    for (const file of fs.readdirSync(dir)) {
      if (!/^\d+\.json$/.test(file)) continue;
      try {
        const data = JSON.parse(fs.readFileSync(path.join(dir, file), "utf8")) as ClaudeSessionFile;
        if (data.sessionId && isPidAlive(data.pid)) {
          out.push(data);
        }
      } catch {
        // Ignore transient write
      }
    }
    return out;
  }

  async observe(ctx: AdapterObserveContext): Promise<ObservedThread[]> {
    const results: ObservedThread[] = [];
    const seenSessionIds = new Set<string>();

    // Refresh `claude agents --json` per configured account at most every 10s
    if (this.enableAgentsCli && ctx.now - this.lastAgentsPoll >= 10_000) {
      this.lastAgentsPoll = ctx.now;
      await Promise.all(
        this.config.claudeAccounts.map(async (acc) => {
          const list = await this.pollAgentsCli(acc);
          this.cachedAgentsByAccount.set(acc.id, list);
        })
      );
    }

    // Build lookup from sessionId -> account configDir
    const accountBySessionId = new Map<string, ClaudeAccountConfig>();
    const standaloneByAccount: Array<{
      account: ClaudeAccountConfig;
      sessions: ClaudeSessionFile[];
      agents: ClaudeAgentJson[];
    }> = [];

    for (const acc of this.config.claudeAccounts) {
      const sessions = this.readSessionFiles(acc);
      const agents = this.cachedAgentsByAccount.get(acc.id) ?? [];
      for (const s of sessions) {
        if (s.sessionId) accountBySessionId.set(s.sessionId, acc);
      }
      for (const a of agents) {
        if (a.sessionId) accountBySessionId.set(a.sessionId, acc);
      }
      standaloneByAccount.push({ account: acc, sessions, agents });
    }

    // 1. Knife-hosted Claude tabs (authoritative host when present)
    for (const tab of ctx.knifeTabs) {
      const isClaudeTab =
        tab.agents.includes("claude") || (tab.sessionId !== null && tab.agyConversation === null);
      if (!isClaudeTab) continue;

      const nativeId = tab.sessionId ?? `knife-tab-${tab.id}`;
      if (tab.sessionId) seenSessionIds.add(tab.sessionId);

      const state = mapKnifeTabState(tab);
      const needsScreen =
        state === "waiting_approval" || state === "waiting_input" || state === "working";
      const screenText = needsScreen ? await ctx.readTabScreen(tab.id) : null;

      let tailInfo: ReturnType<typeof parseClaudeTranscriptTail> | null = null;
      let transcriptBytes: number | null = null;
      if (tab.transcriptPath) {
        const tail = readFileTail(tab.transcriptPath);
        if (tail) {
          transcriptBytes = tail.size;
          tailInfo = parseClaudeTranscriptTail(tail.text);
        }
      }

      const acc = tab.sessionId ? accountBySessionId.get(tab.sessionId) : undefined;
      results.push({
        nodeId: this.nodeId,
        runtime: "claude",
        host: "knife-tab",
        nativeId,
        claudeConfigDir: acc ? acc.configDir : null,
        knifeTabId: tab.id,
        repoPath: tab.cwd,
        gitBranch: null,
        title: tab.title || (tab.cwd ? path.basename(tab.cwd) : `Tab ${tab.id}`),
        state,
        screenText,
        promptSnippet: tailInfo?.promptSnippet ?? tab.activity,
        pendingToolName: tailInfo?.pendingToolName ?? null,
        pendingToolCommand: tailInfo?.pendingToolCommand ?? null,
        transcriptBytes,
        hasActiveWriter: true,
        lastSummary: tab.activity ?? tailInfo?.lastSummary ?? null,
        updatedAt: tab.lastActivityMs ?? ctx.now,
      });
    }

    // 2. Standalone & background Claude sessions across all configured accounts
    for (const { account, sessions, agents } of standaloneByAccount) {
      const byId = new Map<
        string,
        { cwd?: string; name?: string; status?: string; startedAt?: number; alive: boolean; helper?: boolean }
      >();
      for (const s of sessions) {
        if (!s.sessionId || seenSessionIds.has(s.sessionId)) continue;
        byId.set(s.sessionId, {
          cwd: s.cwd,
          name: s.name,
          status: s.status,
          startedAt: s.startedAt,
          alive: true,
          helper: s.entrypoint?.startsWith("sdk-") ?? false,
        });
      }
      for (const a of agents) {
        if (!a.sessionId || seenSessionIds.has(a.sessionId)) continue;
        const prev = byId.get(a.sessionId);
        // The agents list is cached for seconds, so it still names sessions that have already exited
        if (!prev && a.pid && a.kind !== "background" && !isPidAlive(a.pid)) continue;
        byId.set(a.sessionId, {
          cwd: a.cwd ?? prev?.cwd,
          name: a.name ?? prev?.name,
          status: a.status ?? a.state ?? prev?.status,
          startedAt: a.startedAt ?? prev?.startedAt,
          alive: prev?.alive || isPidAlive(a.pid) || a.kind === "background",
          // No session file yet means it only just started: not counted until it says what it is
          helper: prev ? prev.helper : a.kind !== "background",
        });
      }

      for (const [sid, info] of byId.entries()) {
        seenSessionIds.add(sid);
        // Skip Knife/Chief internal helper runs under ~/.knife
        if (
          info.cwd &&
          (info.cwd === this.config.knifeDir || info.cwd.startsWith(this.config.knifeDir + path.sep))
        ) {
          continue;
        }
        if (info.helper && ctx.now - (info.startedAt ?? ctx.now) < HELPER_VISIBLE_AFTER_MS) continue;
        results.push({
          nodeId: this.nodeId,
          runtime: "claude",
          host: "standalone",
          nativeId: sid,
          claudeConfigDir: account.configDir,
          knifeTabId: null,
          repoPath: info.cwd ?? null,
          gitBranch: null,
          title: info.name || (info.cwd ? path.basename(info.cwd) : sid.slice(0, 8)),
          state: mapStandaloneState(info.status),
          hasActiveWriter: info.alive,
          isHelper: info.helper ?? false,
          lastSummary: info.name ? `${account.label} · ${info.name}` : account.label,
          updatedAt: info.startedAt ?? ctx.now,
        });
      }
    }

    return results;
  }
}
