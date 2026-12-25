import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { describe, expect, it } from "vitest";
import { detectCheckoutCollisions, resolveRepoCheckout } from "../core/gitGuard.js";
import type { ManagedThread } from "../types.js";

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

function makeThread(id: string, repoPath: string, lastChangeAt: number, isFocused = false): ManagedThread {
  return {
    id,
    nodeId: "local",
    runtime: "claude",
    host: "knife-tab",
    nativeId: id,
    claudeConfigDir: null,
    knifeTabId: 1,
    goalId: null,
    repoPath,
    gitBranch: "main",
    title: id,
    state: "working",
    autonomy: "auto",
    isFocused,
    focusReleasedAt: null,
    nudgeCount: 0,
    autoTurnCount: 0,
    lastProgressHash: null,
    lastScreenHash: null,
    lastChangeAt,
    lastSummary: null,
    spawnedByChief: false,
    updatedAt: lastChangeAt,
  };
}

describe("gitGuard collision detector", () => {
  it("flags two active threads sharing one checkout, but allows separate git worktrees", () => {
    const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "chief-git-"));
    const mainRepo = path.join(tmp, "repo");
    const subDir = path.join(mainRepo, "sub");
    const wtDir = path.join(tmp, "repo-wt");
    fs.mkdirSync(subDir, { recursive: true });

    git(mainRepo, ["init", "-b", "main"]);
    fs.writeFileSync(path.join(subDir, "a.txt"), "hello\n");
    git(mainRepo, ["add", "."]);
    git(mainRepo, ["commit", "-m", "init"]);
    git(mainRepo, ["worktree", "add", "-b", "chief/task-1", wtDir]);

    const mainInfo = resolveRepoCheckout(subDir);
    const wtInfo = resolveRepoCheckout(wtDir);
    expect(mainInfo?.isWorktree).toBe(false);
    expect(wtInfo?.isWorktree).toBe(true);
    expect(mainInfo?.topLevel).not.toBe(wtInfo?.topLevel);

    // Collision: two threads in mainRepo (root + subdir)
    const collisions = detectCheckoutCollisions([
      makeThread("t1", mainRepo, 1000, true),
      makeThread("t2", subDir, 2000, false),
    ]);
    expect(collisions).toHaveLength(1);
    expect(collisions[0].pausedThreads.map((t) => t.id)).toEqual(["t2"]);

    // No collision: one in mainRepo, one in isolated worktree
    const noCollisions = detectCheckoutCollisions([
      makeThread("t1", mainRepo, 1000, true),
      makeThread("t3", wtDir, 2000, false),
    ]);
    expect(noCollisions).toHaveLength(0);
  });
});
