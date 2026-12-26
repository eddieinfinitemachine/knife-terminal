# Chief for iPhone: talk, and one of your Macs does it

**Date:** 2026-12-25 · **Branch:** `chief-phone` (from a snapshot of `knife-2`) · **Status:** direction approved by Eddie 2026-12-25

## What it is
A native iPhone app called **Chief** with one job: hold a thought, say it, put the phone away.
Home is a record button. Top left opens the threads. A thread is one piece of work; talking inside it continues it.
Behind it, the existing `chief` daemon picks the project and agent (Claude, Antigravity or Codex) and does the work.

Eddie's decisions: native iOS; notifications built in; the MacBook does the work, and the HQ mini only when the MacBook is asleep;
transcription stays on the phone.

## Path of a request
1. **Phone** transcribes on device, saves a `request` message to iCloud, shows "Sent". Works offline: it queues and retries.
2. **Mac bridge** (inside Knife Terminal, which holds the iCloud entitlement) sees it, claims it, passes it to `~/.knife/chief.sock`.
3. **Chief** decides kind, project and runtime, runs it, and emits events.
4. **Mac bridge** writes the events back as messages, thread state and, when Eddie is needed or it is finished, an alert record that iCloud turns into a push.

## Which Mac
- Roles: `primary` (MacBook) and `backup` (mini), a setting on each Mac: default `off`, so installing a build changes nothing.
- A request is claimed by setting `claimedBy` with CloudKit's if-unchanged save, so two Macs can never both take it.
- `primary` claims at once. `backup` claims only a request that is **60 s old and still unclaimed**. No heartbeat is needed for that.
- A thread stays with the Mac that claimed it. Follow-ups go to that Mac. If it is asleep, the backup does **not** silently take over:
  after 60 s it applies the freshness rule below.
- While a job runs the Mac holds an idle-sleep assertion. A closed lid still sleeps. `leaseUntil` is renewed every 60 s while working (5 min long);
  the phone shows "MacBook went to sleep. It will carry on when it wakes." when a working thread's lease has passed. Started work is never restarted elsewhere by itself.

### Freshness rule (the mini does not have everything)
Measured 2026-12-25 on the 60 most recent projects: 15 are fully on GitHub, 19 have no GitHub copy, most of the rest have newer work on the MacBook only.
- The primary publishes, per recent project: name, remote, branch, head commit, `dirty` (count), `unpushed` (count), checkedAt.
- When the backup takes a request for a project: **clean and pushed** → fetch from GitHub and run. **Anything else** → it does not run. It posts a question:
  "Your MacBook has newer work on personal-os that isn't on GitHub." with choices **Wait for the MacBook** (default; returns the claim) and
  **Use the GitHub version** (only when there is a remote).
- No project involved (a question, an errand) → it runs on the backup.
- Nothing is pushed, copied or synced automatically to make a project eligible.

## Three kinds of job (Chief today only knows the first)
| kind | example | how it runs | finished when |
|---|---|---|---|
| `code` | "fix the crash on the coach screen" | existing Goal flow: own worktree, verify, critic | ready to review; tap to open a draft PR |
| `question` | "do you see the email from Apple" | read-only, no worktree | an answer |
| `errand` | "install the creative library on my iPhone" | in the project folder or home, no worktree | a report |

## Modes
`shadow` (today) · **`jobs`** (new: runs only work Eddie handed to Chief; every other session stays watch-only, exactly as in shadow) · `live`.

## What needs a tap
Before sending anything to anyone, deploying, spending, merging to main, deleting outside its own worktree, or changing a database schema,
the job stops and posts an `approval` with the **exact** text, recipients or command. Approving needs Face ID in the app; never voice, and never a button on the notification.
An approval covers that one action. If the content changes, it asks again.

## iCloud records (private database, new zone `ChiefZone`, the container Knife already uses)
A new zone, so no Knife build reads or trips over them. Types: `ChiefThread`, `ChiefMessage`, `ChiefMachine`, `ChiefAlert`. Fields are in
`apple/KnifeKit/Sources/KnifeKit/ChiefTalk.swift`, the single source for both sides. Rollback: delete the zone.

## Chief database (`~/.knife/chief.sqlite`), additive
`goals` + `kind TEXT NOT NULL DEFAULT 'code'`, `conversation_id TEXT`, `request_id TEXT` (unique when set), `session_id TEXT`.
New table `job_events (seq INTEGER PRIMARY KEY, conversation_id, goal_id, type, payload_json, created_at)`.
**Applying this to the live database waits for Eddie's yes.** Tests use temporary databases only. Rollback: the columns are ignored by the old build; the file is copied first.

## Socket contract: Mac bridge ↔ Chief (NDJSON JSON-RPC on `~/.knife/chief.sock`)
Requests:
- `job.submit {requestId, conversationId, text, runtime?: "claude"|"agy"|"codex", projectPath?, context?: [{role, text}]}` → `{goalId, duplicate}`. Idempotent on `requestId`.
  If the conversation has a live or finished job, this is a **follow-up**: resume the same agent session.
- `job.answer {conversationId, messageId, choice?: string, text?: string, approved?: boolean}` → `{ok}`
- `job.retarget {conversationId, projectPath?, runtime?}` → `{ok}` (stop, then restart on the new target)
- `job.stop {conversationId}` → `{ok}`
- `job.preview {text}` → `{kind, projectPath|null, projectName|null, runtime, confidence}` (used by the backup before it runs anything)
- `job.events {after: seq, limit?: number}` → `{events: [...], last: seq}` The bridge polls this and stores `last` only after iCloud accepted the write.
Event: `{seq, conversationId, goalId, type, at, payload}` where `type` is
- `started` `{projectName, projectPath, runtime, kind, title}`
- `progress` `{text}` one plain line, at most one per 20 s
- `question` `{messageId, text, choices: [string]}`
- `approval` `{messageId, title, exact, actionKind}`
- `result` `{text, links: [{title, url}], images: [absolutePath], ok}` text: outcome first, two short sentences, no paths, no jargon
- `stopped` `{text}`

Workers talk to Chief with a `chief job` CLI, never by having their screen scraped:
`chief job done --job ID --text "…" [--link "title|url"]… [--image path]… [--failed]` · `chief job ask --job ID --text "…" [--choice "…"]…` ·
`chief job approve --job ID --title "…" --kind send --exact-file path` (blocks until answered; exit 0 approved, 3 declined) · `chief job note --job ID --text "…"`.
