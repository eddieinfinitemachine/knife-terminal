import fs from "node:fs";
import net from "node:net";
import path from "node:path";
import type { GateAnswer, JobFile } from "./core/jobs.js";
import { classifyToolCall } from "./core/toolGate.js";

/**
 * `chief job …`: what a worker says to Chief, and the hook Claude Code runs before each of its tool calls.
 * There is deliberately no way to answer an approval from here.
 */
export const EXIT = { ok: 0, error: 1, usage: 2, declined: 3, waiting: 4 } as const;

const USAGE = `usage:
  chief job done    --job ID --text "…" [--link "title|url"]… [--image path]… [--failed]
  chief job ask     --job ID --text "…" [--choice "…"]…
  chief job approve --job ID --title "…" --kind send|deploy|spend|merge|delete|schema|other --exact-file path
  chief job note    --job ID --text "…"`;

class Unreachable extends Error {}

function callOnce(socketPath: string, method: string, params: Record<string, unknown>, timeoutMs: number): Promise<unknown> {
  return new Promise((resolve, reject) => {
    const sock = net.createConnection({ path: socketPath });
    let buf = "";
    const end = (err: Error | null, value?: unknown) => {
      clearTimeout(timer);
      sock.destroy();
      if (err) reject(err);
      else resolve(value);
    };
    const timer = setTimeout(() => end(new Unreachable("Chief did not answer")), timeoutMs);
    sock.setEncoding("utf8");
    sock.on("connect", () => sock.write(JSON.stringify({ id: 1, method, params }) + "\n"));
    sock.on("error", (e) => end(new Unreachable(e.message)));
    sock.on("close", () => end(new Unreachable("Chief closed the connection")));
    sock.on("data", (chunk: string) => {
      buf += chunk;
      const nl = buf.indexOf("\n");
      if (nl < 0) return;
      try {
        const res = JSON.parse(buf.slice(0, nl)) as { result?: unknown; error?: { message: string } };
        if (res.error) end(new Error(res.error.message));
        else end(null, res.result);
      } catch (err) {
        end(err as Error);
      }
    });
  });
}

/** Asks again while Chief restarts. Every request that waits is safe to repeat. */
async function call(socketPath: string, method: string, params: Record<string, unknown>, timeoutMs: number, patienceMs: number): Promise<unknown> {
  const giveUp = Date.now() + patienceMs;
  for (;;) {
    try {
      return await callOnce(socketPath, method, params, timeoutMs);
    } catch (err) {
      if (!(err instanceof Unreachable) || Date.now() >= giveUp) throw err;
      await new Promise((r) => setTimeout(r, 500));
    }
  }
}

function parseFlags(argv: string[]): { one: Record<string, string>; many: Record<string, string[]>; failed: boolean } {
  const one: Record<string, string> = {};
  const many: Record<string, string[]> = { link: [], image: [], choice: [] };
  let failed = false;
  for (let i = 0; i < argv.length; i++) {
    const m = /^--([a-z-]+)(?:=([\s\S]*))?$/.exec(argv[i]);
    if (!m) throw new Error(`Unexpected "${argv[i]}"`);
    if (m[1] === "failed") {
      failed = true;
      continue;
    }
    const value = m[2] ?? argv[++i];
    if (value === undefined) throw new Error(`--${m[1]} needs a value`);
    if (m[1] in many) many[m[1]].push(value);
    else one[m[1]] = value;
  }
  return { one, many, failed };
}

export async function runJobCommand(argv: string[], env: NodeJS.ProcessEnv = process.env): Promise<number> {
  const [sub, ...rest] = argv;
  if (sub === "hook") return runHook(rest);

  let flags: ReturnType<typeof parseFlags>;
  try {
    flags = parseFlags(rest);
  } catch (err) {
    console.error(`${(err as Error).message}\n${USAGE}`);
    return EXIT.usage;
  }
  const { one, many, failed } = flags;
  const jobId = one.job ?? env.CHIEF_JOB_ID;
  const token = env.CHIEF_JOB_TOKEN;
  const socket = env.CHIEF_SOCK;
  const text = one.text ?? "";
  if (!jobId || (sub === "approve" ? !one.title || !one["exact-file"] : !text) || !["done", "ask", "approve", "note"].includes(sub ?? "")) {
    console.error(USAGE);
    return EXIT.usage;
  }
  if (!token || !socket) {
    console.error("This command only works inside a job Chief started.");
    return EXIT.error;
  }

  const base = { jobId, token };
  try {
    if (sub === "note") {
      await call(socket, "job.note", { ...base, text }, 5000, 0);
      return EXIT.ok;
    }
    if (sub === "ask") {
      await call(socket, "job.ask", { ...base, text, choices: many.choice }, 5000, 30_000);
      console.log("Asked. End your turn now; his answer arrives as your next message.");
      return EXIT.ok;
    }
    if (sub === "done") {
      const images = many.image.map((p) => path.resolve(p));
      const missing = images.find((p) => !fs.existsSync(p));
      if (missing) {
        console.error(`There is no picture at ${missing}`);
        return EXIT.error;
      }
      const res = (await call(socket, "job.done", { ...base, text, links: many.link, images, failed }, 5000, 30_000)) as { ok: boolean; message?: string };
      if (!res.ok) console.error(res.message);
      return res.ok ? EXIT.ok : EXIT.error;
    }

    const exact = fs.readFileSync(one["exact-file"], "utf8");
    // By hand it waits for as long as it takes. Inside a job a tool call can't, so it says "not yet" and he wakes the job later.
    const limit = Number(env.CHIEF_JOB_WAIT_MS ?? 0);
    const giveUp = limit > 0 ? Date.now() + limit : Infinity;
    for (;;) {
      const waitMs = Math.max(0, Math.min(300_000, giveUp - Date.now()));
      const res = (await call(socket, "job.approve", { ...base, title: one.title, kind: one.kind ?? "other", exact, waitMs }, waitMs + 10_000, 60_000)) as {
        status: "approved" | "declined" | "waiting";
      };
      if (res.status === "approved") {
        console.log("Approved, once, for exactly this.");
        return EXIT.ok;
      }
      if (res.status === "declined") {
        console.log("Declined. Do not do it in any other way.");
        return EXIT.declined;
      }
      if (Date.now() >= giveUp) {
        console.log("Not answered yet. End your turn now; you will be woken with his answer.");
        return EXIT.waiting;
      }
    }
  } catch (err) {
    console.error((err as Error).message);
    return EXIT.error;
  }
}

// ─── The hook ───

interface HookInput {
  tool_name?: string;
  tool_input?: Record<string, unknown>;
  tool_use_id?: string;
  cwd?: string;
}

function decide(permissionDecision: "allow" | "deny", reason: string): void {
  process.stdout.write(
    JSON.stringify({
      hookSpecificOutput: { hookEventName: "PreToolUse", permissionDecision, permissionDecisionReason: reason },
    }) + "\n"
  );
}

/**
 * Exit 0 with a decision, or exit 0 in silence to leave the call to Claude's own permission rules.
 * Anything unexpected throws, and the caller turns that into a refusal.
 */
async function runHook(argv: string[]): Promise<number> {
  const job = JSON.parse(fs.readFileSync(argv[argv.indexOf("--file") + 1], "utf8")) as JobFile;
  const base = { jobId: job.jobId, token: job.token };
  if (argv.includes("--hello")) {
    await call(job.socketPath, "job.hello", base, 5000, 20_000);
    return EXIT.ok;
  }
  const hook = JSON.parse(fs.readFileSync(0, "utf8")) as HookInput;
  if (!hook.tool_name || !hook.cwd) throw new Error("Unreadable hook input");
  const input = hook.tool_input ?? {};
  const verdict = classifyToolCall(hook.tool_name, input, { ...job, cwd: hook.cwd });
  if (verdict.decision === "pass") {
    if (verdict.readOnly) decide("allow", "Reads only");
    return EXIT.ok;
  }
  if (verdict.decision === "deny") {
    decide("deny", verdict.reason ?? "Not allowed from a phone job");
    return EXIT.ok;
  }
  try {
    const answer = (await call(
      job.socketPath,
      "job.gate",
      { ...base, tool: hook.tool_name, input, cwd: hook.cwd, callId: hook.tool_use_id ?? "" },
      job.waitMs + 30_000,
      60_000
    )) as GateAnswer;
    decide(answer.decision === "allow" ? "allow" : "deny", answer.reason || "Approved");
  } catch (err) {
    decide("deny", `This needs Eddie's approval and Chief could not be asked (${(err as Error).message}). It was not run.`);
  }
  return EXIT.ok;
}
