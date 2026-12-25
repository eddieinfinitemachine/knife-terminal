import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { describe, expect, it } from "vitest";
import { normalizeGitRemote, resolveRepoCheckout } from "../core/gitGuard.js";
import {
  buildCombinedPrBody,
  detectSiblingFileOverlaps,
  mergeBranchIntoIntegration,
  resetIntegrationWorktree,
} from "../core/projectIntegrator.js";
import type { ManagedThread, ProjectIntegration } from "../types.js";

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

function makeThread(id: string, title: string, repoPath: string, gitBranch: string): ManagedThread {
  return {
    id,
    nodeId: "local",
    runtime: "claude",
    host: "knife-tab",
    nativeId: id,
    claudeConfigDir: null,
    knifeTabId: 1,
    goalId: null,
    projectKey: "github.com/im/platform",
    repoPath,
    gitBranch,
    title,
    state: "working",
    autonomy: "auto",
    isFocused: false,
    focusReleasedAt: null,
    nudgeCount: 0,
    autoTurnCount: 0,
    lastProgressHash: null,
    lastScreenHash: null,
    lastChangeAt: 1000,
    lastSummary: null,
    spawnedByChief: true,
    updatedAt: 1000,
  };
}

describe("Per-Project Chief: remote parity, file-overlap radar, and chief/integrate refinery", () => {
  it("normalizes git remotes byte-identically to Knife Prompts.swift Repos.normalize", () => {
    expect(normalizeGitRemote("git@github.com:InfiniteMachine/infinitemachineplatform.git")).toBe(
      "github.com/infinitemachine/infinitemachineplatform"
    );
    expect(normalizeGitRemote("https://github.com/InfiniteMachine/infinitemachineplatform/")).toBe(
      "github.com/infinitemachine/infinitemachineplatform"
    );
    expect(normalizeGitRemote("ssh://git@github.com:22/InfiniteMachine/infinitemachineplatform.git")).toBe(
      "github.com/infinitemachine/infinitemachineplatform"
    );
  });

  it("detects live sibling file overlaps across distinct worktrees of the same project", async () => {
    const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "chief-overlap-"));
    const mainRepo = path.join(tmp, "platform");
    const wt1 = path.join(tmp, "wt-hearts");
    const wt2 = path.join(tmp, "wt-comments");
    fs.mkdirSync(mainRepo, { recursive: true });
    fs.writeFileSync(path.join(mainRepo, "shared.ts"), "export const v = 1;\n");
    fs.writeFileSync(path.join(mainRepo, "a.ts"), "export const a = 1;\n");

    git(mainRepo, ["init", "-b", "main"]);
    git(mainRepo, ["add", "."]);
    git(mainRepo, ["commit", "-m", "init"]);
    git(mainRepo, ["worktree", "add", "-b", "chief/hearts", wt1]);
    git(mainRepo, ["worktree", "add", "-b", "chief/comments", wt2]);

    // Both sibling worktrees edit shared.ts; only wt1 edits a.ts
    fs.appendFileSync(path.join(wt1, "shared.ts"), "export const hearts = true;\n");
    fs.appendFileSync(path.join(wt1, "a.ts"), "export const a2 = 2;\n");
    fs.appendFileSync(path.join(wt2, "shared.ts"), "export const comments = true;\n");

    const info1 = resolveRepoCheckout(wt1)!;
    const info2 = resolveRepoCheckout(wt2)!;
    expect(info1.projectKey).toBe(info2.projectKey);
    expect(info1.mainRepoPath).toBe(info2.mainRepoPath);

    const overlaps = await detectSiblingFileOverlaps(
      [
        makeThread("t1", "Concept hearts", wt1, "chief/hearts"),
        makeThread("t2", "Annotate comments", wt2, "chief/comments"),
      ],
      "main"
    );
    expect(overlaps).toHaveLength(1);
    expect(overlaps[0].file).toBe("shared.ts");
    expect(overlaps[0].threads.map((t) => t.id).sort()).toEqual(["t1", "t2"]);

    // Two threads in the SAME checkout must NOT produce self-overlaps
    const sameCheckoutOverlaps = await detectSiblingFileOverlaps(
      [
        makeThread("t1", "Tab 1", wt1, "chief/hearts"),
        makeThread("t1b", "Tab 2", wt1, "chief/hearts"),
      ],
      "main"
    );
    expect(sameCheckoutOverlaps).toHaveLength(0);
  });

  it("merges concurrent ideas into chief/integrate, catches semantic combined-build breaks, and catches conflicts", async () => {
    const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "chief-integ-"));
    const mainRepo = path.join(tmp, "app");
    const wts = path.join(tmp, "wts");
    const wtA = path.join(wts, "app-chief-a");
    const wtB = path.join(wts, "app-chief-b");
    const wtC = path.join(wts, "app-chief-c");
    fs.mkdirSync(mainRepo, { recursive: true });
    fs.mkdirSync(wts, { recursive: true });

    fs.writeFileSync(path.join(mainRepo, "util.mjs"), "export function helper() { return 'ok'; }\n");
    fs.writeFileSync(path.join(mainRepo, "app.mjs"), "import { helper } from './util.mjs'; console.log(helper());\n");
    fs.writeFileSync(
      path.join(mainRepo, "package.json"),
      JSON.stringify({ name: "app", scripts: { test: "node app.mjs && node feature-b.mjs" } })
    );
    fs.writeFileSync(path.join(mainRepo, "feature-b.mjs"), "console.log('base');\n");

    git(mainRepo, ["init", "-b", "main"]);
    git(mainRepo, ["add", "."]);
    git(mainRepo, ["commit", "-m", "init"]);

    // Branch A: removes `helper` from util.mjs and updates app.mjs (passes alone!)
    git(mainRepo, ["worktree", "add", "-b", "chief/idea-a", wtA]);
    fs.writeFileSync(path.join(wtA, "util.mjs"), "export function helperV2() { return 'v2'; }\n");
    fs.writeFileSync(path.join(wtA, "app.mjs"), "import { helperV2 } from './util.mjs'; console.log(helperV2());\n");
    git(wtA, ["add", "."]);
    git(wtA, ["commit", "-m", "rename helper to helperV2"]);

    // Branch B: adds feature-b.mjs importing old `helper` (passes alone against main, BREAKS when combined with A!)
    git(mainRepo, ["worktree", "add", "-b", "chief/idea-b", wtB]);
    fs.writeFileSync(path.join(wtB, "feature-b.mjs"), "import { helper } from './util.mjs'; console.log(helper());\n");
    git(wtB, ["add", "."]);
    git(wtB, ["commit", "-m", "feature b uses helper"]);

    // Branch C: edits util.mjs incompatibly -> textual merge conflict with A!
    git(mainRepo, ["worktree", "add", "-b", "chief/idea-c", wtC]);
    fs.writeFileSync(path.join(wtC, "util.mjs"), "export function helper() { return 'conflict'; }\n");
    git(wtC, ["add", "."]);
    git(wtC, ["commit", "-m", "conflicting util change"]);

    // 1. Merge Idea A -> clean merge + combined tests GREEN
    const resA = await mergeBranchIntoIntegration({
      mainRepoPath: mainRepo,
      baseRef: "main",
      branchToMerge: "chief/idea-a",
      goalTitle: "Rename helper",
      worktreesDir: wts,
      augmentedPath: process.env.PATH ?? "/usr/bin:/bin",
    });
    expect(resA.status).toBe("green");

    // 2. Merge Idea B -> textual merge CLEAN, but combined tests FAIL (crm-backend #266+#267 class bug!)
    const resB = await mergeBranchIntoIntegration({
      mainRepoPath: mainRepo,
      baseRef: "main",
      branchToMerge: "chief/idea-b",
      goalTitle: "Feature B",
      worktreesDir: wts,
      augmentedPath: process.env.PATH ?? "/usr/bin:/bin",
    });
    expect(resB.status).toBe("verify_failed");
    expect(resB.error).toContain("Combined verify failed");

    // 3. Reset integration cleanly back to main, merge A again, then merge conflicting C -> conflict detected
    resetIntegrationWorktree({ worktreePath: resA.integrationWorktree, baseRef: "main" });
    await mergeBranchIntoIntegration({
      mainRepoPath: mainRepo,
      baseRef: "main",
      branchToMerge: "chief/idea-a",
      goalTitle: "Rename helper",
      worktreesDir: wts,
      augmentedPath: process.env.PATH ?? "/usr/bin:/bin",
    });
    const resC = await mergeBranchIntoIntegration({
      mainRepoPath: mainRepo,
      baseRef: "main",
      branchToMerge: "chief/idea-c",
      goalTitle: "Conflict C",
      worktreesDir: wts,
      abortOnConflict: true,
      augmentedPath: process.env.PATH ?? "/usr/bin:/bin",
    });
    expect(resC.status).toBe("conflict");
    expect(resC.conflictedFiles).toContain("util.mjs");

    const pr = buildCombinedPrBody({
      projectKey: "k",
      repoPath: mainRepo,
      repoName: "app",
      baseRef: "main",
      integrationBranch: "chief/integrate",
      integrationWorktree: resA.integrationWorktree,
      status: "green",
      mergedBranches: [
        { branch: "chief/idea-a", goalId: "g1", title: "Idea A", headSha: "abc", mergedAt: 1 },
        { branch: "chief/idea-b", goalId: "g2", title: "Idea B", headSha: "def", mergedAt: 2 },
      ],
      pendingBranches: [],
      overlapWarnings: [],
      lastVerifyOutput: "all green",
      lastError: null,
      fixRounds: 0,
      prUrl: null,
      activeThreadCount: 2,
      openDecisionCount: 0,
      updatedAt: 2,
    } as ProjectIntegration);
    expect(pr.title).toContain("2 concurrent Chief ideas");
    expect(pr.body).toContain("chief/idea-a");
    expect(pr.body).toContain("chief/idea-b");
  });
});
