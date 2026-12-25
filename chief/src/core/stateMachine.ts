import crypto from "node:crypto";
import type { ManagedThread, ObservedThread, ThreadState } from "../types.js";

export function hashText(text: string | null | undefined): string | null {
  if (!text) return null;
  return crypto.createHash("sha256").update(text).digest("hex").slice(0, 16);
}

export function computeProgressHash(parts: {
  gitHead?: string | null;
  diffStat?: string | null;
  transcriptBytes?: number | null;
}): string | null {
  const raw = [parts.gitHead ?? "", parts.diffStat ?? "", String(parts.transcriptBytes ?? "")].join("|");
  if (raw === "||") return null;
  return hashText(raw);
}

/**
 * Classifies effective thread state from observed signals + prior state/timing.
 * Zero LLM tokens: purely deterministic transition rules.
 */
export function classifyThreadState(
  observed: ObservedThread,
  previous: ManagedThread | null,
  now: number,
  stallThresholdMs: number
): { state: ThreadState; screenHash: string | null; progressHash: string | null } {
  const screenHash = hashText(observed.screenText ?? observed.promptSnippet ?? null);
  const progressHash = computeProgressHash({
    transcriptBytes: observed.transcriptBytes ?? null,
  });

  // Explicit non-working states pass through directly
  if (
    observed.state === "rate_limited" ||
    observed.state === "waiting_approval" ||
    observed.state === "waiting_input" ||
    observed.state === "done" ||
    observed.state === "idle"
  ) {
    return { state: observed.state, screenHash, progressHash };
  }

  // Working thread whose screen + transcript haven't moved for >= stallThresholdMs -> stalled
  if (observed.state === "working" && previous && (previous.state === "working" || previous.state === "stalled")) {
    const sameScreen = screenHash !== null && previous.lastScreenHash === screenHash;
    const sameProgress =
      progressHash === null || previous.lastProgressHash === null || previous.lastProgressHash === progressHash;

    if (sameScreen && sameProgress && now - previous.lastChangeAt >= stallThresholdMs) {
      return { state: "stalled", screenHash, progressHash };
    }
  }

  return { state: observed.state, screenHash, progressHash };
}
