import { execFile, execFileSync } from "node:child_process";
import fs from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { afterAll, afterEach, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";
import type { RuntimeAdapter } from "../adapters/adapter.js";
import { loadConfig } from "../config.js";
import { ChiefBrain } from "../core/brain.js";
import type { JobMessage } from "../core/jobs.js";
import { ChiefOrchestrator } from "../core/orchestrator.js";
import { ChiefStore } from "../db/store.js";
import type { KnifeClient } from "../ipc/knifeClient.js";
import { ChiefIpcServer } from "../ipc/server.js";
import type { JobEvent, ObservedThread, OperatingMode } from "../types.js";

/**
 * The phone-job service end to end: a real socket, the real `chief job` command and hook, real git worktrees and
 * detached processes. Only the agent is fake: a script that takes Claude's arguments, runs its tool calls through
 * the hook the way Claude Code does, and answers in Claude's JSON.
 */
const FAKE_CLAUDE = `#!/usr/bin/env node
const fs = require("fs"), path = require("path"), { spawnSync } = require("child_process");
const args = process.argv.slice(2), arg = (n) => { const i = args.indexOf(n); return i < 0 ? null : args[i + 1]; };
const home = process.env.FAKE_HOME, sid = arg("--resume") || arg("--session-id"), prompt = fs.readFileSync(0, "utf8");
fs.appendFileSync(home + "/calls.jsonl", JSON.stringify({ args, prompt, cwd: process.cwd(), job: process.env.CHIEF_JOB_ID || null }) + "\\n");
const known = path.join(process.env.HOME_CLAUDE, "projects", "p"); fs.mkdirSync(known, { recursive: true });
const file = path.join(known, sid + ".jsonl");
if (arg("--resume") && !fs.existsSync(file)) { console.error("No conversation found"); process.exit(1); }
fs.appendFileSync(file, "x\\n");
const hook = JSON.parse(arg("--settings")).hooks.PreToolUse[0].hooks[0].command;
let result = "ok";
const steps = JSON.parse(fs.readFileSync(home + "/script.json", "utf8"));
const step = steps.shift() || { say: "Nothing scripted." };
fs.writeFileSync(home + "/script.json", JSON.stringify(steps));
const log = [];
for (const [i, command] of (step.run || []).entries()) {
  const h = spawnSync("/bin/sh", ["-c", hook], { input: JSON.stringify({ tool_name: "Bash", tool_input: { command }, tool_use_id: "t" + Date.now() + i, cwd: process.cwd() }), encoding: "utf8" });
  const out = h.stdout ? JSON.parse(h.stdout).hookSpecificOutput : null;
  if (h.status !== 0 || (out && out.permissionDecision === "deny")) { log.push("DENIED " + (out ? out.permissionDecisionReason : h.stderr)); continue; }
  const r = spawnSync("/bin/sh", ["-c", command], { encoding: "utf8" });
  log.push("RAN " + r.status + " " + r.stdout + r.stderr);
}
fs.appendFileSync(home + "/log.jsonl", JSON.stringify(log) + "\\n");
if (step.wait) { const until = Date.now() + step.wait; while (Date.now() < until && !fs.existsSync(home + "/go")) spawnSync("sleep", ["0.05"]); }
if (step.crash) process.kill(process.ppid, "SIGKILL"), process.exit(1);
console.log(JSON.stringify({ type: "result", is_error: false, result: step.say || "ok", session_id: sid }));
`;

vi.setConfig({ testTimeout: 30_000 });

let built: string;
beforeAll(() => {
  built = fs.mkdtempSync(path.join(os.tmpdir(), "chief-built-"));
  fs.writeFileSync(path.join(built, "package.json"), '{"type":"module"}');
  execFileSync(process.execPath, ["node_modules/typescript/bin/tsc", "-p", "tsconfig.json", "--outDir", path.join(built, "dist"), "--sourceMap", "false"]);
}, 60_000);
afterAll(() => fs.rmSync(built, { recursive: true, force: true }));

type Step = { say?: string; run?: string[]; wait?: number; crash?: boolean };

interface World {
  dir: string;
  store: ChiefStore;
  orch: ChiefOrchestrator;
  observed: ObservedThread[];
  typed: Array<{ tab: number; text: string }>;
  opened: Array<Record<string, unknown>>;
  closed: number[];
  tabs: Array<{ id: number; cwd: string }>;
  plan: Record<string, unknown>;
  brainCalls: string[];
  clock: { skew: number };
  rpc: (method: string, params?: Record<string, unknown>) => Promise<any>;
  script: (...steps: Step[]) => void;
  events: (type?: string) => JobEvent[];
  until: (type: string, n?: number) => Promise<JobEvent>;
  calls: () => Array<{ args: string[]; prompt: string; cwd: string }>;
  log: () => string[][];
  restart: () => Promise<void>;
  message: (e: JobEvent) => JobMessage;
}

let w: World;
let cleanup: Array<() => Promise<void> | void> = [];

const git = (cwd: string, ...args: string[]) =>
  execFileSync("git", ["-c", "user.name=T", "-c", "user.email=t@example.com", ...args], { cwd, encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] }).trim();

function repo(dir: string, name: string): string {
  const p = path.join(dir, "code", name);
  fs.mkdirSync(p, { recursive: true });
  fs.writeFileSync(path.join(p, "README.md"), `# ${name}\n`);
  git(p, "init", "-b", "main");
  git(p, "add", ".");
  git(p, "commit", "-m", "first");
  return fs.realpathSync(p);
}

async function makeWorld(opts: { mode?: OperatingMode; waitMs?: number } = {}): Promise<World> {
  const dir = fs.realpathSync(fs.mkdtempSync(path.join("/tmp", "chief-jobs-")));
  const knifeDir = path.join(dir, ".knife");
  const bin = path.join(dir, "bin");
  fs.mkdirSync(knifeDir, { recursive: true });
  fs.mkdirSync(bin);
  fs.writeFileSync(path.join(bin, "claude"), FAKE_CLAUDE, { mode: 0o755 });
  // `ps` as it is, or giving no answer while the file "busy" is there
  fs.writeFileSync(path.join(bin, "ps"), `#!/bin/sh\n[ -e ${dir}/busy ] && exit 142\nexec /bin/ps "$@"\n`, { mode: 0o755 });
  fs.writeFileSync(path.join(dir, "script.json"), "[]");
  process.env.FAKE_HOME = dir;
  process.env.HOME_CLAUDE = path.join(dir, ".claude");
  const config = loadConfig({
    homeDir: dir,
    knifeDir,
    socketPath: path.join(dir, "c.sock"),
    worktreesDir: path.join(dir, "wt"),
    augmentedPath: `${bin}:${path.dirname(process.execPath)}:/usr/bin:/bin`,
    pollIntervalMs: 60_000,
  });
  const world = {
    dir, observed: [], typed: [], opened: [], closed: [], tabs: [], brainCalls: [], clock: { skew: 0 },
    plan: { kind: "question", project: 0, confidence: 0.9, title: "A question" },
  } as unknown as World;

  let nextTab = 900;
  const knife = {
    listTabs: async () => ({ connected: true, tabs: world.tabs }),
    getFocused: async () => ({ tabId: null, appActive: false }),
    readTab: async () => "❯ ",
    keyTab: async () => true,
    typeTab: async (tab: number, text: string) => (world.typed.push({ tab, text }), true),
    closeTab: async (id: number) => (world.closed.push(id), (world.tabs = world.tabs.filter((t) => t.id !== id)), true),
    focusTab: async () => true,
    openAgent: async (p: { dir: string }) => {
      world.opened.push(p as unknown as Record<string, unknown>);
      const id = nextTab++;
      world.tabs.push({ id, cwd: p.dir });
      // Claude Code runs the SessionStart hook as it opens
      const settings = JSON.parse(fs.readFileSync(path.join(p.dir, ".claude", "settings.local.json"), "utf8"));
      const hello = settings.hooks.SessionStart[0].hooks[0].command as string;
      setTimeout(() => {
        const [file, ...args] = ["/bin/sh", "-c", hello];
        execFile(file, args);
      }, 0);
      return id;
    },
  } as unknown as KnifeClient;
  const adapter: RuntimeAdapter = { nodeId: "local", runtime: "claude", observe: async () => world.observed };

  let server: ChiefIpcServer;
  const boot = async () => {
    world.store = new ChiefStore(config.dbPath);
    const brain = new ChiefBrain({
      config,
      store: world.store,
      runner: {
        runJson: async ({ prompt }) => {
          world.brainCalls.push(prompt);
          if (prompt.startsWith("You are an independent senior"))
            return JSON.stringify({ verdict: "clean", summary: "The button now says Send.", prTitle: "t", prBody: "b", blockers: [] });
          return JSON.stringify(world.plan);
        },
      },
    });
    const orch = new ChiefOrchestrator({
      config, store: world.store, knife, adapters: [adapter], brain, spawnPollMs: 20, spawnMaxPolls: 200,
      nowFn: () => Date.now() + world.clock.skew,
      jobs: { cli: [process.execPath, path.join(built, "dist", "cli.js")], pollMs: 40, waitMs: opts.waitMs ?? 20_000, ps: path.join(bin, "ps") },
    });
    world.orch = orch;
    server = new ChiefIpcServer(config.socketPath, (m, p) => orch.handleRpc(m, p));
    await server.start();
    await orch.jobs.start();
  };
  const halt = async () => {
    world.orch.stop();
    await server.stop();
    await world.orch.jobs.settle().catch(() => {});
    world.store.close();
  };

  world.rpc = (method, params = {}) =>
    new Promise((resolve, reject) => {
      const s = net.createConnection(config.socketPath);
      let buf = "";
      s.setEncoding("utf8");
      s.on("error", reject);
      s.on("connect", () => s.write(JSON.stringify({ id: 1, method, params }) + "\n"));
      s.on("data", (c) => {
        buf += c;
        if (!buf.includes("\n")) return;
        s.destroy();
        const r = JSON.parse(buf);
        if (r.error) reject(new Error(r.error.message));
        else resolve(r.result);
      });
    });
  world.script = (...steps) => fs.writeFileSync(path.join(dir, "script.json"), JSON.stringify(steps));
  world.events = (type) => world.store.listJobEvents(0, 500).filter((e) => !type || e.type === type);
  world.until = async (type, n = 1) => {
    for (let i = 0; i < 160; i++) {
      const found = world.events(type);
      if (found.length >= n) return found[n - 1];
      await new Promise((r) => setTimeout(r, 25));
    }
    throw new Error(`No ${type} #${n}. Events: ${JSON.stringify(world.events(), null, 1)}\nLog: ${JSON.stringify(world.log())}`);
  };
  const lines = (f: string) => (fs.existsSync(path.join(dir, f)) ? fs.readFileSync(path.join(dir, f), "utf8").trim().split("\n").map((l) => JSON.parse(l)) : []);
  world.calls = () => lines("calls.jsonl");
  world.log = () => lines("log.jsonl");
  world.message = (e) => JSON.parse(world.store.getKv(`msg:${e.goalId}:${e.payload.messageId}`)!);
  world.restart = async () => {
    await halt();
    await boot();
  };

  await boot();
  world.store.setMode(opts.mode ?? "jobs");
  cleanup.push(async () => {
    await halt();
    fs.rmSync(dir, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
  });
  return world;
}

const submit = (text: string, extra: Record<string, unknown> = {}) =>
  w.rpc("job.submit", { requestId: `r-${Math.random()}`, conversationId: "c1", text, ...extra });

const tabThread = (cwd: string, over: Partial<ObservedThread> = {}): ObservedThread => ({
  nodeId: "local", runtime: "claude", host: "knife-tab", nativeId: "sess-1", claudeConfigDir: null, knifeTabId: w.tabs.at(-1)!.id,
  repoPath: cwd, gitBranch: null, title: "worker", state: "working", lastSummary: null, updatedAt: Date.now(), ...over,
});

beforeEach(() => {
  cleanup = [];
});
afterEach(async () => {
  for (const c of cleanup) await c();
});

describe("questions and errands", () => {
  it("answers a question, then a follow-up in the same session", async () => {
    w = await makeWorld();
    w.script({ say: "It is **391**." }, { say: "That makes 392." });
    const res = await submit("what is 17 times 23");
    expect(res).toEqual({ goalId: expect.stringMatching(/^goal_/), duplicate: false });
    const result = await w.until("result");
    expect(w.events().map((e) => e.type)).toEqual(["started", "result"]);
    expect(w.events("started")[0].payload).toEqual({ projectName: null, projectPath: null, runtime: "claude", kind: "question", title: "A question" });
    expect(result).toMatchObject({ conversationId: "c1", goalId: res.goalId, payload: { text: "It is 391.", links: [], images: [], ok: true } });

    const again = await submit("add one to that");
    expect(again.goalId).toBe(res.goalId);
    expect((await w.until("result", 2)).payload.text).toBe("That makes 392.");
    const [first, second] = w.calls();
    expect(second.args[second.args.indexOf("--resume") + 1]).toBe(first.args[first.args.indexOf("--session-id") + 1]);
    expect(second.prompt).toContain("add one to that");
    expect(first.args.join(" ")).toContain("--permission-mode dontAsk --permission-prompts none");
    expect(first.args[first.args.indexOf("--tools") + 1]).not.toMatch(/Edit|Write|Agent/);
  });

  it("keeps a question read-only in the hook, whatever the model tries", async () => {
    w = await makeWorld();
    w.script({ run: ["touch made.txt", "ls"], say: "Done." });
    await submit("what is here");
    await w.until("result");
    expect(w.log()[0][0]).toMatch(/^DENIED This is a question/);
    expect(w.log()[0][1]).toMatch(/^RAN 0/);
    expect(fs.existsSync(path.join(w.dir, "made.txt"))).toBe(false);
  });

  it("runs an errand in its folder on Claude, even when another agent is named, and queues what he says meanwhile", async () => {
    w = await makeWorld();
    const folder = path.join(w.dir, "stuff");
    fs.mkdirSync(folder);
    w.plan = { kind: "errand", project: 0, confidence: 0.9, title: "Tidy" };
    w.script({ wait: 5000, say: "Tidied it." }, { say: "And named it." });
    await submit("use codex to tidy this folder", { projectPath: folder });
    expect((await w.until("started")).payload).toMatchObject({ runtime: "claude", kind: "errand", projectPath: folder });
    while (w.calls().length === 0) await new Promise((r) => setTimeout(r, 20));
    await submit("and name it nicely");
    expect(w.calls()).toHaveLength(1);
    fs.writeFileSync(path.join(w.dir, "go"), "");
    await w.until("result", 2);
    expect(w.calls().map((c) => c.cwd)).toEqual([folder, folder]);
    expect(w.calls()[1].prompt).toContain("and name it nicely");
    expect((await w.until("progress")).payload.text).toMatch(/Claude is doing this one/);
  });

  it("lets a worker report, ask and note through `chief job`, only with its own token", async () => {
    w = await makeWorld();
    const chief = path.join(w.dir, ".knife/phone-jobs/bin/chief");
    w.plan = { kind: "errand", project: 0, confidence: 0.9, title: "Trip" };
    w.script(
      { run: [`${chief} job note --job $CHIEF_JOB_ID --text "Looking at flights"`, `${chief} job ask --job $CHIEF_JOB_ID --text "Morning or evening?" --choice Morning --choice Evening`] },
      {
        run: [
          `${chief} job done --job $CHIEF_JOB_ID --text "Saved to /Users/x/y/z.txt at abc1234. One. Two. Three."`,
          `${chief} job done --job $CHIEF_JOB_ID --text "Your evening flight is saved." --link "Flight|https://example.com/f"`,
        ],
        say: "long internal chatter that must not be shown",
      }
    );
    const { goalId } = await submit("find me a flight");
    const q = await w.until("question");
    expect(q.payload).toEqual({ messageId: expect.any(String), text: "Morning or evening?", choices: ["Morning", "Evening"] });
    expect(w.events("progress")[0].payload).toEqual({ text: "Looking at flights." });
    await w.rpc("job.answer", { conversationId: "c1", messageId: q.payload.messageId, choice: "Evening" });
    const r = await w.until("result");
    expect(r.payload).toEqual({ text: "Your evening flight is saved.", links: [{ title: "Flight", url: "https://example.com/f" }], images: [], ok: true });
    expect(w.log()[1][0]).toMatch(/^RAN 1 .*Say it again/s);
    expect(w.calls()[1].prompt).toContain('"Morning or evening?": Evening');

    for (const method of ["job.done", "job.ask", "job.note", "job.approve", "job.gate"])
      await expect(w.rpc(method, { jobId: goalId, token: "0".repeat(48), text: "x", title: "x", exact: "x", tool: "Bash", cwd: "/" })).rejects.toThrow(/token/);
    const other = await w.rpc("job.submit", { requestId: "other", conversationId: "c2", text: "what time is it" });
    const token = JSON.parse(w.store.getKv(`job:${other.goalId}`)!).token;
    await expect(w.rpc("job.done", { jobId: goalId, token, text: "x" })).rejects.toThrow(/token/);
  });
});

describe("the safety gate", () => {
  const sendStub = () => {
    const folder = path.join(w.dir, "stuff");
    fs.mkdirSync(folder, { recursive: true });
    fs.writeFileSync(path.join(folder, "send.mjs"), `import fs from "node:fs"; fs.appendFileSync("sent.txt", process.argv.slice(2).join(" ") + "\\n");`);
    fs.writeFileSync(path.join(folder, "letter.txt"), "Hello Joe.\n");
    w.plan = { kind: "errand", project: 0, confidence: 0.9, title: "Mail Joe" };
    return folder;
  };
  const sent = (folder: string) => (fs.existsSync(path.join(folder, "sent.txt")) ? fs.readFileSync(path.join(folder, "sent.txt"), "utf8").trim().split("\n") : []);
  const cmd = "node send.mjs me@x.com joe@x.com Hi letter.txt";

  it("holds a send, shows it word for word, and lets that exact call through once", async () => {
    w = await makeWorld();
    const folder = sendStub();
    w.script({ run: [cmd, cmd], say: "Sent." });
    await submit("mail Joe", { projectPath: folder });
    const a = await w.until("approval");
    expect(a.payload).toEqual({ messageId: expect.any(String), title: "Send this message?", exact: `${cmd}\n\nletter.txt:\nHello Joe.`, actionKind: "send" });
    expect(sent(folder)).toEqual([]);

    const answer = (extra: Record<string, unknown>) => w.rpc("job.answer", { conversationId: "c1", messageId: a.payload.messageId, ...extra });
    await expect(answer({ text: "yes" })).rejects.toThrow(/true or false/);
    await expect(answer({ choice: "Approve" })).rejects.toThrow(/true or false/);
    await expect(answer({ approved: "true" })).rejects.toThrow(/true or false/);
    await expect(w.rpc("job.answer", { conversationId: "nope", messageId: a.payload.messageId, approved: true })).rejects.toThrow();
    expect(await answer({ approved: true })).toEqual({ ok: true });
    expect(await answer({ approved: true })).toEqual({ ok: true });

    // The same command a second time is a new send, so it asks again
    const second = await w.until("approval", 2);
    expect(sent(folder)).toHaveLength(1);
    await w.rpc("job.answer", { conversationId: "c1", messageId: second.payload.messageId, approved: false });
    await w.until("result");
    expect(sent(folder)).toHaveLength(1);
    expect(w.log()[0][1]).toMatch(/^DENIED He declined/);
  });

  it("asks again when the letter changes while he decides", async () => {
    w = await makeWorld();
    const folder = sendStub();
    w.script({ run: [cmd], say: "Sent." });
    await submit("mail Joe", { projectPath: folder });
    const a = await w.until("approval");
    fs.writeFileSync(path.join(folder, "letter.txt"), "Goodbye Joe.\n");
    await w.rpc("job.answer", { conversationId: "c1", messageId: a.payload.messageId, approved: true });
    const b = await w.until("approval", 2);
    expect(b.payload.exact).toContain("Goodbye Joe.");
    expect(sent(folder)).toEqual([]);
    await w.rpc("job.answer", { conversationId: "c1", messageId: b.payload.messageId, approved: true });
    await w.until("result");
    expect(sent(folder)).toHaveLength(1);
  });

  it("ends the turn when he takes long, and wakes the same session once he approves", async () => {
    w = await makeWorld({ waitMs: 300 });
    const folder = sendStub();
    w.script({ run: [cmd], say: "Waiting for approval." }, { run: [cmd], say: "Sent it to Joe." });
    await submit("mail Joe", { projectPath: folder });
    const a = await w.until("approval");
    while (w.store.getGoal(a.goalId!)!.status !== "needs_you") await new Promise((r) => setTimeout(r, 20));
    expect(w.log()[0][0]).toMatch(/^DENIED He has not answered yet/);
    expect(w.events("result")).toEqual([]);
    await w.restart();
    await w.rpc("job.answer", { conversationId: "c1", messageId: a.payload.messageId, approved: true });
    expect((await w.until("result")).payload).toMatchObject({ text: "Sent it to Joe.", ok: true });
    expect(sent(folder)).toHaveLength(1);
    expect(w.events("approval")).toHaveLength(1);
  });

  it("refuses when Chief cannot be reached or the hook itself breaks", async () => {
    w = await makeWorld();
    w.script({ say: "ok" });
    const { goalId } = await submit("what time is it");
    await w.until("result");
    const settings = JSON.parse(w.calls()[0].args[w.calls()[0].args.indexOf("--settings") + 1]);
    expect(settings.disableAllHooks).toBe(false);
    const { command, timeout } = settings.hooks.PreToolUse[0].hooks[0];
    expect(timeout * 1000).toBeGreaterThan(20_000 + 60_000);
    // Not the sync version: the daemon lives in this process and has to be able to answer
    const run = (input: string, c = command) =>
      new Promise<{ code: number; out: string }>((resolve) => {
        const p = execFile("/bin/sh", ["-c", c], (e, out) => resolve({ code: e ? Number(e.code) : 0, out }));
        p.stdin!.end(input);
      });
    expect((await run("not json")).code).toBe(2);
    expect((await run("{}", command.replace("job.json", "missing.json"))).code).toBe(2);
    const file = path.join(w.dir, ".knife/phone-jobs", goalId, "job.json");
    const job = JSON.parse(fs.readFileSync(file, "utf8"));
    expect(fs.statSync(file).mode & 0o077).toBe(0);
    fs.writeFileSync(file, JSON.stringify({ ...job, kind: "errand", token: "wrong" }));
    const res = await run(JSON.stringify({ tool_name: "mcp__claude_ai_Gmail__send_message", tool_input: { to: "a" }, tool_use_id: "1", cwd: w.dir }));
    expect(JSON.parse(res.out).hookSpecificOutput).toMatchObject({ permissionDecision: "deny" });
  });

  it("blocks `chief job approve` until answered: 0 approved, 3 declined, 4 not yet; and that approval covers only the same text", async () => {
    w = await makeWorld({ waitMs: 20_000 });
    const folder = sendStub();
    const chief = path.join(w.dir, ".knife/phone-jobs/bin/chief");
    fs.writeFileSync(path.join(folder, "exact.txt"), `${cmd}\n\nletter.txt:\nHello Joe.`);
    const approve = `${chief} job approve --job $CHIEF_JOB_ID --title "Mail Joe" --kind send --exact-file exact.txt`;
    w.script({ run: [approve, cmd, `echo other > exact.txt; ${approve}`], say: "Sent." });
    await submit("mail Joe", { projectPath: folder });
    const a = await w.until("approval");
    expect(a.payload).toMatchObject({ title: "Mail Joe.", actionKind: "send" });
    await w.rpc("job.answer", { conversationId: "c1", messageId: a.payload.messageId, approved: true });
    const b = await w.until("approval", 2);
    expect(b.payload.exact).toBe("other");
    expect(sent(folder)).toHaveLength(1);
    await w.rpc("job.answer", { conversationId: "c1", messageId: b.payload.messageId, approved: false });
    await w.until("result");
    expect(w.log()[0].map((l) => l.slice(0, 5))).toEqual(["RAN 0", "RAN 0", "RAN 3"]);
  });
});

describe("the socket contract", () => {
  it("creates one job per requestId: twice at once, again later, and after a restart", async () => {
    w = await makeWorld({ mode: "shadow" });
    const p = { requestId: "same", conversationId: "c1", text: "what time is it" };
    const both = await Promise.all([w.rpc("job.submit", p), w.rpc("job.submit", p)]);
    expect(both.map((r) => r.duplicate).sort()).toEqual([false, true]);
    expect(both[0].goalId).toBe(both[1].goalId);
    await w.restart();
    expect(await w.rpc("job.submit", p)).toEqual({ goalId: both[0].goalId, duplicate: true });
    expect(w.store.listGoals()).toHaveLength(1);
    await expect(w.rpc("job.submit", { ...p, requestId: "x", text: " " })).rejects.toThrow("text is required");
  });

  it("pages events by seq", async () => {
    w = await makeWorld({ mode: "shadow" });
    for (let i = 0; i < 5; i++) w.store.addJobEvent({ conversationId: "c", goalId: null, type: "progress", payload: { text: `${i}` } });
    const a = await w.rpc("job.events", { after: 0, limit: 3 });
    const b = await w.rpc("job.events", { after: a.last });
    expect([...a.events, ...b.events].map((e: JobEvent) => e.payload.text)).toEqual(["0", "1", "2", "3", "4"]);
    expect(a.events[0]).toEqual({ seq: expect.any(Number), conversationId: "c", goalId: null, type: "progress", at: expect.any(Number), payload: { text: "0" } });
    expect(await w.rpc("job.events", { after: b.last })).toEqual({ events: [], last: b.last });
  });

  it("starts nothing in shadow, says so once, and starts when Jobs is turned on", async () => {
    w = await makeWorld({ mode: "shadow" });
    w.script({ say: "Noon." });
    await submit("what time is it");
    await w.until("progress");
    await w.orch.jobs.pump();
    expect(w.calls()).toEqual([]);
    expect(w.events()).toHaveLength(1);
    expect((await w.rpc("mode.set", { mode: "jobs" })).mode).toBe("jobs");
    expect((await w.until("result")).payload.text).toBe("Noon.");
  });

  it("asks which project when unsure, with at most three names, and understands the answer", async () => {
    w = await makeWorld();
    const paths = ["ec-pad", "olto-site", "tennis-ios", "silo"].map((n) => ({ name: n, path: repo(w.dir, n), lastTouched: String(Date.now() / 1000) }));
    fs.writeFileSync(path.join(w.dir, ".knife/manifest.json"), JSON.stringify(paths));
    w.plan = { kind: "code", project: 1, confidence: 0.3, title: "Fix login", maybe: [2, 3, 4] };
    await submit("fix the login bug");
    const q = await w.until("question");
    expect((q.payload.choices as string[]).length).toBe(3);
    expect(w.events("started")).toEqual([]);
    // Knife shows the same question from the snapshot
    expect((await w.rpc("snapshot")).questions).toMatchObject([
      { conversationId: "c1", messageId: q.payload.messageId, type: "question", text: q.payload.text, choices: q.payload.choices },
    ]);
    await w.rpc("job.answer", { conversationId: "c1", messageId: q.payload.messageId, text: "the easy pad one" });
    expect((await w.until("started")).payload).toMatchObject({ projectName: "ec-pad", projectPath: paths[0].path, kind: "code", runtime: "claude" });
    await w.orch.jobs.settle();
  });

  it("places a job given on the Chief screen in a folder that is no project, the way it places a note", async () => {
    w = await makeWorld();
    const pad = repo(w.dir, "ec-pad");
    fs.writeFileSync(path.join(w.dir, ".knife/manifest.json"), JSON.stringify([{ name: "ec-pad", path: pad }]));
    const scratch = path.join(w.dir, "scratch");
    fs.mkdirSync(scratch);
    w.plan = { kind: "code", project: 1, confidence: 0.95, title: "Rename button" };
    const goal = await w.rpc("goal.create", { prompt: "rename the share button in easy pad", projectKey: `dir:${scratch}` });
    expect((await w.until("started")).payload).toMatchObject({ projectName: "ec-pad", projectPath: pad });
    await w.orch.jobs.settle();
    expect(w.store.getGoal(goal.id)).toMatchObject({ status: "running", repoPath: pad });

    // Several at once, and not sure where they belong: it asks, and doesn't fail
    w.plan = { kind: "code", project: 1, confidence: 0.2, title: "Unclear" };
    const goals = await w.rpc("goal.batchCreate", { prompts: ["do the thing", "and the other"], repoPath: scratch });
    await w.until("question", 2);
    expect(goals.map((g: { id: string }) => w.store.getGoal(g.id)!.status)).not.toContain("failed");
  });

  it("previews without starting anything", async () => {
    w = await makeWorld();
    fs.writeFileSync(path.join(w.dir, ".knife/manifest.json"), JSON.stringify([{ name: "ec-pad", path: repo(w.dir, "ec-pad") }]));
    w.plan = { kind: "code", project: 1, confidence: 0.92, title: "t" };
    expect(await w.rpc("job.preview", { text: "use codex to fix easy pad" })).toEqual({
      kind: "code", projectPath: path.join(w.dir, "code/ec-pad"), projectName: "ec-pad", runtime: "codex", confidence: 0.92,
    });
    expect(w.store.listGoals()).toEqual([]);
  });

  it("stops a running job for good, and restarts it on another target", async () => {
    w = await makeWorld();
    const folder = path.join(w.dir, "elsewhere");
    fs.mkdirSync(folder);
    w.script({ wait: 20_000, say: "too late" }, { say: "Found it here." });
    await submit("what is in the notes");
    while (w.calls().length === 0) await new Promise((r) => setTimeout(r, 20));
    expect(await w.rpc("job.retarget", { conversationId: "c1", projectPath: folder })).toEqual({ ok: true });
    expect((await w.until("result")).payload.text).toBe("Found it here.");
    expect(w.calls()[1].cwd).toBe(folder);
    expect(w.calls()[1].args).toContain("--session-id");

    w.script({ wait: 20_000, say: "too late" });
    await submit("look again");
    while (w.calls().length < 3) await new Promise((r) => setTimeout(r, 20));
    expect(await w.rpc("job.stop", { conversationId: "c1" })).toEqual({ ok: true });
    expect(await w.rpc("job.stop", { conversationId: "c1" })).toEqual({ ok: true });
    await new Promise((r) => setTimeout(r, 300));
    expect(w.events("stopped")).toHaveLength(1);
    expect(w.events("result")).toHaveLength(1);
  });
});

describe("restarts", () => {
  it("keeps a running turn through a restart and reports it once", async () => {
    w = await makeWorld();
    w.script({ wait: 10_000, say: "Still here." });
    await submit("what survives");
    while (w.calls().length === 0) await new Promise((r) => setTimeout(r, 20));
    await w.restart();
    await new Promise((r) => setTimeout(r, 200));
    fs.writeFileSync(path.join(w.dir, "go"), "");
    expect((await w.until("result")).payload.text).toBe("Still here.");
    await new Promise((r) => setTimeout(r, 200));
    expect(w.calls()).toHaveLength(1);
    expect(w.events("result")).toHaveLength(1);
    expect(w.events("started")).toHaveLength(1);
  });

  it("waits for a working agent when the Mac is too busy to say whether it is alive", async () => {
    w = await makeWorld();
    w.script({ wait: 10_000, say: "Still here." }, { say: "a second agent" });
    fs.writeFileSync(path.join(w.dir, "busy"), "");
    await submit("what takes long");
    while (w.calls().length === 0) await new Promise((r) => setTimeout(r, 20));
    await new Promise((r) => setTimeout(r, 400)); // ten looks
    expect(w.events("result")).toEqual([]);
    fs.rmSync(path.join(w.dir, "busy"));
    await new Promise((r) => setTimeout(r, 200));
    fs.writeFileSync(path.join(w.dir, "go"), "");
    expect((await w.until("result")).payload).toMatchObject({ text: "Still here.", ok: true });
    expect(w.calls()).toHaveLength(1);
  });

  it("resumes a turn that was killed, once, and then says plainly that it did not finish", async () => {
    w = await makeWorld();
    w.script({ crash: true }, { crash: true }, { say: "never" });
    await submit("what breaks");
    expect((await w.until("result")).payload).toMatchObject({ ok: false, text: expect.stringMatching(/^This didn't finish/) });
    expect(w.calls()).toHaveLength(2);
    expect(w.calls()[1].args).toContain("--resume");
    expect(w.calls()[1].prompt).toContain("Never repeat a step that sent");
  });
});

describe("code jobs", () => {
  async function startCode(): Promise<{ goalId: string; tree: string; project: string }> {
    const project = repo(w.dir, "ec-pad");
    fs.writeFileSync(path.join(w.dir, ".knife/manifest.json"), JSON.stringify([{ name: "ec-pad", path: project }]));
    w.plan = { kind: "code", project: 1, confidence: 0.95, title: "Rename button" };
    const { goalId } = await submit("rename the share button in easy pad");
    await w.until("started");
    await w.orch.jobs.settle();
    return { goalId, project, tree: w.opened[0].dir as string };
  }
  const run = (tree: string, goalId: string, args: string[]) => {
    const env = JSON.parse(fs.readFileSync(path.join(tree, ".claude/settings.local.json"), "utf8")).env;
    return new Promise<void>((resolve, reject) =>
      execFile(path.join(w.dir, ".knife/phone-jobs/bin/chief"), ["job", args[0], "--job", goalId, ...args.slice(1)], { env: { ...process.env, ...env } }, (e) => (e ? reject(e) : resolve()))
    );
  };

  it("opens Claude in its own worktree with the hook in place, reviews the work, reports, and offers a draft PR", async () => {
    w = await makeWorld();
    const { goalId, tree, project } = await startCode();
    git(project, "remote", "add", "origin", "git@github.com:me/ec-pad.git");
    expect(w.opened).toEqual([{ runtime: "claude", dir: tree, activate: false }]);
    expect(tree.startsWith(path.join(w.dir, "wt"))).toBe(true);
    expect(w.typed).toHaveLength(1);
    expect(w.typed[0].text).toMatch(/rename the share button in easy pad[\s\S]*job done --job/);
    expect(git(tree, "status", "--porcelain")).toBe("");

    fs.writeFileSync(path.join(tree, "button.txt"), "Send");
    git(tree, "add", ".");
    git(tree, "commit", "-m", "rename");
    w.observed = [tabThread(tree)];
    await w.orch.tick();
    await run(tree, goalId, ["done", "--text", "The share button now says Send."]);
    expect(w.events("result")).toEqual([]);
    w.observed = [tabThread(tree, { state: "done" })];
    await w.orch.tick();
    expect((await w.until("result")).payload).toMatchObject({ text: "The share button now says Send.", ok: true });
    const q = await w.until("question");
    expect(q.payload).toMatchObject({ text: "Open a draft pull request?", choices: ["Open a draft PR", "Not now"] });
    expect(w.closed).toHaveLength(1);

    // A follow-up reopens the same session in the same worktree
    w.observed = [];
    await submit("make it green too");
    for (let i = 0; i < 100 && w.typed.length < 2; i++) await new Promise((r) => setTimeout(r, 30));
    expect(w.opened[1]).toMatchObject({ dir: tree, resumeId: "sess-1" });
    expect(w.typed[1].text).toContain("make it green too");
    expect(w.store.listOpenDecisions().filter((d) => d.kind === "ready_to_review")).toEqual([]);
  });

  it("types a follow-up into the open tab only when the turn has ended, and does not verify while a question is open", async () => {
    w = await makeWorld();
    const { goalId, tree } = await startCode();
    w.observed = [tabThread(tree)];
    await w.orch.tick();
    await submit("also the icon");
    await w.orch.tick();
    expect(w.typed).toHaveLength(1);
    w.observed = [tabThread(tree, { state: "done" })];
    await w.orch.tick();
    await w.orch.jobs.settle();
    expect(w.typed).toHaveLength(2);
    expect(w.typed[1]).toMatchObject({ tab: w.tabs[0].id, text: expect.stringContaining("also the icon") });

    // Knife still shows "done" from before: nothing is judged yet
    await w.orch.tick();
    expect(w.store.getGoal(goalId)!.status).toBe("running");
    w.observed = [tabThread(tree)];
    await w.orch.tick();
    await run(tree, goalId, ["ask", "--text", "Blue or green?", "--choice", "Blue", "--choice", "Green"]);
    w.observed = [tabThread(tree, { state: "done" })];
    await w.orch.tick();
    expect(w.store.getGoal(goalId)).toMatchObject({ status: "running", verifyRounds: 0 });
    const q = w.events("question")[0];
    await w.rpc("job.answer", { conversationId: "c1", messageId: q.payload.messageId, choice: "Green" });
    await w.orch.tick();
    await w.orch.jobs.settle();
    expect(w.typed[2].text).toContain("Green");
  });

  it("types nothing when the safety hook never reports in", async () => {
    w = await makeWorld();
    const original = w.orch.jobs.gateIsReady;
    w.orch.jobs.gateIsReady = () => false;
    await startCode();
    expect(w.typed).toEqual([]);
    expect(w.closed).toHaveLength(1);
    expect((await w.until("result")).payload).toMatchObject({ ok: false, text: expect.stringMatching(/^This didn't start/) });
    w.orch.jobs.gateIsReady = original;
  });

  it("maps what Chief raises: failed checks become a question, and one settled on the Mac says so", async () => {
    w = await makeWorld();
    const { goalId, tree } = await startCode();
    w.observed = [tabThread(tree)];
    await w.orch.tick();
    const dec = w.store.createDecision({ goalId, threadId: "local:claude:sess-1", kind: "verify_failed", title: "x", detail: "3 tests fail", provenance: "system_guard" });
    w.store.updateGoal(goalId, { status: "needs_you" });
    await w.orch.jobs.pump();
    const q = await w.until("question");
    expect(q.payload).toMatchObject({ text: "The change is made, but it doesn't pass its checks. Try again?", choices: ["Try again", "Leave it"] });
    w.store.resolveDecision(dec.id, "dismissed", "on the Mac");
    await w.orch.jobs.pump();
    expect(w.message(q).status).toBe("answered");
    expect((await w.until("progress")).payload.text).toBe("Answered on your Mac.");
  });
});

describe("code jobs, less common ends", () => {
  const project = () => {
    const p = repo(w.dir, "ec-pad");
    git(p, "config", "user.name", "T");
    git(p, "config", "user.email", "t@example.com");
    fs.writeFileSync(path.join(w.dir, ".knife/manifest.json"), JSON.stringify([{ name: "ec-pad", path: p }]));
    w.plan = { kind: "code", project: 1, confidence: 0.95, title: "Rename button" };
    return p;
  };
  const fakeCodex = (body: string) =>
    fs.writeFileSync(
      path.join(w.dir, "bin", "codex"),
      `#!/usr/bin/env node
const fs = require("fs"); const args = process.argv.slice(2);
fs.appendFileSync(process.env.FAKE_HOME + "/calls.jsonl", JSON.stringify({ args, prompt: fs.readFileSync(0, "utf8"), cwd: process.cwd() }) + "\\n");
console.log(JSON.stringify({ type: "thread.started", thread_id: "th-1" }));
const say = (t) => fs.writeFileSync(args[args.indexOf("-o") + 1], t);
const resumed = args[1] === "resume";
${body}`,
      { mode: 0o755 }
    );

  it("runs Codex headless in a sandboxed worktree, commits for it, takes a question, and reviews the result", async () => {
    w = await makeWorld();
    project();
    fakeCodex(`if (!resumed) say("QUESTION: Blue or green?"); else { fs.writeFileSync("button.txt", "green"); say("The button is green now."); }`);
    await submit("use codex to colour the button in ec pad");
    const q = await w.until("question");
    expect(q.payload.text).toBe("Blue or green?");
    expect(w.events("result")).toEqual([]);
    await w.rpc("job.answer", { conversationId: "c1", messageId: q.payload.messageId, text: "green" });
    expect((await w.until("result")).payload).toMatchObject({ text: "The button is green now.", ok: true });
    const [first, second] = w.calls();
    expect(first.args.slice(0, 3)).toEqual(["exec", "-s", "workspace-write"]);
    expect(second.args.slice(0, 3)).toEqual(["exec", "resume", "th-1"]);
    expect(second.cwd.startsWith(path.join(w.dir, "wt"))).toBe(true);
    expect(git(second.cwd, "show", "--stat", "HEAD")).toContain("button.txt");
    expect(w.opened).toEqual([]);
  });

  it("sends failed checks back to a headless worker as its next turn", async () => {
    w = await makeWorld();
    const p = project();
    fs.writeFileSync(path.join(p, "package.json"), JSON.stringify({ scripts: { test: "test -f good.txt" } }));
    git(p, "add", ".");
    git(p, "commit", "-m", "tests");
    fakeCodex(`fs.writeFileSync(resumed ? "good.txt" : "bad.txt", "x"); say(resumed ? "Fixed the tests." : "Changed it.");`);
    await submit("use codex to change ec pad");
    const r = await w.until("result");
    expect(w.calls()).toHaveLength(2);
    expect(w.calls()[1].prompt).toContain("verification failed");
    expect(r.payload).toMatchObject({ text: "Fixed the tests.", ok: true });
  });

  it("says so when the worker's window is closed before anything was made", async () => {
    w = await makeWorld();
    project();
    await submit("rename the button in ec pad");
    await w.until("started");
    await w.orch.jobs.settle();
    w.tabs = [];
    await w.orch.tick();
    expect((await w.until("result")).payload).toMatchObject({ ok: false, text: expect.stringMatching(/^This didn't finish/) });
  });

  it("keeps the job's token out of git without touching the project's files", async () => {
    w = await makeWorld();
    const p = project();
    fs.mkdirSync(path.join(p, ".claude"));
    fs.writeFileSync(path.join(p, ".claude/settings.local.json"), JSON.stringify({ permissions: { allow: ["Read"] } }));
    git(p, "add", "-f", ".");
    git(p, "commit", "-m", "tracked settings");
    await submit("rename the button in ec pad");
    await w.until("started");
    await w.orch.jobs.settle();
    const tree = w.opened[0].dir as string;
    const file = path.join(tree, ".claude/settings.local.json");
    expect(JSON.parse(fs.readFileSync(file, "utf8"))).toMatchObject({ permissions: { allow: ["Read"] }, env: { CHIEF_JOB_ID: expect.any(String) } });
    git(tree, "add", "-A");
    expect(git(tree, "status", "--porcelain")).toBe("");
    expect(git(p, "status", "--porcelain")).toBe("");
  });

  it("does not come back to life when stopped during the checks, and delivers what was said during them", async () => {
    w = await makeWorld();
    project();
    fakeCodex(`fs.appendFileSync("x.txt", "x"); say("Changed it.");`);
    let release = () => {};
    const review = w.orch as unknown as { brain: ChiefBrain };
    const original = review.brain.reviewDiff.bind(review.brain);
    const gate = () => new Promise<void>((r) => (release = r));
    review.brain.reviewDiff = async (a) => (await gate(), original(a));
    const { goalId } = await submit("use codex to change ec pad");
    const verifying = async () => {
      for (let i = 0; i < 300 && w.store.getGoal(goalId)!.status !== "verifying"; i++) await new Promise((r) => setTimeout(r, 20));
      await new Promise((r) => setTimeout(r, 1000));
    };
    await verifying();
    await submit("and make it green");
    release();
    await w.until("result");
    for (let i = 0; i < 200 && w.calls().length < 2; i++) await new Promise((r) => setTimeout(r, 20));
    expect(w.calls()[1].prompt).toContain("make it green");
    await verifying();
    await w.rpc("job.stop", { conversationId: "c1" });
    release();
    await w.orch.jobs.settle();
    expect(w.store.getGoal(goalId)!.status).toBe("cancelled");
    expect(w.events("result")).toHaveLength(1);
    expect(w.events("stopped")).toHaveLength(1);
  });

  it("drops an approval that was given but never used when the job ends", async () => {
    w = await makeWorld({ waitMs: 300 });
    const folder = path.join(w.dir, "stuff");
    fs.mkdirSync(folder);
    w.plan = { kind: "errand", project: 0, confidence: 0.9, title: "Mail" };
    w.script({ run: ["vercel --prod"], say: "Waiting." }, { say: "Changed my mind." });
    const { goalId } = await submit("put it live", { projectPath: folder });
    const a = await w.until("approval");
    expect(a.payload.actionKind).toBe("deploy");
    while (w.store.getGoal(goalId)!.status !== "needs_you") await new Promise((r) => setTimeout(r, 20));
    await w.rpc("job.answer", { conversationId: "c1", messageId: a.payload.messageId, approved: true });
    await w.until("result");
    expect(w.message(a).status).toBe("expired");
  });
});

describe("mode `jobs`", () => {
  it("acts on Chief's own workers and only watches every other session", async () => {
    w = await makeWorld();
    const project = repo(w.dir, "ec-pad");
    fs.writeFileSync(path.join(w.dir, ".knife/manifest.json"), JSON.stringify([{ name: "ec-pad", path: project }]));
    w.plan = { kind: "code", project: 1, confidence: 0.95, title: "Rename" };
    await submit("rename a thing in ec pad");
    await w.until("started");
    await w.orch.jobs.settle();
    const tree = w.opened[0].dir as string;
    const prompt = { state: "waiting_approval" as const, pendingToolName: "Read", screenText: "Allow Read?" };
    const before = w.typed.length;
    const keys: number[] = [];
    (w.orch as unknown as { knife: { keyTab: unknown } }).knife.keyTab = async (id: number) => (keys.push(id), true);
    w.observed = [
      tabThread(tree, { nativeId: "mine", ...prompt }),
      tabThread(project, { nativeId: "his", knifeTabId: 5, title: "his", ...prompt }),
      tabThread(project, { nativeId: "his2", knifeTabId: 6, title: "his2", state: "waiting_input", promptSnippet: "Continue?", repoPath: os.tmpdir() }),
    ];
    w.tabs.push({ id: 5, cwd: project }, { id: 6, cwd: os.tmpdir() });
    const calls = w.brainCalls.length;
    await w.orch.tick();
    expect(keys).toEqual([w.opened.length + 899]);
    expect(w.typed).toHaveLength(before);
    expect(w.brainCalls).toHaveLength(calls);
    const audit = w.store.listAudit().filter((a) => a.threadId?.includes("his"));
    expect(audit.length).toBeGreaterThan(0);
    expect(audit.every((a) => a.outcome === "shadow_logged" && a.mode === "shadow")).toBe(true);
    expect(w.store.getSnapshot({ knifeConnected: true, maxConcurrentSpawned: 4, focusedTabId: null, knifeAppActive: false, defaultMode: "shadow" }).mode).toBe("jobs");
    expect(w.store.listAudit(200).every((a) => a.mode === "live" || a.mode === "shadow")).toBe(true);
  });

  it("raises one collision per shared checkout, never for helpers or finished sessions, and closes it afterwards", async () => {
    w = await makeWorld({ mode: "shadow" });
    const p = repo(w.dir, "ec-pad");
    const at = (nativeId: string, over: Partial<ObservedThread> = {}): ObservedThread => ({
      nodeId: "local", runtime: "claude", host: "standalone", nativeId, claudeConfigDir: null, knifeTabId: null, repoPath: p, gitBranch: null,
      title: nativeId, state: "working", lastSummary: null, updatedAt: 1, ...over,
    });
    const open = () => w.store.listOpenDecisions().filter((d) => d.kind === "collision");
    w.observed = [at("a"), at("h", { isHelper: true }), at("d", { state: "done" })];
    await w.orch.tick();
    expect(open()).toHaveLength(0);
    for (let i = 0; i < 6; i++) {
      w.observed = [at("a"), at(`b${i}`)];
      await w.orch.tick();
    }
    expect(open()).toHaveLength(1);
    expect(w.store.db.prepare("SELECT count(*) n FROM decisions WHERE kind = 'collision'").get()).toEqual({ n: 1 });
    w.observed = [at("a")];
    await w.orch.tick();
    expect(open()).toHaveLength(0);
    expect(w.events()).toEqual([]);
  });
});
