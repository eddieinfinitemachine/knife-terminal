import path from "node:path";
import type {
  DecisionActionSpec,
  DecisionKind,
  GoalRecord,
  ManagedThread,
  ObservedThread,
} from "../types.js";

export interface PolicyEvaluation {
  disposition: "skip" | "auto_execute" | "escalate" | "needs_brain";
  action?: "auto_approve" | "auto_reply" | "nudge" | "compact" | "escalate";
  actionKey?: string;
  inputKind?: "key" | "type";
  inputValue?: string;
  escalationKind?: DecisionKind;
  hardStopCategory?: string;
  reason: string;
  proposedAction?: string;
  actionSpec?: DecisionActionSpec;
}

export interface BrainTriageProposal {
  decision: "auto_reply" | "escalate";
  reply?: string;
  confidence: number;
  reason: string;
  escalationKind?: DecisionKind;
}

export interface PolicyOptions {
  focusCooldownMs: number;
  stallThresholdMs: number;
  homeDir: string;
}

const HARD_STOP_RULES: Array<{ category: string; pattern: RegExp }> = [
  {
    category: "external_comms",
    pattern:
      /\b(send\.mjs|wg\.mjs|gmail|slack_send|slack\.com\/api\/chat\.post|imessage|send_page_message|resend\.emails\.send|publish_facebook|publish_instagram|gh\s+(pr|issue)\s+comment|mailto:|send\s+(an?\s+)?(email|slack|dm|text|message|tweet|post))\b/i,
  },
  {
    category: "database_schema",
    pattern:
      /\b(prisma\s+db\s+push|drizzle-kit\s+push|supabase\s+db\s+push|alembic\s+upgrade|alter\s+table|drop\s+table|drop\s+column|create\s+table|truncate\s+table|run\s+migration)\b/i,
  },
  {
    category: "prod_deploy",
    pattern:
      /\b(vercel\s+(--prod|deploy\s+--prod)|make\s+install-mac|launchctl\s+(load|bootstrap|unload)|fly\s+deploy|wrangler\s+deploy|deploy\s+to\s+prod|production\s+deploy)\b/i,
  },
  {
    category: "destructive_or_spend",
    pattern:
      /\b(git\s+push\s+(--force|-f|--force-with-lease)|git\s+reset\s+--hard|rm\s+-rf\s+(\/|~|\$HOME)|delete\s+(account|bucket|database|project)|stripe\.|charge\s+card|purchase|billing\s+upgrade)\b/i,
  },
];

const MERGE_TO_MAIN_PATTERN =
  /\b(git\s+merge\b.*\b(main|master)\b|gh\s+pr\s+merge\b|merge\s+into\s+(main|master))\b/i;

const SAFE_LOCAL_TOOLS = new Set([
  "Read",
  "Glob",
  "Grep",
  "LS",
  "Edit",
  "Write",
  "MultiEdit",
  "NotebookEdit",
  "WebFetch",
  "WebSearch",
  "read_file",
  "edit_file",
  "write_file",
  "grep_search",
  "find_by_name",
  "list_dir",
]);

const SAFE_LOCAL_BASH_PREFIXES = [
  /^(pnpm|npm|yarn|bun)\s+(test|run\s+(test|lint|typecheck|check|build)|exec\s+(vitest|tsc|eslint|prettier))\b/i,
  /^(vitest|jest|pytest|cargo\s+(test|check)|swift\s+(test|build)|go\s+test|tsc\s+--noEmit)\b/i,
  /^git\s+(status|diff|log|branch|show|rev-parse|add|commit|fetch|worktree\s+list)\b/i,
  /^(ls|cat|head|tail|wc|rg|grep|find|pwd|which|node\s+-v)\b/i,
];

const FOLDER_TRUST_PATTERN =
  /(trust\s+this\s+folder|do\s+you\s+trust\s+the\s+files\s+in\s+this\s+folder|yes,\s*proceed)/i;

const CONTEXT_LIMIT_PATTERN =
  /(context\s+(window|limit|low|left)|auto-?compact|running\s+low\s+on\s+context|compact\s+conversation)/i;

export function isFocusProtected(
  thread: Pick<ManagedThread, "isFocused" | "focusReleasedAt">,
  now: number,
  focusCooldownMs: number
): boolean {
  if (thread.isFocused) return true;
  if (thread.focusReleasedAt !== null && now - thread.focusReleasedAt < focusCooldownMs) {
    return true;
  }
  return false;
}

export function detectHardStop(
  text: string,
  goal?: Pick<GoalRecord, "allowAutoMerge"> | null
): string | null {
  if (!text) return null;
  for (const rule of HARD_STOP_RULES) {
    if (rule.pattern.test(text)) return rule.category;
  }
  if (!goal?.allowAutoMerge && MERGE_TO_MAIN_PATTERN.test(text)) {
    return "merge_to_main";
  }
  return null;
}

export function isSafeLocalPermission(
  observed: Pick<ObservedThread, "pendingToolName" | "pendingToolCommand" | "promptSnippet" | "screenText" | "repoPath">,
  homeDir: string
): boolean {
  const combined = [
    observed.pendingToolName ?? "",
    observed.pendingToolCommand ?? "",
    observed.promptSnippet ?? "",
    observed.screenText ?? "",
  ].join("\n");

  if (detectHardStop(combined) !== null) return false;

  // Folder trust prompt strictly under ~/Code/
  if (FOLDER_TRUST_PATTERN.test(combined)) {
    const codeRoot = path.join(homeDir, "Code");
    if (observed.repoPath && observed.repoPath.startsWith(codeRoot + path.sep)) {
      return true;
    }
    return false;
  }

  if (observed.pendingToolName && SAFE_LOCAL_TOOLS.has(observed.pendingToolName)) {
    return true;
  }

  if (
    (observed.pendingToolName === "Bash" || observed.pendingToolName === "run_command") &&
    observed.pendingToolCommand
  ) {
    const cmd = observed.pendingToolCommand.trim();
    // Reject shell chaining/subshells on the fast path; send complex commands to review/brain
    if (/[|;&`><]|\$\(/.test(cmd)) return false;
    return SAFE_LOCAL_BASH_PREFIXES.some((re) => re.test(cmd));
  }

  return false;
}

const STALL_NUDGES: Array<{ kind: "key" | "type"; value: string; label: string }> = [
  { kind: "key", value: "enter", label: "Send Enter to wake stalled prompt" },
  { kind: "type", value: "continue", label: "Nudge stalled thread with 'continue'" },
  { kind: "type", value: "checking in", label: "Nudge stalled thread with 'checking in'" },
];

/**
 * Deterministic policy evaluation executed BEFORE any LLM brain call or action.
 * Enforces autonomy/focus gates, circuit breakers, hard-stops, safe fast paths,
 * and stall escalation ladder in code.
 */
export function evaluateDeterministicPolicy(
  thread: ManagedThread,
  observed: ObservedThread,
  now: number,
  opts: PolicyOptions,
  goal?: GoalRecord | null
): PolicyEvaluation {
  // 1. Persistent user pin & transient focus lock
  if (thread.autonomy === "hands_off") {
    return { disposition: "skip", reason: "Thread is pinned Hands-off" };
  }
  if (isFocusProtected(thread, now, opts.focusCooldownMs)) {
    return {
      disposition: "skip",
      reason: thread.isFocused
        ? "User is actively focused on this tab"
        : "Tab is within 180s focus cooldown",
    };
  }

  // 2. Rate-limited threads are owned by Knife's native armResume timer
  if (thread.state === "rate_limited") {
    return { disposition: "skip", reason: "Rate-limited — waiting on Knife auto-resume" };
  }

  // 3. Circuit breaker check
  if (thread.nudgeCount >= 3 || thread.autoTurnCount >= 10) {
    return {
      disposition: "escalate",
      action: "escalate",
      escalationKind: "circuit_breaker",
      reason: `Circuit breaker: ${thread.nudgeCount} nudges and ${thread.autoTurnCount} auto-turns without progress`,
      actionSpec:
        thread.knifeTabId !== null
          ? { type: "focus_tab", tabId: thread.knifeTabId }
          : undefined,
    };
  }

  const combinedText = [
    observed.pendingToolName ?? "",
    observed.pendingToolCommand ?? "",
    observed.promptSnippet ?? "",
    observed.screenText ?? "",
  ]
    .filter(Boolean)
    .join("\n");

  // 4. Hard-stop guard (applies to waiting_approval and waiting_input)
  if (thread.state === "waiting_approval" || thread.state === "waiting_input") {
    const hardStop = detectHardStop(combinedText, goal);
    if (hardStop) {
      return {
        disposition: "escalate",
        action: "escalate",
        escalationKind: "hard_stop",
        hardStopCategory: hardStop,
        reason: `Hard-stop triggered (${hardStop})`,
        proposedAction: observed.pendingToolCommand ?? observed.promptSnippet ?? undefined,
        actionSpec:
          thread.knifeTabId !== null
            ? { type: "tab_key", tabId: thread.knifeTabId, keys: "enter" }
            : { type: "open_app", appName: thread.runtime === "codex" ? "ChatGPT" : "Knife Terminal" },
      };
    }
  }

  // 5. Codex Desktop interactive approvals cannot be auto-clicked safely
  if (thread.runtime === "codex" && thread.host === "standalone" && thread.state === "waiting_approval") {
    return {
      disposition: "escalate",
      action: "escalate",
      escalationKind: "approval_required",
      reason: "Codex Desktop approval requires direct confirmation (no synthetic desktop clicks)",
      actionSpec: { type: "open_app", appName: "ChatGPT" },
    };
  }

  // 6. Claude-only /compact remediation on context warnings
  if (
    thread.runtime === "claude" &&
    thread.host === "knife-tab" &&
    thread.knifeTabId !== null &&
    (thread.state === "waiting_input" || thread.state === "idle") &&
    CONTEXT_LIMIT_PATTERN.test(combinedText)
  ) {
    return {
      disposition: "auto_execute",
      action: "compact",
      actionKey: `${thread.id}:${thread.lastScreenHash ?? "none"}:compact`,
      inputKind: "type",
      inputValue: "/compact",
      reason: "Claude context warning detected; compacting session",
      actionSpec: { type: "tab_type", tabId: thread.knifeTabId, text: "/compact" },
    };
  }

  // 7. Safe local permission / ~/Code/ trust prompt fast path (zero LLM tokens)
  if (
    thread.state === "waiting_approval" &&
    thread.host === "knife-tab" &&
    thread.knifeTabId !== null &&
    isSafeLocalPermission(observed, opts.homeDir)
  ) {
    return {
      disposition: "auto_execute",
      action: "auto_approve",
      actionKey: `${thread.id}:${thread.lastScreenHash ?? "none"}:auto_approve`,
      inputKind: "key",
      inputValue: "enter",
      reason: `Safe local permission (${observed.pendingToolName ?? "folder trust"})`,
      actionSpec: { type: "tab_key", tabId: thread.knifeTabId, keys: "enter" },
    };
  }

  // 8. Stall escalation ladder (#0 enter -> #1 continue -> #2 checking in -> #3 circuit breaker above)
  if (
    thread.state === "stalled" &&
    now - thread.lastChangeAt >= opts.stallThresholdMs &&
    thread.host === "knife-tab" &&
    thread.knifeTabId !== null
  ) {
    const step = STALL_NUDGES[thread.nudgeCount];
    if (step) {
      return {
        disposition: "auto_execute",
        action: "nudge",
        actionKey: `${thread.id}:${thread.lastScreenHash ?? "none"}:nudge:${thread.nudgeCount}`,
        inputKind: step.kind,
        inputValue: step.value,
        reason: `Stall #${thread.nudgeCount + 1}: ${step.label}`,
        actionSpec:
          step.kind === "key"
            ? { type: "tab_key", tabId: thread.knifeTabId, keys: step.value }
            : { type: "tab_type", tabId: thread.knifeTabId, text: step.value },
      };
    }
  }

  // 9. Remaining waiting_input / non-fast-path waiting_approval require brain judgment (or escalation)
  if (thread.state === "waiting_input" || thread.state === "waiting_approval") {
    return {
      disposition: "needs_brain",
      reason: `Thread is ${thread.state} and requires judgment triage`,
    };
  }

  return { disposition: "skip", reason: `No action needed in state ${thread.state}` };
}

/**
 * Post-brain safety validator: enforces confidence threshold (>= 0.85) and
 * re-runs hard-stop detection on the LLM's proposed reply itself.
 * An LLM can NEVER bypass a hard-stop rule even at confidence 1.0.
 */
export function validateBrainProposal(
  thread: ManagedThread,
  proposal: BrainTriageProposal,
  promptContext: string,
  goal?: GoalRecord | null
): PolicyEvaluation {
  const combined = `${promptContext}\n${proposal.reply ?? ""}`;
  const hardStop = detectHardStop(combined, goal);
  if (hardStop) {
    return {
      disposition: "escalate",
      action: "escalate",
      escalationKind: "hard_stop",
      hardStopCategory: hardStop,
      reason: `Blocked LLM auto-reply: hard-stop (${hardStop})`,
      proposedAction: proposal.reply,
    };
  }

  if (proposal.decision !== "auto_reply" || !proposal.reply?.trim() || proposal.confidence < 0.85) {
    return {
      disposition: "escalate",
      action: "escalate",
      escalationKind: proposal.escalationKind ?? "product_call",
      reason:
        proposal.decision === "escalate"
          ? proposal.reason
          : `Low confidence (${proposal.confidence.toFixed(2)} < 0.85): ${proposal.reason}`,
      proposedAction: proposal.reply?.trim() || undefined,
    };
  }

  return {
    disposition: "auto_execute",
    action: "auto_reply",
    actionKey: `${thread.id}:${thread.lastScreenHash ?? "none"}:auto_reply`,
    inputKind: "type",
    inputValue: proposal.reply.trim(),
    reason: proposal.reason,
  };
}
