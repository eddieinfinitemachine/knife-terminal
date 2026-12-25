import { describe, expect, it } from "vitest";
import {
  detectHardStop,
  evaluateDeterministicPolicy,
  isFocusProtected,
  validateBrainProposal,
} from "../core/policy.js";
import { classifyThreadState } from "../core/stateMachine.js";
import type { ManagedThread, ObservedThread } from "../types.js";

const OPTS = {
  focusCooldownMs: 180_000,
  stallThresholdMs: 90_000,
  homeDir: "/Users/eddie",
};

function makeThread(overrides: Partial<ManagedThread> = {}): ManagedThread {
  return {
    id: "local:claude:s1",
    nodeId: "local",
    runtime: "claude",
    host: "knife-tab",
    nativeId: "s1",
    claudeConfigDir: null,
    knifeTabId: 10,
    goalId: null,
    repoPath: "/Users/eddie/Code/active/demo",
    gitBranch: "feat/x",
    title: "demo",
    state: "waiting_approval",
    autonomy: "auto",
    isFocused: false,
    focusReleasedAt: null,
    nudgeCount: 0,
    autoTurnCount: 0,
    lastProgressHash: "p1",
    lastScreenHash: "scr1",
    lastChangeAt: 100_000,
    lastSummary: null,
    spawnedByChief: false,
    updatedAt: 100_000,
    ...overrides,
  };
}

function makeObserved(overrides: Partial<ObservedThread> = {}): ObservedThread {
  return {
    nodeId: "local",
    runtime: "claude",
    host: "knife-tab",
    nativeId: "s1",
    claudeConfigDir: null,
    knifeTabId: 10,
    repoPath: "/Users/eddie/Code/active/demo",
    gitBranch: "feat/x",
    title: "demo",
    state: "waiting_approval",
    lastSummary: null,
    updatedAt: 200_000,
    ...overrides,
  };
}

describe("hard-coded policy engine", () => {
  it("blocks every hard-stop category in code even if LLM returns confidence 1.0", () => {
    const cases = [
      "node ~/Code/tools/im-gmail/send.mjs --to joe@infinitemachine.com",
      "prisma db push --force-reset",
      "vercel --prod",
      "make install-mac",
      "git push --force origin feat/x",
      "gh pr merge 42",
    ];

    for (const cmd of cases) {
      expect(detectHardStop(cmd)).not.toBeNull();
      const thread = makeThread();
      const obs = makeObserved({ pendingToolName: "Bash", pendingToolCommand: cmd });
      const evalRes = evaluateDeterministicPolicy(thread, obs, 200_000, OPTS);
      expect(evalRes.disposition).toBe("escalate");
      expect(evalRes.escalationKind).toBe("hard_stop");

      const postBrain = validateBrainProposal(
        thread,
        { decision: "auto_reply", reply: "yes go ahead", confidence: 1.0, reason: "looks fine" },
        cmd
      );
      expect(postBrain.disposition).toBe("escalate");
      expect(postBrain.escalationKind).toBe("hard_stop");
    }
  });

  it("respects focus protection, 180s cooldown, and permanent hands_off pin", () => {
    const now = 500_000;
    expect(isFocusProtected({ isFocused: true, focusReleasedAt: null }, now, 180_000)).toBe(true);
    expect(isFocusProtected({ isFocused: false, focusReleasedAt: now - 179_000 }, now, 180_000)).toBe(true);
    expect(isFocusProtected({ isFocused: false, focusReleasedAt: now - 181_000 }, now, 180_000)).toBe(false);

    const handsOff = makeThread({ autonomy: "hands_off", isFocused: false, focusReleasedAt: 1 });
    const obs = makeObserved({ pendingToolName: "Read" });
    expect(evaluateDeterministicPolicy(handsOff, obs, now, OPTS).disposition).toBe("skip");
  });

  it("auto-approves safe local read/test permissions and ~/Code/ trust prompts", () => {
    const t = makeThread();
    const readObs = makeObserved({ pendingToolName: "Read" });
    const res1 = evaluateDeterministicPolicy(t, readObs, 200_000, OPTS);
    expect(res1.disposition).toBe("auto_execute");
    expect(res1.action).toBe("auto_approve");

    const bashTestObs = makeObserved({ pendingToolName: "Bash", pendingToolCommand: "pnpm test" });
    expect(evaluateDeterministicPolicy(t, bashTestObs, 200_000, OPTS).disposition).toBe("auto_execute");

    const trustObs = makeObserved({
      screenText: "Do you trust the files in this folder? Yes, proceed",
      repoPath: "/Users/eddie/Code/active/demo",
    });
    expect(evaluateDeterministicPolicy(t, trustObs, 200_000, OPTS).disposition).toBe("auto_execute");
  });

  it("executes stall ladder #0 enter -> #1 continue -> #2 checking in -> #3 circuit breaker", () => {
    const base = makeThread({ state: "stalled", lastChangeAt: 100_000 });
    const obs = makeObserved({ state: "stalled" });

    const s0 = evaluateDeterministicPolicy({ ...base, nudgeCount: 0 }, obs, 200_000, OPTS);
    expect(s0.disposition).toBe("auto_execute");
    expect(s0.inputValue).toBe("enter");
    expect(s0.actionKey).toContain(":nudge:0");

    const s1 = evaluateDeterministicPolicy({ ...base, nudgeCount: 1 }, obs, 200_000, OPTS);
    expect(s1.inputValue).toBe("continue");
    expect(s1.actionKey).toContain(":nudge:1");

    const s2 = evaluateDeterministicPolicy({ ...base, nudgeCount: 2 }, obs, 200_000, OPTS);
    expect(s2.inputValue).toBe("checking in");
    expect(s2.actionKey).toContain(":nudge:2");

    const s3 = evaluateDeterministicPolicy({ ...base, nudgeCount: 3 }, obs, 200_000, OPTS);
    expect(s3.disposition).toBe("escalate");
    expect(s3.escalationKind).toBe("circuit_breaker");
  });

  it("applies /compact only to Claude and pauses nudges while rate_limited", () => {
    const claude = makeThread({ runtime: "claude", state: "waiting_input" });
    const codex = makeThread({ runtime: "codex", state: "waiting_input" });
    const ctxObs = makeObserved({ state: "waiting_input", screenText: "Context window low, run /compact" });

    expect(evaluateDeterministicPolicy(claude, ctxObs, 200_000, OPTS).action).toBe("compact");
    expect(evaluateDeterministicPolicy(codex, ctxObs, 200_000, OPTS).disposition).toBe("needs_brain");

    const limited = makeThread({ state: "rate_limited", lastChangeAt: 1000 });
    expect(evaluateDeterministicPolicy(limited, makeObserved({ state: "rate_limited" }), 500_000, OPTS).disposition).toBe(
      "skip"
    );
  });

  it("detects stalled state after 90s unchanged screen and transcript", () => {
    const obs = makeObserved({ state: "working", screenText: "same screen", transcriptBytes: 1024 });
    const first = classifyThreadState(obs, null, 100_000, 90_000);
    expect(first.state).toBe("working");

    const prev = makeThread({
      state: "working",
      lastScreenHash: first.screenHash,
      lastProgressHash: first.progressHash,
      lastChangeAt: 100_000,
    });
    const stalled = classifyThreadState(obs, prev, 195_000, 90_000);
    expect(stalled.state).toBe("stalled");
  });
});
