import { execFile } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { promisify } from "node:util";
import { buildClaudeEnv } from "../config.js";
import type { KnifeClient } from "../ipc/knifeClient.js";
import type { ChiefConfig, DecisionActionSpec, ManagedThread, RuntimeKind } from "../types.js";
import { parseLsofPresenceOutput } from "./agyAdapter.js";
import { openExternalSqliteReadOnly } from "./sqliteRead.js";

const execFileAsync = promisify(execFile);

export interface ActionResult {
  ok: boolean;
  message: string;
  prUrl?: string;
  openedTabId?: number;
}

export interface RuntimeActionDeps {
  config: ChiefConfig;
  knife: KnifeClient;
  execCmd?: (
    file: string,
    args: string[],
    opts: { cwd?: string; env?: NodeJS.ProcessEnv; timeout?: number }
  ) => Promise<{ stdout: string; stderr: string }>;
}

async function defaultExecCmd(
  file: string,
  args: string[],
  opts: { cwd?: string; env?: NodeJS.ProcessEnv; timeout?: number }
): Promise<{ stdout: string; stderr: string }> {
  const { stdout, stderr } = await execFileAsync(file, args, {
    cwd: opts.cwd,
    env: opts.env,
    timeout: opts.timeout ?? 20_000,
    maxBuffer: 4 * 1024 * 1024,
  });
  return { stdout, stderr };
}

export class RuntimeActionExecutor {
  private readonly config: ChiefConfig;
  private readonly knife: KnifeClient;
  private readonly execCmd: NonNullable<RuntimeActionDeps["execCmd"]>;

  constructor(deps: RuntimeActionDeps) {
    this.config = deps.config;
    this.knife = deps.knife;
    this.execCmd = deps.execCmd ?? defaultExecCmd;
  }

  private baseEnv(): NodeJS.ProcessEnv {
    return { ...process.env, PATH: this.config.augmentedPath };
  }

  /** Checks whether an Antigravity conversation has an active writer lock or DB running state. */
  async isAgyWriterActive(conversationId: string): Promise<boolean> {
    // 1. Check live open FD on presence/<id>.lock via `lsof -F pn +d`
    if (fs.existsSync(this.config.agyPresenceDir)) {
      try {
        const { stdout } = await this.execCmd("lsof", ["-F", "pn", "+d", this.config.agyPresenceDir], {
          env: this.baseEnv(),
          timeout: 2500,
        });
        if (parseLsofPresenceOutput(stdout).has(conversationId)) return true;
      } catch (err: unknown) {
        const stdout = (err as { stdout?: string })?.stdout;
        if (typeof stdout === "string" && parseLsofPresenceOutput(stdout).has(conversationId)) {
          return true;
        }
      }
    }

    // 2. Cross-check conversation_summaries.db status + running child conversations
    const db = openExternalSqliteReadOnly(this.config.agyDbPath);
    if (db) {
      try {
        const row = db
          .prepare(
            `SELECT s.status, s.not_fully_idle,
                    (SELECT COUNT(*) FROM conversation_summaries c
                       WHERE c.parent_conversation_id = s.conversation_id
                         AND c.status = 'CASCADE_RUN_STATUS_RUNNING') AS running_children
               FROM conversation_summaries s
              WHERE s.conversation_id = ?`
          )
          .get(conversationId) as
          | { status?: string; not_fully_idle?: number; running_children?: number }
          | undefined;
        if (
          row &&
          (row.status === "CASCADE_RUN_STATUS_RUNNING" ||
            Number(row.running_children ?? 0) > 0 ||
            Boolean(row.not_fully_idle))
        ) {
          return true;
        }
      } catch {
        // Ignore transient read error
      } finally {
        db.close();
      }
    }
    return false;
  }

  /** Checks if a standalone Claude session has an active owning PID (dual-writer protection). */
  isClaudeSessionPidAlive(sessionId: string, claudeConfigDir: string | null): boolean {
    const sessionsRoot = claudeConfigDir ?? path.join(this.config.homeDir, ".claude");
    const sessionsDir = path.join(sessionsRoot, "sessions");
    if (!fs.existsSync(sessionsDir)) return false;
    for (const file of fs.readdirSync(sessionsDir)) {
      if (!/^\d+\.json$/.test(file)) continue;
      try {
        const data = JSON.parse(fs.readFileSync(path.join(sessionsDir, file), "utf8")) as {
          pid?: number;
          sessionId?: string;
        };
        if (data.sessionId === sessionId && typeof data.pid === "number" && data.pid > 0) {
          try {
            process.kill(data.pid, 0);
            return true;
          } catch {
            return false;
          }
        }
      } catch {
        // Ignore unreadable file
      }
    }
    return false;
  }

  /**
   * Sends a follow-up text reply or key sequence to a managed thread across any runtime,
   * strictly honoring dual-writer safety and never sending synthetic desktop keystrokes.
   */
  async sendToThread(
    thread: ManagedThread,
    input: { kind: "key" | "type"; value: string }
  ): Promise<ActionResult> {
    // 1. Knife-hosted tab (any runtime): native PTY via ~/.knife-terminal.sock
    if (thread.host === "knife-tab" && thread.knifeTabId !== null) {
      const ok =
        input.kind === "key"
          ? await this.knife.keyTab(thread.knifeTabId, input.value)
          : await this.knife.typeTab(thread.knifeTabId, input.value);
      return {
        ok,
        message: ok
          ? `Sent ${input.kind} to Knife tab ${thread.knifeTabId}`
          : `Knife tab ${thread.knifeTabId} unreachable`,
      };
    }

    if (input.kind === "key") {
      return {
        ok: false,
        message: `Cannot send key "${input.value}" to standalone ${thread.runtime} thread without Knife PTY`,
      };
    }

    // 2. Standalone Codex Desktop or CLI: native `codex queue --thread <id> --message <text> --resume`
    if (thread.runtime === "codex") {
      try {
        await this.execCmd(
          "codex",
          ["queue", "--thread", thread.nativeId, "--message", input.value, "--resume"],
          { cwd: thread.repoPath ?? undefined, env: this.baseEnv(), timeout: 15_000 }
        );
        return { ok: true, message: `Queued message into Codex thread ${thread.nativeId}` };
      } catch (err: unknown) {
        return {
          ok: false,
          message: `codex queue failed: ${err instanceof Error ? err.message : String(err)}`,
        };
      }
    }

    // 3. Standalone Antigravity: guard active writer first, send via headless `agy -p`, fall back to background Knife tab
    if (thread.runtime === "agy") {
      if (await this.isAgyWriterActive(thread.nativeId)) {
        return {
          ok: false,
          message: `Blocked standalone agy follow-up: active writer holds lock on ${thread.nativeId}`,
        };
      }
      try {
        await this.execCmd(
          "agy",
          [
            "--conversation",
            thread.nativeId,
            "-p",
            input.value,
            "--output-format",
            "stream-json",
            "--print-timeout",
            "55s",
          ],
          { cwd: thread.repoPath ?? undefined, env: this.baseEnv(), timeout: 60_000 }
        );
        return { ok: true, message: `Sent follow-up to agy conversation ${thread.nativeId}` };
      } catch {
        // Fallback when headless agy fails: open background Knife tab resuming conversation
        const dir = thread.repoPath ?? this.config.homeDir;
        const tabId = await this.knife.openAgent({
          runtime: "agy",
          dir,
          resumeId: thread.nativeId,
          activate: false,
        });
        if (tabId !== null) {
          return {
            ok: true,
            openedTabId: tabId,
            message: `Opened background Knife tab ${tabId} to resume agy ${thread.nativeId}`,
          };
        }
        return {
          ok: false,
          message: `agy headless send failed and Knife offline for ${thread.nativeId}`,
        };
      }
    }

    // 4. Standalone Claude: NEVER write while owning PID is alive
    if (thread.runtime === "claude") {
      if (this.isClaudeSessionPidAlive(thread.nativeId, thread.claudeConfigDir)) {
        return {
          ok: false,
          message: `Blocked standalone claude resume: owning PID is still alive for ${thread.nativeId}`,
        };
      }
      try {
        await this.execCmd("claude", ["-p", input.value, "--resume", thread.nativeId], {
          cwd: thread.repoPath ?? undefined,
          env: buildClaudeEnv(thread.claudeConfigDir, this.config.augmentedPath),
          timeout: 90_000,
        });
        return { ok: true, message: `Resumed idle Claude session ${thread.nativeId}` };
      } catch (err: unknown) {
        return {
          ok: false,
          message: `claude --resume failed: ${err instanceof Error ? err.message : String(err)}`,
        };
      }
    }

    return { ok: false, message: `Unsupported runtime ${thread.runtime}` };
  }

  /**
   * Executes a user-confirmed Decision action spec (e.g. Approve & Send, Create Draft PR, Open Worktree).
   */
  async executeDecisionAction(
    spec: DecisionActionSpec,
    overrideText?: string | null
  ): Promise<ActionResult> {
    const text = overrideText ?? spec.text ?? "";

    switch (spec.type) {
      case "tab_key": {
        if (spec.tabId === undefined || !spec.keys) {
          return { ok: false, message: "Missing tabId or keys" };
        }
        const ok = await this.knife.keyTab(spec.tabId, spec.keys);
        return { ok, message: ok ? `Sent key ${spec.keys} to tab ${spec.tabId}` : "Knife unreachable" };
      }

      case "tab_type": {
        if (spec.tabId === undefined || !text) {
          return { ok: false, message: "Missing tabId or text" };
        }
        const ok = await this.knife.typeTab(spec.tabId, text);
        return { ok, message: ok ? `Sent reply to tab ${spec.tabId}` : "Knife unreachable" };
      }

      case "focus_tab": {
        if (spec.tabId === undefined) return { ok: false, message: "Missing tabId" };
        const ok = await this.knife.focusTab(spec.tabId);
        return { ok, message: ok ? `Focused tab ${spec.tabId}` : "Knife unreachable" };
      }

      case "codex_queue": {
        if (!spec.nativeId || !text) return { ok: false, message: "Missing Codex threadId or message" };
        try {
          await this.execCmd(
            "codex",
            ["queue", "--thread", spec.nativeId, "--message", text, "--resume"],
            { cwd: spec.dir, env: this.baseEnv(), timeout: 15_000 }
          );
          return { ok: true, message: `Queued reply to Codex ${spec.nativeId}` };
        } catch (err: unknown) {
          return { ok: false, message: `codex queue failed: ${err instanceof Error ? err.message : String(err)}` };
        }
      }

      case "agy_send": {
        if (!spec.nativeId || !text) return { ok: false, message: "Missing Agy conversationId or message" };
        if (await this.isAgyWriterActive(spec.nativeId)) {
          return { ok: false, message: `Agy conversation ${spec.nativeId} has an active writer` };
        }
        try {
          await this.execCmd(
            "agy",
            [
              "--conversation",
              spec.nativeId,
              "-p",
              text,
              "--output-format",
              "stream-json",
              "--print-timeout",
              "55s",
            ],
            { cwd: spec.dir, env: this.baseEnv(), timeout: 60_000 }
          );
          return { ok: true, message: `Sent reply to Agy ${spec.nativeId}` };
        } catch (err: unknown) {
          return { ok: false, message: `agy send failed: ${err instanceof Error ? err.message : String(err)}` };
        }
      }

      case "open_worktree": {
        if (spec.tabId !== undefined) {
          const focused = await this.knife.focusTab(spec.tabId);
          if (focused) return { ok: true, openedTabId: spec.tabId, message: `Focused tab ${spec.tabId}` };
        }
        if (!spec.dir) return { ok: false, message: "Missing worktree dir" };
        const runtime = (spec.runtime ?? "claude") as RuntimeKind;
        const tabId = await this.knife.openAgent({
          runtime,
          dir: spec.dir,
          resumeId: spec.nativeId,
          claudeConfigDir: spec.claudeConfigDir,
          activate: true,
        });
        return tabId !== null
          ? { ok: true, openedTabId: tabId, message: `Opened worktree in Knife tab ${tabId}` }
          : { ok: false, message: "Failed to open worktree in Knife Terminal" };
      }

      case "create_pr": {
        if (!spec.dir || !spec.branch || !spec.baseRef) {
          return { ok: false, message: "Missing dir, branch, or baseRef for PR creation" };
        }
        try {
          await this.execCmd("git", ["push", "-u", "origin", spec.branch], {
            cwd: spec.dir,
            env: this.baseEnv(),
            timeout: 30_000,
          });
          const { stdout } = await this.execCmd(
            "gh",
            [
              "pr",
              "create",
              "--draft",
              "--base",
              spec.baseRef,
              "--head",
              spec.branch,
              "--title",
              spec.prTitle || `Chief: ${spec.branch}`,
              "--body",
              spec.prBody || "Automated draft PR created via Chief after verify + cross-model review.",
            ],
            { cwd: spec.dir, env: this.baseEnv(), timeout: 30_000 }
          );
          const prUrl = stdout.trim().split("\n").pop()?.trim() || undefined;
          return { ok: true, prUrl, message: prUrl ? `Created draft PR: ${prUrl}` : "Created draft PR" };
        } catch (err: unknown) {
          return {
            ok: false,
            message: `Create Draft PR failed: ${err instanceof Error ? err.message : String(err)}`,
          };
        }
      }

      default:
        return { ok: true, message: `No daemon execution needed for ${spec.type}` };
    }
  }
}
