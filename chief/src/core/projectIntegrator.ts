import { execFile, execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { promisify } from "node:util";
import type {
  FileOverlapWarning,
  ManagedThread,
  MergedBranchRecord,
  ProjectIntegration,
} from "../types.js";
import { resolveRepoCheckout, runGitAsync, type RepoCheckoutInfo } from "./gitGuard.js";
import { discoverRepoHarness } from "./verifyGate.js";

const execFileAsync = promisify(execFile);

function runGitSync(cwd: string, args: string[], augmentedPath?: string): string | null {
  try {
    return execFileSync("git", args, {
      cwd,
      encoding: "utf8",
      timeout: 5000,
      stdio: ["ignore", "pipe", "ignore"],
      env: augmentedPath ? { ...process.env, PATH: augmentedPath } : process.env,
    }).trim();
  } catch {
    return null;
  }
}

/**
 * Lists modified files in a thread's checkout/worktree relative to repo root:
 * union of committed diff (`baseRef...HEAD`) + uncommitted working-tree changes.
 */
export async function listThreadChangedFiles(
  repoPath: string,
  baseRef: string,
  augmentedPath?: string
): Promise<string[]> {
  if (!fs.existsSync(repoPath)) return [];
  const files = new Set<string>();

  const diffOut = await runGitAsync(repoPath, ["diff", "--name-only", `${baseRef}...HEAD`], augmentedPath);
  if (diffOut) {
    for (const line of diffOut.split("\n")) {
      const f = line.trim();
      if (f) files.add(f);
    }
  }

  const statusOut = await runGitAsync(repoPath, ["status", "--porcelain"], augmentedPath);
  if (statusOut) {
    for (const line of statusOut.split("\n")) {
      if (line.length < 4) continue;
      // porcelain format: "XY path" or "XY old -> new" (keep leading space intact!)
      const raw = line.slice(3).trim();
      const target = raw.includes(" -> ") ? raw.split(" -> ").pop()!.trim() : raw;
      if (target) files.add(target);
    }
  }

  return [...files].sort();
}

const ACTIVE_OVERLAP_STATES = new Set(["working", "waiting_approval", "waiting_input", "stalled", "idle"]);

/**
 * Live Sibling File-Overlap Radar:
 * Given active threads grouped inside ONE project (`projectKey`), finds every file currently
 * being modified by >= 2 sibling threads in DISTINCT worktrees/checkouts.
 * (Two threads sharing the exact same working directory are handled once by checkout collision guard,
 * never reported as self-overlaps on every dirty file.)
 */
export async function detectSiblingFileOverlaps(
  projectThreads: ManagedThread[],
  baseRef: string,
  augmentedPath?: string,
  resolveFn: (cwd: string) => RepoCheckoutInfo | null = (cwd) => resolveRepoCheckout(cwd, augmentedPath)
): Promise<FileOverlapWarning[]> {
  const candidates = projectThreads.filter(
    (t) => t.repoPath && ACTIVE_OVERLAP_STATES.has(t.state)
  );
  if (candidates.length < 2) return [];

  // Map each checkout topLevel -> representative threads + changed files (computed once per checkout)
  const threadsByCheckout = new Map<string, ManagedThread[]>();
  for (const t of candidates) {
    if (!t.repoPath) continue;
    const top = resolveFn(t.repoPath)?.topLevel ?? t.repoPath;
    const list = threadsByCheckout.get(top) ?? [];
    list.push(t);
    threadsByCheckout.set(top, list);
  }
  if (threadsByCheckout.size < 2) return [];

  const fileMap = new Map<
    string,
    {
      checkouts: Set<string>;
      threads: Map<string, { id: string; title: string; branch: string | null; runtime: ManagedThread["runtime"] }>;
    }
  >();

  for (const [checkoutTop, group] of threadsByCheckout.entries()) {
    const files = await listThreadChangedFiles(checkoutTop, baseRef, augmentedPath);
    for (const f of files) {
      let entry = fileMap.get(f);
      if (!entry) {
        entry = { checkouts: new Set(), threads: new Map() };
        fileMap.set(f, entry);
      }
      entry.checkouts.add(checkoutTop);
      // Include primary thread from this checkout
      const rep = group[0];
      entry.threads.set(rep.id, {
        id: rep.id,
        title: rep.title,
        branch: rep.gitBranch,
        runtime: rep.runtime,
      });
    }
  }

  const warnings: FileOverlapWarning[] = [];
  for (const [file, entry] of fileMap.entries()) {
    if (entry.checkouts.size >= 2) {
      warnings.push({ file, threads: [...entry.threads.values()] });
    }
  }
  return warnings.sort((a, b) => a.file.localeCompare(b.file));
}

export interface IntegrationMergeResult {
  status: "green" | "conflict" | "verify_failed";
  integrationWorktree: string;
  integrationBranch: string;
  headSha: string | null;
  conflictedFiles: string[];
  verifyOutput: string;
  error?: string;
}

/**
 * Ensures a dedicated per-project integration worktree exists at
 * `~/Code/.worktrees/<repo>-chief-integrate` on branch `chief/integrate`.
 */
export function ensureIntegrationWorktree(input: {
  mainRepoPath: string;
  baseRef: string;
  worktreesDir: string;
  integrationBranch?: string;
  augmentedPath?: string;
}): { worktreePath: string; branch: string; baseRef: string } {
  const info = resolveRepoCheckout(input.mainRepoPath, input.augmentedPath);
  if (!info) throw new Error(`Not a git repo: ${input.mainRepoPath}`);

  const branch = input.integrationBranch ?? "chief/integrate";
  const repoName = path.basename(info.mainRepoPath);
  fs.mkdirSync(input.worktreesDir, { recursive: true });
  const worktreePath = path.join(input.worktreesDir, `${repoName}-chief-integrate`);
  const env = input.augmentedPath ? { ...process.env, PATH: input.augmentedPath } : process.env;

  if (fs.existsSync(worktreePath) && fs.existsSync(path.join(worktreePath, ".git"))) {
    // Already exists; verify it's on integration branch
    const current = runGitSync(worktreePath, ["symbolic-ref", "--short", "HEAD"], input.augmentedPath);
    if (current !== branch) {
      execFileSync("git", ["checkout", branch], { cwd: worktreePath, env, stdio: "ignore" });
    }
    return { worktreePath: fs.realpathSync(worktreePath), branch, baseRef: input.baseRef };
  }

  // Check if branch already exists locally
  const branchExists = runGitSync(info.mainRepoPath, ["rev-parse", "--verify", `refs/heads/${branch}`], input.augmentedPath) !== null;
  if (branchExists) {
    execFileSync("git", ["worktree", "add", worktreePath, branch], {
      cwd: info.mainRepoPath,
      env,
      stdio: ["ignore", "pipe", "pipe"],
      timeout: 15_000,
    });
  } else {
    execFileSync("git", ["worktree", "add", "-b", branch, worktreePath, input.baseRef], {
      cwd: info.mainRepoPath,
      env,
      stdio: ["ignore", "pipe", "pipe"],
      timeout: 15_000,
    });
  }

  const vercelSrc = path.join(info.mainRepoPath, ".vercel");
  if (fs.existsSync(vercelSrc)) {
    try {
      fs.cpSync(vercelSrc, path.join(worktreePath, ".vercel"), { recursive: true });
    } catch {
      // non-fatal
    }
  }

  return { worktreePath: fs.realpathSync(worktreePath), branch, baseRef: input.baseRef };
}

/**
 * Resets a project's `chief/integrate` worktree cleanly back to `baseRef` (for starting a new wave of ideas).
 */
export function resetIntegrationWorktree(input: {
  worktreePath: string;
  baseRef: string;
  augmentedPath?: string;
}): void {
  if (!fs.existsSync(input.worktreePath)) return;
  const env = input.augmentedPath ? { ...process.env, PATH: input.augmentedPath } : process.env;
  // Abort any in-progress merge first
  try {
    execFileSync("git", ["merge", "--abort"], { cwd: input.worktreePath, env, stdio: "ignore" });
  } catch {
    // No merge in progress
  }
  execFileSync("git", ["reset", "--hard", input.baseRef], { cwd: input.worktreePath, env, stdio: "ignore" });
  execFileSync("git", ["clean", "-fd"], { cwd: input.worktreePath, env, stdio: "ignore" });
}

/**
 * Merges a finished idea branch into the project's `chief/integrate` worktree AND runs
 * the repo's combined `verify` command on the integrated result (preventing the
 * "clean git merge != clean combined build" failure mode!).
 */
export async function mergeBranchIntoIntegration(input: {
  mainRepoPath: string;
  baseRef: string;
  branchToMerge: string;
  goalTitle: string;
  worktreesDir: string;
  integrationBranch?: string;
  verifyCmdOverride?: string | null;
  abortOnConflict?: boolean;
  augmentedPath: string;
  verifyTimeoutMs?: number;
}): Promise<IntegrationMergeResult> {
  const env = {
    ...process.env,
    PATH: input.augmentedPath,
    GIT_AUTHOR_NAME: process.env.GIT_AUTHOR_NAME || "Chief Orchestrator",
    GIT_AUTHOR_EMAIL: process.env.GIT_AUTHOR_EMAIL || "chief@knife.local",
    GIT_COMMITTER_NAME: process.env.GIT_COMMITTER_NAME || "Chief Orchestrator",
    GIT_COMMITTER_EMAIL: process.env.GIT_COMMITTER_EMAIL || "chief@knife.local",
  };

  const wt = ensureIntegrationWorktree({
    mainRepoPath: input.mainRepoPath,
    baseRef: input.baseRef,
    worktreesDir: input.worktreesDir,
    integrationBranch: input.integrationBranch,
    augmentedPath: input.augmentedPath,
  });

  // Ensure any stale conflict is cleaned before attempting a fresh merge
  try {
    await execFileAsync("git", ["merge", "--abort"], { cwd: wt.worktreePath, env, timeout: 5000 });
  } catch {
    // No merge in progress
  }

  // 1. Attempt git merge --no-ff <branch>
  try {
    await execFileAsync(
      "git",
      ["merge", "--no-ff", "-m", `chief: integrate ${input.branchToMerge} (${input.goalTitle})`, input.branchToMerge],
      { cwd: wt.worktreePath, env, timeout: 15_000 }
    );
  } catch (err: unknown) {
    const conflictedRaw =
      runGitSync(wt.worktreePath, ["diff", "--name-only", "--diff-filter=U"], input.augmentedPath) ?? "";
    const conflictedFiles = conflictedRaw.split("\n").map((s) => s.trim()).filter(Boolean);

    if (input.abortOnConflict) {
      try {
        await execFileAsync("git", ["merge", "--abort"], { cwd: wt.worktreePath, env, timeout: 5000 });
      } catch {
        // ignore
      }
    }

    return {
      status: "conflict",
      integrationWorktree: wt.worktreePath,
      integrationBranch: wt.branch,
      headSha: runGitSync(wt.worktreePath, ["rev-parse", "HEAD"], input.augmentedPath),
      conflictedFiles,
      verifyOutput: "",
      error:
        conflictedFiles.length > 0
          ? `Merge conflict in ${conflictedFiles.join(", ")}`
          : err instanceof Error
            ? err.message
            : String(err),
    };
  }

  // 2. Run combined verification on the integrated tree!
  const harness = discoverRepoHarness(wt.worktreePath);
  const verifyCmd = input.verifyCmdOverride !== undefined ? input.verifyCmdOverride : harness.verifyCmd;
  let verifyOutput = "(no automated verify command detected; clean combined git merge)";

  if (verifyCmd) {
    try {
      const { stdout, stderr } = await execFileAsync("/bin/zsh", ["-c", verifyCmd], {
        cwd: wt.worktreePath,
        env,
        timeout: input.verifyTimeoutMs ?? 120_000,
        maxBuffer: 4 * 1024 * 1024,
      });
      verifyOutput = `${stdout}\n${stderr}`.trim().slice(-3000);
    } catch (err: unknown) {
      const e = err as { stdout?: string; stderr?: string; message?: string };
      const tail = `${e.stdout ?? ""}\n${e.stderr ?? ""}`.trim().slice(-2500);
      return {
        status: "verify_failed",
        integrationWorktree: wt.worktreePath,
        integrationBranch: wt.branch,
        headSha: runGitSync(wt.worktreePath, ["rev-parse", "HEAD"], input.augmentedPath),
        conflictedFiles: [],
        verifyOutput: tail || e.message || "Combined verify failed",
        error: `Combined verify failed after merging ${input.branchToMerge}: ${(tail || e.message || "").slice(0, 400)}`,
      };
    }
  }

  return {
    status: "green",
    integrationWorktree: wt.worktreePath,
    integrationBranch: wt.branch,
    headSha: runGitSync(wt.worktreePath, ["rev-parse", "HEAD"], input.augmentedPath),
    conflictedFiles: [],
    verifyOutput,
  };
}

export function buildCombinedPrBody(project: ProjectIntegration): { title: string; body: string } {
  const count = project.mergedBranches.length;
  const title =
    count === 1
      ? project.mergedBranches[0].title.slice(0, 72)
      : `feat(${project.repoName}): integrate ${count} concurrent Chief ideas`;

  const list = project.mergedBranches
    .map((b: MergedBranchRecord) => `- **${b.title}** (\`${b.branch}\`)`)
    .join("\n");

  const body = [
    `## Integrated Ideas (${count})`,
    list || "- (none)",
    "",
    `## Combined Verification (\`${project.integrationBranch}\` → \`${project.baseRef}\`)`,
    "```",
    (project.lastVerifyOutput ?? "Combined verify passed.").slice(0, 1500),
    "```",
  ].join("\n");

  return { title, body };
}
