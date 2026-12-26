import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { DatabaseSync } from "node:sqlite";
import { afterAll, describe, expect, it } from "vitest";
import { ClaudeAdapter } from "../adapters/claudeAdapter.js";
import { buildTurn, parseTurn, type TurnSpec } from "../adapters/headless.js";
import { loadConfig, parseMode } from "../config.js";
import {
  matchName,
  mustAskWhichProject,
  planFromAnswer,
  planFromWords,
  planPrompt,
  projectFromAnswer,
  rankProjects,
  runtimeFromText,
} from "../core/jobPlanner.js";
import { MAX_RESULT_CHARS, problemWithResult, toLine, toResultText } from "../core/jobText.js";
import { ChiefStore } from "../db/store.js";

const NOW = 1_798_000_000_000;
const DAY = 86_400;
const CODE = fs.mkdtempSync(path.join(os.tmpdir(), "chief-code-"));
afterAll(() => fs.rmSync(CODE, { recursive: true, force: true }));
const entry = (name: string, daysAgo = 10, extra: object = {}) => {
  const dir = path.join(CODE, name);
  fs.mkdirSync(dir, { recursive: true });
  return { name, path: dir, lastTouched: String(NOW / 1000 - daysAgo * DAY), ...extra };
};
const MANIFEST = [
  entry("ec-pad", 1), entry("olto-site", 3), entry("personal-os", 2), entry("tennis-ios", 4), entry("c2-dashboard", 1),
  entry("knife-terminal", 1), entry("im-creative-library", 20), entry("silo-ops", 30),
];
const rank = (text: string) => rankProjects(text, MANIFEST, NOW);

describe("planning a dictated request", () => {
  it("matches names the way dictation garbles them", () => {
    expect(matchName("fix the button in easy pad", "ec-pad")).toBeGreaterThan(0.8);
    expect(matchName("the all toe site is slow", "olto-site")).toBeGreaterThan(0.6);
    expect(rank("fix the share button in easy pad")[0].name).toBe("ec-pad");
    expect(rank("change the sea two dashboard")[0].name).toBe("c2-dashboard");
    expect(rank("what is the weather").every((c) => c.match < 0.5)).toBe(true);
  });

  it("reads an agent named out loud, garbled or not", () => {
    expect(runtimeFromText("use codex to fix it")).toBe("codex");
    expect(runtimeFromText("with anti gravity, fix it")).toBe("agy");
    expect(runtimeFromText("have gemini do it")).toBe("agy");
    expect(runtimeFromText("ask clawed to do it")).toBe("claude");
    expect(runtimeFromText("fix the login page")).toBeNull();
  });

  it("sorts his three real requests without a model, none of them as code he must review", () => {
    const kinds = ["Download this skill https://x.com/a/status/1", "Install the creative library on my iPhone", "Do u see the email from Apple"].map(
      (t) => planFromWords(t, rank(t)).kind
    );
    expect(kinds).toEqual(["errand", "errand", "question"]);
  });

  it("asks when a change could belong to several projects, and offers at most three", () => {
    const plan = planFromAnswer({ kind: "code", project: 1, confidence: 0.4, maybe: [2, 3, 4, 5] }, "fix the login bug", rank("fix the login bug"));
    expect(mustAskWhichProject(plan)).toBe(true);
    expect(plan.choices.length).toBe(3);
    expect(mustAskWhichProject(planFromAnswer({ kind: "code", project: 1, confidence: 0.95 }, "fix ec pad", rank("fix ec pad")))).toBe(false);
    expect(mustAskWhichProject(planFromAnswer({ kind: "question", project: 0, confidence: 0.9 }, "what time is it", rank("what time is it")))).toBe(false);
  });

  it("survives nonsense from the model", () => {
    for (const obj of [{}, { project: 99 }, { project: "x", kind: "party" }, { confidence: 40, project: -1 }]) {
      const plan = planFromAnswer(obj as Record<string, unknown>, "fix ec pad", rank("fix ec pad"));
      expect(["code", "question", "errand"]).toContain(plan.kind);
      expect(plan.confidence).toBeLessThanOrEqual(1);
      expect(plan.projectPath === null || plan.projectPath.startsWith(CODE)).toBe(true);
    }
  });

  it("sorts a dictated new project as an errand, whatever he opens with", () => {
    const said = "How do you know? I want you to go into my car to make a new project for end of year and year end planning. Check my clot history as well.";
    expect(planFromWords(said, [])).toMatchObject({ kind: "errand", projectPath: null });
    const near = [{ name: "personal-os", path: "/p", lastTouched: 1, match: 0.2, rank: 0.4 }];
    const plan = planFromAnswer({ kind: "code", project: 1, confidence: 0.45, title: "Year-end review" }, said, near);
    expect(plan).toMatchObject({ kind: "errand", projectPath: null, title: "Year-end review" });
    expect(mustAskWhichProject(plan)).toBe(false);
    expect(planFromWords("How do I make a cake?", []).kind).toBe("question");
    expect(planPrompt(said, "", [])).toContain("misheard");
  });

  it("keeps the packet small whatever the manifest holds", () => {
    const many = Array.from({ length: 267 }, (_, i) => entry(`project-${i}`, i, { description: "long words ".repeat(200) }));
    const packet = planPrompt("fix it ".repeat(2000), "context ".repeat(2000), rankProjects("fix project 5", many, NOW));
    expect(packet.length).toBeLessThanOrEqual(6 * 1024);
  });

  it("understands a spoken answer to the project question", () => {
    const choices = [{ name: "ec-pad", path: path.join(CODE, "ec-pad") }, { name: "olto-site", path: path.join(CODE, "olto-site") }];
    expect(projectFromAnswer("ec-pad", choices, MANIFEST, NOW)?.path).toBe(path.join(CODE, "ec-pad"));
    expect(projectFromAnswer("the easy pad one", choices, MANIFEST, NOW)?.path).toBe(path.join(CODE, "ec-pad"));
    expect(projectFromAnswer("no, tennis ios", choices, MANIFEST, NOW)?.path).toBe(path.join(CODE, "tennis-ios"));
    expect(projectFromAnswer("hmm not sure", choices, MANIFEST, NOW)).toBeNull();
  });
});

describe("what he reads", () => {
  it("is at most two short sentences without paths, branches, hashes or code", () => {
    const samples = [
      "Done. I updated /Users/e/Code/x/src/App.swift on branch chief/fix-login at commit a1b2c3d4e5f. The tests pass. Then I did more. And more.",
      "## Summary\n- **Fixed** the `loginButton`\n- see [the page](https://example.com/p)\n\n```js\nrm()\n```",
      "word ".repeat(400),
      `${"a".repeat(1000)}`,
    ];
    for (const raw of samples) {
      const { text } = toResultText(raw, true);
      expect(text.length).toBeGreaterThan(0);
      expect(text.length).toBeLessThanOrEqual(MAX_RESULT_CHARS);
      expect(text).not.toMatch(/\/Users|chief\/fix|a1b2c3d|`|\*\*|##/);
      expect((text.match(/[.!?](\s|$)/g) ?? []).length).toBeLessThanOrEqual(2);
    }
    expect(toResultText(samples[1], true).links).toEqual([{ title: "the page", url: "https://example.com/p" }]);
  });

  it("says plainly when something did not finish", () => {
    expect(toResultText("The export ran out of memory.", false).text).toMatch(/^This didn't finish/);
    expect(toResultText("", false).text).toMatch(/didn't finish/);
  });

  it("sends a worker back when its own summary breaks the rules, not when it is fine", () => {
    expect(problemWithResult("The button now says Send.")).toBeNull();
    expect(problemWithResult("Edited /Users/e/x.ts. It works.")).not.toBeNull();
    expect(problemWithResult("One. Two. Three. Four.")).not.toBeNull();
    expect(toLine("a\nb  c")).not.toContain("\n");
  });
});

describe("headless turns", () => {
  const spec: TurnSpec = {
    runtime: "claude", kind: "question", sessionId: "s1", resume: false, prompt: "hi", cwd: "/x", settings: "{}", agyModel: "m", lastMessageFile: "/l",
  };
  const args = (over: Partial<TurnSpec>) => buildTurn({ ...spec, ...over }).args.join(" ");

  it("gives questions read tools only, and never a way around permissions", () => {
    expect(args({})).toMatch(/--session-id s1 .*--permission-mode dontAsk .*--tools Bash,Read,Glob,Grep,WebFetch,WebSearch,ToolSearch/);
    expect(args({ resume: true })).toContain("--resume s1");
    expect(args({ runtime: "codex" })).toContain("exec -s read-only");
    expect(args({ runtime: "codex", resume: true })).toContain('sandbox_mode="read-only"');
    expect(args({ runtime: "agy" })).toMatch(/--mode plan --sandbox .*"deny":\["command\(\*\)","mcp\(\*\)","write_file\(\*\)"\]/);
    for (const runtime of ["claude", "agy", "codex"] as const)
      for (const kind of ["question", "errand", "code"] as const)
        expect(args({ runtime, kind })).not.toMatch(/dangerously|bypass|danger-full-access|--yolo/);
  });

  it("reads each agent's answer, and treats an error or silence as a failure", () => {
    expect(parseTurn("claude", '{"result":"391","session_id":"s","is_error":false}', "", 0)).toEqual({ ok: true, text: "391", sessionId: "s" });
    expect(parseTurn("claude", '{"result":"limit","session_id":"s","is_error":true}', "", 0).ok).toBe(false);
    expect(parseTurn("claude", "", "", 137).ok).toBe(false);
    expect(parseTurn("codex", '{"type":"thread.started","thread_id":"t"}\n{}', "391", 0)).toEqual({ ok: true, text: "391", sessionId: "t" });
    expect(parseTurn("codex", '{"thread_id":"t"}', "", 0).ok).toBe(false);
    expect(parseTurn("agy", '{"conversation_id":"c","response":"391","status":"OK"}', "", 0)).toEqual({ ok: true, text: "391", sessionId: "c" });
    expect(parseTurn("agy", '{"conversation_id":"c","response":"x","status":"ERROR"}', "", 3).ok).toBe(false);
  });
});

describe("collisions", () => {
  const withStore = (run: (s: ChiefStore) => void) => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "chief-col-"));
    const store = new ChiefStore(path.join(dir, "c.sqlite"));
    try {
      run(store);
    } finally {
      store.close();
      fs.rmSync(dir, { recursive: true, force: true });
    }
  };
  const thread = (s: ChiefStore, id: string) =>
    s.upsertObservedThread({
      id, nodeId: "local", runtime: "claude", host: "standalone", nativeId: id, claudeConfigDir: null, knifeTabId: null, projectKey: null,
      repoPath: "/r", gitBranch: null, title: id, state: "working", lastProgressHash: null, lastScreenHash: null, lastSummary: null, now: NOW,
    });
  const raise = (s: ChiefStore, id: string, now: number, checkoutPath = "/r") =>
    s.upsertCollision({ checkoutPath, threadId: id, goalId: null, title: "t", detail: `d ${id}`, tabId: null, now });
  const open = (s: ChiefStore) => s.listOpenDecisions().filter((d) => d.kind === "collision");

  it("keeps one alert per checkout however many sessions come and go, and closes it when the overlap ends", () =>
    withStore((s) => {
      for (let i = 0; i < 50; i++) {
        thread(s, `t${i}`);
        raise(s, `t${i}`, NOW + i * 1000);
      }
      expect(open(s)).toHaveLength(1);
      expect(open(s)[0]).toMatchObject({ threadId: "t49", detail: "d t49" });
      raise(s, "t1", NOW, "/other");
      expect(open(s)).toHaveLength(2);
      s.expireCollisionsExcept(new Set(["/other"]), NOW + 60_000);
      expect(open(s)).toHaveLength(1);
      s.expireCollisionsExcept(new Set(), NOW + 60_000);
      expect(open(s)).toHaveLength(0);
    }));

  it("stays quiet about an overlap he dismissed, until it ends and starts anew", () =>
    withStore((s) => {
      thread(s, "a");
      const first = raise(s, "a", NOW)!;
      s.resolveDecision(first.id, "dismissed", undefined, NOW + 1);
      raise(s, "a", NOW + 2000);
      expect(open(s)).toHaveLength(0);
      s.expireCollisionsExcept(new Set(), NOW + 3000);
      raise(s, "a", NOW + 3_600_000);
      expect(open(s)).toHaveLength(1);
    }));

  it("clears the pile the old build left behind", () =>
    withStore((s) => {
      for (let i = 0; i < 5; i++) {
        thread(s, `t${i}`);
        s.createDecision({ threadId: `t${i}`, goalId: null, kind: "collision", title: "old", detail: "old", provenance: "system_guard", now: NOW });
      }
      s.expireCollisionsExcept(new Set(["/r"]), NOW);
      expect(open(s)).toHaveLength(0);
    }));

  it("leaves out usage polls and one-line helpers, and sessions that have exited", async () => {
    const home = fs.mkdtempSync(path.join(os.tmpdir(), "chief-help-"));
    const sessions = path.join(home, ".claude", "sessions");
    fs.mkdirSync(sessions, { recursive: true });
    const now = Date.now();
    let n = 0;
    const write = (id: string, over: object) =>
      fs.writeFileSync(path.join(sessions, `${++n}.json`), JSON.stringify({ pid: process.pid, sessionId: id, cwd: "/r", startedAt: now - 5000, status: "busy", entrypoint: "cli", ...over }));
    write("person", {});
    write("poll", { entrypoint: "sdk-cli" });
    write("longrun", { entrypoint: "sdk-cli", startedAt: now - 300_000 });
    write("gone", { pid: 2 ** 22 + 1 });
    const adapter = new ClaudeAdapter(loadConfig({ homeDir: home, knifeDir: path.join(home, ".knife") }), { enableAgentsCli: false });
    const seen = await adapter.observe({ now, knifeTabs: [] } as never);
    expect(seen.map((t) => [t.nativeId, t.isHelper]).sort()).toEqual([["longrun", true], ["person", false]]);
    fs.rmSync(home, { recursive: true, force: true });
  });
});

describe("the database upgrade", () => {
  it("keeps every old row, runs twice safely, and still takes the old build's writes", () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "chief-v1-"));
    const file = path.join(dir, "c.sqlite");
    // Back to the shape before phone jobs
    new ChiefStore(file).close();
    const old = new DatabaseSync(file);
    old.exec("DROP INDEX idx_goals_request_id; DROP TABLE job_events;");
    for (const c of ["kind", "conversation_id", "request_id", "session_id"]) old.exec(`ALTER TABLE goals DROP COLUMN ${c}`);
    const insert = "INSERT INTO goals (id, title, prompt, status, created_at, updated_at) VALUES (?, 'T', 'P', 'queued', 1, 1)";
    old.prepare(insert).run("g1");
    old.close();

    new ChiefStore(file).close();
    const store = new ChiefStore(file);
    expect(store.getGoal("g1")).toMatchObject({ title: "T", kind: "code", conversationId: null, requestId: null, sessionId: null });
    expect(store.listUnfinishedJobs()).toEqual([]);
    store.db.prepare(insert).run("g2");
    store.db.prepare(insert).run("g3");
    expect(store.listGoals()).toHaveLength(3);
    store.createGoal({ title: "a", prompt: "a", conversationId: "c", requestId: "r" });
    expect(() => store.createGoal({ title: "b", prompt: "b", conversationId: "d", requestId: "r" })).toThrow(/UNIQUE/);
    store.close();
    fs.rmSync(dir, { recursive: true, force: true });
  });
});

describe("the mode setting", () => {
  it("accepts exactly shadow, jobs and live", () => {
    expect(["shadow", "jobs", "live", "LIVE", "", null, undefined, "on"].map(parseMode)).toEqual(["shadow", "jobs", "live", null, null, null, null, null]);
  });
});
