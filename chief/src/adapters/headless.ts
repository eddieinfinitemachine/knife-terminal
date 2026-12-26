import { execFile, spawn } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { promisify } from "node:util";
import { buildClaudeEnv } from "../config.js";
import type { ChiefConfig, GoalKind, RuntimeKind } from "../types.js";

/**
 * Runs one turn of a phone job without a Knife tab. The agent runs in its own process group with its output in
 * files, so a daemon restart neither kills it nor loses what it said.
 */
const execFileAsync = promisify(execFile);

export interface TurnSpec {
  runtime: RuntimeKind;
  kind: GoalKind;
  /** Claude: always set (we choose it). agy and Codex: null on the first turn, they choose it. */
  sessionId: string | null;
  resume: boolean;
  prompt: string;
  cwd: string;
  /** Claude only: JSON for --settings, holding the safety hook. */
  settings: string;
  agyModel: string;
  lastMessageFile: string;
}

export interface TurnCommand {
  file: string;
  args: string[];
  /** Null when the prompt travels as an argument. */
  stdin: string | null;
}

export interface TurnOutput {
  ok: boolean;
  text: string;
  sessionId: string | null;
}

/** Screen and browser tools: a click could send or buy anything, and nothing in the call says so. */
const POINTER_SERVERS = "mcp__computer-use,mcp__claude-in-chrome";
const QUESTION_TOOLS = "Bash,Read,Glob,Grep,WebFetch,WebSearch,ToolSearch";
/** Connectors and app control run outside Codex's sandbox, so they are off along with his own config. */
const CODEX_LOCKDOWN = ["--skip-git-repo-check", "--ignore-user-config"].concat(
  ["apps", "plugins", "browser_use", "browser_use_external", "computer_use"].flatMap((f) => ["--disable", f])
);

export function buildTurn(t: TurnSpec): TurnCommand {
  if (t.runtime === "codex") {
    const sandbox = t.kind === "code" ? "workspace-write" : "read-only";
    const common = ["--json", ...CODEX_LOCKDOWN, "-c", 'approval_policy="never"', "-o", t.lastMessageFile];
    return {
      file: "codex",
      args:
        t.resume && t.sessionId
          ? ["exec", "resume", t.sessionId, ...common, "-c", `sandbox_mode="${sandbox}"`, "-"]
          : ["exec", "-s", sandbox, ...common, "-"],
      stdin: t.prompt,
    };
  }
  if (t.runtime === "agy") {
    // His own settings pre-allow commands such as `gh` and `vercel --prod`; these replace them for this session
    const permissions =
      t.kind === "code"
        ? { allow: ["read_file(*)", "write_file(*)"], deny: ["mcp(*)", "command(git push)", "command(gh)", "command(vercel)"], ask: [] }
        : { allow: ["read_file(*)"], deny: ["command(*)", "mcp(*)", "write_file(*)"], ask: [] };
    return {
      file: "agy",
      args: [
        "-p", t.prompt,
        ...(t.resume && t.sessionId ? ["--conversation", t.sessionId] : []),
        "--mode", t.kind === "code" ? "accept-edits" : "plan",
        "--sandbox",
        "--settings", JSON.stringify({ permissions }),
        "--output-format", "json",
        "--disable-slash-commands",
        "--model", t.agyModel,
        "--print-timeout", t.kind === "code" ? "60m" : "10m",
      ],
      stdin: null,
    };
  }
  return {
    file: "claude",
    args: [
      "-p",
      ...(t.resume ? ["--resume", t.sessionId!] : ["--session-id", t.sessionId!]),
      "--output-format", "json",
      "--settings", t.settings,
      "--permission-mode", t.kind === "question" ? "dontAsk" : "auto",
      "--permission-prompts", "none",
      "--no-chrome",
      "--disallowedTools", POINTER_SERVERS,
      ...(t.kind === "question" ? ["--tools", QUESTION_TOOLS] : []),
    ],
    stdin: t.prompt,
  };
}

export function parseTurn(runtime: RuntimeKind, stdout: string, lastMessage: string, exitCode: number): TurnOutput {
  const fail = (sessionId: string | null = null): TurnOutput => ({ ok: false, text: "", sessionId });
  if (runtime === "codex") {
    const sessionId = /"thread_id":"([^"]+)"/.exec(stdout)?.[1] ?? null;
    const text = lastMessage.trim();
    return exitCode === 0 && text ? { ok: true, text, sessionId } : fail(sessionId);
  }
  let obj: Record<string, unknown> | null = null;
  for (const candidate of [stdout, ...stdout.split("\n").reverse()]) {
    try {
      const parsed = JSON.parse(candidate) as unknown;
      obj = (Array.isArray(parsed) ? parsed[parsed.length - 1] : parsed) as Record<string, unknown>;
      break;
    } catch {
      // A line of chatter before the JSON
    }
  }
  if (!obj || typeof obj !== "object") return fail();
  if (runtime === "agy") {
    const sessionId = typeof obj.conversation_id === "string" ? obj.conversation_id : null;
    const text = typeof obj.response === "string" ? obj.response.trim() : "";
    return exitCode === 0 && obj.status !== "ERROR" && text ? { ok: true, text, sessionId } : fail(sessionId);
  }
  const sessionId = typeof obj.session_id === "string" ? obj.session_id : null;
  const text = typeof obj.result === "string" ? obj.result.trim() : "";
  return { ok: exitCode === 0 && obj.is_error !== true && text !== "", text, sessionId };
}

/** The Claude account to use, from `clauto pick --json`. Null means Account 1, whose CLAUDE_CONFIG_DIR stays unset. */
export async function pickClaudeConfigDir(
  config: ChiefConfig,
  exec: (file: string, args: string[], opts: { env?: NodeJS.ProcessEnv; timeout?: number }) => Promise<{ stdout: string }> = execFileAsync
): Promise<string | null> {
  const clauto = path.join(config.homeDir, ".local", "bin", "clauto");
  if (!fs.existsSync(clauto)) return null;
  try {
    const { stdout } = await exec(clauto, ["pick", "--json"], {
      env: { ...process.env, PATH: config.augmentedPath },
      timeout: 4000,
    });
    return (JSON.parse(stdout) as { config_dir?: string | null }).config_dir ?? null;
  } catch {
    return null;
  }
}

/** A clean environment: nothing that makes the agent think it runs inside another agent or a Knife tab. */
export function headlessEnv(
  config: ChiefConfig,
  configDir: string | null,
  extra: Record<string, string>,
  baseEnv: NodeJS.ProcessEnv = process.env
): NodeJS.ProcessEnv {
  const env = buildClaudeEnv(configDir, config.augmentedPath, baseEnv);
  for (const k of Object.keys(env)) {
    if (/^(CLAUDECODE|CLAUDE_CODE_|KNIFE_TAB|ANTHROPIC_API_KEY|ANTHROPIC_AUTH_TOKEN)/.test(k)) delete env[k];
  }
  return { ...env, ...extra };
}

/** Starts a command whose stdout, stderr and exit code land in `<base>.out`, `.err` and `.exit`. */
export function startDetached(input: {
  base: string;
  command: TurnCommand;
  cwd: string;
  env: NodeJS.ProcessEnv;
}): number | null {
  fs.writeFileSync(`${input.base}.in`, input.command.stdin ?? "", { mode: 0o600 });
  const script = 'b="$1"; shift; "$@" < "$b.in" > "$b.out" 2> "$b.err"; echo $? > "$b.exit.tmp"; mv "$b.exit.tmp" "$b.exit"';
  const child = spawn("/bin/sh", ["-c", `umask 077; ${script}`, "chief-job", input.base, input.command.file, ...input.command.args], {
    cwd: input.cwd,
    env: input.env,
    detached: true,
    stdio: "ignore",
  });
  child.on("error", () => {
    // Reported by the missing .exit file
  });
  child.unref();
  return child.pid ?? null;
}

export function readTurnFiles(base: string): { exitCode: number; stdout: string } | null {
  try {
    const exitCode = Number.parseInt(fs.readFileSync(`${base}.exit`, "utf8").trim(), 10);
    let stdout = "";
    try {
      stdout = fs.readFileSync(`${base}.out`, "utf8");
    } catch {
      // Nothing was written
    }
    return { exitCode: Number.isFinite(exitCode) ? exitCode : 1, stdout };
  } catch {
    return null;
  }
}

/**
 * When the process started, so a reused pid is never mistaken for the job. Null: there is no such process.
 * Undefined: `ps` gave no answer, as on a very busy Mac, which says nothing about the process.
 */
export async function processStart(pid: number, ps = "/bin/ps"): Promise<string | null | undefined> {
  try {
    process.kill(pid, 0);
  } catch {
    return null;
  }
  try {
    const { stdout } = await execFileAsync(ps, ["-o", "lstart=", "-p", String(pid)], { timeout: 3000 });
    return stdout.trim() || null;
  } catch (e) {
    return (e as { code?: unknown }).code === 1 ? null : undefined; // 1 is how ps says "no such process"
  }
}

export function signalGroup(pid: number, signal: NodeJS.Signals): void {
  try {
    process.kill(-pid, signal);
  } catch {
    // Already gone
  }
}
