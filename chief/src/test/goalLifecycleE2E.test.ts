import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { describe, expect, it } from "vitest";
import { RuntimeActionExecutor } from "../adapters/actions.js";
import type { RuntimeAdapter } from "../adapters/adapter.js";
import { loadConfig } from "../config.js";
import { ChiefBrain } from "../core/brain.js";
import { ChiefOrchestrator } from "../core/orchestrator.js";
import { ChiefStore } from "../db/store.js";
import type { KnifeClient } from "../ipc/knifeClient.js";
import type { ObservedThread } from "../types.js";

function git(cwd: string, args: string[]): void {
  execFileSync("git", args, {
    cwd,
    stdio: "ignore",
    env: {
      ...process.env,
      GIT_AUTHOR_NAME: "Test",
      GIT_AUTHOR_EMAIL: "test@example.com",
      GIT_COMMITTER_NAME: "Test",
      GIT_COMMITTER_EMAIL: "test@example.com",
    },
  });
}

describe("Phase 3 Goal Lifecycle E2E (real git worktree + verify gate + cross-model critic + teardown)", () => {
  it("runs isolated worktree spawn -> verify bounce -> critic bounce -> clean close -> draft PR -> GC", async () => {
    const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "chief-e2e-"));
    const repoDir = path.join(tmp, "sample-repo");
    const worktreesDir = path.join(tmp, "worktrees");
    fs.mkdirSync(path.join(repoDir, ".vercel"), { recursive: true });
    fs.writeFileSync(path.join(repoDir, ".vercel", "project.json"), '{"projectName":"sample"}');
    fs.writeFileSync(
      path.join(repoDir, "package.json"),
      JSON.stringify({ name: "sample", scripts: { test: "node -e \"process.exit(require('fs').existsSync('fixed.txt') ? 0 : 1)\"" } })
    );
    fs.writeFileSync(path.join(repoDir, "README.md"), "# sample\n");

    // Deliberately use non-`main` default branch `dev` to verify `baseRef` is never hardcoded to `main`
    git(repoDir, ["init", "-b", "dev"]);
    git(repoDir, ["add", "."]);
    git(repoDir, ["commit", "-m", "initial"]);

    const cfg = loadConfig({ homeDir: tmp, worktreesDir, dbPath: ":memory:" });
    const store = new ChiefStore(":memory:");
    store.setMode("live");

    const typedMessages: Array<{ tabId: number; text: string }> = [];
    const keyedMessages: Array<{ tabId: number; keys: string }> = [];
    const closedTabs: number[] = [];
    const openedCalls: Array<Record<string, unknown>> = [];
    let readPollCount = 0;

    const fakeKnife = {
      listTabs: async () => ({ connected: true, tabs: [] }),
      getFocused: async () => ({ tabId: null, appActive: false }),
      openAgent: async (p: Record<string, unknown>) => {
        openedCalls.push(p);
        return 501;
      },
      readTab: async () => {
        readPollCount++;
        // Poll 1: folder trust prompt; Poll 2: ready prompt
        return readPollCount === 1 ? "Do you trust the files in this folder?" : "❯ ";
      },
      keyTab: async (tabId: number, keys: string) => {
        keyedMessages.push({ tabId, keys });
        return true;
      },
      typeTab: async (tabId: number, text: string) => {
        typedMessages.push({ tabId, text });
        return true;
      },
      closeTab: async (tabId: number) => {
        closedTabs.push(tabId);
        return true;
      },
      focusTab: async () => true,
    } as unknown as KnifeClient;

    let criticCallCount = 0;
    const criticRuntimes: string[] = [];
    const brain = new ChiefBrain({
      config: cfg,
      store,
      runner: {
        runJson: async ({ runtime }) => {
          criticCallCount++;
          criticRuntimes.push(runtime);
          if (criticCallCount === 1) {
            return JSON.stringify({
              verdict: "needs_fix",
              summary: "Missing edge test",
              prTitle: "fix: sample",
              prBody: "body",
              blockers: ["Add README note for fixed.txt"],
            });
          }
          return JSON.stringify({
            verdict: "clean",
            summary: "Added fixed.txt and README note; tests pass.",
            prTitle: "fix: add fixed.txt and verify",
            prBody: "## Summary\nVerified cleanly.",
            blockers: [],
          });
        },
      },
    });

    const prExecCalls: Array<{ file: string; args: string[] }> = [];
    const actions = new RuntimeActionExecutor({
      config: cfg,
      knife: fakeKnife,
      execCmd: async (file, args) => {
        prExecCalls.push({ file, args });
        if (file === "gh") return { stdout: "https://github.com/eddie/sample/pull/9\n", stderr: "" };
        return { stdout: "", stderr: "" };
      },
    });

    const emptyAdapter: RuntimeAdapter = {
      nodeId: "local",
      runtime: "claude",
      observe: async (): Promise<ObservedThread[]> => [],
    };

    const orch = new ChiefOrchestrator({
      config: cfg,
      store,
      knife: fakeKnife,
      adapters: [emptyAdapter],
      brain,
      actions,
      spawnPollMs: 0,
      spawnMaxPolls: 5,
    });

    // 1. Create Goal & dispatch in background worktree
    const goal = store.createGoal({
      prompt: "Add fixed.txt to pass sample tests",
      repoPath: repoDir,
      preferredRuntime: "claude",
    });
    const dispatched = await orch.dispatchGoal(goal);
    expect(dispatched).toBe(true);
    expect(openedCalls[0].activate).toBe(false);
    expect(keyedMessages).toEqual([{ tabId: 501, keys: "enter" }]);
    expect(typedMessages[0].text).toContain("npm test");

    const lease = store.getWorktreeLeaseByGoal(goal.id)!;
    expect(lease.baseRef).toBe("dev");
    expect(lease.branch.startsWith("chief/")).toBe(true);
    expect(fs.existsSync(path.join(lease.worktreePath, ".vercel", "project.json"))).toBe(true);

    const thread = store.getThreadByGoal(goal.id)!;

    // 2. Worker stops WITHOUT committing fixed.txt -> verify gate fails and bounces back (verifyRounds = 1)
    await orch.runGoalVerification(store.getGoal(goal.id)!, thread, "live");
    expect(store.getGoal(goal.id)!.status).toBe("running");
    expect(store.getGoal(goal.id)!.verifyRounds).toBe(1);
    expect(typedMessages[1].text).toContain("Chief verification failed");

    // 3. Worker writes fixed.txt & commits -> deterministic verify passes -> cross-model critic (`agy`) bounces back!
    fs.writeFileSync(path.join(lease.worktreePath, "fixed.txt"), "ok\n");
    git(lease.worktreePath, ["add", "fixed.txt"]);
    git(lease.worktreePath, ["commit", "-m", "fix: add fixed.txt"]);

    await orch.runGoalVerification(store.getGoal(goal.id)!, thread, "live");
    expect(criticRuntimes[0]).toBe("agy"); // Independent cross-model critic (not claude!)
    expect(store.getGoal(goal.id)!.status).toBe("running");
    expect(store.getGoal(goal.id)!.criticRounds).toBe(1);
    expect(typedMessages[2].text).toContain("Add README note");

    // 4. Worker fixes critic blocker & commits -> verify + critic pass -> tab CLOSED + ready_to_review Decision created!
    fs.appendFileSync(path.join(lease.worktreePath, "README.md"), "\nfixed.txt verified\n");
    git(lease.worktreePath, ["add", "README.md"]);
    git(lease.worktreePath, ["commit", "-m", "docs: note fixed.txt"]);

    await orch.runGoalVerification(store.getGoal(goal.id)!, thread, "live");
    expect(closedTabs).toEqual([501]);
    expect(store.getGoal(goal.id)!.status).toBe("needs_you");

    const openDecs = store.listOpenDecisions();
    const reviewDec = openDecs.find((d) => d.kind === "ready_to_review")!;
    expect(reviewDec).toBeDefined();
    expect(reviewDec.actionJson?.baseRef).toBe("dev");

    // 5. User approves Create Draft PR -> pushes & calls gh pr create --draft --base dev -> Goal done + lease ready_for_gc
    await orch.handleRpc("decision.resolve", { decisionId: reviewDec.id, resolution: "approve" });
    expect(store.getGoal(goal.id)!.status).toBe("done");
    expect(store.getGoal(goal.id)!.prUrl).toBe("https://github.com/eddie/sample/pull/9");
    expect(prExecCalls.some((c) => c.file === "gh" && c.args.includes("--base") && c.args.includes("dev"))).toBe(true);

    // 6. Safe worktree GC cleans up the preserved worktree
    const gcRes = orch.cleanupReadyWorktrees();
    expect(gcRes).toHaveLength(1);
    expect(gcRes[0].removed).toBe(true);
    expect(fs.existsSync(lease.worktreePath)).toBe(false);

    store.close();
  });

  it("keeps worker tab open and raises verify_failed when verify retries are exhausted", async () => {
    const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "chief-exhaust-"));
    const repoDir = path.join(tmp, "repo");
    const worktreesDir = path.join(tmp, "wts");
    fs.mkdirSync(repoDir, { recursive: true });
    fs.writeFileSync(path.join(repoDir, "a.txt"), "1\n");
    git(repoDir, ["init", "-b", "main"]);
    git(repoDir, ["add", "."]);
    git(repoDir, ["commit", "-m", "init"]);

    const cfg = loadConfig({ homeDir: tmp, worktreesDir, dbPath: ":memory:" });
    const store = new ChiefStore(":memory:");
    const closedTabs: number[] = [];
    const fakeKnife = {
      listTabs: async () => ({ connected: true, tabs: [] }),
      getFocused: async () => ({ tabId: null, appActive: false }),
      openAgent: async () => 601,
      readTab: async () => "❯ ",
      typeTab: async () => true,
      keyTab: async () => true,
      closeTab: async (id: number) => {
        closedTabs.push(id);
        return true;
      },
      focusTab: async () => true,
    } as unknown as KnifeClient;

    const orch = new ChiefOrchestrator({
      config: cfg,
      store,
      knife: fakeKnife,
      adapters: [],
      spawnPollMs: 0,
      spawnMaxPolls: 2,
    });

    const goal = store.createGoal({ prompt: "Make change", repoPath: repoDir, preferredRuntime: "claude" });
    await orch.dispatchGoal(goal);
    store.updateGoal(goal.id, { verifyRounds: 2 }); // Already exhausted retries
    const thread = store.getThreadByGoal(goal.id)!;

    await orch.runGoalVerification(store.getGoal(goal.id)!, thread, "live");
    // Tab MUST remain open so user can inspect directly
    expect(closedTabs).toEqual([]);
    expect(store.getGoal(goal.id)!.status).toBe("needs_you");
    expect(store.listOpenDecisions().some((d) => d.kind === "verify_failed")).toBe(true);
    store.close();
  });
});
