# Chief Phase 1 (Observer + Shadow Mode + Knife UI) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Build and verify Phase 1 of Chief — the standalone local orchestrator daemon (`chief/`) monitoring Claude Code (both accounts), Antigravity (`agy`), and Codex (Desktop + CLI) in safe `shadow` mode, plus Knife Terminal's `Chief` view (`⌘⇧M`) and headless `--qa chief` visual verification.

**Architecture:** `chief/` runs as a standalone Node 22+ TypeScript daemon inside `~/Code/experiments/knife-terminal/chief/` backed by built-in `node:sqlite` (`~/.knife/chief.sqlite`) and a `0600` Unix domain socket (`~/.knife/chief.sock`). Knife Terminal exposes read/focus/control socket verbs (`tab list`, `tab focused`, `tab focus`, `tab open-agent`, `tab close`), forwards hook/focus events off-main to Chief, suppresses conflicting `TabModel.autoAnswer` timers when Chief owns or escalated a tab, and renders a calm, zero-chime **Chief** view built from stateless `ChiefFaces` components shared with `--qa chief`.

**Tech Stack:** TypeScript (ESM, Node 25.9 built-in `node:sqlite`, `vitest`), Swift 5.9 / SwiftUI / `KnifeKit` (`swift test`, `xcodegen`, `xcodebuild`).

**Spec:** `docs/superpowers/specs/2026-12-24-chief-design.md`

---

### Task 1: Scaffold `chief/` Package, Domain Types & Finder-Safe Config

**Files:**
- Create: `chief/package.json`
- Create: `chief/tsconfig.json`
- Create: `chief/src/types.ts`
- Create: `chief/src/config.ts`
- Test: `chief/src/test/config.test.ts`

- [ ] **Step 1: Create `chief/package.json` and `chief/tsconfig.json`**
  - ESM (`"type": "module"`), `typescript`, `tsx`, `vitest`, `@types/node` (zero native addons).
  - Scripts: `"test": "vitest run"`, `"typecheck": "tsc --noEmit"`, `"build": "tsc"`, `"chief": "node bin/chief.mjs"`.
- [ ] **Step 2: Write failing config test (`chief/src/test/config.test.ts`)**
  - Tests default paths (`~/.knife/chief.sqlite`, `~/.knife/chief.sock`), Finder-safe PATH augmentation (`~/.local/bin`, `/opt/homebrew/bin`, `/usr/local/bin`), and reading `~/.knife/claude-accounts.json` preserving `config_dir: null` for Account 1.
- [ ] **Step 3: Implement `chief/src/types.ts` and `chief/src/config.ts`**
  - Define `RuntimeKind`, `ThreadHost`, `ThreadState`, `AutonomyPref`, `OperatingMode`, `ManagedThread`, `GoalRecord`, `DecisionKind`, `DecisionRecord`, `WorktreeLease`, `AuditEntry`, `ChiefSnapshot`, `KnifeTabInfo`, `ChiefConfig`, `ClaudeAccountConfig`.
- [ ] **Step 4: Install deps (`pnpm install` or `npm install` in `chief/`), run `npm test` and `npm run typecheck`**
  - Expected: PASS, zero TS errors.

---

### Task 2: SQLite Durable Store (`node:sqlite`)

**Files:**
- Create: `chief/src/db/schema.ts`
- Create: `chief/src/db/store.ts`
- Test: `chief/src/test/store.test.ts`

- [ ] **Step 1: Write failing store tests (`chief/src/test/store.test.ts`)**
  - Tests schema creation (`goals`, `threads`, `decisions`, `worktree_leases`, `audit_log`, `kv`).
  - Tests `threads.autonomy` (`auto` | `hands_off`) surviving `is_focused` transitions cleanly.
  - Tests partial unique index `idx_audit_applied_key`: inserting `shadow_logged` with `action_key = "t1:h1:nudge:0"` does NOT block inserting `applied` with the same key; inserting a second `applied` with the same key IS rejected/deduped; `nudge:1` succeeds.
  - Tests snapshot assembly (`getSnapshot()`).
- [ ] **Step 2: Implement `chief/src/db/schema.ts` and `chief/src/db/store.ts`**
  - WAL mode, `PRAGMA busy_timeout = 5000`, `PRAGMA foreign_keys = ON`.
  - Typed methods: `upsertThread`, `listThreads`, `setThreadAutonomy`, `updateFocusState`, `createGoal`, `listGoals`, `updateGoal`, `createDecision`, `listOpenDecisions`, `resolveDecision`, `recordAudit`, `hasAppliedAction`, `listAudit`, `getMode`/`setMode`, `getSnapshot`.
- [ ] **Step 3: Run `npm test`**
  - Expected: PASS.

---

### Task 3: Hard-Coded Policy Engine & Zero-Token State Machine

**Files:**
- Create: `chief/src/core/policy.ts`
- Create: `chief/src/core/stateMachine.ts`
- Test: `chief/src/test/policy.test.ts`

- [ ] **Step 1: Write failing policy & state-machine tests (`chief/src/test/policy.test.ts`)**
  - Every hard-stop category blocked in code even if LLM returned `{decision: "auto_reply", confidence: 1.0}`:
    - external comms (`send.mjs`, `wg.mjs`, Slack post, email, iMessage)
    - DB DDL (`prisma db push`, `drizzle-kit push`, `DROP TABLE`, `ALTER TABLE`)
    - prod deploy / app replace (`vercel --prod`, `make install-mac`)
    - destructive / merge (`git push --force`, `rm -rf /`, `git merge main` without `allow_auto_merge`)
  - Focus protection: `is_focused === 1` blocks action; `focus_released_at` 179s ago blocks action; `focus_released_at` 181s ago allows action when `autonomy === 'auto'`; `autonomy === 'hands_off'` ALWAYS blocks action regardless of focus or cooldown.
  - Stall ladder: 90s unchanged → nudge #0 (`enter`), #1 (`continue`), #2 (`checking in`), #3 (`nudge_count >= 3`) → `circuit_breaker` Decision; progress hash advance resets `nudge_count` and `auto_turn_count` to `0`.
  - Safe fast paths: `~/Code/` trust prompt → auto-approve; safe local test/read tool prompt → auto-approve; Claude context-limit warning → `/compact` (never on Codex/Agy); `rate_limited` → pause stall nudges.
- [ ] **Step 2: Implement `chief/src/core/policy.ts` and `chief/src/core/stateMachine.ts`**
- [ ] **Step 3: Run `npm test`**
  - Expected: PASS.

---

### Task 4: Git Checkout Collision Detector & Worktree Inspector

**Files:**
- Create: `chief/src/core/gitGuard.ts`
- Test: `chief/src/test/gitGuard.test.ts`

- [ ] **Step 1: Write failing git guard tests (`chief/src/test/gitGuard.test.ts`)**
  - Creates a temporary git repo + a second git worktree in `os.tmpdir()`.
  - Verifies two active threads in the same checkout (even different subdirs) trigger a collision on the newer thread.
  - Verifies one thread in main checkout + one thread in a separate worktree do NOT collide.
  - Verifies `resolveRepoInfo(cwd)` returns `{ topLevel, branch, baseRef, isWorktree }` cleanly without throwing on non-git dirs.
- [ ] **Step 2: Implement `chief/src/core/gitGuard.ts`**
- [ ] **Step 3: Run `npm test`**
  - Expected: PASS.

---

### Task 5: Knife Terminal Socket Extensions & `KnifeClient`

**Files:**
- Modify: `apple/macOS/AppModel.swift` (`handleTabCommand`, `markAttention`, `notifyChief`)
- Modify: `apple/macOS/WindowController.swift` (`showChief`, active-tab focus notify)
- Create: `chief/src/ipc/knifeClient.ts`
- Test: `chief/src/test/knifeClient.test.ts`

- [ ] **Step 1: Implement Knife socket verbs in `apple/macOS/AppModel.swift`**
  - Add `tab list` (JSON array with `id`, `title`, `cwd`, `shellPid`, `sessionId`, `agyConversation`, `transcriptPath`, `agents`, `status`, `working`, `attention`, `needsYou`, `askPending`, `limited`, `focused`, `activity`, `lastActivityMs`).
  - Add `tab focused` (`{"tabId": <Int|null>, "appActive": <Bool>}`).
  - Add `tab focus <id>` (activates tab, clears `showBoard`/`tasksView`/`showChief`, brings window forward).
  - Add `tab open-agent <json>` (`{"runtime","dir","resumeId?","claudeConfigDir?","activate?"}`, defaulting `activateIt: false`, no `NSApp.activate`, routing Claude via `ClaudeAccounts.shared`).
  - Add `tab close <id>` (closes tab cleanly via owner `KnifeWindowController`).
  - Add off-main fire-and-forget NDJSON notifier to `~/.knife/chief.sock` on hook events and focus/app-active changes (`NSApplication.didBecomeActiveNotification` / `didResignActiveNotification` + `WindowController.activeId`).
  - Update `markAttention` to also exclude `wc?.showChief`.
- [ ] **Step 2: Write failing `knifeClient` test against a mock Unix socket (`chief/src/test/knifeClient.test.ts`)**
- [ ] **Step 3: Implement `chief/src/ipc/knifeClient.ts`** (gracefully returns offline/empty when Knife isn't running, handles half-close EOF protocol matching `knife-job.sh`).
- [ ] **Step 4: Run `npm test`**
  - Expected: PASS.

---

### Task 6: Three Local Read Adapters (`claudeAdapter`, `agyAdapter`, `codexAdapter`)

**Files:**
- Create: `chief/src/adapters/adapter.ts`
- Create: `chief/src/adapters/sqliteRead.ts` (shared WAL-safe read-only opener with `busy_timeout = 1000` and strict `?immutable=1` fallback only when no non-empty `-wal` exists)
- Create: `chief/src/adapters/claudeAdapter.ts`
- Create: `chief/src/adapters/agyAdapter.ts`
- Create: `chief/src/adapters/codexAdapter.ts`
- Test: `chief/src/test/adapters.test.ts`

- [ ] **Step 1: Write failing adapter unit tests (`chief/src/test/adapters.test.ts`)**
  - Tests `sqliteRead.ts` reading live uncommitted WAL frames from a WAL-mode SQLite fixture.
  - Tests `claudeAdapter.ts`: Account 1 (`config_dir: null`) omits `CLAUDE_CONFIG_DIR`; Account 2 sets `CLAUDE_CONFIG_DIR`; Knife tab deduplicates session JSON by `sessionId`; `askPending` maps to `waiting_input`; `needsYou` maps to `waiting_approval`.
  - Tests `agyAdapter.ts`: queries `conversation_summaries` with running-child subquery `WHERE c.parent_conversation_id = s.conversation_id AND c.status = 'CASCADE_RUN_STATUS_RUNNING'`; parses `lsof -F pn +d` output into active lock IDs; deduplicates against Knife `agyConversation`.
  - Tests `codexAdapter.ts`: reads `state_5.sqlite` `threads` + `queue_1.sqlite` + rollout JSONL tail; merges with Knife Codex tab by `cwd`/`shellPid`.
- [ ] **Step 2: Implement `adapter.ts`, `sqliteRead.ts`, `claudeAdapter.ts`, `agyAdapter.ts`, `codexAdapter.ts`**
- [ ] **Step 3: Run `npm test`**
  - Expected: PASS.

---

### Task 7: Chief Unix Socket IPC Server, Shadow Orchestrator Loop & CLI

**Files:**
- Create: `chief/src/ipc/server.ts` (`0600` `~/.knife/chief.sock`, JSON-RPC 2.0 + NDJSON `subscribe`)
- Create: `chief/src/core/orchestrator.ts` (2.5s tick + instant hook/focus wakeup, shadow & live plumbing, collision detection, audit logging, decision CRUD)
- Create: `chief/bin/chief.mjs` (`daemon`, `status [--once] [--json]`, `decisions`, `audit`, `mode <shadow|live>`, `goal <text>`)
- Create: `chief/launchd/com.zelig.chief.plist.template`
- Test: `chief/src/test/ipcAndOrchestrator.test.ts`

- [ ] **Step 1: Write failing IPC + shadow orchestrator integration test (`chief/src/test/ipcAndOrchestrator.test.ts`)**
  - Starts server on temp Unix socket, verifies `0600` file permissions, tests `snapshot`, `subscribe` push updates, `thread.setAutonomy`, `goal.create`, `decision.resolve`, `mode.set`, and shadow-mode audit logging without ever calling `sendInput`.
- [ ] **Step 2: Implement `server.ts`, `orchestrator.ts`, `bin/chief.mjs`, and `launchd` template**
- [ ] **Step 3: Run `npm test` and live read-only smoke test (`node chief/bin/chief.mjs status --once`)**
  - Expected: all unit/integration tests PASS; live `--once` discovers actual local Claude, Antigravity, and Codex sessions cleanly with exit code 0.

---

### Task 8: `KnifeKit` Chief Models & Freeze Helper

**Files:**
- Create: `apple/KnifeKit/Sources/KnifeKit/ChiefModels.swift`
- Test: `apple/KnifeKit/Tests/KnifeKitTests/ChiefModelsTests.swift`

- [ ] **Step 1: Write failing Swift tests (`ChiefModelsTests.swift`)**
  - Decoding `ChiefSnapshot`, `ChiefThread`, `ChiefGoal`, `ChiefDecision`, `ChiefAuditEntry`.
  - Testing `ChiefFreeze` (String-ID order freeze while pointer moves or draft is active, then release).
  - Testing `shouldSuppressAutoAnswer` matrix across offline / shadow / live / focused / hands_off / open-decision states.
- [ ] **Step 2: Implement `ChiefModels.swift`**
- [ ] **Step 3: Run `cd apple/KnifeKit && swift test`**
  - Expected: ALL tests pass (existing 80+ plus new Chief tests).

---

### Task 9: Knife macOS `ChiefClient`, `ChiefFaces`, `ChiefView`, Menu & Timer Guard

**Files:**
- Create: `apple/macOS/ChiefClient.swift` (off-main async Unix socket client for `~/.knife/chief.sock`, exposes `snapshot`, `connected`, `shouldSuppressAutoAnswer`, optimistic actions, off-main `launchctl kickstart` for `Start Chief`)
- Create: `apple/macOS/ChiefFaces.swift` (pure stateless SwiftUI views matching Knife `TermTheme`, Helvetica Now + JetBrains Mono, WCAG AA, 200% text scaling, `tabular-nums`, provenance pills, zero subprocesses in `body`)
- Create: `apple/macOS/ChiefView.swift` (live view wiring `ChiefClient`, `ChiefFreeze`, `PointerClock`, Goal Composer, Needs You inbox, Managed Threads ledger, Audit Trail sheet)
- Modify: `apple/macOS/BoardView.swift` (make `PointerClock` `internal`)
- Modify: `apple/macOS/TabModel.swift` (guard `autoAnswer` with `ChiefClient.shared.shouldSuppressAutoAnswer(tabId: id)`)
- Modify: `apple/macOS/AppDelegate.swift` (add `View -> Chief` `⌘⇧M`, clear `showChief` in `toggleBoard`/`toggleTasks`/`toggleChatView`)
- Modify: `apple/macOS/ContentView.swift` (add `chief` toggle + Needs You badge in `FooterViewSwitch` and no-tab fallback; route `controller.showChief` to `ChiefView`)

- [ ] **Step 1: Implement `ChiefClient.swift`, `ChiefFaces.swift`, `ChiefView.swift`, and wire Knife entry points**
- [ ] **Step 2: Regenerate Xcode project and build (`make mac`)**
  - Expected: `BUILD SUCCEEDED` with zero errors (do NOT overwrite `/Applications/Knife Terminal.app` without Eddie's explicit go-ahead).

---

### Task 10: Headless `--qa chief` Visual Verification & Stripped-Env Smoke Check

**Files:**
- Modify: `apple/macOS/QAModes.swift` (add `--qa chief <out.png> [--width N] [--height N] [--dark|--light] [--scale S]` rendering realistic multi-runtime fixtures through `ChiefFaces`)

- [ ] **Step 1: Implement `--qa chief` in `QAModes.swift` and rebuild (`make mac`)**
- [ ] **Step 2: Run headless renders under stripped Finder environment (`env -i ...`)**
  - Render Dark wide (`1440×1100`), Light wide (`1440×1100`), Narrow (`860×1000`), and 200% text scale (`--scale 2.0`).
- [ ] **Step 3: Inspect every rendered PNG directly with `read_file` and fix any visual, contrast, clipping, or hierarchy defects**
- [ ] **Step 4: Run full verification suite (`cd chief && npm test && npm run typecheck`, `cd apple/KnifeKit && swift test`, `node chief/bin/chief.mjs status --once`) and update `tasks/todo.md` with review notes.**
