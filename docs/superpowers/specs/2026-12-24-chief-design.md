# Chief — Multi-Runtime Coding Session Orchestrator Design

**Date:** 2026-12-24  
**Repo:** `~/Code/experiments/knife-terminal` (branch `knife-2`)  
**Status:** Approved design specification

## 1. Purpose & Problem

Running concurrent coding sessions across **Claude Code** (two accounts via `clauto`), **Antigravity (`agy`)**, and **Codex** (Desktop + CLI) shifts the bottleneck from code generation to human attention, tab switching, file/branch collisions, unverified "done" claims, and idle MCP RAM/worktree bloat.

**Chief** is a local background orchestrator daemon (`chief/`) paired with a calm **Chief** view inside Knife Terminal (`apple/macOS/`). It lets the user stay in deep work on one active thread while Chief:

1. Monitors every live session across Claude Code, Antigravity, and Codex in one unified ledger.
2. Automatically unblocks routine friction (safe local tool permissions, folder-trust prompts, stalls, `/compact`, high-confidence technical clarifications) on all non-focused threads.
3. Enforces hard-coded safety gates and focus-tab protection, batching only genuine human decisions into a single **Needs You** inbox.
4. Accepts high-level outcome goals, routes them to the right repo/runtime in isolated git worktrees, enforces `verify`-gated completion + independent cross-model diff review, and cleanly tears down finished spawned tabs.

## 2. Scope & Boundaries

### In Scope (Phases 1–3 — Core macOS Deliverable)
- Standalone local daemon `chief/` inside `knife-terminal` (TypeScript on Node 22+, zero native addons using built-in `node:sqlite`), managed by `launchd` (`com.zelig.chief`) with durable state in `~/.knife/chief.sqlite`.
- Three local runtime adapters: **Knife/Claude Code** (both `~/.claude` and `~/.claude-worker`), **Antigravity (`agy`)**, and **Codex (Desktop + CLI)**.
- Deterministic zero-token state loop + selective stateless LLM judgment calls + code-enforced policy engine + git worktree collision guard + verification/critic gate + teardown.
- Thin **Chief** view inside Knife Terminal (`⌘⇧M` / footer `chief` toggle), minimal extensions to Knife's Unix socket (`~/.knife-terminal.sock`), and headless `--qa chief` visual verification.

### Explicitly Out of Scope (Defined as Extension Seams for Phase 4)
- **HQ Mac mini (`im-hq-tv-1`) remote execution:** every adapter and thread record carries `nodeId` (`"local"` in v1) and communicates through the `RuntimeAdapter` interface so a future authenticated Tailscale remote adapter plugs in without schema or UI changes.
- **Knife iOS CloudKit mirror:** Chief exposes structured `DecisionItem` and `Goal` snapshots over `~/.knife/chief.sock` so Knife's `SyncPublisher` can mirror them to iOS in a dedicated follow-up without changing daemon logic.
- **Secondary Knife instances (`Knife 2.app` / `~/.knife-2.sock`):** v1 connects to the primary Knife socket (`~/.knife-terminal.sock`); since Knife 1 now owns both `~/.claude` and `~/.claude-worker` via `clauto`, multi-account Claude sessions are already covered.
- **No synthetic desktop keystrokes** (`osascript`/System Events/`cliclick`): all programmatic input uses native PTY sockets (`~/.knife-terminal.sock`) or official runtime CLIs/APIs (`codex queue`, `agy`, `claude`).
- **No app-wide restyle of Knife Terminal** and **no default-on sounds/chimes**.

## 3. Repository & Module Architecture

```text
knife-terminal/
├── chief/
│   ├── package.json              # ESM, Node >= 22, tsx/tsc, vitest
│   ├── tsconfig.json
│   ├── bin/chief.mjs             # CLI entrypoint: daemon | status | shadow | goal | decisions
│   ├── launchd/com.zelig.chief.plist.template
│   └── src/
│       ├── types.ts              # Shared domain types (Thread, Goal, Decision, AuditEntry, Policy)
│       ├── config.ts             # Config loader (~/.knife/chief.json) + Finder-safe PATH resolution
│       ├── db/
│       │   ├── schema.ts         # SQLite migrations (node:sqlite DatabaseSync)
│       │   └── store.ts          # Typed CRUD for threads, goals, decisions, leases, audit_log
│       ├── ipc/
│       │   ├── server.ts         # 0600 Unix socket (~/.knife/chief.sock): JSON-RPC + NDJSON stream
│       │   └── knifeClient.ts    # Client for ~/.knife-terminal.sock (tab list/focused/read/type/key/open/close)
│       ├── adapters/
│       │   ├── adapter.ts        # RuntimeAdapter interface (observe, sendInput, spawn, close)
│       │   ├── claudeAdapter.ts  # Knife Claude tabs + claude agents --json + ~/.claude{,-worker}
│       │   ├── agyAdapter.ts     # conversation_summaries.db + lsof presence + transcript + agy CLI
│       │   └── codexAdapter.ts   # ~/.codex/state_5.sqlite + queue_1.sqlite + codex queue/exec
│       ├── core/
│       │   ├── stateMachine.ts   # Zero-token state classifier (working/waiting/stalled/limit/done)
│       │   ├── policy.ts         # Hard-coded safety rules, focus lock, circuit breaker
│       │   ├── gitGuard.ts       # Checkout collision detection + ~/Code/.worktrees allocator/GC
│       │   ├── brain.ts          # Stateless narrow-context LLM triage, goal planner & cross-model critic
│       │   ├── verifyGate.ts     # Repo verify skill discovery + deterministic diff/test checks
│       │   └── orchestrator.ts   # Main 2.5s tick + instant hook wakeup loop (shadow vs live mode)
│       └── test/                 # Unit, policy, adapter contract, and live read-only smoke tests
└── apple/
    ├── KnifeKit/Sources/KnifeKit/
    │   └── ChiefModels.swift     # Pure Codable models + layout/filtering helpers for Chief view
    ├── KnifeKit/Tests/KnifeKitTests/
    │   └── ChiefModelsTests.swift
    └── macOS/
        ├── ChiefClient.swift     # Async Unix socket client for ~/.knife/chief.sock (off-main)
        ├── ChiefView.swift       # SwiftUI Chief view (Goal Bar, Needs You, Threads/Goals, Audit)
        ├── ChiefFaces.swift      # Pure stateless cards (reused by live ChiefView & --qa chief)
        ├── AppModel.swift        # Add tab list/focused/focus/open-agent/close socket verbs + hook forwarder
        ├── WindowController.swift # Add showChief + focus.changed notification on activeId change
        ├── TabModel.swift        # Suppress autoAnswer when Chief owns or escalated the tab
        ├── AppDelegate.swift     # View -> Chief (⌘⇧M)
        ├── ContentView.swift     # Footer `chief` toggle + badge + content router
        └── QAModes.swift         # Add `--qa chief <out.png>` fixture renderer
```

### IPC & Authentication Boundary
- **Local daemon transport:** Unix domain socket `~/.knife/chief.sock` created with mode `0600` (owner-only read/write, unlinked before bind). Zero TCP ports opened in v1.
- **Protocol:** Newline-delimited JSON-RPC 2.0 requests (`snapshot`, `subscribe`, `goal.create`, `goal.cancel`, `decision.resolve`, `thread.setAutonomy`, `thread.interrupt`, `thread.focus`, `mode.set`, `hook.event`, `focus.changed`) plus server-pushed NDJSON `state.patch` events for `subscribe` clients.
- **Future remote transport rule:** Any future HTTP/Tailscale listener for `im-hq-tv-1` MUST bind only to the Tailscale interface and enforce constant-time Bearer token auth (`~/.config/chief/token`, `chmod 600`) on every route.

## 4. Runtime Adapters & Knife Socket Extensions

### 4.1 Knife Terminal Socket Extensions (`AppModel.swift`)
Existing `tab` verbs (`open`, `shell`, `type`, `key`, `read`, `links`, `status`, `echo`) are preserved unchanged. Add five read/control verbs:

| Verb | Reply | Purpose |
|---|---|---|
| `tab list` | JSON array of open tabs: `id`, `title`, `cwd`, `shellPid`, `sessionId`, `agyConversation`, `transcriptPath`, `agents`, `status`, `working`, `attention`, `needsYou`, `askPending`, `limited`, `focused`, `activity`, `lastActivityMs` | Authoritative open-tab inventory with join keys for Claude (`sessionId`), Agy (`agyConversation`), and Codex (`shellPid`/`cwd`) |
| `tab focused` | JSON `{"tabId": <int\|null>, "appActive": <bool>}` | Real-time focus-thread protection |
| `tab open-agent <json>` | `<tabId>` | JSON payload `{"runtime": "claude"\|"agy"\|"codex", "dir": "<path>", "resumeId"?: "<id>", "claudeConfigDir"?: "<dir\|null>", "activate"?: false}` — safe for paths with spaces; defaults to **background** (`activateIt: false`, no `NSApp.activate`) so Chief spawns never steal focus; `activate: true` is passed only for user-initiated `Open Worktree` actions |
| `tab focus <id>` | `ok` or `error: ...` | Activates tab `<id>`, clears Chief/Board/Tasks overlays, and brings its window forward (backs `thread.focus` / `Jump to Tab`) |
| `tab close <id>` | `ok` or `error: ...` | Cleanly terminates finished Chief-spawned tabs to free MCP memory |

Knife's `handleSocketMessage`, `WindowController` active-tab observer, and `NSApplication` `didBecomeActiveNotification`/`didResignActiveNotification` observers send an off-main, non-blocking, best-effort fire-and-forget NDJSON notification (`hook.event` / `focus.changed`) over the `~/.knife/chief.sock` `AF_UNIX` stream socket whenever a Claude/Agy hook lands or the active tab/app-active state changes, giving Chief sub-second reaction time without blocking Knife's main thread. `AppModel.markAttention` also excludes `wc?.showChief` alongside `showBoard`/`tasksView`.

**Coordination with Knife's built-in timers (`TabModel.swift`):**
- **`TabModel.armResume` (usage-limit auto-resume):** Remains owned by Knife unchanged; Chief does not suppress or duplicate it. While `tab.limited == true`, Chief marks the thread `rate_limited` and pauses stall nudging until Knife's timer (or user) resumes it.
- **`TabModel.autoAnswer` (300s auto-pick `"1"` on `AskUserQuestion`):** Checked via `ChiefClient.shared.shouldSuppressAutoAnswer(tabId: id)` before firing:
  - **Chief offline:** returns `false` (Knife's native timer behaves unchanged).
  - **Chief connected in `live` mode:** returns `true` for every tab that is not currently focus-protected (i.e. `is_focused == 0` and past cooldown) OR is marked `hands_off` OR has an open Chief `Decision`.
  - **Chief connected in `shadow` mode:** returns `true` ONLY for tabs that have an open Chief `Decision` or are marked `hands_off`; all other tabs keep Knife's existing `questionTimeout` behavior.

### 4.2 Claude Code Adapter (`claudeAdapter.ts`)
- **Observe:**
  - Knife-hosted tabs via `tab list` + `tab read <id>` + transcript tail (`transcriptPath`).
  - Standalone & background sessions across **both** configured accounts read from `~/.knife/claude-accounts.json` (Account 1 `main` has `"config_dir": null`, reading `~/.claude/sessions/*.json` and invoking `claude agents --json` with `CLAUDE_CONFIG_DIR` **unset** — never set to `~/.claude`, matching `clauto.py:account_env` so Claude reads `~/.claude.json`; Account 2 sets `CLAUDE_CONFIG_DIR=~/.claude-worker` and reads `~/.claude-worker/sessions/*.json`). `claude agents --json` polling is throttled to every 10s per account.
  - Records `claude_config_dir` (nullable: `null` for Account 1, `"~/.claude-worker"` for Account 2) on every Claude thread so future `--resume` commands target the owning account.
  - Deduplicates Knife tabs against session JSON files by `sessionId` (Knife tab wins as primary host).
- **Act:**
  - Knife-hosted: `tab type <id> <text>` / `tab key <id> <keys>`.
  - Spawn: `tab open-agent {"runtime":"claude","dir":"<worktreeDir>"}` (background tab in Knife, routed through `clauto`).
  - Standalone: **never** writes to a session while its owning PID is alive and interactive (prevents transcript corruption from dual writers). Only resumes idle or `--bg` sessions via `claude -p --resume <id>` (with matching `CLAUDE_CONFIG_DIR` set or unset) when explicitly requested; otherwise monitors and escalates blockers with "Focus / Open in Knife".

### 4.3 Antigravity Adapter (`agyAdapter.ts`)
- **Observe:**
  - Primary (v1, no live `ConversationService` dependency): open `~/.gemini/antigravity-cli/conversation_summaries.db` in normal read-only mode (`{ readOnly: true }` + `PRAGMA busy_timeout = 1000`, matching `AgyTitles.swift` so live `-wal` writes are always visible; fall back to `?immutable=1` ONLY if normal read-only open fails *and* no non-empty `-wal` file exists). Determine live run state from `conversation_summaries` directly: `status = 'CASCADE_RUN_STATUS_RUNNING'`, `not_fully_idle`, and running child rows via `WHERE c.parent_conversation_id = s.conversation_id AND c.status = 'CASCADE_RUN_STATUS_RUNNING'` (matching `AgyTitles.swift` / `AgyConversation.swift`). Enrich with tail of `~/.gemini/antigravity-cli/brain/<id>/.system_generated/logs/transcript.jsonl` and deduplicate against Knife tabs by `tab.agyConversation`.
  - **Active-writer detection (zero native addons):** `~/.gemini/antigravity-cli/presence/<id>.lock` files are persistent 0-byte files held by an open OS file descriptor (never deleted on exit and containing no PID). Chief detects active writers with one batched `lsof -F pn +d ~/.gemini/antigravity-cli/presence` (note `+d`, required on macOS to inspect files inside the directory) per tick, mapping open lock paths to live PIDs and cross-checking against the DB run state.
- **Act:**
  - Knife-hosted: `tab type` / `tab key`.
  - Spawn: `tab open-agent {"runtime":"agy","dir":"<worktreeDir>"}` (background Knife tab).
  - Standalone follow-up: ONLY when neither an open `presence/<id>.lock` FD nor DB `CASCADE_RUN_STATUS_RUNNING` is active. Prefers `agy --conversation <id> -p "<msg>" --output-format stream-json --server`; if `--server` fails because no shared CLI server is running, falls back to opening a background Knife tab via `tab open-agent {"runtime":"agy","dir":"<dir>","resumeId":"<id>"}` (avoids cold MCP stalls by reusing Knife's interactive environment).

### 4.4 Codex Adapter (`codexAdapter.ts`)
- **Observe:**
  - Open `~/.codex/state_5.sqlite` (`threads` where `archived = 0` and updated within 24h), `~/.codex/queue_1.sqlite` (`queued_items`), and `~/.codex/turn_metadata_1.sqlite` in normal read-only mode (`{ readOnly: true }` + `PRAGMA busy_timeout = 1000`) so live WAL frames are always seen; fall back to `?immutable=1` ONLY if open fails *and* no non-empty `-wal` exists. Read rollout JSONL tail from `rollout_path`.
  - Merges with Knife tab state when Codex runs inside a Knife tab.
- **Act:**
  - Existing Codex Desktop or CLI thread: `codex queue --thread <id> --message <text> --resume` (native daemon queue, zero GUI automation).
  - Spawn: `tab open-agent codex <worktreeDir>` (or `codex exec` for headless critic/review passes).
  - Interactive approval dialogs inside the Codex Desktop UI cannot be clicked safely without synthetic keystrokes; Chief detects approval-wait state from rollout/turn metadata and surfaces a **Needs You** card with a 1-click **Open Codex** action.

## 5. Durable State Schema (`~/.knife/chief.sqlite`)

SQLite opened in WAL mode (`busy_timeout = 5000`). All state persists across daemon and Knife restarts:

```sql
CREATE TABLE goals (
  id TEXT PRIMARY KEY,
  title TEXT NOT NULL,
  prompt TEXT NOT NULL,
  repo_path TEXT,
  preferred_runtime TEXT NOT NULL DEFAULT 'auto', -- auto|claude|agy|codex
  verify_cmd TEXT,                                -- auto-detected verify skill or command
  allow_auto_merge INTEGER NOT NULL DEFAULT 0,
  verify_rounds INTEGER NOT NULL DEFAULT 0,       -- caps deterministic verify fix bounces at 2
  critic_rounds INTEGER NOT NULL DEFAULT 0,       -- caps automatic critic bounce-backs at 2
  status TEXT NOT NULL,                           -- queued|planning|running|verifying|needs_you|done|failed|cancelled
  summary TEXT,
  pr_url TEXT,
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL
);

CREATE TABLE threads (
  id TEXT PRIMARY KEY,                            -- "<nodeId>:<runtime>:<nativeId>"
  node_id TEXT NOT NULL DEFAULT 'local',
  runtime TEXT NOT NULL,                          -- claude|agy|codex
  host TEXT NOT NULL,                             -- knife-tab|standalone
  native_id TEXT NOT NULL,                        -- sessionId / conversationId / codex thread UUID
  claude_config_dir TEXT,                         -- nullable: null = Account 1 (~/.claude default), path = secondary account
  knife_tab_id INTEGER,
  goal_id TEXT REFERENCES goals(id),
  repo_path TEXT,
  git_branch TEXT,
  title TEXT NOT NULL,
  state TEXT NOT NULL,                            -- working|waiting_approval|waiting_input|stalled|rate_limited|idle|done
  autonomy TEXT NOT NULL DEFAULT 'auto',          -- persistent user preference: auto|hands_off
  is_focused INTEGER NOT NULL DEFAULT 0,          -- transient live focus state (independent of hands_off pin)
  focus_released_at INTEGER,                      -- enforces 180s cooldown after user leaves tab
  nudge_count INTEGER NOT NULL DEFAULT 0,
  auto_turn_count INTEGER NOT NULL DEFAULT 0,
  last_progress_hash TEXT,                        -- git diff/HEAD + transcript len hash
  last_screen_hash TEXT,
  last_change_at INTEGER NOT NULL,
  last_summary TEXT,
  spawned_by_chief INTEGER NOT NULL DEFAULT 0,
  updated_at INTEGER NOT NULL
);

CREATE TABLE decisions (
  id TEXT PRIMARY KEY,
  thread_id TEXT REFERENCES threads(id),
  goal_id TEXT REFERENCES goals(id),
  kind TEXT NOT NULL,                             -- hard_stop|product_call|collision|ready_to_review|verify_failed|approval_required|circuit_breaker
  title TEXT NOT NULL,
  detail TEXT NOT NULL,                           -- exact preview: recipients/diff/command/question
  proposed_action TEXT,                           -- human-readable preview of proposed reply or command
  action_json TEXT,                               -- structured execution spec: {type: "tab_key"|"tab_type"|"codex_queue"|"agy_send"|"create_pr"|"open_worktree"|"retry_verify", ...}
  provenance TEXT NOT NULL,                       -- hard_stop|ai_drafted|system_guard
  status TEXT NOT NULL DEFAULT 'open',            -- open|approved|edited|dismissed|expired
  resolution TEXT,
  created_at INTEGER NOT NULL,
  resolved_at INTEGER
);

CREATE TABLE worktree_leases (
  id TEXT PRIMARY KEY,
  repo_path TEXT NOT NULL,
  worktree_path TEXT NOT NULL UNIQUE,
  base_ref TEXT NOT NULL,                         -- base branch/ref recorded at allocation (e.g. main, knife-2)
  branch TEXT NOT NULL,
  thread_id TEXT REFERENCES threads(id),
  goal_id TEXT REFERENCES goals(id),
  status TEXT NOT NULL,                           -- active|ready_for_gc|cleaned
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL
);

CREATE TABLE audit_log (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  ts INTEGER NOT NULL,
  mode TEXT NOT NULL,                             -- shadow|live
  action_key TEXT,                                -- idempotency key: "<threadId>:<screenHash>:<action>[:<ordinal>]"
  thread_id TEXT,
  goal_id TEXT,
  action TEXT NOT NULL,                           -- auto_approve|auto_reply|nudge|compact|escalate|spawn|verify|critic|close|collision_pause|interrupt
  reason TEXT NOT NULL,
  payload_json TEXT,
  outcome TEXT NOT NULL                           -- applied|shadow_logged|blocked|failed
);

-- Uniqueness applies only to actually-applied live actions so shadow_logged entries
-- never block execution when the user switches Shadow -> Live.
CREATE UNIQUE INDEX idx_audit_applied_key
  ON audit_log(action_key)
  WHERE outcome = 'applied' AND action_key IS NOT NULL;

CREATE TABLE kv (
  key TEXT PRIMARY KEY,
  value TEXT NOT NULL
);
```

## 6. Orchestration Loop, Policy Engine & Verification Harness

### 6.1 Operating Modes
- **`shadow` (Phase 1 default):** Runs full observation, collision detection, state transitions, and LLM triage, writes every proposed action into `audit_log` (`outcome = 'shadow_logged'`) and surfaces cards in Knife's Chief view, but **never** sends input, spawns tabs, or closes tabs.
- **`live` (Phase 2+):** Executes policy-approved actions automatically on `auto` threads while continuing to log every action to `audit_log`. Users can toggle `Shadow / Live` directly in the Chief header at any time.

### 6.2 Deterministic Fast Loop (Zero Tokens)
Runs every `2500ms` (plus immediate wake on `hook.event` from Knife):
1. Poll adapters (Knife tabs, Claude sessions, Agy DB/LS, Codex SQLite) and normalize into `threads`.
2. Update transient focus lock (independent of persistent `autonomy = 'auto' | 'hands_off'`):
   - While Knife is active (`appActive: true`), its active tab has `is_focused = 1` and `focus_released_at = NULL`.
   - When the user switches to a different Knife tab OR switches away from Knife (`appActive: false`), the previously focused tab sets `is_focused = 0` and records `focus_released_at = now` (if not already set); it stays focus-protected for **180 seconds** before autopilot eligibility resumes (provided `autonomy == 'auto'`).
   - A manual `hands_off` pin (or `Take Over`) writes `autonomy = 'hands_off'` and is **never** overwritten by focus changes or cooldown expiry.
   - Chief computes `isFocusProtected(thread, now) = thread.is_focused === 1 || (thread.focus_released_at != null && now - thread.focus_released_at < 180_000)`.
3. Detect state transitions:
   - `waiting_approval`: permission prompt detected via Knife `needsYou` / `ScreenPrompt` / Codex approval state.
   - `waiting_input`: Knife `askPending == true` (`AskUserQuestion`) or turn ended with a direct question.
   - `stalled`: `working` with identical `last_screen_hash` + unchanged transcript size for `> 90s` (ignored while `limited == true`).
   - `rate_limited`: Knife `limited == true` or rate-limit stop event (Chief pauses stall nudges and lets Knife's `armResume` handle reset resume).
   - `done`: worker stopped with no live subagents and claims task complete (or goal worktree has new commits and clean prompt).
4. Run **Git Collision Check**: group active working threads by canonical checkout path (`git rev-parse --show-toplevel`). If ≥ 2 active threads share a checkout (not distinct worktrees), pause autopilot on the newer thread and open a `collision` Decision card.
5. Enqueue only threads with actionable transitions into the Policy + Brain pipeline.

### 6.3 Hard-Coded Policy Engine (`policy.ts`)
Runs in TypeScript **before** any action executes — LLM output cannot override it:

1. **Autonomy & focus gate:** If `thread.autonomy === 'hands_off'` OR `isFocusProtected(thread, now)` → **never act**; observe only.
2. **Circuit breaker:** Compare `last_progress_hash` (git HEAD + diff stat + transcript byte length). Whenever `last_progress_hash` advances, reset `nudge_count = 0` and `auto_turn_count = 0` so long-running healthy threads never falsely trip. If `nudge_count >= 3` or `auto_turn_count >= 10` without progress → pause thread and create `circuit_breaker` Decision card.
3. **Hard-stop classifier (deterministic regex/tool-name inspection + LLM tag check):** Any prompt, pending tool call, or proposed reply touching any of the following ALWAYS forces a `hard_stop` Decision card with exact preview:
   - **External comms:** email (`gmail`, `send.mjs`, `wg.mjs`, `Resend`), Slack post/DM, iMessage/SMS, social posts, webhooks/forms, or posting public GitHub comments/issues outside local git.
   - **Database schema / DDL:** `prisma db push`, `drizzle-kit push`, `CREATE/ALTER/DROP TABLE`, Supabase migrations against non-local URLs.
   - **Production deploys & live app replacement:** `vercel --prod`, `make install-mac`, restarting prod services, launching/modifying `launchd` agents on remote machines.
   - **Spend / billing / irreversible destruction:** `rm -rf` outside worktree build caches, `git push --force`, `git reset --hard` with unpushed commits, account deletion, `merge` to `main` (unless `goal.allow_auto_merge = 1`).
4. **Auto-allow fast path (zero LLM tokens needed):**
   - Safe read/test/lint/build/local-git tool permission prompts inside the thread's own repo/worktree → auto-approve (`enter`).
   - Folder-trust prompts for paths under `~/Code/` → auto-approve (`enter`).
   - Context near limit warning (Claude Code only, where `/compact` is supported) → send `/compact`, then `continue from where you left off`.
   - Stall escalation ladder (every `90s` of unchanged `last_screen_hash` + transcript size while `working` and not `limited`, keyed by `<threadId>:<screenHash>:nudge:<nudgeCount>`):
     - Stall #1 (`nudge_count == 0`): send single `enter`
     - Stall #2 (`nudge_count == 1`): send `continue`
     - Stall #3 (`nudge_count == 2`): send `checking in`
     - Stall #4 (`nudge_count >= 3` with unchanged `last_progress_hash`): circuit breaker pauses the thread and opens a `circuit_breaker` Decision card.
5. **User interrupt (`thread.interrupt`):** Immediately sets `autonomy = 'hands_off'` (so Chief never re-nudges the interrupted thread) and delivers a runtime-native stop: Knife tab → `tab key <id> ctrl-c`; standalone Chief-spawned subprocess → `SIGINT`; standalone Codex Desktop/CLI → marks `hands_off` and returns `"Paused in Chief (Hands-off) — stop in Codex if still running"`.
6. **LLM-mediated path:** All other `waiting_input` / `waiting_approval` prompts go to `brain.triage()` returning strict JSON `{ decision: "auto_reply" | "escalate", reply?: string, confidence: number, reason: string, escalationKind?: DecisionKind }`. Auto-execution requires `decision === "auto_reply" && confidence >= 0.85` AND passing the hard-stop filter on the proposed reply itself.

### 6.4 Stateless Supervisor Brain (`brain.ts`)
- Never keeps a single unbounded chat history. Each call passes a bounded packet (≤ 12 KB): Goal brief + repo `CLAUDE.md`/`PRODUCT.md`/`SECURITY.md` excerpts + last 15–20 turns + current prompt/diff + JSON schema.
- **Provider routing:** Configured in `~/.knife/chief.json`, defaulting to local subscription CLIs:
  - Primary: `agy -p --model gemini-4-neon-high --output-format json --disable-slash-commands` (Gemini Neon High, configurable via `agyModel` in `~/.knife/chief.json`, executed inside `~/.knife/chief-brain` so brain calls never pollute tracked repo threads).
  - Fallback (if `agy` is unreachable or fails): resolve the optimal Claude account via `~/.local/bin/clauto pick --json` (never piping through `clauto`'s stdout wrapper, which prints a pick banner), then invoke `claude -p --model sonnet --output-format json` directly with `CLAUDE_CONFIG_DIR` **unset** when `picked.config_dir == null` (Account 1) or set to `picked.config_dir` (Account 2).
  - Optional direct API key path (`ANTHROPIC_API_KEY` / `GEMINI_API_KEY` from Keychain/env) for sub-second triage if explicitly enabled.
- **Budget guard:** Hard cap of 60 brain invocations/hour (configurable); hitting the cap degrades gracefully to deterministic-only mode + escalates judgment calls to **Needs You** with a clear banner.

### 6.5 Goal Lifecycle, `verify` Harness & Cross-Model Critic
1. **Intake:** User submits an outcome goal in Chief UI (or CLI `chief goal "..."`).
2. **Routing & Concurrency Cap:** Chief resolves the repo (reusing `~/.knife/manifest.json`), discovers any repo `verify` skill (`.claude/skills/verify/SKILL.md`, `.agents/skills/verify/SKILL.md`, or `package.json`/`Makefile` test/typecheck scripts), and chooses runtime:
   - `claude` (via `clauto`): architecture, Swift/Xcode, multi-file complex refactors.
   - `codex`: scoped implementation, test-fixing loops, backend/TS edits.
   - `agy`: heavy research, cross-repo analysis, Gemini-native tasks.
   - Respects local concurrency cap (`maxConcurrentSpawned = 4`); excess goals stay `queued` until a slot frees.
3. **Isolated Worktree Allocation (`gitGuard.ts`):** Every dispatched Goal **always** allocates a fresh isolated git worktree at `~/Code/.worktrees/<repo>-chief-<slug>` on branch `chief/<slug>` branched off the repo's current default/base branch (`base_ref`, recorded on `worktree_leases`; copies `.vercel/` metadata if present; never symlinks `node_modules`). Chief never runs a Goal directly in the main checkout, guaranteeing clean diffs against `base_ref`, zero accidental edits to the user's working tree, and consistent PR/GC lifecycles. (Collision detection in Section 6.2 separately guards manually-started threads sharing a checkout.)
4. **Brief Injection & Spawn Readiness:** Chief calls `tab open-agent {"runtime":"<runtime>","dir":"<worktreeDir>"}` (which creates the tab in the background with `activateIt: false`, zero window activation, and `spawned_by_chief = 1`, exempt from focus-lock until the user explicitly activates that tab). Because Knife's `TabModel.whenAgentUp` fires immediately on newly opened tabs (it only defers restored dormant tabs), Chief uses its own `tab read <id>` readiness poll every 1s (up to 30s) as the sole readiness gate: clearing any `~/Code/` folder-trust prompt via `tab key <id> enter`, waiting for the runtime's input prompt pattern, and then delivering the Goal brief via `tab type <id> <brief>`. The brief includes the Goal outcome, any `PRODUCT.md`/`SECURITY.md` pointers, and the explicit completion contract: run the repo's `verify` skill/checks and report concrete pass/fail evidence before finishing.
5. **Verification Gate + Cross-Model Critic (`verifyGate.ts`):** When a Goal's thread reaches `done`:
   - **Deterministic verify:** Check non-empty diff against `lease.base_ref...HEAD`, clean working tree (no untracked temp junk), and `verify` command/evidence present in transcript (or run configured `verify_cmd` directly in the worktree).
     - On deterministic failure while `goal.verify_rounds < 2`: increment `verify_rounds` and send the exact failure output back to the worker thread to fix.
     - On deterministic failure at `goal.verify_rounds >= 2`: leave the spawned tab **open** for live inspection, set `goals.status = 'needs_you'`, and open a `verify_failed` Decision card (`Jump to Tab`, `Retry Verify`, `Dismiss`).
   - **Cross-model critic:** Once deterministic checks pass, invoke a fresh-context critic on a *different* model family than the worker (`claude`/`codex` worker → `agy` Gemini Neon critic; `agy` worker → `claude` Sonnet critic) inspecting `git diff <base_ref>...HEAD` + verify output + Goal criteria.
     - If critic flags a concrete blocker (broken edge case, missing test, policy violation) while `goal.critic_rounds < 2`: increment `critic_rounds` and send targeted fix feedback straight back to the worker thread without interrupting the user.
     - If critic still flags a blocker at `goal.critic_rounds >= 2`: leave the spawned tab **open**, set `goals.status = 'needs_you'`, and open a `verify_failed` Decision card showing the critic's findings (`Jump to Tab`, `Retry Verify`, `Dismiss`).
   - **Clean pass:** Summarize outcome in 2–3 lines, close the finished Chief-spawned tab (`tab close <id>`) to reclaim MCP RAM while preserving the worktree and branch, set `goals.status = 'needs_you'`, and create a `ready_to_review` Decision card with structured `action_json`. The card displays `base_ref`, branch, diff stat, verify result, and exact draft PR title/body preview with three explicit actions:
     - **`Create Draft PR`** — Chief executes `git push -u origin <branch> && gh pr create --draft --base <base_ref> --title ... --body ...` directly in the worktree (never via an LLM agent), records `pr_url` on the Goal, and sets `goals.status = 'done'`.
     - **`Open Worktree`** — opens and activates a Knife tab in the preserved worktree via `tab open-agent {"runtime":"<runtime>","dir":"<worktreeDir>","resumeId":"<nativeId>","claudeConfigDir":<dir|null>,"activate":true}` (or `tab focus <id>` if still open) for hands-on inspection.
     - **`Dismiss`** — marks `goals.status = 'done'` and flags the worktree lease `ready_for_gc` once merged/pushed.

## 7. Knife Terminal "Chief" UI (`ChiefView.swift` + `ChiefFaces.swift`)

Follows Knife's exact visual identity (Helvetica Now + JetBrains Mono + Ghostty `TermTheme`, no restyle, zero sounds) and Apple HIG + Modern Craft rules:

- **Entry points:** Footer toggle `chief` (with numeric badge when `Needs You > 0`, `tabular-nums`) and menu `View -> Chief` (`⌘⇧M`). Mutually exclusive with `BoardView` (`⌘⇧B`) and `Tasks` (`⌘⌥K`).
- **Header strip:** Daemon health pill (`Running · Shadow` or `Running · Live` — clickable to toggle mode; or `Daemon Offline` with `Start Chief` button that runs `launchctl kickstart` off-main), active concurrency counter (`2/4 workers`), and `Audit Trail` drawer button.
- **Band 1 — Goal Composer (top):** Single-line outcome input with visible label, repo picker (defaults to `Auto-detect`), runtime picker (`Auto`, `Claude`, `Antigravity`, `Codex`), and single primary accent verb button (`Dispatch Goal`). Return dispatches optimistically.
- **Band 2 — Needs You (Batched Decision Inbox):** Hidden completely when empty (no clutter narrating emptiness — replaces with a calm single-line status `"All clear — Chief is managing N active threads"`). Each card displays:
  - Provenance pill with icon + text (never color alone): `Hard-stop`, `Product Call`, `Collision`, `Ready to Review`, `Approval`, `Circuit Breaker`.
  - Concise context (repo, branch, runtime badge, 2-line summary, exact preview of message/diff/command).
  - Verb actions (driven by `action_json`): `Approve & Send` (or `Create Draft PR` on `ready_to_review` cards), `Edit Reply…` (inline composer, preserves draft across ticks), `Jump to Tab` (via `tab focus <id>`) / `Open Worktree` / `Open Codex`, `Take Over` (sets thread `hands_off` and activates tab), `Dismiss`.
  - Uses a String-ID `ChiefFreeze` helper in `ChiefModels.swift` + shared `PointerClock` (made `internal` from `BoardView.swift`, 2s rest settle + draft hold) so cards never jump under the cursor or while typing.
- **Band 3 — Active Goals & Managed Threads (Dense Pro Ledger):** Tabular list (`monospacedDigit`) unifying **Claude Code (Acc 1 & 2), Antigravity (`agy`), and Codex (Desktop + CLI)**. Each row shows runtime icon+label, repo/branch, status pill, `verify` indicator, last activity, and a visible **Auto / Hands-off** toggle (`is_focused == 1` or in cooldown shows a separate `"Focused — Chief paused"` pill without overwriting the `Hands-off` toggle).
- **Audit Trail Sheet/Drawer:** Chronological feed of every autonomous (or shadow-logged) Chief action with timestamp, thread, reason, and 1-click **Interrupt / Take Over** on active threads.
- **Accessibility & HIG checks:** ≥ 28×28 pt pointer hit targets, full keyboard navigation with visible focus, WCAG AA contrast in Light & Dark modes, clean stacking at 200% text scale, zero subprocesses ever invoked from SwiftUI `body` or `.contextMenu`.

## 8. Reliability, Failure Handling & Verification Strategy

### Failure Modes & Recovery
- **Daemon crash / restart:** `launchd` (`KeepAlive: true`, `ThrottleInterval: 5`) restarts `chief`; on boot it reloads `~/.knife/chief.sqlite`, reconciles live tabs/sessions against stored state, and never re-sends an already-applied action (idempotent action keys per `(thread_id, last_screen_hash, action)`).
- **Knife not running:** Daemon stays alive supervising standalone `agy` and `codex` threads; `knifeClient` reconnects cleanly when Knife relaunches.
- **Stripped Finder environment:** Daemon and Knife resolve tool paths explicitly (`~/.local/bin`, `/opt/homebrew/bin`, `/usr/local/bin`, `/usr/bin`, `/bin`) instead of relying on interactive `.zshrc`.
- **SQLite WAL contention on external stores:** All reads of `conversation_summaries.db` and `~/.codex/*.sqlite` open in normal read-only mode (`{ readOnly: true }` + `PRAGMA busy_timeout = 1000`) so live `-wal` frames are always visible without blocking writers; `?immutable=1` is used strictly as a last-resort fallback when normal read-only open fails *and* no non-empty `-wal` file exists.
- **Dual-writer protection:** Chief checks live open file descriptors on `~/.gemini/antigravity-cli/presence/<id>.lock` via batched `lsof -F pn +d ~/.gemini/antigravity-cli/presence` (plus `conversation_summaries.db` `CASCADE_RUN_STATUS_RUNNING`) for Agy, and live PID ownership (`kill -0` + interactive status) for Claude before any headless resume.

### Verification Plan
1. **Unit & Policy Tests (`vitest` in `chief/`):**
   - Exhaustive `policy.ts` tests proving every hard-stop category (external comms, DB DDL, prod deploy, force-push, focus tab, 180s focus cooldown, `hands_off`, circuit breaker) is blocked in code even if mocked LLM says `auto_reply` with confidence `1.0`.
   - State machine transition tests (working → stalled → nudge → circuit breaker; permission prompt → auto-approve vs hard-stop).
   - `gitGuard.ts` tests against temporary git repos verifying collision detection and clean worktree creation/teardown.
   - Adapter parsing tests with real sanitized fixtures from Claude JSONL, Agy SQLite/JSONL, and Codex `state_5.sqlite`/rollout JSONL.
2. **Live Read-Only Smoke Test:** Run `chief status --once` against the live Mac (read-only!) and verify it accurately discovers active Claude, Antigravity, and Codex sessions without errors or mutations.
3. **KnifeKit & Swift Verification:**
   - `swift test` in `apple/KnifeKit` covering `ChiefModels` decoding, grouping, and freeze-on-move behavior.
   - `make mac` clean signed build (without clobbering `/Applications/Knife Terminal.app` until explicitly approved for install).
   - Stripped environment test: `env -i HOME=... USER=... SHELL=/bin/zsh PATH=/usr/bin:/bin:/usr/sbin:/sbin "<binary>" --qa chief ...` verifying zero PATH assumptions.
   - Visual inspection of rendered `--qa chief` PNGs across Light mode, Dark mode, narrow/wide widths, and 200% text scale.

## 9. Phased Delivery Plan

Each phase gets its own focused implementation plan (`docs/superpowers/plans/YYYY-MM-DD-chief-phaseN.md`), gated on the previous phase's real-world verification:

| Phase | Deliverable | Gate to Advance |
|---|---|---|
| **Phase 1: Observer + Shadow Mode** | `chief/` daemon, SQLite store, all 3 read adapters, collision detector, Knife socket read/focus verbs (`tab list`, `tab focused`, `tab focus`), Knife `ChiefView` + `--qa chief`, shadow-mode audit log | All unit/policy tests pass; live `chief status --once` discovers all 3 runtimes cleanly; `--qa chief` PNGs verified |
| **Phase 2: Live Autopilot + Decision Inbox** | Enable `live` mode toggle, Knife `tab type`/`key`/`open-agent`/`close` + `TabModel.autoAnswer` suppression, `codex queue` + safe `agy` actions, focus lock + 180s cooldown, `Needs You` approve/edit/take-over/interrupt flow | Shadow audit reviewed cleanly; end-to-end live test on a scratch repo tab confirms auto-unblock + hard-stop + focus protection |
| **Phase 3: Goal Orchestration + Critic + Teardown** | Goal intake/routing, worktree allocator/GC (`base_ref`), repo `verify` skill enforcement, cross-model critic pass, concurrency cap (4), automatic tab teardown + `Create Draft PR` / `Open Worktree` | End-to-end Goal run on a scratch repo proves worktree isolation, `verify` enforcement, critic bounce-back, and clean teardown |
| **Phase 4 (Follow-up)** | Knife iOS CloudKit mirror for Chief Decisions/Goals + HQ Mac mini (`im-hq-tv-1`) authenticated Tailscale remote adapter | Separate short spec & plan once Phases 1–3 are battle-tested locally |

## 10. Per-Project Chief, Sibling File-Overlap Radar & Integration Refinery (`chief/integrate`)

Each git repository group in Knife Terminal's sidebar (`TabGroupID.key`, normalized via `Repos.normalize(remote:)` → `github.com/owner/repo` or canonical repo path) gets its own dedicated **Project Chief**:

- **Canonical project grouping:** `resolveRepoCheckout` resolves `mainRepoPath` (shared git root across worktrees) and `projectKey` (byte-identical to Knife's `Repos.key(for:)`). Threads, Goals, Decisions, and Integrations carry `projectKey` so all sibling worktrees and clones of one repo unify cleanly.
- **Per-project sidebar entry & scoped view:** Each repo group in Knife's sidebar renders a compact **`chief`** row at the top of its tab list (showing active worker count, overlap alert, integration status, and open Needs You badge). Clicking opens `ChiefView` scoped to that `projectKey`, with a top project-switcher bar (`All Projects` + each active repo) and a **multi-idea batch launcher** (enter 1 or multiple lines → spawns each idea concurrently in its own isolated `chief/<slug>` worktree).
- **Live sibling file-overlap radar (`projectIntegrator.ts`):** Every tick, for any project with ≥ 2 active threads in distinct worktrees/branches, Chief computes modified files (`git diff --name-only <baseRef>...HEAD` + `git status --porcelain`) per thread and builds a live `overlapWarnings` map. In `live` mode, Chief sends one idempotent 1-line heads-up notice to overlapping non-focused sibling threads so agents stay interface-compatible before merge time.
- **Shared integration branch (`chief/integrate`):** Each project maintains a dedicated integration worktree (`~/Code/.worktrees/<repo>-chief-integrate` on branch `chief/integrate` off `baseRef`). As each Goal branch passes its individual `verify` + cross-model critic (or on manual **Sync Integration**), Chief auto-merges (`git merge --no-ff`) it into `chief/integrate` and runs the repo's **combined `verify`** on the integrated tree:
  - **Clean merge + green combined verify (`green`):** records branch in `mergedBranches` and enables **Create Combined Draft PR** (pushes `chief/integrate`, opens one draft PR listing all merged ideas + verify proof) while still allowing individual branch PRs and **Open Integration Worktree**.
  - **Merge conflict or combined semantic break (`fixing` → max 2 rounds):** spawns a focused background fix worker inside the integration worktree with exact conflict files or combined test/typecheck failures. If unresolved after 2 rounds (or in `shadow` mode), aborts clean if conflicted, marks `conflict`/`failed`, and raises a project-scoped Decision card (`Open Integration Worktree`, `Retry Integration`).
  - **Reset Integration:** resets `chief/integrate` cleanly back to `baseRef` for the next wave of ideas.

