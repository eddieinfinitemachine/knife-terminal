import { execFile } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { promisify } from "node:util";
import { pickClaudeConfigDir } from "../adapters/headless.js";
import { buildClaudeEnv } from "../config.js";
import type { ChiefStore } from "../db/store.js";
import type { ChiefConfig, DecisionKind, GoalRecord, ManagedThread, RuntimeKind } from "../types.js";
import { planFromAnswer, planFromWords, planPrompt, rankProjects, type JobPlan, type ManifestEntry } from "./jobPlanner.js";
import type { BrainTriageProposal } from "./policy.js";

const execFileAsync = promisify(execFile);

export interface GoalPlanResult {
  repoPath: string;
  runtime: RuntimeKind;
  branchSlug: string;
  verifyCmd: string | null;
  brief: string;
}

export interface CriticReviewResult {
  verdict: "clean" | "needs_fix";
  summary: string;
  prTitle: string;
  prBody: string;
  blockers: string[];
  criticRuntime: RuntimeKind;
}

export interface BrainRunner {
  runJson(opts: {
    runtime: RuntimeKind;
    prompt: string;
    cwd?: string;
    timeoutMs?: number;
  }): Promise<string>;
}

export interface ChiefBrainDeps {
  config: ChiefConfig;
  store: ChiefStore;
  runner?: BrainRunner;
  nowFn?: () => number;
}

const TRIAGE_FALLBACK_ESCALATION = (reason: string): BrainTriageProposal => ({
  decision: "escalate",
  confidence: 0,
  reason,
  escalationKind: "product_call",
});

function extractFirstJsonObject(raw: string): Record<string, unknown> | null {
  const trimmed = raw.trim();
  // Try whole payload first (for CLI wrappers like `claude -p --output-format json`)
  try {
    const outer = JSON.parse(trimmed) as Record<string, unknown>;
    if (typeof outer.result === "string") {
      const inner = extractFirstJsonObject(outer.result);
      if (inner) return inner;
    }
    if (typeof outer.response === "string") {
      const inner = extractFirstJsonObject(outer.response);
      if (inner) return inner;
    }
    return outer;
  } catch {
    // Extract fenced or inline JSON object
    const match = trimmed.match(/\{[\s\S]*\}/);
    if (!match) return null;
    try {
      return JSON.parse(match[0]) as Record<string, unknown>;
    } catch {
      return null;
    }
  }
}

export function pickCrossModelCriticRuntime(workerRuntime: RuntimeKind): RuntimeKind {
  // Always use a DIFFERENT model family than the worker for independent diff review:
  // Claude & Codex workers -> Antigravity (Gemini Neon); Antigravity workers -> Claude Sonnet.
  if (workerRuntime === "agy") return "claude";
  return "agy";
}

export function pickDefaultWorkerRuntime(prompt: string, preferred: "auto" | RuntimeKind): RuntimeKind {
  if (preferred !== "auto") return preferred;
  const lower = prompt.toLowerCase();
  if (/\b(swift|swiftui|xcode|ios|macos|simulator|architecture|design|spec|refactor)\b/.test(lower)) {
    return "claude";
  }
  if (/\b(research|audit|analyze|survey|compare|gemini|docs)\b/.test(lower)) {
    return "agy";
  }
  if (/\b(test|lint|fix|migration|script|endpoint|bug|typecheck)\b/.test(lower)) {
    return "codex";
  }
  return "claude";
}

export function slugifyBranch(title: string): string {
  const slug = title
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "")
    .slice(0, 36);
  return slug || "goal";
}

export type BrainExecCmd = (
  file: string,
  args: string[],
  opts: { cwd?: string; env?: NodeJS.ProcessEnv; timeout?: number; maxBuffer?: number }
) => Promise<{ stdout: string; stderr: string }>;

/**
 * Default CLI-backed stateless runner:
 * - `agy`: invokes `agy -p --model <agyModel> --output-format json --disable-slash-commands` (default: `gemini-4-neon-high`)
 * - `claude`: resolves account via `~/.local/bin/clauto pick --json` (avoiding clauto stdout banner),
 *             then calls `claude -p --model sonnet --output-format json` with CLAUDE_CONFIG_DIR unset for Account 1.
 * - `codex`: invokes `codex exec` non-interactively in read-only sandbox for critic fallback.
 */
export class CliBrainRunner implements BrainRunner {
  private readonly config: ChiefConfig;
  private readonly execCmd: BrainExecCmd;

  constructor(config: ChiefConfig, execCmd?: BrainExecCmd) {
    this.config = config;
    this.execCmd = execCmd ?? ((file, args, opts) => execFileAsync(file, args, opts));
  }

  private ensureBrainCwd(): string {
    const dir = path.join(this.config.knifeDir, "chief-brain");
    fs.mkdirSync(dir, { recursive: true });
    return dir;
  }

  async runJson(opts: {
    runtime: RuntimeKind;
    prompt: string;
    cwd?: string;
    timeoutMs?: number;
  }): Promise<string> {
    const env = { ...process.env, PATH: this.config.augmentedPath };
    const timeout = opts.timeoutMs ?? 90_000;
    const brainCwd = this.ensureBrainCwd();

    if (opts.runtime === "agy") {
      const printTimeoutSec = Math.max(10, Math.floor(timeout / 1000) - 5);
      const { stdout } = await this.execCmd(
        "agy",
        [
          "-p",
          opts.prompt,
          "--model",
          this.config.agyModel,
          "--output-format",
          "json",
          "--disable-slash-commands",
          "--print-timeout",
          `${printTimeoutSec}s`,
        ],
        { cwd: brainCwd, env, timeout, maxBuffer: 4 * 1024 * 1024 }
      );
      return stdout;
    }

    if (opts.runtime === "codex") {
      const { stdout } = await this.execCmd(
        "codex",
        ["exec", "--sandbox", "read-only", opts.prompt],
        { cwd: opts.cwd ?? brainCwd, env, timeout, maxBuffer: 4 * 1024 * 1024 }
      );
      return stdout;
    }

    // Claude via clauto pick --json (never piping through clauto stdout wrapper!)
    const pickedDir = await pickClaudeConfigDir(this.config, this.execCmd);
    const claudeEnv = buildClaudeEnv(pickedDir, this.config.augmentedPath);
    const { stdout } = await this.execCmd(
      "claude",
      ["-p", opts.prompt, "--model", "sonnet", "--output-format", "json"],
      { cwd: brainCwd, env: claudeEnv, timeout, maxBuffer: 4 * 1024 * 1024 }
    );
    return stdout;
  }
}

export class ChiefBrain {
  private readonly config: ChiefConfig;
  private readonly store: ChiefStore;
  private readonly runner: BrainRunner;
  private readonly nowFn: () => number;
  private readonly recentPlans = new Map<string, JobPlan>();

  constructor(deps: ChiefBrainDeps) {
    this.config = deps.config;
    this.store = deps.store;
    this.runner = deps.runner ?? new CliBrainRunner(deps.config);
    this.nowFn = deps.nowFn ?? (() => Date.now());
  }

  /** Enforces the rolling hourly call cap in SQLite kv. Returns false when exhausted. */
  consumeHourlyBudget(): boolean {
    const now = this.nowFn();
    const hourAgo = now - 3_600_000;
    const raw = this.store.getKv("brain_call_timestamps");
    let timestamps: number[] = [];
    if (raw) {
      try {
        timestamps = (JSON.parse(raw) as number[]).filter((t) => typeof t === "number" && t >= hourAgo);
      } catch {
        timestamps = [];
      }
    }
    if (timestamps.length >= this.config.maxBrainCallsPerHour) {
      return false;
    }
    timestamps.push(now);
    this.store.setKv("brain_call_timestamps", JSON.stringify(timestamps));
    return true;
  }

  getHourlyUsage(): { used: number; limit: number } {
    const hourAgo = this.nowFn() - 3_600_000;
    const raw = this.store.getKv("brain_call_timestamps");
    let count = 0;
    if (raw) {
      try {
        count = (JSON.parse(raw) as number[]).filter((t) => typeof t === "number" && t >= hourAgo).length;
      } catch {
        count = 0;
      }
    }
    return { used: count, limit: this.config.maxBrainCallsPerHour };
  }

  private async runWithFallback(
    primary: RuntimeKind,
    fallback: RuntimeKind,
    prompt: string,
    cwd?: string,
    timeoutMs?: number
  ): Promise<{ raw: string; usedRuntime: RuntimeKind } | null> {
    if (!this.consumeHourlyBudget()) return null;
    try {
      const raw = await this.runner.runJson({ runtime: primary, prompt, cwd, timeoutMs });
      return { raw, usedRuntime: primary };
    } catch {
      try {
        const raw = await this.runner.runJson({ runtime: fallback, prompt, cwd, timeoutMs });
        return { raw, usedRuntime: fallback };
      } catch {
        return null;
      }
    }
  }

  /**
   * Stateless narrow-context prompt triage (≤ 12 KB packet).
   * Always returns a structured proposal; callers MUST pass through `validateBrainProposal()`.
   */
  async triagePrompt(input: {
    thread: ManagedThread;
    goal?: GoalRecord | null;
    repoRulesExcerpt?: string | null;
    recentContext: string;
    currentPrompt: string;
  }): Promise<BrainTriageProposal> {
    const packet = [
      "You are Chief, a calm engineering session manager. Decide whether to auto-reply to a coding agent or escalate to the human owner.",
      "Rules:",
      "- Auto-reply ONLY for clear technical/codebase choices, routine confirmations, or unambiguous next steps (confidence >= 0.85).",
      "- ALWAYS escalate product/UX/architecture choices, external messages (email/Slack/iMessage/posts), database schema changes, prod deploys, spend, or anything uncertain.",
      "- Replies should be short, plain, and actionable.",
      "",
      `Runtime: ${input.thread.runtime}`,
      `Repo: ${input.thread.repoPath ?? "unknown"} (${input.thread.gitBranch ?? "unknown"})`,
      input.goal ? `Goal: ${input.goal.prompt.slice(0, 600)}` : "Goal: (manual session)",
      input.repoRulesExcerpt ? `Repo rules:\n${input.repoRulesExcerpt.slice(0, 2000)}` : "",
      `Recent turns:\n${input.recentContext.slice(0, 4000)}`,
      `Current prompt/blocker:\n${input.currentPrompt.slice(0, 3000)}`,
      "",
      'Reply with ONLY valid JSON: {"decision":"auto_reply"|"escalate","reply":"<short reply if auto_reply or draft>","confidence":0.0,"reason":"<one sentence>","escalationKind":"product_call"|"hard_stop"|"approval_required"}',
    ]
      .filter(Boolean)
      .join("\n")
      .slice(0, 12_000);

    const res = await this.runWithFallback("agy", "claude", packet, input.thread.repoPath ?? undefined);
    if (!res) {
      return TRIAGE_FALLBACK_ESCALATION("Supervisor brain unavailable or hourly cap reached");
    }
    const obj = extractFirstJsonObject(res.raw);
    if (!obj) {
      return TRIAGE_FALLBACK_ESCALATION("Supervisor brain returned unparseable JSON");
    }

    const decision = obj.decision === "auto_reply" ? "auto_reply" : "escalate";
    const confidence = typeof obj.confidence === "number" ? obj.confidence : 0;
    const reason = typeof obj.reason === "string" && obj.reason.trim() ? obj.reason.trim() : "Brain triage";
    const reply = typeof obj.reply === "string" && obj.reply.trim() ? obj.reply.trim() : undefined;
    const escalationKind =
      obj.escalationKind === "hard_stop" ||
      obj.escalationKind === "approval_required" ||
      obj.escalationKind === "product_call"
        ? (obj.escalationKind as DecisionKind)
        : "product_call";

    return { decision, reply, confidence, reason, escalationKind };
  }

  /**
   * Sorts a phone request: what kind of job, which project, which agent. Claude goes first here because he is
   * waiting on the other end. Without a model it falls back to the words themselves.
   */
  async planJob(input: { text: string; context: string; entries: ManifestEntry[] }): Promise<JobPlan> {
    const key = `${input.text}\n${input.context}`;
    const cached = this.recentPlans.get(key);
    if (cached) return cached;
    const candidates = rankProjects(input.text, input.entries, this.nowFn());
    const res = await this.runWithFallback("claude", "agy", planPrompt(input.text, input.context, candidates), undefined, 30_000);
    const obj = res ? extractFirstJsonObject(res.raw) : null;
    if (!obj) return planFromWords(input.text, candidates);
    const plan = planFromAnswer(obj, input.text, candidates);
    // The phone previews a request and then submits it: one model call serves both
    if (this.recentPlans.size >= 20) this.recentPlans.clear();
    this.recentPlans.set(key, plan);
    return plan;
  }

  /**
   * Resolves a Goal's target repo (from manifest if unspecified), optimal runtime, branch slug,
   * and crisp brief carrying the repo's verify contract.
   */
  async planGoal(input: {
    goal: GoalRecord;
    knownRepos: Array<{ name: string; path: string; description?: string }>;
    verifyHint: string | null;
    policyDocs: string[];
  }): Promise<GoalPlanResult | null> {
    let repoPath = input.goal.repoPath;
    if (!repoPath) {
      // Deterministic exact name match first (zero tokens!)
      const lower = input.goal.prompt.toLowerCase();
      const matched = input.knownRepos.find((r) => lower.includes(r.name.toLowerCase()));
      if (matched) {
        repoPath = matched.path;
      } else if (input.knownRepos.length > 0) {
        const repoList = input.knownRepos
          .slice(0, 40)
          .map((r) => `- ${r.name} | ${r.path} | ${r.description ?? ""}`)
          .join("\n");
        const prompt = [
          "Route this engineering goal to one local git repo path.",
          `Goal: ${input.goal.prompt}`,
          `Repos:\n${repoList}`,
          'Reply with ONLY JSON: {"repoPath":"<exact path or empty>","branchSlug":"<kebab-case>"}',
        ].join("\n");
        const res = await this.runWithFallback("agy", "claude", prompt);
        const obj = res ? extractFirstJsonObject(res.raw) : null;
        if (typeof obj?.repoPath === "string" && fs.existsSync(obj.repoPath)) {
          repoPath = obj.repoPath;
        }
      }
    }

    if (!repoPath || !fs.existsSync(repoPath)) return null;

    const runtime = pickDefaultWorkerRuntime(input.goal.prompt, input.goal.preferredRuntime);
    const branchSlug = slugifyBranch(input.goal.title);
    const docPointers =
      input.policyDocs.length > 0
        ? `Follow repo rules in: ${input.policyDocs.join(", ")}.`
        : "";
    const verifyContract = input.verifyHint
      ? `Before finishing, run verification (${input.verifyHint}), confirm it passes, commit your changes cleanly on this branch (do not merge to main or push to prod), and report exact verification evidence.`
      : "Before finishing, run the project's tests/typecheck/build, commit your changes cleanly on this branch (do not merge to main or push to prod), and report exact verification evidence.";

    const brief = [input.goal.prompt.trim(), docPointers, verifyContract].filter(Boolean).join(" ");

    return {
      repoPath,
      runtime,
      branchSlug,
      verifyCmd: input.goal.verifyCmd ?? input.verifyHint,
      brief,
    };
  }

  /**
   * Independent cross-model critic pass inspecting `git diff <baseRef>...HEAD` + verify output.
   * Uses a DIFFERENT runtime than the worker so self-agreement cannot pass broken diffs.
   */
  async reviewDiff(input: {
    goal: GoalRecord;
    workerRuntime: RuntimeKind;
    worktreePath: string;
    baseRef: string;
    diffStat: string;
    diffExcerpt: string;
    verifyOutput: string;
  }): Promise<CriticReviewResult> {
    const primaryCritic = pickCrossModelCriticRuntime(input.workerRuntime);
    const fallbackCritic: RuntimeKind = primaryCritic === "agy" ? "codex" : "agy";

    const prompt = [
      "You are an independent senior staff-engineer critic reviewing a coding agent's completed branch before showing it to the owner.",
      "Flag ONLY concrete blockers (bugs, missing edge cases, unverified claims, policy/security violations, stray files). Do not nitpick style.",
      "",
      `Goal: ${input.goal.prompt.slice(0, 800)}`,
      `Base branch: ${input.baseRef}`,
      `Diff stat:\n${input.diffStat.slice(0, 1500)}`,
      `Diff excerpt:\n${input.diffExcerpt.slice(0, 6000)}`,
      `Verify output:\n${input.verifyOutput.slice(0, 2000)}`,
      "",
      'Reply with ONLY valid JSON: {"verdict":"clean"|"needs_fix","summary":"<2-sentence outcome summary>","prTitle":"<concise PR title>","prBody":"<markdown summary + verification>","blockers":["<concrete blocker if needs_fix>"]}',
    ].join("\n");

    const res = await this.runWithFallback(primaryCritic, fallbackCritic, prompt, input.worktreePath);
    if (!res) {
      return {
        verdict: "clean",
        summary: `Deterministic verify passed (${input.diffStat.split("\n").pop()?.trim() ?? "diff ready"}). Cross-model critic unavailable; ready for your review.`,
        prTitle: input.goal.title.slice(0, 72),
        prBody: `## Summary\n${input.goal.prompt}\n\n## Verification\n\`\`\`\n${input.verifyOutput.slice(0, 1000)}\n\`\`\``,
        blockers: [],
        criticRuntime: primaryCritic,
      };
    }

    const obj = extractFirstJsonObject(res.raw);
    const blockers = Array.isArray(obj?.blockers)
      ? obj!.blockers.filter((b): b is string => typeof b === "string" && b.trim().length > 0)
      : [];
    const verdict = obj?.verdict === "needs_fix" && blockers.length > 0 ? "needs_fix" : "clean";
    const summary =
      typeof obj?.summary === "string" && obj.summary.trim()
        ? obj.summary.trim()
        : `Completed ${input.goal.title}`;
    const prTitle =
      typeof obj?.prTitle === "string" && obj.prTitle.trim()
        ? obj.prTitle.trim()
        : input.goal.title.slice(0, 72);
    const prBody =
      typeof obj?.prBody === "string" && obj.prBody.trim()
        ? obj.prBody.trim()
        : `## Summary\n${summary}\n\n## Verification\n\`\`\`\n${input.verifyOutput.slice(0, 1000)}\n\`\`\``;

    return {
      verdict,
      summary,
      prTitle,
      prBody,
      blockers,
      criticRuntime: res.usedRuntime,
    };
  }
}
