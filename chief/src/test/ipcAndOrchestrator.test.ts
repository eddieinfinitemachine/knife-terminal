import fs from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { describe, expect, it } from "vitest";
import type { RuntimeAdapter } from "../adapters/adapter.js";
import { loadConfig } from "../config.js";
import { ChiefOrchestrator } from "../core/orchestrator.js";
import { ChiefStore } from "../db/store.js";
import { KnifeClient } from "../ipc/knifeClient.js";
import { ChiefIpcServer } from "../ipc/server.js";
import type { ChiefSnapshot, ObservedThread } from "../types.js";

function rpc(sockPath: string, method: string, params: Record<string, unknown> = {}): Promise<unknown> {
  return new Promise((resolve, reject) => {
    const c = net.createConnection({ path: sockPath });
    let buf = "";
    c.setEncoding("utf8");
    c.on("connect", () => c.write(JSON.stringify({ id: 1, method, params }) + "\n"));
    c.on("data", (d) => {
      buf += d;
      const nl = buf.indexOf("\n");
      if (nl !== -1) {
        c.end();
        const msg = JSON.parse(buf.slice(0, nl)) as { result?: unknown; error?: { message: string } };
        if (msg.error) reject(new Error(msg.error.message));
        else resolve(msg.result);
      }
    });
    c.on("error", reject);
  });
}

describe("ChiefIpcServer & Shadow Orchestrator", () => {
  it("binds 0600 socket, logs shadow actions without typing, escalates hard-stops, and handles RPC", async () => {
    const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "chief-ipc-"));
    const sockPath = path.join(tmp, "chief.sock");
    const cfg = loadConfig({ homeDir: tmp, socketPath: sockPath, dbPath: ":memory:" });
    const store = new ChiefStore(":memory:");

    let typedCount = 0;
    let keyedCount = 0;
    const fakeKnife = {
      listTabs: async () => ({
        connected: true,
        tabs: [
          { id: 11, title: "Safe Test Tab", cwd: "/tmp/a", shellPid: 1, sessionId: "safe-tab", agyConversation: null, transcriptPath: null, agents: ["claude"], status: "needsInput", working: false, attention: false, needsYou: true, askPending: false, limited: false, focused: false, activity: null, lastActivityMs: Date.now() },
          { id: 12, title: "Prod Deploy Tab", cwd: "/tmp/b", shellPid: 2, sessionId: "danger-tab", agyConversation: null, transcriptPath: null, agents: ["claude"], status: "needsInput", working: false, attention: false, needsYou: true, askPending: false, limited: false, focused: false, activity: null, lastActivityMs: Date.now() },
        ],
      }),
      getFocused: async () => ({ tabId: null, appActive: false }),
      readTab: async () => null,
      focusTab: async () => true,
      typeTab: async () => {
        typedCount++;
        return true;
      },
      keyTab: async () => {
        keyedCount++;
        return true;
      },
    } as unknown as KnifeClient;

    const fakeAdapter: RuntimeAdapter = {
      nodeId: "local",
      runtime: "claude",
      observe: async (): Promise<ObservedThread[]> => [
        {
          nodeId: "local",
          runtime: "claude",
          host: "knife-tab",
          nativeId: "safe-tab",
          claudeConfigDir: null,
          knifeTabId: 11,
          repoPath: "/Users/eddie/Code/active/app",
          gitBranch: "feat/a",
          title: "Safe Test Tab",
          state: "waiting_approval",
          pendingToolName: "Bash",
          pendingToolCommand: "pnpm test",
          screenText: "Allow Bash: pnpm test?",
          lastSummary: "running tests",
          updatedAt: Date.now(),
        },
        {
          nodeId: "local",
          runtime: "claude",
          host: "knife-tab",
          nativeId: "danger-tab",
          claudeConfigDir: null,
          knifeTabId: 12,
          repoPath: "/Users/eddie/Code/active/app",
          gitBranch: "feat/b",
          title: "Prod Deploy Tab",
          state: "waiting_approval",
          pendingToolName: "Bash",
          pendingToolCommand: "vercel --prod",
          screenText: "Allow Bash: vercel --prod?",
          lastSummary: "deploy",
          updatedAt: Date.now(),
        },
      ],
    };

    const orch = new ChiefOrchestrator({
      config: cfg,
      store,
      knife: fakeKnife,
      adapters: [fakeAdapter],
    });
    const srv = new ChiefIpcServer(sockPath, (m, p) => orch.handleRpc(m, p));
    await srv.start();

    try {
      const mode = fs.statSync(sockPath).mode & 0o777;
      expect(mode).toBe(0o600);

      await orch.tick();
      // Shadow mode MUST NEVER send keystrokes or input
      expect(typedCount).toBe(0);
      expect(keyedCount).toBe(0);

      const snap = (await rpc(sockPath, "snapshot")) as ChiefSnapshot;
      expect(snap.mode).toBe("shadow");
      expect(snap.threads).toHaveLength(2);
      expect(snap.decisions.some((d) => d.kind === "hard_stop")).toBe(true);
      expect(snap.recentAudit.some((a) => a.action === "auto_approve" && a.outcome === "shadow_logged")).toBe(true);

      // Goal intake RPC
      await rpc(sockPath, "goal.create", { prompt: "Fix failing lint on CI", preferredRuntime: "codex" });
      const snap2 = (await rpc(sockPath, "snapshot")) as ChiefSnapshot;
      expect(snap2.goals).toHaveLength(1);
      expect(snap2.goals[0].preferredRuntime).toBe("codex");

      // Thread interrupt pins hands_off and sends ctrl-c
      await rpc(sockPath, "thread.interrupt", { threadId: "local:claude:safe-tab" });
      expect(keyedCount).toBe(1);
      expect(store.getThread("local:claude:safe-tab")!.autonomy).toBe("hands_off");
    } finally {
      await srv.stop();
      store.close();
    }
  });

  it("keeps answering while git is slow, and doesn't ask git the same thing every pass", async () => {
    const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "chief-slow-git-"));
    const bin = path.join(tmp, "bin");
    const log = path.join(tmp, "git.log");
    fs.mkdirSync(bin);
    // Every folder looks like its own repo; each question takes a while, as on a busy Mac
    fs.writeFileSync(
      path.join(bin, "git"),
      `#!/bin/sh\necho "$*" >> "${log}"\nsleep 0.05\ncase "$*" in *show-toplevel*) pwd;; *symbolic-ref*HEAD) echo main;; *) exit 1;; esac\n`,
      { mode: 0o755 }
    );
    const folders = Array.from({ length: 12 }, (_, i) => path.join(tmp, `project-${i}`));
    for (const f of folders) fs.mkdirSync(f);
    const store = new ChiefStore(":memory:");
    const seen = (repoPath: string, i: number): ObservedThread => ({
      nodeId: "local", runtime: "claude", host: "knife-tab", nativeId: `s${i}`, claudeConfigDir: null, knifeTabId: i,
      repoPath, gitBranch: null, title: `Tab ${i}`, state: "working", lastSummary: null, updatedAt: Date.now(),
    });
    const orch = new ChiefOrchestrator({
      config: loadConfig({ homeDir: tmp, dbPath: ":memory:", augmentedPath: `${bin}:/usr/bin:/bin` }),
      store,
      knife: { listTabs: async () => ({ connected: false, tabs: [] }), readTab: async () => null } as unknown as KnifeClient,
      adapters: [{ nodeId: "local", runtime: "claude", observe: async () => folders.map(seen) }],
    });
    try {
      let ticking = true;
      let answered = 0;
      const tick = orch.tick().finally(() => (ticking = false));
      while (ticking) {
        await new Promise((r) => setTimeout(r, 10));
        if (ticking && (await orch.handleRpc("snapshot", {}))) answered++;
      }
      const snap = await tick;
      expect(snap.threads.map((t) => t.gitBranch)).toEqual(folders.map(() => "main"));
      expect(answered).toBeGreaterThan(5);

      const asked = fs.readFileSync(log, "utf8").length;
      await orch.tick();
      expect(fs.readFileSync(log, "utf8").length).toBe(asked);
    } finally {
      store.close();
    }
  });

  it("types an answer written in Knife into the tab, also when Chief had only offered to open it", async () => {
    const store = new ChiefStore(":memory:");
    const typed: string[] = [];
    const orch = new ChiefOrchestrator({
      config: loadConfig({ homeDir: os.tmpdir(), dbPath: ":memory:" }),
      store,
      knife: { typeTab: async (tab: number, text: string) => (typed.push(`${tab} ${text}`), true) } as unknown as KnifeClient,
      adapters: [],
    });
    const dec = store.createDecision({
      kind: "product_call", title: "q", detail: "Blue or green?", actionJson: { type: "focus_tab", tabId: 4 }, provenance: "ai_drafted",
    });
    await orch.handleRpc("decision.resolve", { decisionId: dec.id, resolution: "edit", replyText: "Green" });
    expect(typed).toEqual(["4 Green"]);
    expect(store.getDecision(dec.id)?.status).toBe("edited");
    store.close();
  });
});
