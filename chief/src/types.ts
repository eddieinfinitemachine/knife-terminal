export type RuntimeKind = "claude" | "agy" | "codex";
export type ThreadHost = "knife-tab" | "standalone";
export type ThreadState =
  | "working"
  | "waiting_approval"
  | "waiting_input"
  | "stalled"
  | "rate_limited"
  | "idle"
  | "done";

export type AutonomyPref = "auto" | "hands_off";
/**
 * shadow: watch only. jobs: act on work the owner handed to Chief, watch everything else. live: act everywhere.
 */
export type OperatingMode = "shadow" | "jobs" | "live";

/** code: own worktree, verified, reviewed. question: read-only. errand: runs in the project folder or home. */
export type GoalKind = "code" | "question" | "errand";

export type JobEventType = "started" | "progress" | "question" | "approval" | "result" | "stopped";

export interface JobEvent {
  seq: number;
  conversationId: string;
  goalId: string | null;
  type: JobEventType;
  payload: Record<string, unknown>;
  at: number;
}

/** What a phone job is waiting to hear. An approval can only be given on the phone. */
export interface OpenQuestion {
  goalId: string;
  conversationId: string;
  messageId: string;
  type: "question" | "approval";
  text: string;
  choices: string[];
  exact: string | null;
}

export type GoalStatus =
  | "queued"
  | "planning"
  | "running"
  | "verifying"
  | "needs_you"
  | "done"
  | "failed"
  | "cancelled";

export type DecisionKind =
  | "hard_stop"
  | "product_call"
  | "collision"
  | "ready_to_review"
  | "verify_failed"
  | "approval_required"
  | "circuit_breaker";

export type DecisionProvenance = "hard_stop" | "ai_drafted" | "system_guard";
export type DecisionStatus = "open" | "approved" | "edited" | "dismissed" | "expired";

export type AuditOutcome = "applied" | "shadow_logged" | "blocked" | "failed";

export interface FileOverlapWarning {
  file: string;
  threads: Array<{
    id: string;
    title: string;
    branch: string | null;
    runtime: RuntimeKind;
  }>;
}

export interface MergedBranchRecord {
  branch: string;
  goalId: string | null;
  title: string;
  headSha: string | null;
  mergedAt: number;
}

export interface PendingBranchRecord {
  branch: string;
  goalId: string | null;
  title: string;
  reason: string;
}

export type IntegrationStatus = "idle" | "merging" | "verifying" | "fixing" | "green" | "conflict" | "failed";

export interface ProjectIntegration {
  projectKey: string;
  repoPath: string;
  repoName: string;
  baseRef: string;
  integrationBranch: string;
  integrationWorktree: string | null;
  status: IntegrationStatus;
  mergedBranches: MergedBranchRecord[];
  pendingBranches: PendingBranchRecord[];
  overlapWarnings: FileOverlapWarning[];
  lastVerifyOutput: string | null;
  lastError: string | null;
  fixRounds: number;
  prUrl: string | null;
  activeThreadCount: number;
  openDecisionCount: number;
  updatedAt: number;
}

export interface DecisionActionSpec {
  type:
    | "tab_key"
    | "tab_type"
    | "codex_queue"
    | "agy_send"
    | "create_pr"
    | "create_combined_pr"
    | "open_worktree"
    | "retry_verify"
    | "retry_integration"
    | "focus_tab"
    | "open_app";
  tabId?: number;
  keys?: string;
  text?: string;
  nativeId?: string;
  runtime?: RuntimeKind;
  dir?: string;
  projectKey?: string;
  claudeConfigDir?: string | null;
  branch?: string;
  baseRef?: string;
  prTitle?: string;
  prBody?: string;
  appName?: string;
}

export interface ManagedThread {
  id: string; // "<nodeId>:<runtime>:<nativeId>"
  nodeId: string;
  runtime: RuntimeKind;
  host: ThreadHost;
  nativeId: string;
  claudeConfigDir: string | null;
  knifeTabId: number | null;
  goalId: string | null;
  projectKey: string | null;
  repoPath: string | null;
  gitBranch: string | null;
  title: string;
  state: ThreadState;
  autonomy: AutonomyPref;
  isFocused: boolean;
  focusReleasedAt: number | null;
  nudgeCount: number;
  autoTurnCount: number;
  lastProgressHash: string | null;
  lastScreenHash: string | null;
  lastChangeAt: number;
  lastSummary: string | null;
  spawnedByChief: boolean;
  updatedAt: number;
}

export interface GoalRecord {
  id: string;
  title: string;
  prompt: string;
  projectKey: string | null;
  repoPath: string | null;
  preferredRuntime: "auto" | RuntimeKind;
  verifyCmd: string | null;
  allowAutoMerge: boolean;
  verifyRounds: number;
  criticRounds: number;
  status: GoalStatus;
  summary: string | null;
  prUrl: string | null;
  kind: GoalKind;
  /** Set for work submitted from the phone. */
  conversationId: string | null;
  requestId: string | null;
  /** The agent session (Claude session, agy conversation, Codex thread) that follow-ups resume. */
  sessionId: string | null;
  createdAt: number;
  updatedAt: number;
}

export interface DecisionRecord {
  id: string;
  threadId: string | null;
  goalId: string | null;
  kind: DecisionKind;
  title: string;
  detail: string;
  proposedAction: string | null;
  actionJson: DecisionActionSpec | null;
  provenance: DecisionProvenance;
  status: DecisionStatus;
  resolution: string | null;
  createdAt: number;
  resolvedAt: number | null;
}

export interface WorktreeLease {
  id: string;
  repoPath: string;
  worktreePath: string;
  baseRef: string;
  branch: string;
  threadId: string | null;
  goalId: string | null;
  status: "active" | "ready_for_gc" | "cleaned";
  createdAt: number;
  updatedAt: number;
}

export interface AuditEntry {
  id: number;
  ts: number;
  mode: OperatingMode;
  actionKey: string | null;
  threadId: string | null;
  goalId: string | null;
  action: string;
  reason: string;
  payloadJson: Record<string, unknown> | null;
  outcome: AuditOutcome;
}

export interface KnifeTabInfo {
  id: number;
  title: string;
  cwd: string | null;
  repoGroupKey?: string | null;
  repoGroupName?: string | null;
  shellPid: number | null;
  sessionId: string | null;
  agyConversation: string | null;
  transcriptPath: string | null;
  agents: string[];
  status: "idle" | "working" | "ready" | "needsInput";
  working: boolean;
  attention: boolean;
  needsYou: boolean;
  askPending: boolean;
  limited: boolean;
  focused: boolean;
  activity: string | null;
  lastActivityMs: number | null;
}

export interface ObservedThread {
  nodeId: string;
  runtime: RuntimeKind;
  host: ThreadHost;
  nativeId: string;
  claudeConfigDir: string | null;
  knifeTabId: number | null;
  repoPath: string | null;
  gitBranch: string | null;
  title: string;
  state: ThreadState;
  screenText?: string | null;
  promptSnippet?: string | null;
  pendingToolName?: string | null;
  pendingToolCommand?: string | null;
  transcriptBytes?: number | null;
  hasActiveWriter?: boolean;
  /** A short-lived background run (usage poll, one-line describe), not a session anyone works in. */
  isHelper?: boolean;
  lastSummary: string | null;
  updatedAt: number;
}

export interface ClaudeAccountConfig {
  id: string;
  label: string;
  /** null for Account 1 (must unset CLAUDE_CONFIG_DIR, never set ~/.claude) */
  configDir: string | null;
  /** Disk path for reading sessions/*.json (~/.claude when configDir is null) */
  sessionsRoot: string;
}

export interface ChiefConfig {
  homeDir: string;
  knifeDir: string;
  dbPath: string;
  socketPath: string;
  knifeSocketPath: string;
  worktreesDir: string;
  pollIntervalMs: number;
  focusCooldownMs: number;
  stallThresholdMs: number;
  maxConcurrentSpawned: number;
  maxBrainCallsPerHour: number;
  defaultMode: OperatingMode;
  agyModel: string;
  claudeAccounts: ClaudeAccountConfig[];
  agyDbPath: string;
  agyPresenceDir: string;
  agyBrainDir: string;
  codexDir: string;
  augmentedPath: string;
}

export interface ChiefSnapshot {
  version: number;
  ts: number;
  mode: OperatingMode;
  knifeConnected: boolean;
  maxConcurrentSpawned: number;
  activeSpawnedCount: number;
  focusedTabId: number | null;
  knifeAppActive: boolean;
  projects: ProjectIntegration[];
  goals: GoalRecord[];
  threads: ManagedThread[];
  decisions: DecisionRecord[];
  recentAudit: AuditEntry[];
  questions?: OpenQuestion[];
}
