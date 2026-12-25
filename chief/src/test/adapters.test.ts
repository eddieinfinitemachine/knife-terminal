import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { DatabaseSync } from "node:sqlite";
import { describe, expect, it } from "vitest";
import { AgyAdapter, parseLsofPresenceOutput } from "../adapters/agyAdapter.js";
import { ClaudeAdapter, parseClaudeTranscriptTail } from "../adapters/claudeAdapter.js";
import { CodexAdapter, parseCodexRolloutTail } from "../adapters/codexAdapter.js";
import { openExternalSqliteReadOnly } from "../adapters/sqliteRead.js";
import { loadConfig } from "../config.js";

describe("Runtime adapters & WAL-safe SQLite", () => {
  it("reads live WAL writes without skipping -wal frames", () => {
    const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "chief-wal-"));
    const dbPath = path.join(tmp, "live.db");
    const writer = new DatabaseSync(dbPath);
    writer.exec("PRAGMA journal_mode = WAL; CREATE TABLE items(id INT, label TEXT);");
    writer.exec("INSERT INTO items VALUES (1, 'initial');");
    // Write a second row that lives in -wal while writer stays open
    writer.exec("INSERT INTO items VALUES (2, 'in-wal');");

    const reader = openExternalSqliteReadOnly(dbPath);
    expect(reader).not.toBeNull();
    const rows = reader!.prepare("SELECT id, label FROM items ORDER BY id").all() as Array<{
      id: number;
      label: string;
    }>;
    expect(rows.map((r) => r.label)).toEqual(["initial", "in-wal"]);
    reader!.close();
    writer.close();
  });

  it("parses lsof -F pn +d presence output into active conversation lock map", () => {
    const sample = [
      "p12345",
      "n/Users/eddie/.gemini/antigravity-cli/presence/012afbd1-7b46.lock",
      "p67890",
      "n/Users/eddie/.gemini/antigravity-cli/presence/f31b1e0e-55b5.lock",
      "n/Users/eddie/.gemini/antigravity-cli/presence",
    ].join("\n");
    const locks = parseLsofPresenceOutput(sample);
    expect(locks.get("012afbd1-7b46")).toBe(12345);
    expect(locks.get("f31b1e0e-55b5")).toBe(67890);
    expect(locks.size).toBe(2);
  });

  it("observes Agy conversation_summaries including running child subagents and Knife dedupe", async () => {
    const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "chief-agy-"));
    const dbPath = path.join(tmp, "conversation_summaries.db");
    const db = new DatabaseSync(dbPath);
    db.exec(`
      PRAGMA journal_mode = WAL;
      CREATE TABLE conversation_summaries (
        conversation_id text PRIMARY KEY,
        title text NOT NULL DEFAULT '',
        preview text NOT NULL DEFAULT '',
        step_count integer NOT NULL DEFAULT 0,
        last_modified_time datetime NOT NULL,
        workspace_uris text NOT NULL DEFAULT '',
        status text NOT NULL DEFAULT '',
        source text NOT NULL DEFAULT '',
        project_id text NOT NULL DEFAULT '',
        agent_name text NOT NULL DEFAULT '',
        parent_conversation_id text NOT NULL DEFAULT '',
        nesting_depth integer NOT NULL DEFAULT 0,
        battle_id text NOT NULL DEFAULT '',
        winning_conversation_id text NOT NULL DEFAULT '',
        not_fully_idle numeric NOT NULL DEFAULT 0,
        killed numeric NOT NULL DEFAULT 0,
        last_user_input_time datetime NOT NULL,
        last_user_input_step_index integer NOT NULL DEFAULT -1,
        app_data_dir text NOT NULL DEFAULT '',
        raw_summary blob,
        group_id text NOT NULL DEFAULT ''
      );
    `);
    const iso = new Date().toISOString();
    // Parent idle itself, but has a running child -> MUST report working!
    db.prepare(
      `INSERT INTO conversation_summaries (conversation_id, title, preview, last_modified_time, workspace_uris, status, parent_conversation_id, not_fully_idle, killed, last_user_input_time)
       VALUES (?, ?, ?, ?, ?, ?, ?, 0, 0, ?)`
    ).run("conv-parent", "Parent Swarm", "Building chief", iso, '["file:///Users/eddie/Code/active/demo"]', "CASCADE_RUN_STATUS_IDLE", "", iso);
    db.prepare(
      `INSERT INTO conversation_summaries (conversation_id, title, preview, last_modified_time, workspace_uris, status, parent_conversation_id, not_fully_idle, killed, last_user_input_time)
       VALUES (?, ?, ?, ?, ?, ?, ?, 0, 0, ?)`
    ).run("conv-child", "Child Worker", "Running tests", iso, '["file:///Users/eddie/Code/active/demo"]', "CASCADE_RUN_STATUS_RUNNING", "conv-parent", iso);
    // Chief's own headless brain call under ~/.knife/chief-brain -> MUST be ignored!
    db.prepare(
      `INSERT INTO conversation_summaries (conversation_id, title, preview, last_modified_time, workspace_uris, status, parent_conversation_id, not_fully_idle, killed, last_user_input_time)
       VALUES (?, ?, ?, ?, ?, ?, ?, 0, 0, ?)`
    ).run(
      "conv-chief-brain",
      "",
      "You are Chief",
      iso,
      JSON.stringify([`file://${path.join(tmp, ".knife", "chief-brain")}`]),
      "CASCADE_RUN_STATUS_IDLE",
      "",
      iso
    );
    db.close();

    const cfg = loadConfig({
      homeDir: tmp,
      agyDbPath: dbPath,
      agyPresenceDir: path.join(tmp, "presence"),
      agyBrainDir: path.join(tmp, "brain"),
    });
    const adapter = new AgyAdapter(cfg, { enableLsof: false });
    const observed = await adapter.observe({
      knifeTabs: [],
      knifeConnected: false,
      now: Date.now(),
      readTabScreen: async () => null,
    });
    expect(observed).toHaveLength(1);
    expect(observed[0].nativeId).toBe("conv-parent");
    expect(observed[0].state).toBe("working");
    expect(observed[0].repoPath).toBe("/Users/eddie/Code/active/demo");
  });

  it("observes Claude Knife tabs + dual-account sessions without duplicating sessionId", async () => {
    const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "chief-claude-"));
    const acc1Sessions = path.join(tmp, ".claude", "sessions");
    const acc2Sessions = path.join(tmp, ".claude-worker", "sessions");
    fs.mkdirSync(acc1Sessions, { recursive: true });
    fs.mkdirSync(acc2Sessions, { recursive: true });

    // Use process.pid so isPidAlive returns true
    fs.writeFileSync(
      path.join(acc1Sessions, `${process.pid}.json`),
      JSON.stringify({ pid: process.pid, sessionId: "sess-in-knife", cwd: "/tmp/a", status: "busy" })
    );
    fs.writeFileSync(
      path.join(acc2Sessions, `${process.pid}.json`),
      JSON.stringify({ pid: process.pid, sessionId: "sess-worker-standalone", cwd: "/tmp/b", status: "blocked", name: "worker job" })
    );

    const cfg = loadConfig({
      homeDir: tmp,
      claudeAccounts: [
        { id: "main", label: "Account 1", configDir: null, sessionsRoot: path.join(tmp, ".claude") },
        { id: "worker", label: "Account 2", configDir: path.join(tmp, ".claude-worker"), sessionsRoot: path.join(tmp, ".claude-worker") },
      ],
    });
    const adapter = new ClaudeAdapter(cfg, { enableAgentsCli: false });
    const observed = await adapter.observe({
      knifeTabs: [
        {
          id: 5,
          title: "Knife Tab",
          cwd: "/tmp/a",
          shellPid: 999,
          sessionId: "sess-in-knife",
          agyConversation: null,
          transcriptPath: null,
          agents: ["claude"],
          status: "needsInput",
          working: false,
          attention: true,
          needsYou: false,
          askPending: true,
          limited: false,
          focused: false,
          activity: null,
          lastActivityMs: Date.now(),
        },
      ],
      knifeConnected: true,
      now: Date.now(),
      readTabScreen: async () => "Choose option 1 or 2",
    });

    expect(observed).toHaveLength(2);
    const knifeOne = observed.find((o) => o.nativeId === "sess-in-knife")!;
    expect(knifeOne.host).toBe("knife-tab");
    expect(knifeOne.state).toBe("waiting_input");
    expect(knifeOne.claudeConfigDir).toBeNull();

    const workerOne = observed.find((o) => o.nativeId === "sess-worker-standalone")!;
    expect(workerOne.host).toBe("standalone");
    expect(workerOne.claudeConfigDir).toBe(path.join(tmp, ".claude-worker"));
    expect(workerOne.state).toBe("waiting_input");
  });

  it("observes Codex state_5.sqlite + queue_1.sqlite + rollout approval state", async () => {
    const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "chief-codex-"));
    const rolloutPath = path.join(tmp, "rollout.jsonl");
    fs.writeFileSync(
      rolloutPath,
      JSON.stringify({ type: "event", payload: { type: "approval_requested", tool: "shell", command: "pnpm build" } }) + "\n"
    );

    const stateDb = new DatabaseSync(path.join(tmp, "state_5.sqlite"));
    stateDb.exec(`
      PRAGMA journal_mode = WAL;
      CREATE TABLE threads (
        id TEXT PRIMARY KEY, rollout_path TEXT NOT NULL, created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL, source TEXT NOT NULL, model_provider TEXT NOT NULL,
        cwd TEXT NOT NULL, title TEXT NOT NULL, sandbox_policy TEXT NOT NULL,
        approval_mode TEXT NOT NULL, archived INTEGER NOT NULL DEFAULT 0,
        git_branch TEXT, name TEXT, preview TEXT NOT NULL DEFAULT '', updated_at_ms INTEGER
      );
    `);
    const nowSec = Math.floor(Date.now() / 1000);
    stateDb
      .prepare(
        `INSERT INTO threads VALUES ('codex-1', ?, ?, ?, 'desktop', 'openai', '/tmp/proj', 'Fix bug', 'workspace-write', 'on-request', 0, 'feat/fix', 'Fix bug', 'preview text', ?)`
      )
      .run(rolloutPath, nowSec, nowSec, Date.now());
    stateDb.close();

    const cfg = loadConfig({ homeDir: tmp, codexDir: tmp });
    const adapter = new CodexAdapter(cfg);
    const observed = await adapter.observe({
      knifeTabs: [],
      knifeConnected: false,
      now: Date.now(),
      readTabScreen: async () => null,
    });
    expect(observed).toHaveLength(1);
    expect(observed[0].runtime).toBe("codex");
    expect(observed[0].state).toBe("waiting_approval");
    expect(observed[0].pendingToolCommand).toBe("pnpm build");

    const parsedClaude = parseClaudeTranscriptTail(
      JSON.stringify({
        type: "assistant",
        message: { role: "assistant", content: [{ type: "tool_use", name: "Bash", input: { command: "pnpm test" } }] },
      }) + "\n"
    );
    expect(parsedClaude.pendingToolName).toBe("Bash");
    expect(parsedClaude.pendingToolCommand).toBe("pnpm test");

    const parsedCodex = parseCodexRolloutTail(
      JSON.stringify({ payload: { type: "task_complete" } }) + "\n"
    );
    expect(parsedCodex.state).toBe("done");
  });
});
