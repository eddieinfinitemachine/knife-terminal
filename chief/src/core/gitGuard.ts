import { execFile, execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { promisify } from "node:util";
import type { ManagedThread } from "../types.js";

export interface RepoCheckoutInfo {
  topLevel: string;
  mainRepoPath: string;
  commonDir: string;
  projectKey: string;
  projectName: string;
  branch: string;
  headSha: string | null;
  baseRef: string;
  isWorktree: boolean;
}

/**
 * Matches Knife's `Repos.normalize(remote:)` in Prompts.swift:
 * `git@github.com:o/r.git`, `ssh://git@github.com:22/o/r`, `https://github.com/o/r/` -> `github.com/o/r`.
 */
export function normalizeGitRemote(remote: string): string | null {
  let r = remote.trim().toLowerCase();
  r = r.replace(/^[a-z][a-z0-9+.-]*:\/\//, "");
  r = r.replace(/^[^@/]+@/, "");
  if (/^[^/:]+:[0-9]+\//.test(r)) {
    r = r.replace(/^([^/:]+):[0-9]+\//, "$1/");
  } else if (/^[^/:]+:/.test(r)) {
    r = r.replace(/^([^/:]+):/, "$1/");
  }
  r = r.replace(/\/+$/, "");
  if (r.endsWith(".git")) r = r.slice(0, -4);
  r = r.replace(/\/+$/, "");
  return r || null;
}

export interface CheckoutCollision {
  checkoutPath: string;
  threads: ManagedThread[];
  /** Newer threads that should pause autopilot while the primary thread remains active */
  pausedThreads: ManagedThread[];
}

const execFileAsync = promisify(execFile);

function runGit(cwd: string, args: string[], augmentedPath?: string): string | null {
  try {
    return execFileSync("git", args, {
      cwd,
      encoding: "utf8",
      timeout: 3000,
      stdio: ["ignore", "pipe", "ignore"],
      env: augmentedPath ? { ...process.env, PATH: augmentedPath } : process.env,
    }).trim();
  } catch {
    return null;
  }
}

/** `git` without blocking the daemon: null when it fails. `--no-optional-locks`: a look must not get in an agent's way. */
export async function runGitAsync(cwd: string, args: string[], augmentedPath?: string): Promise<string | null> {
  try {
    const { stdout } = await execFileAsync("git", ["--no-optional-locks", ...args], {
      cwd,
      encoding: "utf8",
      timeout: 10_000,
      maxBuffer: 16 * 1024 * 1024,
      env: augmentedPath ? { ...process.env, PATH: augmentedPath } : process.env,
    });
    return stdout.trimEnd();
  } catch {
    return null;
  }
}

export function resolveRepoCheckout(cwd: string | null, augmentedPath?: string): RepoCheckoutInfo | null {
  const steps = inspectCheckout(cwd);
  let step = steps.next();
  while (!step.done) step = steps.next(runGit(cwd!, step.value, augmentedPath));
  return step.value;
}

/** The questions put to git, one at a time, so they can be asked with or without blocking. */
function* inspectCheckout(cwd: string | null): Generator<string[], RepoCheckoutInfo | null, string | null> {
  if (!cwd || !fs.existsSync(cwd)) return null;
  const topLevel = yield ["rev-parse", "--show-toplevel"];
  if (!topLevel) return null;

  const gitDir = yield ["rev-parse", "--git-dir"];
  const commonDirRaw = yield ["rev-parse", "--git-common-dir"];
  const commonDirAbs = commonDirRaw ? path.resolve(cwd, commonDirRaw) : path.join(topLevel, ".git");
  const gitDirAbs = gitDir ? path.resolve(cwd, gitDir) : commonDirAbs;
  const commonDir = fs.existsSync(commonDirAbs) ? fs.realpathSync(commonDirAbs) : commonDirAbs;
  const resolvedGitDir = fs.existsSync(gitDirAbs) ? fs.realpathSync(gitDirAbs) : gitDirAbs;
  const isWorktree = resolvedGitDir !== commonDir;

  const branch =
    (yield ["symbolic-ref", "--short", "HEAD"]) ||
    (yield ["rev-parse", "--short", "HEAD"]) ||
    "HEAD";
  const headSha = yield ["rev-parse", "HEAD"];

  const originHead = yield ["symbolic-ref", "--short", "refs/remotes/origin/HEAD"];
  const baseRef = originHead ? originHead.replace(/^origin\//, "") : branch;

  const realTop = fs.realpathSync(topLevel);
  const mainRepoPath = path.basename(commonDir) === ".git" ? path.dirname(commonDir) : realTop;
  const originUrl = yield ["remote", "get-url", "origin"];
  const normalizedRemote = originUrl ? normalizeGitRemote(originUrl) : null;
  const projectKey = normalizedRemote ?? mainRepoPath;
  const projectName = path.basename(projectKey);

  return {
    topLevel: realTop,
    mainRepoPath,
    commonDir,
    projectKey,
    projectName,
    branch,
    headSha,
    baseRef,
    isWorktree,
  };
}

/**
 * What each folder in use belongs to, looked up without blocking and kept for a few seconds. The tick asks this for
 * every session it sees; asked one `execFileSync` at a time it froze the daemon, and its socket, for seconds.
 */
export class CheckoutCache {
  private readonly known = new Map<string, { at: number; info: RepoCheckoutInfo | null }>();
  private readonly augmentedPath?: string;
  private readonly ttlMs: number;

  constructor(augmentedPath?: string, ttlMs = 30_000) {
    this.augmentedPath = augmentedPath;
    this.ttlMs = ttlMs;
  }

  get(cwd: string | null): RepoCheckoutInfo | null {
    return (cwd && this.known.get(cwd)?.info) || null;
  }

  /** Refreshes what is missing or old, a few folders at a time, and forgets folders nobody uses any more. */
  async load(cwds: Iterable<string | null>): Promise<void> {
    const wanted = new Set([...cwds].filter((c): c is string => Boolean(c)));
    for (const cwd of this.known.keys()) if (!wanted.has(cwd)) this.known.delete(cwd);
    const now = Date.now();
    const old = [...wanted].filter((c) => now - (this.known.get(c)?.at ?? -Infinity) >= this.ttlMs);
    const worker = async () => {
      for (let cwd = old.pop(); cwd !== undefined; cwd = old.pop()) {
        const steps = inspectCheckout(cwd);
        let step = steps.next();
        while (!step.done) step = steps.next(await runGitAsync(cwd, step.value, this.augmentedPath));
        this.known.set(cwd, { at: now, info: step.value });
      }
    };
    await Promise.all([worker(), worker(), worker(), worker()]);
  }
}

const ACTIVE_COLLISION_STATES = new Set(["working", "waiting_approval", "waiting_input", "stalled"]);

/**
 * Detects when 2+ active threads share the exact same git checkout directory
 * (distinct git worktrees have distinct `topLevel` paths and do NOT collide).
 */
export function detectCheckoutCollisions(
  threads: ManagedThread[],
  resolveFn: (cwd: string | null) => RepoCheckoutInfo | null = resolveRepoCheckout
): CheckoutCollision[] {
  const byCheckout = new Map<string, ManagedThread[]>();

  for (const t of threads) {
    if (!ACTIVE_COLLISION_STATES.has(t.state) || !t.repoPath) continue;
    const info = resolveFn(t.repoPath);
    if (!info) continue;
    const list = byCheckout.get(info.topLevel) ?? [];
    list.push(t);
    byCheckout.set(info.topLevel, list);
  }

  const collisions: CheckoutCollision[] = [];
  for (const [checkoutPath, group] of byCheckout.entries()) {
    if (group.length < 2) continue;
    // Keep the oldest/focused thread primary; flag newer threads for pause
    const sorted = [...group].sort((a, b) => {
      if (a.isFocused !== b.isFocused) return a.isFocused ? -1 : 1;
      return a.lastChangeAt - b.lastChangeAt;
    });
    collisions.push({
      checkoutPath,
      threads: sorted,
      pausedThreads: sorted.slice(1),
    });
  }
  return collisions;
}

export interface AllocatedWorktree {
  repoPath: string;
  worktreePath: string;
  branch: string;
  baseRef: string;
}

/**
 * Always allocates a fresh isolated git worktree under `~/Code/.worktrees/<repo>-chief-<slug>`
 * on branch `chief/<slug>` off the repo's current default/base branch (`baseRef`).
 * Copies `.vercel/` metadata when present (never symlinks `node_modules`).
 */
export function allocateGoalWorktree(input: {
  repoPath: string;
  slug: string;
  worktreesDir: string;
  augmentedPath?: string;
}): AllocatedWorktree {
  const info = resolveRepoCheckout(input.repoPath, input.augmentedPath);
  if (!info) {
    throw new Error(`Not a git repository: ${input.repoPath}`);
  }

  fs.mkdirSync(input.worktreesDir, { recursive: true });
  const repoName = path.basename(info.topLevel);
  const safeSlug = input.slug.replace(/[^a-z0-9-]/gi, "-").replace(/^-+|-+$/g, "").slice(0, 32) || "goal";
  const suffix = Math.random().toString(36).slice(2, 6);
  const dirName = `${repoName}-chief-${safeSlug}-${suffix}`;
  const worktreePath = path.join(input.worktreesDir, dirName);
  const branch = `chief/${safeSlug}-${suffix}`;

  execFileSync("git", ["worktree", "add", "-b", branch, worktreePath, info.baseRef], {
    cwd: info.topLevel,
    stdio: ["ignore", "pipe", "pipe"],
    timeout: 15_000,
    env: input.augmentedPath ? { ...process.env, PATH: input.augmentedPath } : process.env,
  });

  // Preserve Vercel project link in fresh worktree (lesson 2026-10-02)
  const vercelSrc = path.join(info.topLevel, ".vercel");
  if (fs.existsSync(vercelSrc)) {
    try {
      fs.cpSync(vercelSrc, path.join(worktreePath, ".vercel"), { recursive: true });
    } catch {
      // Non-fatal
    }
  }

  return {
    repoPath: info.topLevel,
    worktreePath: fs.realpathSync(worktreePath),
    branch,
    baseRef: info.baseRef,
  };
}

/**
 * Safely removes a clean worktree (never deletes symlinked node_modules targets,
 * refuses to remove dirty worktrees unless `force` is explicitly false-checked).
 */
export function removeCleanWorktree(input: {
  repoPath: string;
  worktreePath: string;
  augmentedPath?: string;
}): { removed: boolean; reason: string } {
  if (!fs.existsSync(input.worktreePath)) {
    return { removed: true, reason: "Already removed" };
  }

  const status = runGit(input.worktreePath, ["status", "--porcelain"], input.augmentedPath);
  if (status && status.length > 0) {
    return { removed: false, reason: "Refused to remove dirty worktree" };
  }

  // Guard against symlinked node_modules (lesson 2026-09-29)
  const nm = path.join(input.worktreePath, "node_modules");
  try {
    if (fs.lstatSync(nm).isSymbolicLink()) {
      fs.unlinkSync(nm);
    }
  } catch {
    // No node_modules symlink
  }

  try {
    execFileSync("git", ["worktree", "remove", input.worktreePath], {
      cwd: input.repoPath,
      stdio: ["ignore", "pipe", "pipe"],
      timeout: 15_000,
      env: input.augmentedPath ? { ...process.env, PATH: input.augmentedPath } : process.env,
    });
    return { removed: true, reason: "Worktree removed cleanly" };
  } catch (err: unknown) {
    return {
      removed: false,
      reason: err instanceof Error ? err.message : String(err),
    };
  }
}
