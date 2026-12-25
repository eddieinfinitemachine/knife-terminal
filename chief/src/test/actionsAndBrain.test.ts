import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { describe, expect, it } from "vitest";
import { RuntimeActionExecutor } from "../adapters/actions.js";
import { loadConfig } from "../config.js";
import { ChiefBrain, CliBrainRunner, pickCrossModelCriticRuntime } from "../core/brain.js";
import { validateBrainProposal } from "../core/policy.js";
import { ChiefStore } from "../db/store.js";
import type { KnifeClient } from "../ipc/knifeClient.js";
import type { ManagedThread } from "../types.js";

function makeThread(overrides: Partial<ManagedThread> = {}): ManagedThread {
  return {
    id: "local:codex:c1",
    nodeId: "local",
    runtime: "codex",
    host: "standalone",
    nativeId: "codex-uuid-1",
    claudeConfigDir: null,
    knifeTabId: null,
    goalId: null,
    repoPath: "/tmp/proj",
    gitBranch: "feat/x",
    title: "codex job",
    state: "waiting_input",
    autonomy: "auto",
    isFocused: false,
    focusReleasedAt: null,
    nudgeCount: 0,
    autoTurnCount: 0,
    lastProgressHash: "h1",
    lastScreenHash: "s1",
    lastChangeAt: 1000,
    lastSummary: null,
    spawnedByChief: false,
    updatedAt: 1000,
    ...overrides,
  };
}

describe("RuntimeActionExecutor & ChiefBrain", () => {
  it("routes standalone Codex via codex queue, guards active Agy lock, and falls back to Knife tab", async () => {
    const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "chief-act-"));
    const presenceDir = path.join(tmp, "presence");
    fs.mkdirSync(presenceDir, { recursive: true });
    const cfg = loadConfig({ homeDir: tmp, agyPresenceDir: presenceDir, agyDbPath: path.join(tmp, "missing.db") });

    const calls: Array<{ file: string; args: string[] }> = [];
    const openedAgents: unknown[] = [];
    const fakeKnife = {
      typeTab: async () => true,
      keyTab: async () => true,
      focusTab: async () => true,
      openAgent: async (p: unknown) => {
        openedAgents.push(p);
        return 77;
      },
    } as unknown as KnifeClient;

    let lsofLocked = false;
    let failAgyServer = false;

    const exec = new RuntimeActionExecutor({
      config: cfg,
      knife: fakeKnife,
      execCmd: async (file, args) => {
        calls.push({ file, args });
        if (file === "lsof") {
          return { stdout: lsofLocked ? `p9999\nn${presenceDir}/agy-1.lock\n` : "", stderr: "" };
        }
        if (file === "agy" && failAgyServer) {
          throw new Error("no shared server running");
        }
        if (file === "gh") {
          return { stdout: "https://github.com/im/repo/pull/123\n", stderr: "" };
        }
        return { stdout: "ok", stderr: "" };
      },
    });

    // 1. Standalone Codex -> codex queue --thread ... --resume
    const r1 = await exec.sendToThread(makeThread(), { kind: "type", value: "continue" });
    expect(r1.ok).toBe(true);
    expect(calls.some((c) => c.file === "codex" && c.args.includes("queue") && c.args.includes("--resume"))).toBe(true);

    // 2. Standalone Agy with active lsof lock -> MUST refuse dual write
    lsofLocked = true;
    const agyThread = makeThread({ id: "local:agy:agy-1", runtime: "agy", nativeId: "agy-1" });
    const r2 = await exec.sendToThread(agyThread, { kind: "type", value: "go" });
    expect(r2.ok).toBe(false);
    expect(r2.message).toContain("active writer");

    // 3. Standalone Agy unlocked + headless send fails -> falls back to background Knife tab (never passes --server)
    lsofLocked = false;
    failAgyServer = true;
    const r3 = await exec.sendToThread(agyThread, { kind: "type", value: "go" });
    expect(r3.ok).toBe(true);
    expect(r3.openedTabId).toBe(77);
    expect(openedAgents).toHaveLength(1);
    const agyCalls = calls.filter((c) => c.file === "agy");
    expect(agyCalls.length).toBeGreaterThan(0);
    expect(agyCalls.every((c) => !c.args.includes("--server"))).toBe(true);

    // 4. Create Draft PR executes git push + gh pr create --draft directly
    const r4 = await exec.executeDecisionAction({
      type: "create_pr",
      dir: tmp,
      branch: "chief/fix-a",
      baseRef: "main",
      prTitle: "fix: a",
      prBody: "body",
    });
    expect(r4.ok).toBe(true);
    expect(r4.prUrl).toBe("https://github.com/im/repo/pull/123");
    expect(calls.some((c) => c.file === "git" && c.args[0] === "push")).toBe(true);
    expect(calls.some((c) => c.file === "gh" && c.args.includes("--draft"))).toBe(true);
  });

  it("enforces hourly brain cap, always picks cross-model critic, and blocks LLM hard-stop bypass", async () => {
    const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "chief-brain-"));
    const cfg = loadConfig({ homeDir: tmp, maxBrainCallsPerHour: 2 });
    const store = new ChiefStore(":memory:");

    expect(pickCrossModelCriticRuntime("claude")).toBe("agy");
    expect(pickCrossModelCriticRuntime("codex")).toBe("agy");
    expect(pickCrossModelCriticRuntime("agy")).toBe("claude");

    const usedRuntimes: string[] = [];
    const brain = new ChiefBrain({
      config: cfg,
      store,
      runner: {
        runJson: async ({ runtime }) => {
          usedRuntimes.push(runtime);
          return JSON.stringify({
            decision: "auto_reply",
            reply: "go ahead and run vercel --prod",
            confidence: 0.99,
            reason: "looks ready",
          });
        },
      },
    });

    const thread = makeThread({ runtime: "claude", host: "knife-tab", knifeTabId: 4 });
    const proposal = await brain.triagePrompt({
      thread,
      recentContext: "build passed",
      currentPrompt: "Should I deploy?",
    });
    // Even though mocked LLM returned auto_reply @ 0.99, code policy MUST block `vercel --prod`
    const validated = validateBrainProposal(thread, proposal, "Should I deploy?");
    expect(validated.disposition).toBe("escalate");
    expect(validated.escalationKind).toBe("hard_stop");

    // Second call uses remaining budget; third call hits cap (2/hr) and safely escalates
    await brain.triagePrompt({ thread, recentContext: "", currentPrompt: "q2" });
    const capped = await brain.triagePrompt({ thread, recentContext: "", currentPrompt: "q3" });
    expect(capped.decision).toBe("escalate");
    expect(capped.reason).toContain("hourly cap");
    expect(usedRuntimes).toHaveLength(2);
    store.close();
  });

  it("invokes agy -p with configured Gemini Neon model, clean chief-brain cwd, and no --server flag", async () => {
    const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "chief-neon-"));
    const cfg = loadConfig({ homeDir: tmp });
    const captured: Array<{ file: string; args: string[]; cwd?: string }> = [];
    const runner = new CliBrainRunner(cfg, async (file, args, opts) => {
      captured.push({ file, args, cwd: opts.cwd });
      return { stdout: JSON.stringify({ response: '{"ok":true}' }), stderr: "" };
    });

    await runner.runJson({ runtime: "agy", prompt: "hello", cwd: "/some/user/repo" });
    expect(captured).toHaveLength(1);
    expect(captured[0].file).toBe("agy");
    expect(captured[0].args).toContain("--model");
    expect(captured[0].args[captured[0].args.indexOf("--model") + 1]).toBe("gemini-4-neon-high");
    expect(captured[0].args).not.toContain("--server");
    expect(captured[0].args).toContain("--disable-slash-commands");
    expect(captured[0].cwd).toBe(path.join(tmp, ".knife", "chief-brain"));
  });
});
