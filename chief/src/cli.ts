import fs from "node:fs";
import net from "node:net";
import { pathToFileURL } from "node:url";
import { AgyAdapter } from "./adapters/agyAdapter.js";
import { ClaudeAdapter } from "./adapters/claudeAdapter.js";
import { CodexAdapter } from "./adapters/codexAdapter.js";
import { loadConfig, parseMode } from "./config.js";
import { ChiefOrchestrator } from "./core/orchestrator.js";
import { ChiefStore } from "./db/store.js";
import { KnifeClient } from "./ipc/knifeClient.js";
import { ChiefIpcServer } from "./ipc/server.js";
import { runJobCommand } from "./jobCli.js";
import type { ChiefSnapshot } from "./types.js";

function callDaemon(socketPath: string, method: string, params: Record<string, unknown> = {}): Promise<unknown> {
  return new Promise((resolve, reject) => {
    const sock = net.createConnection({ path: socketPath });
    let buf = "";
    const timer = setTimeout(() => {
      sock.destroy();
      reject(new Error("Timed out talking to Chief daemon"));
    }, 3000);

    sock.on("connect", () => {
      sock.write(JSON.stringify({ id: 1, method, params }) + "\n");
    });
    sock.setEncoding("utf8");
    sock.on("data", (chunk: string) => {
      buf += chunk;
      const nl = buf.indexOf("\n");
      if (nl !== -1) {
        clearTimeout(timer);
        sock.end();
        try {
          const parsed = JSON.parse(buf.slice(0, nl)) as { result?: unknown; error?: { message: string } };
          if (parsed.error) reject(new Error(parsed.error.message));
          else resolve(parsed.result);
        } catch (err) {
          reject(err);
        }
      }
    });
    sock.on("error", (err) => {
      clearTimeout(timer);
      reject(err);
    });
  });
}

function formatSnapshot(snap: ChiefSnapshot): string {
  const lines: string[] = [];
  lines.push(
    `Chief · mode=${snap.mode} · knife=${snap.knifeConnected ? "connected" : "offline"} · workers=${snap.activeSpawnedCount}/${snap.maxConcurrentSpawned} · threads=${snap.threads.length} · decisions=${snap.decisions.length}`
  );
  if (snap.decisions.length > 0) {
    lines.push("\nNEEDS YOU:");
    for (const d of snap.decisions) {
      lines.push(`  [${d.kind}] ${d.title} (${d.id}) — ${d.detail.slice(0, 120)}`);
    }
  }
  lines.push("\nTHREADS:");
  if (snap.threads.length === 0) {
    lines.push("  (no recent threads detected)");
  } else {
    for (const t of snap.threads.slice(0, 30)) {
      const flags = [
        t.runtime.padEnd(6),
        t.state.padEnd(16),
        t.host === "knife-tab" ? `tab:${t.knifeTabId}` : "standalone",
        t.isFocused ? "FOCUSED" : t.autonomy,
      ].join("  ");
      const branch = t.gitBranch ? ` (${t.gitBranch})` : "";
      lines.push(`  ${flags}  ${t.title}${branch}`);
    }
  }
  if (snap.recentAudit.length > 0) {
    lines.push("\nRECENT AUDIT:");
    for (const a of snap.recentAudit.slice(0, 10)) {
      lines.push(`  [${a.mode}/${a.outcome}] ${a.action}: ${a.reason}`);
    }
  }
  return lines.join("\n");
}

async function runOnce(asJson: boolean): Promise<void> {
  const config = loadConfig();
  // Read-only probe uses an in-memory store so `--once` never mutates ~/.knife/chief.sqlite
  const store = new ChiefStore(":memory:");
  const knife = new KnifeClient(config.knifeSocketPath, 1500);
  const orchestrator = new ChiefOrchestrator({
    config,
    store,
    knife,
    adapters: [new ClaudeAdapter(config), new AgyAdapter(config), new CodexAdapter(config)],
  });
  try {
    const snap = await orchestrator.tick();
    console.log(asJson ? JSON.stringify(snap, null, 2) : formatSnapshot(snap));
  } finally {
    store.close();
  }
}

async function runDaemon(): Promise<void> {
  const config = loadConfig();
  const store = new ChiefStore(config.dbPath);
  const knife = new KnifeClient(config.knifeSocketPath, 2000);

  let server: ChiefIpcServer | null = null;
  const orchestrator = new ChiefOrchestrator({
    config,
    store,
    knife,
    adapters: [new ClaudeAdapter(config), new AgyAdapter(config), new CodexAdapter(config)],
    onSnapshot: (snap) => server?.broadcastSnapshot(snap),
  });

  server = new ChiefIpcServer(config.socketPath, (method, params) =>
    orchestrator.handleRpc(method, params)
  );

  await server.start();
  orchestrator.start();
  console.error(`[chief] daemon listening on ${config.socketPath} (mode=${store.getMode(config.defaultMode)})`);

  const shutdown = async () => {
    orchestrator.stop();
    await server?.stop();
    store.close();
    process.exit(0);
  };
  process.on("SIGINT", () => void shutdown());
  process.on("SIGTERM", () => void shutdown());
}

export async function main(argv = process.argv.slice(2)): Promise<void> {
  const cmd = argv[0] ?? "status";
  const asJson = argv.includes("--json");
  const once = argv.includes("--once");
  const config = loadConfig();

  switch (cmd) {
    case "daemon":
      await runDaemon();
      return;

    case "status": {
      if (once) {
        await runOnce(asJson);
        return;
      }
      try {
        const snap = (await callDaemon(config.socketPath, "snapshot")) as ChiefSnapshot;
        console.log(asJson ? JSON.stringify(snap, null, 2) : formatSnapshot(snap));
      } catch {
        // Fall back to one-shot read-only probe when daemon isn't running
        await runOnce(asJson);
      }
      return;
    }

    case "mode": {
      const next = parseMode(argv[1]);
      if (!next) {
        console.error("usage: chief mode <shadow|jobs|live>");
        process.exit(2);
      }
      const res = await callDaemon(config.socketPath, "mode.set", { mode: next });
      console.log(JSON.stringify(res));
      return;
    }

    case "goal": {
      const text = argv.slice(1).filter((a) => !a.startsWith("--")).join(" ").trim();
      if (!text) {
        console.error('usage: chief goal "<outcome description>"');
        process.exit(2);
      }
      const res = await callDaemon(config.socketPath, "goal.create", { prompt: text });
      console.log(JSON.stringify(res, null, 2));
      return;
    }

    case "decisions": {
      const snap = (await callDaemon(config.socketPath, "snapshot")) as ChiefSnapshot;
      console.log(JSON.stringify(snap.decisions, null, 2));
      return;
    }

    case "audit": {
      const snap = (await callDaemon(config.socketPath, "snapshot")) as ChiefSnapshot;
      console.log(JSON.stringify(snap.recentAudit, null, 2));
      return;
    }

    case "gc": {
      const res = await callDaemon(config.socketPath, "worktrees.gc");
      console.log(JSON.stringify(res, null, 2));
      return;
    }

    case "job": {
      process.exitCode = await runJobCommand(argv.slice(1));
      return;
    }

    default:
      console.error("usage: chief daemon | status [--once] [--json] | mode <shadow|jobs|live> | job <done|ask|approve|note> | goal <text> | decisions | audit | gc");
      process.exit(2);
  }
}

const isEntrypoint =
  Boolean(process.argv[1]) &&
  pathToFileURL(fs.realpathSync(process.argv[1])).href === import.meta.url;

if (isEntrypoint) {
  main().catch((err) => {
    console.error("[chief] fatal:", err instanceof Error ? err.message : String(err));
    process.exit(1);
  });
}
