import { execFile } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { promisify } from "node:util";

const execFileAsync = promisify(execFile);

export interface RepoHarnessInfo {
  verifySkillPath: string | null;
  verifyCmd: string | null;
  policyDocs: string[];
}

export interface DeterministicVerifyResult {
  passed: boolean;
  reasons: string[];
  commitCount: number;
  diffStat: string;
  diffExcerpt: string;
  verifyOutput: string;
}

/**
 * Discovers repo-native verification harnesses & policy docs (Boris Cherny's #1 rule):
 * - `.claude/skills/verify/SKILL.md` or `.agents/skills/verify/SKILL.md`
 * - `CLAUDE.md`, `PRODUCT.md`, `SECURITY.md`, `AGENTS.md`
 * - Fallback test/typecheck commands in `package.json`, `Package.swift`, or `Makefile`.
 */
export function discoverRepoHarness(repoPath: string): RepoHarnessInfo {
  const skillCandidates = [
    path.join(repoPath, ".claude", "skills", "verify", "SKILL.md"),
    path.join(repoPath, ".agents", "skills", "verify", "SKILL.md"),
  ];
  const verifySkillPath = skillCandidates.find((p) => fs.existsSync(p)) ?? null;

  const docNames = ["CLAUDE.md", "PRODUCT.md", "SECURITY.md", "AGENTS.md"];
  const policyDocs = docNames.filter((name) => fs.existsSync(path.join(repoPath, name)));

  let verifyCmd: string | null = null;
  const pkgPath = path.join(repoPath, "package.json");
  if (fs.existsSync(pkgPath)) {
    try {
      const pkg = JSON.parse(fs.readFileSync(pkgPath, "utf8")) as {
        scripts?: Record<string, string>;
      };
      const scripts = pkg.scripts ?? {};
      const runner = fs.existsSync(path.join(repoPath, "pnpm-lock.yaml")) ? "pnpm" : "npm run";
      const steps: string[] = [];
      if (scripts.typecheck) steps.push(`${runner} typecheck`);
      if (scripts.test && !scripts.test.includes("no test specified")) {
        steps.push(runner === "pnpm" ? "pnpm test" : "npm test");
      }
      if (steps.length > 0) verifyCmd = steps.join(" && ");
    } catch {
      // Ignore malformed package.json
    }
  } else if (fs.existsSync(path.join(repoPath, "Package.swift"))) {
    verifyCmd = "swift test";
  }

  return { verifySkillPath, verifyCmd, policyDocs };
}

export function readRepoRulesExcerpt(repoPath: string | null, maxChars = 2000): string | null {
  if (!repoPath || !fs.existsSync(repoPath)) return null;
  const chunks: string[] = [];
  for (const doc of ["PRODUCT.md", "SECURITY.md", "CLAUDE.md"]) {
    const p = path.join(repoPath, doc);
    if (!fs.existsSync(p)) continue;
    try {
      const content = fs.readFileSync(p, "utf8").trim();
      if (content) chunks.push(`# ${doc}\n${content.slice(0, 800)}`);
    } catch {
      // Ignore unreadable file
    }
  }
  if (chunks.length === 0) return null;
  return chunks.join("\n\n").slice(0, maxChars);
}

/**
 * Runs deterministic completion checks on a Goal's isolated worktree before inviting the critic:
 * 1. Working tree must be clean (no uncommitted stray edits or untracked junk)
 * 2. At least one commit ahead of `baseRef` with a non-empty diff
 * 3. If `verifyCmd` is configured, executes it directly in the worktree and requires exit code 0
 */
export async function runDeterministicVerify(input: {
  worktreePath: string;
  baseRef: string;
  verifyCmd: string | null;
  augmentedPath: string;
  timeoutMs?: number;
}): Promise<DeterministicVerifyResult> {
  const env = { ...process.env, PATH: input.augmentedPath };
  const reasons: string[] = [];
  let commitCount = 0;
  let diffStat = "";
  let diffExcerpt = "";
  let verifyOutput = "";

  // 1. Clean working tree check
  try {
    const { stdout: statusOut } = await execFileAsync("git", ["status", "--porcelain"], {
      cwd: input.worktreePath,
      env,
      timeout: 5000,
    });
    if (statusOut.trim().length > 0) {
      reasons.push(`Working tree is dirty (uncommitted/untracked files):\n${statusOut.trim().slice(0, 600)}`);
    }
  } catch (err: unknown) {
    reasons.push(`git status failed: ${err instanceof Error ? err.message : String(err)}`);
  }

  // 2. Non-empty diff & commits ahead of baseRef
  try {
    const { stdout: countOut } = await execFileAsync(
      "git",
      ["rev-list", "--count", `${input.baseRef}..HEAD`],
      { cwd: input.worktreePath, env, timeout: 5000 }
    );
    commitCount = Number.parseInt(countOut.trim(), 10) || 0;
    if (commitCount === 0) {
      reasons.push(`No commits found ahead of ${input.baseRef}`);
    }

    const { stdout: statOut } = await execFileAsync(
      "git",
      ["diff", "--stat", `${input.baseRef}...HEAD`],
      { cwd: input.worktreePath, env, timeout: 5000 }
    );
    diffStat = statOut.trim();
    if (!diffStat) {
      reasons.push(`Diff against ${input.baseRef}...HEAD is empty`);
    }

    const { stdout: diffOut } = await execFileAsync(
      "git",
      ["diff", "--unified=2", `${input.baseRef}...HEAD`],
      { cwd: input.worktreePath, env, timeout: 10_000, maxBuffer: 4 * 1024 * 1024 }
    );
    diffExcerpt = diffOut.slice(0, 8000);
  } catch (err: unknown) {
    reasons.push(`git diff against ${input.baseRef} failed: ${err instanceof Error ? err.message : String(err)}`);
  }

  // 3. Programmatic verify command execution (when configured and git checks passed)
  if (reasons.length === 0 && input.verifyCmd) {
    try {
      const { stdout, stderr } = await execFileAsync("/bin/zsh", ["-c", input.verifyCmd], {
        cwd: input.worktreePath,
        env,
        timeout: input.timeoutMs ?? 120_000,
        maxBuffer: 4 * 1024 * 1024,
      });
      verifyOutput = `${stdout}\n${stderr}`.trim().slice(-3000);
    } catch (err: unknown) {
      const e = err as { stdout?: string; stderr?: string; message?: string };
      const tail = `${e.stdout ?? ""}\n${e.stderr ?? ""}`.trim().slice(-2000);
      verifyOutput = tail || e.message || "verify command failed";
      reasons.push(`Verification command failed (${input.verifyCmd}):\n${verifyOutput}`);
    }
  } else if (!input.verifyCmd) {
    verifyOutput = "(no automated verify_cmd configured; verified git diff & clean working tree)";
  }

  return {
    passed: reasons.length === 0,
    reasons,
    commitCount,
    diffStat,
    diffExcerpt,
    verifyOutput,
  };
}
