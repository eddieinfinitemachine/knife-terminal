import type { DatabaseSync } from "node:sqlite";

export const SCHEMA_SQL = `
PRAGMA journal_mode = WAL;
PRAGMA busy_timeout = 5000;
PRAGMA foreign_keys = ON;

CREATE TABLE IF NOT EXISTS goals (
  id TEXT PRIMARY KEY,
  title TEXT NOT NULL,
  prompt TEXT NOT NULL,
  project_key TEXT,
  repo_path TEXT,
  preferred_runtime TEXT NOT NULL DEFAULT 'auto',
  verify_cmd TEXT,
  allow_auto_merge INTEGER NOT NULL DEFAULT 0,
  verify_rounds INTEGER NOT NULL DEFAULT 0,
  critic_rounds INTEGER NOT NULL DEFAULT 0,
  status TEXT NOT NULL,
  summary TEXT,
  pr_url TEXT,
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS threads (
  id TEXT PRIMARY KEY,
  node_id TEXT NOT NULL DEFAULT 'local',
  runtime TEXT NOT NULL,
  host TEXT NOT NULL,
  native_id TEXT NOT NULL,
  claude_config_dir TEXT,
  knife_tab_id INTEGER,
  goal_id TEXT REFERENCES goals(id),
  project_key TEXT,
  repo_path TEXT,
  git_branch TEXT,
  title TEXT NOT NULL,
  state TEXT NOT NULL,
  autonomy TEXT NOT NULL DEFAULT 'auto',
  is_focused INTEGER NOT NULL DEFAULT 0,
  focus_released_at INTEGER,
  nudge_count INTEGER NOT NULL DEFAULT 0,
  auto_turn_count INTEGER NOT NULL DEFAULT 0,
  last_progress_hash TEXT,
  last_screen_hash TEXT,
  last_change_at INTEGER NOT NULL,
  last_summary TEXT,
  spawned_by_chief INTEGER NOT NULL DEFAULT 0,
  updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS project_integrations (
  project_key TEXT PRIMARY KEY,
  repo_path TEXT NOT NULL,
  repo_name TEXT NOT NULL,
  base_ref TEXT NOT NULL,
  integration_branch TEXT NOT NULL DEFAULT 'chief/integrate',
  integration_worktree TEXT,
  status TEXT NOT NULL DEFAULT 'idle',
  merged_branches_json TEXT NOT NULL DEFAULT '[]',
  pending_branches_json TEXT NOT NULL DEFAULT '[]',
  overlap_warnings_json TEXT NOT NULL DEFAULT '[]',
  last_verify_output TEXT,
  last_error TEXT,
  fix_rounds INTEGER NOT NULL DEFAULT 0,
  pr_url TEXT,
  updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS decisions (
  id TEXT PRIMARY KEY,
  thread_id TEXT REFERENCES threads(id),
  goal_id TEXT REFERENCES goals(id),
  kind TEXT NOT NULL,
  title TEXT NOT NULL,
  detail TEXT NOT NULL,
  proposed_action TEXT,
  action_json TEXT,
  provenance TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'open',
  resolution TEXT,
  created_at INTEGER NOT NULL,
  resolved_at INTEGER
);

CREATE TABLE IF NOT EXISTS worktree_leases (
  id TEXT PRIMARY KEY,
  repo_path TEXT NOT NULL,
  worktree_path TEXT NOT NULL UNIQUE,
  base_ref TEXT NOT NULL,
  branch TEXT NOT NULL,
  thread_id TEXT REFERENCES threads(id),
  goal_id TEXT REFERENCES goals(id),
  status TEXT NOT NULL,
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS audit_log (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  ts INTEGER NOT NULL,
  mode TEXT NOT NULL,
  action_key TEXT,
  thread_id TEXT,
  goal_id TEXT,
  action TEXT NOT NULL,
  reason TEXT NOT NULL,
  payload_json TEXT,
  outcome TEXT NOT NULL
);

CREATE UNIQUE INDEX IF NOT EXISTS idx_audit_applied_key
  ON audit_log(action_key)
  WHERE outcome = 'applied' AND action_key IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_threads_updated_at ON threads(updated_at DESC);
CREATE INDEX IF NOT EXISTS idx_decisions_status_created ON decisions(status, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_audit_ts ON audit_log(ts DESC);

CREATE TABLE IF NOT EXISTS kv (
  key TEXT PRIMARY KEY,
  value TEXT NOT NULL
);
`;

export function initSchema(db: DatabaseSync): void {
  db.exec(SCHEMA_SQL);
  // Additive column migrations for existing ~/.knife/chief.sqlite databases
  const addColIfMissing = (table: string, col: string, def: string) => {
    const cols = db.prepare(`PRAGMA table_info(${table})`).all() as Array<{ name?: string }>;
    if (!cols.some((c) => c.name === col)) {
      db.exec(`ALTER TABLE ${table} ADD COLUMN ${col} ${def}`);
    }
  };
  addColIfMissing("goals", "project_key", "TEXT");
  addColIfMissing("threads", "project_key", "TEXT");

  // Phone jobs (2026-12-25). Every column is ignored by older builds, whose INSERTs name their columns.
  addColIfMissing("goals", "kind", "TEXT NOT NULL DEFAULT 'code'");
  addColIfMissing("goals", "conversation_id", "TEXT");
  addColIfMissing("goals", "request_id", "TEXT");
  addColIfMissing("goals", "session_id", "TEXT");
  db.exec(`
    CREATE UNIQUE INDEX IF NOT EXISTS idx_goals_request_id ON goals(request_id) WHERE request_id IS NOT NULL;
    CREATE TABLE IF NOT EXISTS job_events (
      seq INTEGER PRIMARY KEY,
      conversation_id TEXT NOT NULL,
      goal_id TEXT,
      type TEXT NOT NULL,
      payload_json TEXT NOT NULL,
      created_at INTEGER NOT NULL
    );
  `);
}
