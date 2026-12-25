import { describe, expect, it } from "vitest";
import { ChiefStore } from "../db/store.js";

describe("ChiefStore (node:sqlite)", () => {
  it("preserves manual hands_off autonomy across focus/unfocus transitions", () => {
    const store = new ChiefStore(":memory:");
    const now = 1_700_000_000_000;
    store.upsertObservedThread({
      id: "local:claude:sess-1",
      nodeId: "local",
      runtime: "claude",
      host: "knife-tab",
      nativeId: "sess-1",
      claudeConfigDir: null,
      knifeTabId: 42,
      repoPath: "/Users/eddie/Code/active/demo",
      gitBranch: "main",
      title: "demo",
      state: "working",
      lastProgressHash: "p1",
      lastScreenHash: "s1",
      lastSummary: "working",
      now,
    });

    store.setThreadAutonomy("local:claude:sess-1", "hands_off", now + 100);
    // Focus tab 42
    store.updateFocusState(42, true, now + 200);
    let t = store.getThread("local:claude:sess-1")!;
    expect(t.isFocused).toBe(true);
    expect(t.autonomy).toBe("hands_off");
    expect(t.focusReleasedAt).toBeNull();

    // Unfocus tab 42 (switch away from Knife)
    store.updateFocusState(42, false, now + 500);
    t = store.getThread("local:claude:sess-1")!;
    expect(t.isFocused).toBe(false);
    expect(t.focusReleasedAt).toBe(now + 500);
    expect(t.autonomy).toBe("hands_off");
    store.close();
  });

  it("allows live applied audit_log after shadow_logged with same action_key, but dedupes duplicate applied", () => {
    const store = new ChiefStore(":memory:");
    const key = "local:claude:s1:h1:nudge:0";

    const shadow = store.recordAudit({
      mode: "shadow",
      actionKey: key,
      threadId: "local:claude:s1",
      action: "nudge",
      reason: "shadow nudge",
      outcome: "shadow_logged",
    });
    expect(shadow).not.toBeNull();

    // Switching to Live with the exact same key MUST succeed
    const applied1 = store.recordAudit({
      mode: "live",
      actionKey: key,
      threadId: "local:claude:s1",
      action: "nudge",
      reason: "live nudge",
      outcome: "applied",
    });
    expect(applied1).not.toBeNull();
    expect(store.hasAppliedAction(key)).toBe(true);

    // Duplicate applied with same key MUST be rejected idempotently
    const applied2 = store.recordAudit({
      mode: "live",
      actionKey: key,
      threadId: "local:claude:s1",
      action: "nudge",
      reason: "duplicate live nudge",
      outcome: "applied",
    });
    expect(applied2).toBeNull();

    // Next nudge ordinal succeeds
    const nudge2 = store.recordAudit({
      mode: "live",
      actionKey: "local:claude:s1:h1:nudge:1",
      threadId: "local:claude:s1",
      action: "nudge",
      reason: "live nudge 2",
      outcome: "applied",
    });
    expect(nudge2).not.toBeNull();
    store.close();
  });

  it("resets nudge_count and auto_turn_count when progress hash advances", () => {
    const store = new ChiefStore(":memory:");
    const base = 1_700_000_000_000;
    store.upsertObservedThread({
      id: "local:claude:s2",
      nodeId: "local",
      runtime: "claude",
      host: "knife-tab",
      nativeId: "s2",
      claudeConfigDir: null,
      knifeTabId: 7,
      repoPath: "/tmp/repo",
      gitBranch: "feat",
      title: "repo",
      state: "stalled",
      lastProgressHash: "hash-a",
      lastScreenHash: "scr-a",
      lastSummary: null,
      now: base,
    });
    store.incrementThreadCounters("local:claude:s2", { nudges: 2, autoTurns: 4 }, base + 1000);
    expect(store.getThread("local:claude:s2")!.nudgeCount).toBe(2);

    store.upsertObservedThread({
      id: "local:claude:s2",
      nodeId: "local",
      runtime: "claude",
      host: "knife-tab",
      nativeId: "s2",
      claudeConfigDir: null,
      knifeTabId: 7,
      repoPath: "/tmp/repo",
      gitBranch: "feat",
      title: "repo",
      state: "working",
      lastProgressHash: "hash-b",
      lastScreenHash: "scr-b",
      lastSummary: null,
      now: base + 5000,
    });
    const updated = store.getThread("local:claude:s2")!;
    expect(updated.nudgeCount).toBe(0);
    expect(updated.autoTurnCount).toBe(0);
    store.close();
  });
});
