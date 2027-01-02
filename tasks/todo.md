# Sidebar: sections, starring, drag-and-drop + tab coding status (2026-08-26)

Plan: /Users/eddie/.claude/plans/silly-petting-puppy.md

- [x] Part A: tab status word — TabStatus enum on TabModel, set in AppModel/WindowController, label in TabRow
- [x] B1: Support.swift — ProjectSection, ProjectMeta, SidebarMeta, loadMeta/saveMeta
- [x] B2: Support.swift — autoSection + sectioned pure functions
- [x] B3: ContentView.swift — ProjectRow extraction (star button + context menu), sectioned idle rendering, LazyVStack, search-mode flat list, onSubmit fix
- [x] B4: ContentView.swift — ProjectRowDrop / ProjectSectionDrop, liveMove/commitDrop, TabReorderDrop hardening, container onDrop clears both drags
- [x] Build + diff review — full diff verified against plan (Fable); unsigned `xcodebuild` BUILD SUCCEEDED
- [x] Fix local signing: Debug uses macOS/KnifeMacDev.entitlements (no iCloud/push) + Zelig team 5VY7X6W92A; Release keeps CW&T entitlements (now per-config CODE_SIGN_ENTITLEMENTS in project.yml — the xcodegen `entitlements:` block forced one file on all configs). `make mac` + `make install-mac` work again.
- [ ] Manual QA per plan checklist — app installed to /Applications, relaunch to test. Note: locally built Debug apps have CloudKit disabled (runtime guard), so no iOS sync from dev builds.

## Review

- Full diff across the 5 files reviewed against the approved plan — matches (Part A status word; Part B sections/star/drag-drop, order-array + override semantics as designed).
- `xcodebuild … CODE_SIGNING_ALLOWED=NO build` → BUILD SUCCEEDED.
- The CloudKit-entitlement guard in AppModel.swift init is Eddie's pre-existing uncommitted change (verified via relay transcript: seen in a read, not authored) — untouched.
- **Blocker for QA/install**: `make mac` (signed) fails at provisioning before compiling — "No Accounts" + no profile for `com.cwandt.knifeterminal` for CLI xcodebuild. Pre-existing environment state (possibly since the hardened-runtime change, 47ed32b), not caused by these edits. Build from Xcode.app or add the account for CLI builds, then run the QA checklist in the plan.

## Fix round 2 — sidebar project drag felt broken in use (2026-08-27)

Manual QA finally happened (Eddie: "moving projects around in sidebar is not working well").
Five defects found in `apple/macOS/ContentView.swift`, all fixed:

- [x] **Drag start cancelled/glitched.** `.onDrag` wrote `@State` synchronously, re-rendering the
      row while AppKit was opening the drag session. Now deferred via `DispatchQueue.main.async`
      (both project rows and tab rows).
- [x] **List reflowed the instant you picked a row up.** Empty section headers were revealed by
      `|| draggingProject != nil`, pushing every row down mid-drag so the row under the cursor was
      no longer the one grabbed. Headers now always render — layout is fixed while dragging.
- [x] **Drops that snapped back.** The container-level `.onDrop` discarded the live order with a
      bare `rebuild()`, and a project released over the tab list hit `TabReorderDrop`, which
      committed nothing. All four drop targets now funnel through one `endDrag()` that persists
      whatever order is on screen, so releasing anywhere in the sidebar sticks.
- [x] **Section-header drops landed by recency, not where dropped.** Header hover now live-moves
      the row to the top of that section (`liveMove(_:into:)`) and the drop snapshots that order.
- [x] **Two parallel drag optionals** (`draggingTabId` / `draggingProject`) with identical
      `public.plain-text` payloads → replaced by one `SidebarDrag` enum, so a tab dragged over a
      project row (or the reverse) can't be misread as a drag of the target's own kind.
- [x] `commitDrop` takes the path explicitly instead of writing `@State` and reading it back in
      the same call (context-menu "move to …" relied on that round-trip).

Verified: `xcodebuild … CODE_SIGNING_ALLOWED=NO` and `make mac` (signed) both BUILD SUCCEEDED.
The provisioning blocker noted in the previous round is gone — signed CLI builds work again.
Still needs a hands-on pass in the running app: `make install-mac`, relaunch, drag within a
section, across sections, onto a header, onto a collapsed header, and onto blank space.

# Restore every working Claude tab on relaunch (2026-09-09)

Problem: session.json only carries `cmd` for tabs opened from the sidebar (`claude -c`), so
tabs where `claude` was started by hand come back as bare shells, and `-c` resumes "most
recent in cwd" — two tabs in the same project both resume the same conversation.

- [ ] TabModel: `claudeSessionId` (from hook payloads) + `claudeRunning` (pgrep under the tab's shell)
- [ ] AppModel.handleSocketMessage: record `session_id` per tab; clear on SessionEnd
- [ ] saveSession: cmd = `claude --resume <id>` if known, else `claude -c` if claude is live, else restoreCmd
- [ ] SavedTab.fixed: keep the project name pinned only for sidebar-opened tabs (legacy files keep old rule)
- [ ] Build + install

# iOS mirror without CW&T (2026-09-09)

Zelig (5VY7X6W92A) is a paid team, so both apps run under Zelig ids and Zelig's own container:
- [x] CloudSync.containerID reads KnifeCloudContainer (Info.plist ← KNIFE_CLOUD_CONTAINER build setting), CW&T default
- [x] Makefile: XCODEBUILD_FLAGS_IOS + `make install-ios` (devicectl) — committed, pushed to the PR branch
- [x] local.mk (gitignored): com.zelig.knifeterminal / .ios, iCloud.com.zelig.knifeterminal, *.zelig.entitlements (git-excluded), IOS_DEVICE = EC PRO
- [x] Mac: built, installed to /Applications with Zelig container + push entitlements (Xcode auto-provisioning created the App ID + container)
- [x] iOS: built, installed on EC PRO via devicectl
- [ ] Eddie: relaunch Knife on the Mac, open Knife on the phone (same Apple ID as the Mac, eddiemc27@mac.com), confirm tabs appear
- [x] iOS restyle to match the Mac: KnifeStyle.swift (ui()/mono(), TermTheme.current(scheme), RGB→Color), Helvetica Now bundled locally (apple/Fonts/HelveticaNow*, git-excluded), theme backgrounds/accent/attention throughout; built + installed on EC PRO

# Session board (2026-09-09)

One screen with every live agent session as a card: status, the last exchange from its
transcript, and a reply box that types straight into that tab. ⌘⇧B / footer "board" toggles it
in place of the terminal pane; click a card header to jump into the tab.

- [ ] TabModel.runningAgent ("claude" | "codex" | nil) via the existing pgrep; claudeRunning = runningAgent == "claude"
- [ ] TranscriptReader.messages(forCwd:sessionId:) — exact ~/.claude/projects/<slug>/<session>.jsonl when the tab's session id is known, else the newest-in-cwd fallback; chatData(forCwd:sessionId:) wraps it; SyncPublisher passes tab.claudeSessionId
- [ ] KnifeWindowController.showBoard (@Published); AppDelegate View ▸ "Session Board" ⌘⇧B; FooterBar "board" button
- [ ] ContentView: board replaces TerminalPane when showBoard
- [ ] BoardView.swift: adaptive grid of SessionCard (needs-input first), 2 s transcript refresh off the main thread, reply field (text, then CR 0.25 s later, like the phone), header tap → activate tab + close board
- [x] Build + install (signed Debug, BUILD SUCCEEDED) — hands-on check pending Eddie's relaunch

# iOS: readability, status grouping, alerts off (2026-09-10)

- [x] No more one-line truncation: session + project titles wrap to two lines; the nav bar
      shows the full title (middle-truncated) with the project folder beneath it; tool lines
      in the chat expand on tap
- [x] Sessions grouped: needs input / working / idle, counts in the headers, attention color
      on the first — same order as the Mac sidebar and board
- [x] Each row carries the last exchange (Claude's newest reply, or the tool it's running),
      decoded once per sync into a snippet map rather than per row on scroll
- [x] Mirror readability: prose wraps on words, box drawing still on characters; text-size
      menu (small/medium/large) plus "fit Mac width", which solves for the size that makes
      the Mac's own column count fit — landscape then shows the desktop layout unwrapped
- [x] Cleanups: "projects" header is a header again (the sentence moved to a footer), the
      internal device label is gone from the footer
- [x] Notifications: visible pushes are opt-in behind a switch, default off — the alert
      subscription is deleted server-side and the badge cleared when off. Silent sync pushes
      are untouched, so the mirror stays as fresh as before.

# Sidebar grouping is buggy + "active" = worked on in the last 24h (2026-09-14)

Eddie: "its super buggy. also active should be projects that have been worked on in the past 24 hours"

Defects found by reading (grouping shipped without driving the app — see lessons.md):
1. Tab drag across groups: moveTab reorders the flat array but rows are shown grouped, so the
   row doesn't go where dropped and the list reflows under the cursor mid-drag.
2. Clicking a ready / needs-input tab resets its status, so the row jumps out from under the
   cursor into another group. Focusing the window does the same to the current tab.
3. Every keystroke sets status .idle, so a working tab you type into flaps working ↔ active.
4. active/dormant hung off a 3 s process scan: new sessions flash dormant → active.
5. Board cards push/pop the pointing-hand cursor; a card reordering while hovered unbalances
   the stack and the cursor sticks (same bug on the sidebar resize handle).

Plan:
- [x] TabModel.lastActivity (hook events, typing, open), persisted in session.json
- [x] Groups: needs input · working · ready · active (touched < 24h) · dormant — no process scan
- [x] Selected tab keeps the group it was clicked in until you switch away or its status truly changes
- [x] Tab drag only reorders within the dragged tab's group
- [x] Typing clears ready/needs-input but not working unless it's Esc or ^C (interrupts send no Stop hook)
- [x] Cursor: onContinuousHover + set() instead of push/pop (board cards, resize handle)
- [x] Projects: active = touched in the last 24h (was 30 days)
- [x] Build + install (BUILD SUCCEEDED); 14 logic checks pass against the extracted source
      (groups, 24h boundary both sides, old session file, lastActive round-trip, interrupt bytes)
- [ ] Hands-on pass by Eddie: click a ready tab (row should stay put), drag within and across
      groups, type into a working tab, Esc a working tab, hover board cards then move away

## Follow-up: "when clicking on an item in active it doesnt highlight" (2026-09-14)

Cause: the highlight was correct (it marks the clicked tab id) but the row wasn't under the
pointer anymore. The selection pin from the previous round unpinned the old selection on the
next click; that tab left "ready", landed in "active", and shifted the rows being clicked by one.
Hook events on other sessions also reflowed the groups above "active" mid-press.

- [x] Remove the selection pin (WindowController.pinned / displayGroup / sameGroup)
- [x] Freeze group membership while the pointer is over the tab list; order stays live for drags
- [x] Unfreeze on hover exit (animated) and on window resign-key (parked pointer never exits)
- [x] Drag guard compares the group shown on screen, via a closure from the sidebar
- [x] Build + install
- [ ] Hands-on by Eddie: open a ready tab, then click a row in active — highlight should be on
      the row under the pointer; move the pointer off the sidebar and the opened tab slides to active

## 2026-09-25 — merge upstream v1.2.6–v1.2.30 (chat view, git panel, prompts, transcripts)

- [x] Fetch origin (Che-Wei) — 25 commits, 28 files; 10 conflicting files
- [x] Resolve: keep grouped sidebar/board/Helvetica chrome, take chat view + git panel + screen prompts + incremental transcript reader
  - one session-id tracker: upstream's `TabModel.sessionId` (set from any hook, cleared on SessionEnd); my `restoreCommand` still checks claude is running before `--resume`
  - `BoardView` + `SyncPublisher` read transcripts through upstream's `TranscriptReader.source/chat` (hook-reported path, sibling tabs excluded)
  - footer: upstream's bordered buttons in `ui()`; `terminal | chat | board` is one segment
  - project rows: upstream's Finder / repo-page links appended to my rename/star/move menu (`ProjectRow.links`)
  - iOS: upstream's greyed echo + prompt card mapped onto `theme.accent/attention` (my fork dropped `knifeAccent`); tool detail shows when the row is expanded
  - typing still doesn't clear `working` (my flap fix); it does clear `limited`
- [x] `make mac` BUILD SUCCEEDED · `make ios` BUILD SUCCEEDED · KnifeKit `swift test` 9/9
- [ ] Not run live (Claude runs inside Knife — Eddie relaunches): `make install-mac`, then check chat view ⌘⌥C, git panel ⌘⌥B, board segment, a permission prompt in chat, project right-click links
- [ ] Decide: leave ChatPane/GitPanel in Space Mono (upstream) or move their chrome to `ui()` — left as upstream for now to keep future merges clean

## Tab rows: double-click rename + "name | context" (2026-10-05)

First pass landed on the project list (lower sidebar) — Eddie: "i relaunched it but dont see it". Reverted; "top sidebar" = the open tabs.

- [x] Tab row label is `name | context` (context regular weight, dimmed, tail-truncated; tooltip has the full line); board cards and the phone's tab title carry it too
- [x] Context comes from Claude Code's own terminal title (its running summary of the conversation, "✳ …"). Project tabs ignored OSC titles before; now a fixed-name tab routes them into `context` (glyph stripped; "Claude Code"/shell names/the tab's own name or directory ignored, last real one stays)
- [x] Double-click a tab row → "rename tab" alert with name + context fields. A typed context is pinned until cleared; renaming a plain shell fixes its name so titles feed context from then on
- [x] Persisted in session.json (context, contextPinned, fixed) so restored tabs keep their label until Claude re-titles them
- [x] Build + `make install-mac` succeeded
- [ ] Hands-on QA after relaunch: a project tab running Claude shows `name | summary` once Claude titles it; double-click opens the alert on the row clicked; typed context survives a relaunch

## Zach's features → Swift Knife (2026-10-27)

Source: zachcooperdesigns/knife-terminal (remote `zach`), an Electron app in `desktop/` (Windows + a Mac DMG
from GitHub Actions). Its code is reference only — nothing from `desktop/` is merged. Eddie picked three
features to rebuild in the Swift app; the rest (prompt rail, typed-input selection/undo, Ctrl+V screenshot
paste, auto-trust, project folders, text size, contrast nudge, Infinite Machine look, claude on/off) stay open.

- [x] Commit the 10-05 tab-rename WIP on its own first (91a85cf)
- [x] Insert-without-sending: one path that drops text into the active tab (typed for Claude, bracketed paste for a shell, the chat composer when chat view is up)
- [x] Saved prompts: sidebar "prompts" section + a per-repo section (repo = normalized origin remote, so clones/worktrees share); ~/.knife/prompts.json; click inserts, right-click paste/copy/edit/scope/delete, + adds
- [x] Clipboard pile: terminal copies + OSC 52 land in a "clipboard" section (newest first, max 20, shown only when non-empty); click inserts and removes, right-click removes, clear empties
- [x] Project right-click: continue last chat (or switch to the tab that has it), resume chat ▸ recent chats with titles + age (✓ if open), new chat
- [x] `make mac` BUILD SUCCEEDED + unit checks on the pure parts (repo key, chat titles)
- [ ] Hands-on QA after Eddie relaunches: ⌘C and Claude's /copy fill the pile; a prompt click in a Claude tab vs a shell vs chat view; the add sheet (⌘↩ saves); repo section after a cd; project menu checkmarks + switching to an open tab

Notes: chat-view copies aren't captured (SwiftUI text selection has no hook). OSC 52 is caught by a pass-through terminalDelegate (ClipboardTap) — a SwiftTerm upgrade that adds delegate methods needs them forwarded there. The project menu's chat list is built in its own view's body, which SwiftUI runs once per right-click, not per render (measured).

### Batch 2 (Eddie: "do the rest" — he already has screenshot paste)

Four agents in parallel worktrees off 30150a2 (~/Code/.worktrees/knife-zach-*), merged back one at a time:

- [x] input (merged 4eda3f6; model tests 94/94) — Shift+arrow/Home/End highlight of typed input, type/Backspace replace it, ⌘X/⌘C, ⌘Z/⌘⇧Z; mouse selection in the input cuts (main screen only, drops tracking when unsure). Depends on Claude Code keeping the terminal cursor on its caret — if not, it switches itself off there without sending wrong keys. One-row highlights; Shift+Enter, clicks, sidebar inserts end tracking
- [x] textsize — ⌘+/⌘−/⌘0 for every terminal, persisted (36f4d28, on main)
- [ ] contrast — held: SwiftTerm has no per-cell color hook; the palette-nudge fallback greys out black-on-green badges and misses truecolor. Real fix is ~15 lines in SwiftTerm getAttributes (needs a fork/vendored copy — Eddie's call). Attempt kept on zach-port/contrast-palette
- [x] sidebar (merged 8e59586; folder tests 55/55) — claude on/off footer switch (⌘T/+ start claude when on; ⌥⌘T and shift-click = shell; right-click + menu); your own root folders; sidebar folders inside status sections (nested, collapsible, drag to file)
- [x] rail (merged 92b774f; trust+rail tests 91/91) — prompt ticks beside a Claude tab, hover to read, click to scroll back to it; auto-trust folders whose remote owner is yours (~/.knife/config.json trustedOwners) in ~/.claude.json. ~/.knife/config.json pre-created with eddieinfinitemachine, infinite-machine, waldenmeditation (gh account + admin orgs) — the app's own seed would also have trusted cheewee2000 and ramp-public. Gaps: one-line `cd x && claude` races the follow check; SwiftTerm's 500-line scrollback limits how far back the rail can jump outside fullscreen mode
- [x] Merge all four, `make mac`, re-run every logic test
- [~] Infinite Machine look (a6aecda) — REVERTED 09a3c01, Eddie prefers the old look; features keep the old styling.: tokens in ThemeManager (Tone / Color.ink…live), Helvetica Now Display Regular only, numbered section labels, solid ink active tab, 48pt header (repo label + chat title), SF Mono terminal, #00ff57 dot
- [x] All suites green on final main (pile, folders 55, trust/rail 91, input 94); `make install-mac` 19:06
- [ ] Eddie relaunches; hands-on QA of everything above (none of it has been driven by hand)
- [x] Board showed "no live agent sessions" with 22 tabs: transcript LRU (16) thrashed against the board's 2 s full scan, re-parsing ~560 MB every pass; SyncPublisher parsed on main. Fixed in e0f0721, installed. Check after relaunch: board fills within ~10 s of first open

## Expandable projects in the sidebar (2026-10-27)

- [x] ▸ on a hovered project row (trailing, after the star; ▾ stays while open) expands it; persisted in `knife.expandedProjects` (one path per line)
- [x] Up to 8 recent chats under it, one indent deeper: title, ✓ if a tab has it, age; click = switch to that tab or `claude --resume <id>`; right-click open / copy session id; "no chats yet" when empty
- [x] Chats read off the main thread; refreshed on rebuild / window key / pointer leaving the sidebar, never while the pointer is on it (only first loads land then)
- [x] Project row + its chats are one ForEach unit (drag carries them); chats aren't drag sources and a drop on them only ends the drag
- [x] Not in ⌘K search results or "elsewhere" rows; `make mac` + ExpandedProjects tests 13/13
- [ ] Hands-on QA after Eddie relaunches: disclosure click doesn't open a tab; drag a project with chats open, drop on its own chats; rows don't shift while hovering

## Sidebar tabs grouped by repo (2026-10-28)

Replaces the status groups (needs input / working / ready / active / dormant) in the tab list. Same header and row styling.

- [x] Group = the tab's repo (`Repos.key`, so clones and worktrees share one), else its folder ("~" for home), else "shell". Worked out per tab when its cwd changes (at open, OSC 7, the 15 s timer, hover exit), never per render (`TabModel.repoGroup`)
- [x] Group order: any tab needing input, then any working, then the rest; most recent `lastActivity` first within each. Manual order inside a group; drag stays inside its group
- [x] Header = repo name + dimmed count; click folds (`knife.foldedTabGroups`, one key per line). Folded: "▸ n", plus the needs-input dot + word, else the working dot
- [x] Row label drops the name when it matches the header (context alone); renamed tabs keep "name | context"
- [x] Groups stored on the window controller (`tabSections`), so ⌘1–9 / ⌘⇧[ ] / close-lands-on follow what's drawn, folded groups included. Freeze (membership + group order) while the pointer is on the tab list; released on hover exit and resign-key
- [x] `SidebarGroup` removed (sidebar was its only user; iOS has its own)
- [x] Pure logic in TabGroups.swift; tests 43/43 (scratchpad repo-groups-tests); `make mac` BUILD SUCCEEDED
- [x] Activating a tab in a folded group (⌘1–9, next/prev, notification, board, continue chat…) unfolds just that group; folding the active tab's group keeps it folded (`TabGroups.revealing`, on change of activeId only); tests 50/50
- [x] Eddie: "within the side bar i still want to see active dormant and have the repos nested under those." Top level is active / dormant again (the SidebarGroup rule from before f77c5cc: needs input / working / ready = active whatever the timestamp, else touched in 24 h = active, else dormant; `TabTier`). Repo groups nest one indent (12 pt) in, under active ranked by tier then recency, under dormant by recency; a repo can be under both. Both levels fold (`tier:active` / `active:<repo key>` in `knife.foldedTabGroups`; yesterday's bare repo keys are orphaned) and show the needs-input / working summary when folded. Freeze, ⌘1–9, unfold-on-activate and drag cover both levels. All dormant → no tier header and no indent, the old plain-list rule. Tests 82/82
- [ ] Hands-on QA after Eddie relaunches (not driven by hand): click rows while statuses change; active/dormant headers + nesting indent; fold each level; drag within a group and onto another group's row; fold/unfold, folded header lights up on needs input; cd into another repo in a plain shell; ⌘1–9 vs what's drawn; ⌘1–9 into a folded group opens it; a renamed tab's label
- [x] Flag for review (eab143e, merged 3f85dbf): right-click project → flag for review / done reviewing; review section above ★, newest first; folders kept. All 7 suites green on main; installed. Hands-on QA open

## Knife 2: a second instance for Claude account 2 (2026-11-02)

Same code, second app (`make install-mac-2` → /Applications/Knife 2.app), driven by Info.plist keys.
- [x] `Instance` (macOS/Instance.swift): KnifeInstance / KnifeClaudeConfigDir / KnifeTint → socket, session dir, claude paths, tint
- [x] Shells get CLAUDE_CONFIG_DIR + KNIFE_SOCK; hook command reads KNIFE_SOCK (falls back to ~/.knife-terminal.sock); upgrade rewrites the old command
- [x] Claude paths: settings.json, projects/, .claude.json, CLAUDE.md, memory, trust → the instance's account
- [x] Session file per instance; no Electron import for the second one
- [x] Knife 2: no Sparkle, no iCloud (phone mirror + jobs stay on Knife 1)
- [x] Green tint: background + accent from one hex; green dot icon; "knife 2" in the footer
- [x] Build + install Knife 2, launch it next to Knife 1, check sidebar = account 2, alerts land in the right app

**Review**: Built and installed /Applications/Knife 2.app (com.zelig.knifeterminal.2, no iCloud entitlement) and
launched it beside Knife 1. Its shell reports CLAUDE_CONFIG_DIR=~/.claude-worker, KNIFE_SOCK=~/.knife-2.sock; the
real PreToolUse/SessionEnd hook command from ~/.claude-worker/settings.json flipped Knife 2's tab to working/idle.
First launch migrated that file's 11 Knife hooks to the KNIFE_SOCK form; other hooks and keys unchanged;
~/.claude/settings.json untouched. Main app (`make mac`) still builds as com.zelig.knifeterminal with iCloud and
empty instance keys. Knife 1 was not reinstalled.

## Performance: "why is my knife app so slow" (2026-11-17)

Measured: load 224 on 16 cores, 64 live Claude sessions under Knife (29 tabs), main thread 0% idle.

- [x] Autosave ran one `pgrep` per tab on the main thread every 15 s (~3 s freeze at that load) → one `agentsByShell` pass (1 ms, same answers on the live tabs)
- [x] Link scan ran for background tabs on every output → only the tab in a window scans; rescan on `viewDidMoveToWindow`
- [x] Sidebar rows: emoji regexes + `.git/config` stat per row per render → `Emoji.forPath` cached; links menu is its own view
- [x] Closing a tab never ended its shell (SIGTERM is ignored by interactive zsh, monitor cancelled) → SIGHUP + reap in `TabModel.terminate`
- [x] Dormant tabs restore without starting their agent; it starts when the tab has been open 0.6 s, or is sent input (socket `tab type`/`key`, phone, chat composer, board) — `TabTier.defersRestore`, `TabModel.startDeferred` / `whenAgentUp`. Rule checked against the real TabGroups.swift (71 checks, scratchpad)
- [x] Optimised build on this Mac: `OPT` in `local.mk` (-O, whole module) for Knife and Knife 2; build log shows -O for Knife_Terminal, KnifeKit and SwiftTerm
- [x] MCP servers: the 8 locally-run user-scope servers moved to the projects that used them in the last 30 days (hub keeps all 8); definitions backed up in `~/.claude/mcp-user-servers-backup-2026-11-17.json`
- [x] At most 3 `xcodebuild` builds at once: `~/Code/tools/xcodebuild-gate/xcodebuild`, linked as `~/bin/xcodebuild`
- [x] `make install-mac` (previous app zipped beside session.json for rollback); Eddie relaunches (the session runs inside Knife)
- [x] Knife 2 rebuilt and installed with the same fixes and `$(OPT)` (`make install-mac-2`, com.zelig.knifeterminal.2, no iCloud entitlement); it was not running, previous app zipped beside its session.json
- [ ] Hands-on QA after relaunch (not driven by hand, the app can't be run twice): a dormant tab shows a shell, then resumes ~0.6 s after it's opened; stepping past dormant tabs with ⌘⇧] starts nothing; closing a tab ends its claude (`pgrep -P <Knife pid>` count = tab count); links underline after switching tabs; phone/chat input to a dormant tab arrives after its agent is up

**Review**: stopped 33 dormant sessions by hand first (67 → 35 claude processes). Old code timed on the live tabs:
29 `pgrep`s = ~3 s on the main thread at load 224, ~1 s at load 90; replacement 1 ms with identical answers.
Not verified live: everything in the QA line above — the running app is the Oct 29 build until relaunch.

## Merge v1.4.33-eddie (CW&T 1.4.33) into knife-2 (2026-11-22)

Branch `knife-2-1.4.33` (worktree `~/Code/.worktrees/knife-terminal-1.4.33`): knife-2 + the 2026-11-17 performance
work (its own commit) + tag `v1.4.33-eddie`. The main checkout and `knife-2` were not touched.

- [x] Performance work committed on its own before the merge (12 files, same diff as the main checkout's working tree)
- [x] 14 conflicted files resolved, each side's intent kept (release features + version 1.4.33 / build 1.1.13 + SwiftTerm < 1.99; Instance routing; origin from .git/config; every perf fix)
- [x] Upstream fixed two of the same things independently: origin parsing (kept upstream's `Manifest.originURL`, origin-only like `git remote get-url origin`) and orphaned shells on tab close (upstream's session sweep + SIGKILL after 2 s, with the perf SIGHUP + reap folded into the shared `TabModel.terminate(_:session:)`, so mini terminals get it too)
- [x] Semantic fixes in merged code: slash-command lookup reads `Instance.claudeDir`; `restartSync()` (new, zone join/leave) is gated like `start()` (`syncAllowed`: entitlement and not Knife 2); "Run Jobs On" hidden in Knife 2 (it would rewrite the main app's ~/.knife/manifest.json); phone photo paste waits for a dormant tab's agent; `make mac-2` gets the release's optimisation flags
- [x] Built, not installed: `KnifeMac` as Knife Terminal (com.zelig.knifeterminal, 1.4.33 / 1.1.13) and as Knife 2 (com.zelig.knifeterminal.2, KnifeInstance 2, ~/.claude-worker, no iCloud entitlement); KnifeKit `swift test` 17/17; `apple/knife-job-check.sh` ok
- [x] `knife-2` in the main checkout fast-forwarded to the merge (`3c0133e`); the uncommitted perf diff was identical to commit `6fe5fd4`, so nothing was left over. Gold-dot `apple/Resources/icon.icns` kept (skip-worktree); the old tracked `build/icon.icns` is still in git at `1d14b1a`
- [x] Installed from the main checkout: `make install-mac` and `make install-mac-2` → both apps 1.4.33 (1.1.13). Previous apps zipped beside each session.json as "(Nov 17 build).zip". Knife was not relaunched (this session runs inside it): the running app is still the Nov 17 build until Eddie relaunches
- [ ] Hands-on QA of the merged app (and of the perf QA line above) after relaunch
- [x] Pushed `knife-2` to `eddie/knife-2` (the fork-release workflow only runs for `main` and `claude/**`, so no CI build); merge worktree and branch `knife-2-1.4.33` removed

**Review**: the release untracks `build/` (and deletes the tracked `build/icon.icns`, the source of the local gold-dot
`apple/Resources/icon.icns`, which stays skip-worktree). Merging into the main checkout would delete that file there:
copy it aside first. Local builds still point Sparkle at CW&T's appcast (`KNIFE_FEED_URL` default); only the fork's CI
build uses appcast-eddie.xml.

## Merge CW&T v1.4.43 into knife-2 (2026-11-22)

Branch `knife-2-1.4.43` (worktree `~/Code/.worktrees/knife-terminal-1.4.43`), merge `b21df59`. The main checkout and
`knife-2` were not touched; nothing installed or pushed.

- [x] 10 conflicted files resolved, both sides kept: release features (agent picker, Debate / Work together, Sign-in & Plans, other Macs' sessions as tabs, phone `/model` · `/effort`, iPhone Duo split view) + version 1.4.43 / build 1.1.13 + SwiftTerm pinned to 1.20.x (upstream's `minorVersion`, still below 1.99); sidebar groups, Instance routing, deferred restore, every perf fix
- [x] Phone input and `/model` · `/effort` from the phone still wait for a dormant tab's agent (`whenAgentUp`); "seen" clears status as well as attention (`TabModel.seen()` + the fork's status reset)
- [x] `restartSync()` drops other Macs' mirrored tabs, then keeps its `syncAllowed` gate (Knife 2 never syncs)
- [x] Claude's session id is kept and restored only while the tab runs Claude (or a plain shell started it): `restoreCommand` and the hook gate on `tab.agents`, so the SessionEnd of a claude switched away from doesn't forget the session switching back resumes, and a Codex / Gemini / agy / debate tab restores with its own command
- [x] Agent switch on a dormant tab clears its pending agent (`switchAgents` → `deferredCmd = nil`), so the old agent isn't typed into the new one 0.6 s later
- [x] Agent menus in the fork's sidebar: "+ new agent ▾" under "+ new tab", "Open Agent Here" on tab rows and project rows; the tab's cwd is read in its own menu view (not per render), chrome font kept
- [x] Knife 2: `knife-debate.sh` reports to `$KNIFE_SOCK` (was hard-coded to ~/.knife-terminal.sock); Sign-in & Plans asks `claude auth status` with the tab environment (CLAUDE_CONFIG_DIR = ~/.claude-worker) and keeps its API keys under its own Keychain service (`knife-terminal.api-key.2`)
- [x] New agent and sign-in tabs open with `lastActivity` = now, so they land under active, not dormant
- [x] iPhone: the fork's title + folder, mirror wrap / text-size menu and theme colours folded into the new Duo toolbar; snippets rebuild when the tab list changes (lastSync now moves at most every 30 s); the composer uses JetBrains Mono (Space Mono isn't bundled here)
- [x] Built, not installed: `make mac` → Knife Terminal (com.zelig.knifeterminal, 1.4.43 / 1.1.13, iCloud entitlement) and `make mac-2` → Knife 2 (com.zelig.knifeterminal.2, KnifeInstance 2, ~/.claude-worker, no iCloud entitlement), both team 5VY7X6W92A with -O; iOS target compiles (unsigned); KnifeKit `swift test` 19/19; `apple/knife-job-check.sh` ok
- [x] `knife-2` in the main checkout fast-forwarded to the merge (`8269c9f`); installed from there with `make install-mac` and `make install-mac-2` → both apps 1.4.43 (1.1.13), signature verifies. Previous apps zipped beside each session.json as "(1.4.33 build).zip". Neither app was relaunched (this session runs inside Knife). Not pushed; worktree and branch `knife-2-1.4.43` still in place
- [ ] Hands-on QA after relaunch: agent picker switches in place (scrollback kept, Claude resumes its session on the way back); a debate tab runs and its "working / done" reaches the right app in Knife 2; Sign-in & Plans in Knife 2 shows account 2; a dormant tab's picker switch doesn't also start the old agent; other Macs' sessions appear as tabs in Knife 1 only

**Review**: Process scan (`agentsByShell`) still names only claude and codex. It doesn't need more: only claude/codex
tabs are restored dormant (`TabTier.defersRestore`), so `whenAgentUp` never waits on gemini, agy or a debate loop, and
the board / prompt rail stay claude-and-codex only, as before. Debate launchers and histories (~/.knife/launch,
~/.knife/debates) are shared by both apps and named by tab id + second, so a clash needs both to open the same tab id in
the same second. Not verified without running the app: everything on the QA line.

## agy (Antigravity CLI) tab status (2026-11-23)

Branch `knife-2-agy-status` off `knife-2`. Not merged, not pushed, not installed.

- [x] Probed agy 1.5.15's hooks with a workspace-local `.agents/hooks.json` (one print turn, one interactive turn): hooks.json is a map of *named* hooks; tool events take `matcher` groups, the rest flat handler lists; the loader knows SessionStart, PreInvocation, PostInvocation, PreToolUse, PostToolUse, Stop and ignores UserPromptSubmit (`agy plugin validate`). Payloads are camelCase (`hookEventName`, `toolCall.name`, `terminationReason`), no final assistant text. Hooks run as children of the agy process itself and inherit the tab's `KNIFE_TAB` / `KNIFE_SOCK`; empty stdout is accepted
- [x] `AgentHook` (KnifeKit): `normalized` maps agy payloads onto Claude's shape at the socket boundary (PreInvocation → UserPromptSubmit, PreToolUse/PostToolUse + `tool_name`, Stop, Stop on ERROR → StopFailure; others dropped; no transcript path or session id); `agyMerged` / `agyInstalled` for `~/.gemini/config/hooks.json` (named hook `knife-terminal`, refuses files it can't read). 8 tests on captured payloads
- [x] `HooksInstaller`: agy hooks counted, installed and silently upgraded only when `~/.gemini/config` exists; alert wording mentions Antigravity then
- [x] Process scan names `agy`; `agy …` restore commands defer like claude/codex; the session board leaves agy tabs out (it would show a Claude/Codex transcript from the same folder)
- [x] `make mac` built; KnifeKit `swift test` 27/27; the generated hooks.json passes `agy plugin validate` with no warnings; the real hook command delivered `<tab> <payload>` to a scratch socket
- [ ] Hands-on in the app: an agy tab animates while working, glows ready at turn end, groups active; a dormant agy tab restores with `agy -c` when opened; Knife 2's agy tabs report to Knife 2

**Review**: agy has no hook for "waiting on a permission prompt" or for exiting, so an agy tab never shows needs-input
(only working → ready) and stays at its last status after `/exit`. agy reads hooks.json at startup: sessions already
running when Knife adds the hooks report nothing until restarted. The alert/push says "ready for input" (agy's Stop
carries no reply text). The footer model button and chat pane still fall back to the newest Claude/Codex transcript in
an agy tab's folder, as before this change.

## Start an agy session as easily as a Claude one (2026-11-24)

On `knife-2`, committed as 2223889 (by the Zach-port session, at Eddie's go).

- [x] Shell › New Antigravity Tab, ⌃⌘T (beside ⌘T claude / ⌥⌘T plain shell): `agy` in a new tab, restores as `agy -c`
- [x] Sidebar "+ new tab" right-click: "new agy tab" (shows ⌃⌘T); hover help mentions ⌃⌘T
- [x] Project row right-click: "new agy chat" under "new chat"; `open(project:cmd:)` restores any bare agent command with its own resume (`agy` → `agy -c`, was a fresh `agy`)
- [x] `KnifeWindowController.newTab(claude: Bool)` → `newTab(_ agent: Agent?)` (nil = plain shell); all 5 callers moved
- [x] `make install-mac` + `make install-mac-2`: both BUILD SUCCEEDED, signatures verify; not relaunched (this session runs inside Knife)
- [x] Tab group header "+" (asked for with a screenshot): ⌥-click or right-click → agy; `newSession(in:agent:)`
- [ ] Hands-on after relaunch: ⌃⌘T opens agy in a new tab (where ⌘T would start claude); the right-click items; a relaunch brings the tab back with `agy -c`

## Zach batch 3: quick wins (2026-11-24)

Source: zach/main PRs #23–#31 (his Electron app, used for reference only). Two worktrees off knife-2 673a983:
`~/Code/.worktrees/knife-qw-mac` (branch `knife-2-qw-mac`) and `~/Code/.worktrees/knife-qw-phone` (`knife-2-qw-phone`).
The main checkout has another session's uncommitted agy work in AppDelegate / ContentView / WindowController; merge
after that is committed (done: 2223889). No new chrome: menus and existing rows only (look changes go through the styling mock).

- [x] ⌘A in a Claude tab highlights only the typed input (the Shift+arrow highlight); nothing typed or a plain shell → Select All
- [x] Back / forward through the tabs you've visited: ⌘[ / ⌘] (View menu), per window, browser-style; skips closed tabs
- [x] Fold all / unfold all sidebar groups: View menu + right-click a tier or repo header
- [x] Right-click a tab row → Rename… (same as double-click)
- [x] Phone (`knife-2-qw-phone`, 3 commits): chat page going blank (plain VStack; the Mac already caps at 50 messages, `TranscriptReader.chatData`), repo name above each chat title; Mac: alert "<name>: folder not found on this Mac" when the phone opens a missing folder with no remote
- [x] `make mac`, iOS compile, logic tests, review both branches; trial merge of both branches + the other session's uncommitted agy diff in a scratch worktree: no conflicts, `make mac` BUILD SUCCEEDED
- [x] Eddie: "yes commit it": the agy WIP committed (2223889), both branches merged (c5061d9, ec8115b; todo.md conflict kept both sections), `make install-mac` + `make install-mac-2` BUILD SUCCEEDED, signatures verify; previous apps zipped beside each session.json as "(1.4.43+agy build).zip". Not relaunched (this session runs inside Knife)
- [ ] Hands-on after Eddie relaunches: ⌘A then Backspace in a Claude box; ⌘A at a zsh prompt; ⌘[ / ⌘] into a folded group; header right-click = Fold All while the "+" keeps the agy menu; Rename… from a tab's right-click; phone chat no longer blanks

**Review (Mac items, `knife-2-qw-mac`).** `make mac` BUILD SUCCEEDED after each feature. Pure logic tested by swiftc
scripts compiling the real files (kept out of the repo): `InputEdit.selectAll` 20/20, `TabHistory` 28/28,
`TabGroups.foldingAll` 10/10. KnifeKit untouched. ⌘A counts as "a Claude tab" when the pty's foreground process group
isn't the shell (checked with `tcgetpgrp`, so Codex and other raw-mode programs get it too); at the shell's prompt it
is Select All. Wrapped input highlights only the cursor's row (the overlay is one row). Changed on review (eae7453): ⌘A takes over only when all of the typed input is on the cursor's row, else Select All, so Backspace can't leave half a prompt behind. Back/Forward reach a folded
group's tab through the existing `revealing` on active-id change (read, not seen; needs the sidebar open, like ⌘1–9).
Fold All has no shortcut. Not checked by hand, since nothing was launched: ⌘A in a live Claude box then ⌘C / Backspace
/ typing, ⌘A at a zsh prompt and in vim, ⌘[ / ⌘] greying out and landing in folded groups, both header right-click
menus (and the "+" keeping its own once the other branch lands), Rename… from the menu opening the alert.

## Style: zach (2026-11-24)

On `knife-2-style` (worktree `~/Code/.worktrees/knife-style`). Target: the approved mock "Your pick" (root classes
`zt ink nl ru rt dk nd ch`, Zach's palette off). A fifth stop on the footer's `style:` button, after ghostty; based on
house (palette, terminal font, emoji, bold, greys). Every new piece sits behind a per-profile flag that defaults off.

- [x] `UserStyle.zach` + flags `chromeSizes inkActive numberedLabels sectionRules rightTitles dotKey zachDots chatHeader`; appended to `UserStyle.all`
- [x] Chrome font: Helvetica Now Display (`-Regular` / `-Md`) through `chromeFont`, which `ui()` now honours too
- [x] Numbered section labels "01 · ACTIVE 7": tiers, prompts, the repo's prompts, clipboard, a new "projects" label; numbered in drawn order (PromptSections reports where it stopped via `NextSectionNumber`)
- [x] Rules and heading levels: ink rule over each label, hairline over each repo group, ★ as a 13 pt heading with a 2 pt rule; the house divider above search is dropped in this style
- [x] Right-aligned rows: × on the left (active / hover), dormant age, title right, dot in a 16 pt column; no status words; emoji on the repo header
- [x] Ink active row: solid #E3E3E4 bar / #1B1D22 text in dark, #111111 / white in light, full width
- [x] `TabDot` (Foundation only): idle, working (pulse), needs input (8 pt), background agents (blue, beats working), background shell (yellow, commands in the tooltip), dormant (ring), plain shell (none); folded headers show the loudest
- [x] Dot key at the top of the sidebar (wraps at narrow widths)
- [x] Chat header: REPO · BRANCH (linked worktree only) over the chat title in 20 pt, 48 pt tall, above terminal / chat; branch read from `.git` + HEAD off the main thread (`WorktreeBranch`)
- [x] `make mac` BUILD SUCCEEDED; `swift test` (KnifeKit) passes; scripts on the real files: TabDot 30/30, WorktreeBranch 12/12
- [x] Background work (`knife-2-bgwork`, merged into the style branch ceef9fc): `background.agents` from the hooks (Stop while sub-agents run → count; cleared on UserPromptSubmit, stop finish, SessionEnd, close); `background.commands` from a 5 s off-main scan of Claude's Bash wrappers (`shell-snapshots/snapshot-`, label from `eval '…'`), only after the turn's Stop (a keypress answering a permission prompt leaves the tab idle mid-turn; an Esc interrupt's leftovers show from the next Stop). ~1 ms/pass over 1,166 processes; live check found `pnpm dev` in a Knife 2 tab and a test `sleep 300`. Tests 38/38
- [x] Merged into knife-2 (3e44333); `make install-mac` + `install-mac-2` BUILD SUCCEEDED, signatures verify; previous apps zipped as "(quick wins build).zip". Not relaunched; house stays the default
- [ ] Eddie's eyes: relaunch, click the footer's `style:` until it reads zach, compare against the mock ("Your pick"), in dark and light; a background dot after a turn that left `npm run dev` running

**Review.** Gating checked by reading the whole `cb4e3d0..HEAD` diff of ContentView / PromptsView and listing every
style read it adds: each new view is behind `numberedLabels`, `sectionRules`, `rightTitles`, `inkActive`, `zachDots`,
`dotKey`, `chatHeader` or `chromeSizes` (all false outside zach), and `PromptSections.firstNumber` is nil unless
`numberedLabels`. `ui()` reads `chromeFont`: nil for house / plain (same Text faces as before) and the same
HelveticaNowText faces for ghostty, so neither changes. Structural-only changes for the other styles: the pane sits in a
`VStack(spacing: 0)` with one child, `TabRow` in a `Group`, PromptSections observes the theme. Background dots stay
empty until the other branch fills `TabModel.background`. Zach's type sizes cover the sidebar only (footer stays at
house sizes). Not run: nothing was launched, so the look, the wrap of the dot key, truncation of long right-aligned
titles, hover/× behaviour and the header's height against the terminal grid are unverified by eye.

## Group header "+": a near miss folded the group (2026-11-24)

Eddie, with a screenshot of a repo header's "+": "clicking near the plus sign here should open a new tab not collapse the folder".

- [x] Cause: the "+" was a plain Button around an 8 × 11 pt glyph, inside a header whose whole row folds on tap
- [x] The glyph is now only drawn (`groupPlusGlyph`); the click goes to `groupPlusTarget`, an overlay over the header's trailing end at its full height, reaching 20 pt left of the glyph (38 pt wide in house; 40 / 62 in zach, where it also covers the dot column after the "+"). Same action, tooltip, ⌥-click and right-click menu; still off unless the header is hovered
- [x] `make install-mac` + `make install-mac-2` BUILD SUCCEEDED, signatures verify; previous apps zipped as "(zach style build).zip". Not relaunched (this session runs inside Knife); not committed
- [ ] Hands-on after relaunch: click just left of, above and below a header's "+" → new claude tab in that repo; click the name → folds; right-click near the "+" → claude / agy, right-click the name → Fold All

**Review.** Checked with a click harness on a copy of the header's layout (not the shipped view; kept out of the repo): synthesized
clicks on the old layout fold at 6 pt left of the glyph and at the row's top and bottom edges; on the new one all of those
start a session, and 24 pt left of the glyph and the name still fold. With the header not hovered every click folds, as before.
The real sidebar wasn't clicked.

## agy: context + usage limits under the prompt (2026-11-24)

Eddie, with a screenshot of an agy tab: "for agy i want to see context as well like i have for claude as well as usage limits".

Claude's gauges are not Knife's: they come from `~/.claude/statusline.sh` (Claude Code's `statusLine`). agy 1.5.16 has the
same hook, so this is config outside the repo; no Knife code changed.

- [x] Payload captured from a live agy (throwaway tmux session, session-only `--settings`): `context_window` has Claude Code's field names; `quota` has `gemini-5h`, `gemini-weekly`, `3p-5h`, `3p-weekly` as `{remaining_fraction, reset_in_seconds}`
- [x] `~/.gemini/antigravity-cli/statusline.sh`: line 1 context bar · % · used/window · left; line 2 session + week for the running model's family, then the other family (bars dropped, then the family dropped, as `terminal_width` shrinks). Same bars and colour ramp as the Claude script; shows % used
- [x] `statusLine` in `~/.gemini/antigravity-cli/settings.json` (`stack_with_default: true`, so agy's own mode · model · effort line stays); backup beside it as `settings.json.bak-pre-statusline`
- [x] Checked: script under bash 3.2 against captured and edited payloads (first render, after a turn, Claude model, no quota, unknown bucket, bad JSON, widths 160/120/100/60); a new `agy` shows both lines; a session started before the change shows them after `/statusline on`
- [ ] Eddie's eyes: colours in a Knife tab (tmux downsampled them), and the context bar moving over a long session

**Review.** After a one-word turn agy reported 30,737 of 1,048,576 tokens and its own `used_percentage` was 2.93, so the bar
reads the same number agy does. Not checked: a session with subagents, and whether the two extra rows crowd a short tab.
The chat view / phone `UsageBar` parser doesn't lift these (it expects `5h ██████████ 42% (2h30m)`), same as with the
current Claude script.

## Session restore: a quit wiped session.json (10:43 and 14:07 relaunches, 2026-11-24)

Cause: a quit saves twice. `shutdown()` saves the live tabs and hangs up every shell; AppKit then closes the window,
and `windowClosing` saves again over the first save. Since tabs get SIGHUP (6fe5fd4, Nov 22) their shells are dead by
then: no folder (restore skips the tab) and no claude running (the tab keeps the command it was opened with). At 10:43
that left 10 stale tabs, at 14:07 none. Seen in a test copy's session.log on a normal quit: `quit: saved 3 tabs`, then
`window closing` in the same second.

- [x] Fix: nothing writes session.json after the quit save (`quitSaved` in `saveSession`). Test copy (bundle id
  `…sessionlogtest`, instance 9): 3 tabs, quit, relaunch restored 3, quit again kept 3
- [x] `SessionLog` brought over from the `knife-2-sessionlog` worktree (written by the session that chased the 10:43
  loss): session.log beside session.json logs each launch's restore, changes in the saved tabs, quit and window-close
  saves, write failures, save gaps; each launch copies session.json to session.prev.json first
- [x] `make install-mac` + `make install-mac-2` BUILD SUCCEEDED, signatures verify; previous apps zipped as
  "(header click build).zip". Not relaunched, not committed
- [x] Reopened the 9 Claude and 2 agy conversations that were live at 14:07 through the socket; all 11 running, the
  Claude ones saved with their `--resume` ids
- [x] Guards started by Eddie (14:16) for both running processes. Knife relaunched 14:17: its quit left 0 restorable
  tabs, the guard put back 13, the fixed build restored 13. Knife 2 (1429) not relaunched yet, its guard still runs
- [x] An agent typed into a plain shell tab was saved as a shell, so the two agy conversations came back as empty
  shells ("i think it didnt relaunch one of my agy sessions"). `restoreCommand(for:running:)`: a tab opened with
  nothing to restore saves the running agent's own resume (`agy -c`, `codex resume --last`) while it runs. Test copy
  with a fake `agy`: saved as `agy -c` while running, back to a shell after it exits, kept across a quit
- [x] Both agy conversations restarted (7da881cc in the industrial-design-app tab, f917d492 in a new
  infinite-machine-crm tab); `make install-mac` + `install-mac-2` BUILD SUCCEEDED, signatures verify; previous apps
  zipped as "(quit save fix build).zip". Not relaunched, not committed
- [ ] The Knife running now (7497, the 14:13 build) still saves those two as shells: after its next relaunch they are
  empty shells one last time. From the 14:24 build on they come back as `agy -c`
- [ ] After the next relaunch of each app: session.log should read `launch (1.4.43): restoring N tabs`

Not done: `agy -c` continues agy's most recent conversation, not the tab's own (Knife has no conversation id for
agy; a tab started with `agy --conversation <id>` also restores as `agy -c`). The `knife-2-sessionlog` worktree and
branch are still in place with the same AppModel / SessionLog diff uncommitted; its test copy (instance 9) is quit.

## Board: an AI recap on every card, and what is waiting on Eddie (2026-11-24)

Asked with a screenshot of the board: "this view should have an ai generated recap of where the project is along with
if an action is waiting on me". Today a card shows the raw tail of the transcript (two of them a compaction summary).

Defaults picked: recap written by `claude -p --model haiku` on Eddie's own account (the pattern Manifest's project
descriptions use), no tools / MCP / hooks / saved session; only while the board is open; rewritten when a turn ends,
kept while the agent works; cached per transcript on disk. Probe by hand on two real sessions: 3 s and 5 s, clean JSON,
right "waiting" line both times.

- [x] KnifeKit `SessionRecap` / `RecapWriter`: prompt from the last 40 messages (1500 chars each, last 12,000 in
  all), tolerant parse of `{"recap","waiting"}`, staleness rule (none yet → write, even mid-turn; else rewrite when a
  turn ends on something new). 5 tests, 32 of 32 pass
- [x] macOS `RecapStore`: 2 calls at a time, 60 s backoff after a failure, recaps.json per instance in Application
  Support (7 days). Added in review: the transcript's end has to hold for one 2 s refresh, and no rewrite within 20 s
  of the last one (sub-agents appending after a Stop would otherwise mean a call every few seconds)
- [x] `Manifest.run` takes stdin and extra env (Knife 2 asks with `CLAUDE_CONFIG_DIR` of its own account);
  `TranscriptReader.transcript` returns the file too (the recap's key)
- [x] Board card: recap under the header (grey once the agent has moved on), "waiting on you · …" in the attention
  colour with the attention border, waiting cards sort after needs-input and before working; card 340 pt tall
- [x] End to end in the test copy (instance 9, real account, a process named `claude` beside a copy of a real
  transcript, board opened from its menu): recaps.json written 6 s later with the right recap
- [x] `make install-mac` + `install-mac-2` BUILD SUCCEEDED, signatures verify; previous apps zipped as
  "(agent restore build).zip". Not relaunched, not committed
- [ ] Eddie's eyes after a relaunch: the card layout was never seen (the test window could not be captured), nor
  Knife 2's account, nor a real "waiting on you" card

**Review.** Opus worker wrote it from a spec; diff read, two guards added in RecapStore. The test copy took focus
while Eddie was typing and caught "we be" in its tab: a test app that calls `NSApp.activate` should not be launched
while he is at the keyboard without saying so first. Not done: cards still show a compaction summary as a "you"
bubble; agy tabs are not on the board.

## Board: where each session is at, and the next step (2026-11-25)

Eddie, with a screenshot of the board (16 cards, each a 340 pt wall of transcript): "the board view is too tough to
follow. it should be much more clear on where something is at and what the next step is".

Found first: yesterday's recaps never appear in the installed app. It starts with `PATH=/usr/bin:/bin:/usr/sbin:/sbin`,
`Manifest.run` uses a login shell (`zsh -lc`), and `~/.local/bin` (where `claude` is) is only added in `~/.zshrc`,
which a non-interactive shell doesn't read: `claude: command not found`, every recap fails silently, no recaps.json
in the real app's folder. The test copy passed because it was started from a shell that already had the PATH.
Manifest's project descriptions (`claude -p`, same runner) fail the same way.

Design (defaults picked):
- Three sections by whose move it is: **waiting on you** (prompt on screen, or the agent asked something it needs),
  **working**, **finished** (unread first). Membership and order hold while the pointer is over the board or a reply
  is being typed (the sidebar's rule, lessons 2026-09-14); a "re-sort" button shows when the live order differs.
- A card leads with the recap (where it's at), then one next-step row: `you` + the ask, `now` + the live tool line,
  or `next` + the follow-up ("nothing left" when there is none). Transcript is off the card unless it's a waiting
  card (the agent's last message, to answer from) or the card is expanded.
- Recap gains `next`; a card with no recap falls back to the agent's last message and offers "try again".
- Compaction summaries are no longer parsed as something "you" said.

- [x] `Manifest.run`: PATH as the user's interactive shell has it (resolved once, off the main thread, with a fallback)
- [x] KnifeKit: `SessionRecap.next` + prompt + parse; `BoardLayout` (sections, frozen arrangement, age text);
      parser skips `isCompactSummary`; tests
- [x] `RecapStore`: failures published, forced rewrite ("try again"), nothing else changed in its pacing
- [x] `BoardView`: sections, the new card, drafts and expansion kept in the board (a card that changes section
      keeps its draft), loading / empty / no-recap states
- [x] `--qa` modes in the app binary (no window shown, no activation, no session or socket): render the board from
      fixtures to a PNG; write one recap for a transcript with the app's own code and a bare PATH
- [x] Seen: PNGs narrow / wide, light / dark, large text; recap written from a bare-PATH environment
- [x] `make install-mac` + `install-mac-2` BUILD SUCCEEDED, signatures verify; previous apps zipped as
      "(board recap build).zip". Not relaunched (this session runs inside Knife), not committed
- [x] From each installed binary, `--qa recap` under `env -i … PATH=/usr/bin:/bin:/usr/sbin:/sbin`: recap / waiting /
      next came back (4.6 s main, 5.5 s Knife 2 on its own account)
- [ ] Eddie's eyes after a relaunch: real recaps on real cards; reply from a card; a card moving to "waiting on you"
      when its recap comes back with an ask; re-sort; the chevron; ⌘⇧B with the pointer already over the board

**Review.** Opus worker. Checked: `swift test` in KnifeKit, 42 of 42 (new: `next` parse and prompt, old cache dropped,
compaction summary skipped, BoardLayout sections / held arrangement / moved count / age). `make mac` BUILD SUCCEEDED,
no new warnings. `--qa board` PNGs from fixtures, looked at one by one: wide dark and light (1560), mid (820), narrow
(420), text ×1.8, and the house style (`-userStyle house`, argument domain, nothing written); `isDark` follows
`NSApp.appearance` with the saved mode auto. Two fixes came from them: the ask's text took the attention colour
(`.primary` is relative to the row's colour; now `Color.primary`), and at ×1.8 titles clipped to "…", so grid columns
and the section headers now scale with the text (columns 320–560 pt × text scale; ZachLabel gained a `scale`
defaulting to 1, the sidebar unchanged). `--qa recap` on two of today's transcripts with a Finder-like bare
environment (`env -i … PATH=/usr/bin:/bin:/usr/sbin:/sbin`): both came back with recap / waiting / next, 5.3 s and
6.4 s. Every `Manifest.run` caller is off the main thread (GitInfo.load in a detached task, project descriptions
and RecapStore in detached tasks, `--qa recap` on a global queue), so the PATH resolution never runs on main.
A card's last message opens by the section it is *drawn* in, so a held card doesn't grow under the pointer when its
state changes. Not checked (needs the live app): clicks, hover hold and release, re-sort, keyboard focus order,
VoiceOver labels, a draft surviving a section change, the pointing-hand cursor, and real recaps appearing in the
installed app. Sidebar order on the board is `controller.tabs` order (as before), not the sidebar's urgency-grouped order.

Changed in my review, after reading the diff and the PNGs: the worker held the arrangement "while the pointer is over
the board" (my brief, the sidebar's rule). The board fills the window, so that is nearly always: on first open the
recaps come back over a minute or so and a card with an ask would have stayed under "finished" until the pointer
left. Now it holds only while the pointer is moving (2 s after its last move) or a reply is half-written, and the 2 s
tick lets go; a focused but empty reply field no longer holds. Also: an empty transcript says "no transcript yet"
instead of "summarising…" for ever. Rebuilt, 42 of 42 tests, PNGs re-rendered. Not done: recaps are still only
written while the board is open (the first open after a busy stretch fills in two at a time, ~5 s each); agy tabs
have no card (the top line counts them); the orange on small text in light mode wasn't measured for contrast.

## agy tabs named like Claude tabs, and restored to their own conversation (2026-12-03)

Eddie: "why doesnt knife automatically make a new name" / "yeah make it work for agy". Claude Code sets a terminal title
(its running summary), agy never does, so every agy tab showed its folder and several agy tabs in one folder looked
the same. agy titles its own conversations: the running agy holds `~/.gemini/antigravity-cli/presence/<id>.lock` open,
and `conversation_summaries.db` has that conversation's `title`. On a relaunch every agy tab came back as `agy -c`, so
several in one folder all reopened the same (most recent) conversation.

- [x] KnifeKit `AgyConversation`: lock path → id, choosing among summary rows (top-level first, newest on a tie; only
      sub-agent rows → their parent; one id with no row → that id), `agy --conversation <id>`, UUID check, parsing an
      agy command back; 8 tests
- [x] `AgyTitles` (macOS): one pass for all agy tabs, off the main thread: one process walk, each agy's open files via
      libproc (no lsof), one read-only SQLite query (200 ms busy timeout, never creates or writes); a SessionLog line
      when reading the db starts or stops failing
- [x] `TabModel.applyTitle`: the body of `setTerminalTitle`, shared by terminal titles and agy titles (fixed name →
      context, pinned context kept, `contextLine` filter); publishes nothing when nothing changed
- [x] `tab.agyConversation`: kept when a look finds nothing, replaced when agy holds another conversation; seeded from a
      restored `agy --conversation <id>`
- [x] When: before each 15 s save (the save runs after the pass), 1 s after an agy tab's last hook, once 5 s after
      restore. Debate tabs and tabs running another agent are left alone
- [x] Restore: an agy tab (opened as agy, or a shell where agy was typed) saves `agy --conversation <id>`; switching a
      tab back to agy resumes it too. `Agent.detect`, `TabTier.defersRestore`, TabGroups read the first word, so
      `agy --conversation …` is an agy tab everywhere `agy -c` was
- [x] Found on the way: an agy that was running when agy updated itself runs a deleted `agy.<n>.old` binary, so
      `proc_pidpath` fails and `agentsByShell` didn't see it at all (8 of the 15 running). Now matched by the name it
      started under too
- [x] `--qa agy-titles`: every agy on the Mac, pid / KNIFE_TAB / conversation / title, timed. Under the Finder-like
      `env -i … PATH=/usr/bin:/bin:/usr/sbin:/sbin`: 15 of 15 agree with `pgrep -x agy` + `lsof` + `sqlite3 -readonly`
      (14 titled, one fresh agy with no conversation)
- [x] Sidebar dots (zach style), Eddie: "if its working it should pulse blue. green should just be when it needs me.
      idle should be gray" / "for subagents still working it should be the same as working no?": working and
      sub-agents still running both pulse blue, needs-you green, idle a filled grey, background shell yellow; the key's
      "background" is the yellow dot. House style, board, chat pane, iOS untouched. No `--qa` mode draws the sidebar,
      so not seen rendered
- [x] KnifeKit `swift test` 50/50; `make mac` and `make mac-2` BUILD SUCCEEDED; not installed, not relaunched
- [ ] Eddie's eyes after a relaunch: agy tabs take agy's titles (a renamed / project tab as "name | title"); a new
      conversation's title within a few seconds of its first reply; several agy tabs in one folder come back each in
      its own conversation
- [ ] Eddie's eyes after a relaunch: dot colours in dark and light

**Review.** Opus worker. Timed under the bare environment: the pass as the app runs it (its tabs' shells as parents)
7.6 ms for 15 agy; the whole-Mac QA pass ~22 ms, of which reading every process's path 15 ms, open files 6.5 ms, the
query 0.4 ms. db files' modification dates unchanged by the reads. Each 15 s tick does one off-main process walk when
any tab could run agy (a plain shell or an agy tab), and goes no further (no open files, no db) unless an agy is found.
Not checked: anything in the running app (titles appearing, the hook-triggered refresh, restore after a relaunch) and
the dot colours on screen.

### Fewer redraws, and counters to measure them (2026-12-03)

Sampling the app's main thread: most busy time is SwiftUI render passes with their accessibility updates, and several
hot paths wrote `@Published` values that hadn't changed (every write fires `objectWillChange`).

- [x] Guarded (write only a change): `askEnded`/`armAsk` (`askDeadline`, hit on every non-Notification hook);
      `tab.status = .working` per working hook, `.needsInput`, the Stop finish's `working`/`status`;
      `markAttention`'s `attention`; the socket `type`/`key` commands' `working`/`attention`; `onUserInput`'s
      `status = .idle` (every keystroke); `TabModel.seen()`; `activate`'s `activeId`; Collab's mirrored
      `working`/`attention` (each written only when its own value differs); RecapStore's `failed[key] = nil`
- [x] `Perf` counters (off by default, `perfLog` read once at launch): hooks, TabModel / window `objectWillChange`
      (watched only when on), SidebarView / tab row / project row bodies, terminal output chunks. When on, the 15 s
      timer writes one SessionLog line (`perf 15s: …`) and zeroes them. Turn on:
      `defaults write com.zelig.knifeterminal perfLog -bool true` and
      `defaults write com.zelig.knifeterminal.2 perfLog -bool true`, then relaunch; read
      `~/Library/Application Support/<app folder>/session.log`
- [x] `make mac` / `make mac-2` BUILD SUCCEEDED (with upstream's Manifest.swift fix in the tree), `swift test` 50/50,
      `--qa agy-titles` from both binaries agrees with pgrep + lsof + sqlite3
- [ ] Read the counters after a relaunch (perfLog on), and pick the next round from them. Left alone this round,
      likely next: the sidebar's 10 s `rebuild()` reassigns its @State lists (projects, sectioned, meta) whether or
      not they changed

### A sidebar "+" asks which agent (2026-12-03)

Eddie: "when i click plus it should default to let me choose agy or claude code".

- [x] Repo header "+": a click opens a menu at the pointer (New Claude Session / New agy Session); ⌥-click is agy at
      once; the right-click menu has the same two items. Same Button and hit area, still hover-only
- [x] "+ new tab": a click opens New Claude Tab / New agy Tab / New Plain Shell; shift-click, or the footer's claude
      switch off, is a plain shell with no menu; its right-click menu and shortcuts unchanged
- [x] One helper (`PointerMenu`, an NSMenu built in the click action, never in a body). Unchanged: ⌘T / ⌃⌘T / ⌥⌘T,
      the Shell menu, "+ new agent ▾", project rows, the prompts section's "+"
- [ ] Eddie's eyes after a relaunch: click each + → menu; ⌥-click header + → agy; Escape cancels

### Upstream fix, a read that failed after agy's checkpoint, install and the first relaunch (2026-12-03)

- [x] Che-Wei's v1.4.44 fix applied to `Manifest.swift` as a patch (prompt before `--add-dir`; a failed project description
      is not retried until relaunch). Not a merge: the version bump and appcast wait for one, after this work is committed.
      Watched 20 s: this Mac was not in the spawn loop
- [x] `AgyTitles.summaries`: the first run from the installed app failed with "unable to open database file (14)". A
      read-only connection can't create the `-shm` a WAL database needs, so the read fails whenever agy has just
      checkpointed and removed `-wal`/`-shm`. With no `-wal` it now reads the main file with `immutable=1`. Shown on a
      copy with no `-wal`/`-shm` (scratch `shmtest.swift`): plain read-only → 14, immutable → rows, nothing created
- [x] Previous apps zipped beside each session.json as "(before agy names, 2026-12-03).zip"; both apps installed from
      the verified DerivedData products (binaries identical by `cmp`, signatures verify); `--qa agy-titles` from
      /Applications under the bare environment: 13 of 13 titled, three runs each app. Not relaunched, not committed
- [x] First relaunch: the Knife running now (28453, the Nov 24 build) saves every agy tab as `agy -c`.
      `~/Code/tools/knife-agy-bridge/agy_bridge.py` runs detached, watches 28453, and when it exits rewrites
      session.json once: each `agy -c` tab gets `agy --conversation <id>` and agy's title as its context, paired per
      folder (hand-named tabs by words in the title, the rest by recency). Backup: `session.pre-agy-bridge.json`; log:
      `session.agy-bridge.log`. Self-tested end to end on a copy of session.json (14 tabs, 14 distinct conversations,
      other tabs untouched). "wexperiment" is paired by recency only
- [ ] Eddie's eyes after the relaunch: every agy tab back in its own conversation and named; `session.agy-bridge.log`
      reads "patched"; then the unchecked items above (dots, "+", counters)

## A done agy tab pulsing blue: tab ids reused across launches (2026-12-03)

Eddie: "why is this blue?" / "it looks done tho" (Video Import And Tagging Feature, an agy tab, finished at 11:55).
Knife had it `working`. The conversation hadn't changed since 11:55 and agy sent nothing. The hooks came from a
`tmux new-session -d -s design-app … pnpm start` started on Nov 24 inside a Knife tab. Its env still carried that
launch's `KNIFE_TAB=7970011`, and the design app's unattended `claude -p "Read cad/CHANGE.md…"` (13:02:56) inherited it.
Tab ids are `hash(machine) × 10000 + n` with `n` restarting at 1 every launch, so 7970011 was the Video Import tab in
this launch, and that Claude run's UserPromptSubmit/PreToolUse lit it.

- [x] KnifeKit `TabIds.first(saved:base:)` / `after(_:base:)`: ids carry on across launches inside the machine's 10,000
      block (wrapping to its start); with nothing saved, start past every id the old restart-at-1 launches used; tests
- [x] AppModel: `nextTabId` from UserDefaults `knife.nextTabId` (per instance: separate bundle ids), saved on each take
- [x] Socket: a hook for a tab id this launch doesn't have is dropped (today it still chimes, and a Stop still runs
      the finish timer)
- [x] KnifeKit `swift test` 51/51; `make mac` and `make mac-2` BUILD SUCCEEDED; not installed, not relaunched
- [ ] Eddie's eyes after a relaunch: the Video Import tab stays grey while the design app runs `claude -p`

**Review.** Found by listing every process whose env carries the tab's id (`ps eww` for `KNIFE_TAB=7970011`), after
ruling out agy: its conversation files were untouched since 11:55 and no message was sent to it after the 12:40
relaunch. Knife's socket `tab status <id>` showed 5 agy tabs working. The other 4 really were (`tab read` showed
"esc to cancel" or running sub-agents). The fix keeps ids unique across launches; it doesn't stop a detached process
from reporting into the tab that started it while that tab is still open in the same launch. Phone sync is
unaffected: `clearStaleTabs` already deletes the previous launch's tab records, and Input/Seen/Close records written
before the launch are already ignored. Until the relaunch, Esc in the tab clears the dot (onInterrupt), but the next
design-app run lights it again.


## Written status on each tab row, clickable to change (2026-12-03)

Eddie: "in addition to the color dots, i want to be able to see written status. so needs, review, working, done,
idle. and then if i click on something, it should change the status". Zach-style rows (`ZachTabRow`); dots unchanged.

Defaults picked (not asked):
- One word per row, in the empty left side after the ×: needs · review · working · done · idle
- Automatic: a turn starts → working; the turn ends (incl. sub-agents) → review; a question, a permission prompt or an
  error/limit stop → needs; Esc/^C mid-turn → idle. Claude's idle nag (`idle_prompt`) changes nothing. Looking at or
  typing in a tab changes nothing: review stays until Eddie changes it or the agent works again
- Manual: click the word → a menu of the five, the current one checked (a pop-up button, HIG); the same list under
  Status in the row's right-click menu. A pick holds until the next automatic change; live work always shows working
- Saved in session.json (`status`); a tab saved as working comes back idle (its agent restarts idle)

- [x] KnifeKit `WorkStatus` (five cases) + transitions as a pure function; tests
- [x] TabModel `workStatus` (@Published, write only a change); AppModel hooks → transitions; interrupt; restore/save
- [x] ZachTabRow: the word (pop-up via `PointerMenu`), tooltip, accessibility label; right-click Status submenu
- [x] `--qa rows` renders real rows (each status, active, dormant, long title) light/dark, wide/narrow → look at them
- [x] KnifeKit `swift test`; `make mac` and `make mac-2`; not installed, not relaunched

**Review.** `WorkStatus` (KnifeKit/WorkStatus.swift) holds the five words, the events (turnStarted, turnFinished,
needsYou, interrupted, picked, restored), `Event.attention(type)` (nil for `idle_prompt`, SessionEnd and Stop), the
tooltip meanings and `init(saved:)` (missing/unknown/working → idle); 7 new tests, 58 of 58 pass. `TabModel.workStatus`
moves only through `moveWorkStatus`, which publishes and saves only a change. Hooks: every working event → working; the
Stop finish → review; AskUserQuestion's PreToolUse → needs, applied after `attention()` so it wins over its own working
hook; permission/elicitation/StopFailure → needs; Esc/^C → idle; guest tabs follow the mirrored working/attention.
session.json rows carry `status`. The row shows the word after the ×, in a column as wide as "working" (measured once
per font size, + 2 pt because SwiftUI sets it a point wider than AppKit measures), hit area the full row height and
37 pt wide; click → `PointerMenu` with the current word ticked and placed under the pointer (pop-up behaviour);
right-click → Status submenu (only in the style that shows the word). `--qa rows` (QAModes) drew 300/200 pt, light/dark:
words line up, nothing clipped or overlapping, row height unchanged (same PNG height with and without the word), the
hit area checked with a temporary tint; titles truncate earlier at 200 pt (the word takes ~45 pt). **Deviation:** the
brief's faint (tertiary) for working/done/idle measured 1.9:1 in light mode, so the quiet words use `theme.muted` (the
inactive titles' colour: 3.95:1 light, 5.3:1 dark) and needs/review use `theme.tabActive` (15:1 / 10.5:1) so they still
stand out on inactive rows; the ink row keeps paper. Not checked: the non-ink active row (zach always has inkActive),
the click/menu and right-click menu live (no relaunch), text at 200%.

## agy tabs stay blue while their sub-agents run (2026-12-03)

An agy tab went green while its swarm still ran: agy sends no sub-agent hooks, so its Stop finished the turn. agy
records the state itself in `conversation_summaries.db` (`status`, `not_fully_idle`, children by
`parent_conversation_id`), which the title pass already reads.

- [x] `AgentHook.normalized`: agy's Stop keeps `fullyIdle` as `fully_idle` (absent when agy omits it); test
- [x] Stop with `fully_idle` false: main loop done, finish held, agy sub-agents counted (≥1) → blue; word stays working
- [x] AgyTitles query reads `status`, `not_fully_idle` and RUNNING children in the same statement; `applyAgy` applies
      `AgyConversation.step` (KnifeKit): count, hold a pending finish, release a held one when fully idle
- [x] agy's count kept apart from the hook count (`agyAgents`) and summed in `settleBackground`; cleared on a new
      turn, SessionEnd and tab close
- [x] Stale working cleared quietly: two passes in a row fully idle, no hook for 30 s, last hook agy's
- [x] Selected (ink) row: idle and dormant dots in the row's paper colour
- [x] `--qa agy-titles` prints status / not_fully_idle / running children; run live
- [x] `swift test`; `make mac` and `make mac-2`; `--qa rows` re-rendered; not installed, not relaunched

**Review.** The rules are pure and tested in KnifeKit (`AgyConversation.Run`, `TabRun`, `step`; 6 new tests, 64 of 64
pass). The app keeps `agyAgents`, `agyHeld`, `agyIdleSeen` and `lastHook` (time and whether agy sent it). A Stop that
said fullyIdle but whose children still run is caught by the pass 1 s after the hook, inside the 2 s finish window, and
held; a finish that already fired just turns blue again until agy is idle (no second chime). With no agent left under a
shell whose last hook was agy's, the run counts as idle (agy killed mid-turn may leave its row RUNNING). Live
`--qa agy-titles` at 18:43 UTC: Site UX (e947896a, tab 7970005) and Video Import (ce6c7ea4) both IDLE, not_fully_idle
0, fully idle: Site UX's swarm had finished before this ran (all its children IDLE), so "sub-agents running" couldn't
be shown on it. Two other tabs (7970017, 7970033) read IDLE with not_fully_idle 1 and no RUNNING child, so they'd show
blue with 1 sub-agent; whether agy clears that flag reliably wasn't checked. Selected row's dot: white on the black bar
(light), near-black on the light bar (dark). Not checked live: the hold/release and the quiet clear in the running app
(needs a relaunch).


## iOS app redesign — HIG, modern craft, agentic UX & iPhone Duo (2026-12-06)

Applying `hig-design` (`SKILL.md`, `modern-craft.md`, `iphone-duo.md`, Apple HIG) to `apple/iOS/` while keeping Knife's Helvetica Now + JetBrains Mono + Ghostty `TermTheme` identity and 100% CloudKit compatibility with the Mac app.

- [x] `KnifeStyle.swift`: Dynamic Type (`relativeTo:`) for Helvetica Now + JetBrains Mono (11 pt floor, 16–17 pt body), OKLCH-calibrated `KnifePalette` (WCAG AA ≥ 4.5:1 + Dark Mode APCA anti-halation, fixed light-mode attention contrast, Increase Contrast support), concentric radii & 44 pt hit-target metrics, `SessionStatusPill` (never color alone), Reduce Motion–aware `KnifePulseDot`, Duo toolbar priority/axis/compression helpers
- [x] `MirrorStore.swift` + `KnifeiOSApp.swift`: lazy `CloudSync` (fixes Simulator `-knifeDemo` crash), `hasCompletedInitialSync`, `pendingInputCount`, per-session `SessionUIState` for zero-loss `compact ↔ regular` fold continuity (scroll anchor ID, draft/attachments, chat/terminal toggle, expanded tools, question picks), `ContentUnavailableView` iCloud sign-out screen with Open Settings + Retry
- [x] `ChatBlocksView.swift`: cached `ChatMarkdown` block rendering (headings, horizontal-scrolling code blocks with Copy, nested lists, blockquotes, hairlines, tabular-nums tables), collapsible multi-tool step ledgers, interactive `AskQuestion` cards, refined permission `ScreenPrompt` cards with concentric geometry, and live working step ledger with inline Stop
- [x] `SessionDetailView.swift`: smart scroll anchoring (no scroll hijack) + floating "Jump to Latest" pill, centered editorial reading measure (≤ 680 pt) on wide screens, Duo-native Liquid Glass toolbars (`Label` title+symbol, `ToolbarItemVisibilityPriority`, `ToolbarOverflowMenu`, `.prefersToolbarItems`, no custom bar fill), visible voice dictation toggle + 44 pt composer targets, `.safeAreaInset` terminal composer + quick terminal key strip (`Esc`, `Tab`, `^C`, `↑`, `↓`, `⏎`), scroll-anchored `MirrorTextView`, HIG `UsageLimitsSheet` with Done button
- [x] `SessionListView.swift` + `DemoData.swift`: remove landscape override so iPhone Duo inner portrait uses native `NavigationSplitView` (sidebar ~280 pt + readable detail ≥ 360 pt), `@SceneStorage` selection + auto-select on unfold, content-first sessions list with inline offline/error banner (hidden when healthy), CLS-free cold-load skeleton, confirmation before closing working sessions, focused `NewRequestSheet` (example prompt chips + voice dictation), `SettingsSyncSheet`, rich demo fixtures
- [x] Verify: `xcodegen generate`, Simulator build (`KnifeiOS`), signed device build (`make ios`, `com.zelig.knifeterminal.ios`), `KnifeKit` tests 64/64, iPhone Duo Simulator launch, and visual inspection across iPhone 18 Pro (light, dark, list, chat, AskQuestion, permission card, terminal + key strip, usage sheet, new request, settings, 200% Dynamic Type) and regular-width 2-pane split view (light + dark).

**Review.** Caught and fixed during live screenshot review: (1) `trackBottomAnchor` used raw `contentOffset.y` instead of `visibleRect.maxY` and settled before initial bottom scroll, causing a false "Jump to Latest" pill; (2) redundant status pills inside already-grouped session rows wrapped into tall ovals at 200% Dynamic Type; (3) `.borderedProminent` inside Liquid Glass sheet toolbar made disabled "Send" dark-on-dark, and dark-mode `.borderedProminent` buttons used white on light periwinkle; (4) `Active Step` duplicated the tail tool row and needed vertical stacking at 200% text; (5) regular-width `.sidebar` selection contrast + `ProjectRow` badge squeezing narrow project names. Not tested live on physical hardware (not installed to `EC PRO`, live CloudKit sync, live microphone dictation, live physical Duo fold/flex poses).

# agy on the HQ mini in New York (2026-12-17)

Why: agy refuses with "User location is not supported" from China; Google labels Astrill's exits (Tokyo, LA, Miami) as China.

- [x] `agy-nyc` command in ~/Code/tools/agy-nyc (ssh + tmux on the mini), linked from ~/.local/bin; 16 tests with stand-ins
- [x] AgyNYC.swift: session naming and path → project; not an `Agent` (the tab runs ssh: no hooks, titles or debates)
- [x] Entry points: + new tab (click and right-click), group header +, project right-click, Shell menu ⌃⌥⌘T
- [x] Left out: "new agent ▾" / debates, and opening from the phone
- [x] Restores by its own session name (`agy-nyc -s <name>`), dormant tabs wait like other agents (TabTier.defersRestore)
- [x] Built; installed in Knife Terminal.app only (not Knife 2). Uncommitted, like the December work around it
- [ ] Relaunch and click through the menus
- [ ] A real session on the mini: needs Astrill off; Tailscale without Astrill not yet tried

# Start a Codex session by right-clicking (2026-12-18)

- [x] Sidebar project row right-click (`ProjectChatsMenu`): `new codex chat` (beside `new chat` and `new agy chat`)
- [x] Sidebar `+ new tab` (click and right-click): `New Codex Tab` / `new codex tab` (`⌃⇧⌘T`)
- [x] Tab group header (right-click the header row or `+`, plus click `+`): `New Codex Session` (and `New Claude Session` / `New agy Session` on header right-click above `Fold All Groups`)
- [x] `Shell` menu: `New Codex Tab` (`⌃⇧⌘T`)
- [x] Tab row right-click already has `Open Agent Here ▸ Codex`
- [x] Built and installed to `/Applications/Knife Terminal.app` (`make install-mac`), signature verified, `KnifeKit` tests 66/66, `codex` verified in clean login shell; not relaunched (session runs inside Knife)
- [ ] Hands-on after relaunch: right-click a project row, repo group header / `+`, and `+ new tab` to launch Codex and verify relaunch restores with `codex resume --last`

# Multi-agent collaboration upgrade + Che-Wei upstream v1.4.45–v1.4.60 port (2026-12-18)

## Part 1: Two-model collaboration (`knife-debate.sh`, `knife-stream.py`, `knife-input.py`)
- [x] `knife-input.py`: raw-mode PTY composer with bracketed paste (multi-line pastes stay one prompt), `Alt+Enter`/`Ctrl+J`/`\`+Enter multi-line, persisted `input_history.json`, `Ctrl-C` clears/cancels without killing the session
- [x] `knife-stream.py`: captures native session IDs (`claude` `session_id`, `codex` `thread_id`, `agy` `conversation_id`, `gemini` `session_id`), emits final `result` when non-streamed, strips startup noise, detects quota/rate-limit/auth failures (`.failed` marker)
- [x] `knife-debate.sh`: new `pair` (**Build + Review**) mode (lead builds, exact turn-scoped SHA-256 diff works even on dirty repos, reviewer inspects in read-only sandbox, up to 2 fix+review rounds until `LGTM`); persistent per-agent resume across turns (with stale-session fresh fallback); fixed debate plan amnesia + `yes`/`p`/`r [note]`/`1`/`2`/`n` prompt; parallel `together` waves + diff review; removed DECSTBM scroll-region corruption; file-backed quota failover; slash commands (`/solo`, `/pair`, `/debate`, `/together`, `/<agent>`, `/mode`, `/swap`, `/status`, `/retry`, `/reset`, `/help`, `/exit`)
- [x] Swift integration: `TeamMode.pair` (`Build + Review`), 1-click 2-model presets (`Claude + Codex`, `Claude + agy`, `Codex + agy`) in `AgentMenuItems`, persistent `KNIFE_DEBATE_DIR` launcher files in `AppModel.agentOptions`, fixed `Agent.launcherBody` regex for unquoted paths
- [x] Verified: 30/30 end-to-end PTY, stream-parser, and mock-agent tests pass

## Part 2: Port Che-Wei upstream `v1.4.45`–`v1.4.60` (`8793e62..38bda3f`)
- [x] `KnifeKit`: `ScreenPrompt` (cursor/confirm/select/question/yes-no), `KeyEcho`, `BoardTask`, `WidgetSnapshot` (App Group parameterized via `KnifeAppGroup`), `StyledScreen` cursor ANSI, `UsageLimit.resetDate`, `ChatTranscript` (`secs`, `earlierId`/`merged`, `zen`, preserving `Format.agy`), `CloudSync` (`tabId` alerts, `keySeparator`, `sendMore`, `fetchTab`, rows-first fetch keeping `styled` so Active/Dormant stays fresh)
- [x] `macOS`: `Board.swift` task Kanban + checklists + inline prompt cards (`tasks` / `⌘⌥K`, coexists beside `BoardView.swift` recaps `⌘⇧B`); `ChatPane` zen mode, `⌘'` cite, fork session, turn duration + live timer, `↑`/`↓` prompt recall, `⌘S` stash, `⌘⏎` send+next (skipped upstream minimap to preserve `PromptRail`); `ContentView` `⌘K` open-tab search, Fork Session, Open Claude in a Worktree, `RemoteNote` overlay, scrollable footer with `tasks`/`zen`/auto-resume on limit reset; `TabModel`/`AppModel`/`SyncPublisher`/`Collab` live `workingSince`/`idleSince`, `needsYou`/`lastPrompt`, `press`/`pick` via `whenAgentUp`, ordered outbox + `KeyEcho` + `Typed` dedup
- [x] `iOS` + `KnifeWidget`: `KnifeWidget` target (Home + Lock Screen widget, `knife://tab/<id>` deep link, App Group entitlements for CW&T and Zelig), `MirrorStore` disk-backed outbox + rows-first fetch + `Load Earlier Messages` + `WidgetSnapshot` writes, `SessionDetailView` zen toggle in overflow menu + `Load Earlier Messages` + Duo `ComposeField` fix, `project.yml` bumped to `1.4.60` (`1.1.14`) and `local.mk` updated with per-target `KNIFE_IOS_*` / `KNIFE_WIDGET_ENTITLEMENTS` flags
- [x] Preserved Eddie's fork features: `BoardView` recaps, `ZachTabRow`/`WorkStatus`, `AgyNYC`, `AgyTitles`, `PromptRail`, `FolderTrust`, `Instance` (Knife 2), Codex right-click menus, and iOS HIG/Duo redesign + `SessionGrouping`
- [x] Verified: `KnifeKit` `swift test` 76/76 pass; `make install-mac` installed `/Applications/Knife Terminal.app` (`1.4.60` / `1.1.14`, `codesign --verify --deep --strict` OK, `knife-input.py`/`knife-debate.sh`/`knife-stream.py` bundled & executable); `KnifeiOS` + `KnifeWidget` compile cleanly for Simulator (`BUILD SUCCEEDED`). Not relaunched (session runs inside Knife).
- [ ] iOS device install (`make install-ios`): headless `xcodebuild` reported no Xcode account to auto-provision the new `group.com.zelig.knifeterminal` App Group + `com.zelig.knifeterminal.ios.widget` profile; open `apple/KnifeTerminal.xcodeproj` in Xcode once (signed into team `5VY7X6W92A`) to provision them, then run `make install-ios`.
- [ ] Hands-on after relaunch: try `Build + Review` (`Claude + Codex`), `⌘⌥K` Task Board alongside `⌘⇧B` Session Board, `zen` / `⌘'` cite / `↑` recall / `⌘S` stash in Chat, `⌘K` open-tab search, Fork Session & Worktree right-click items, and `make install-mac-2` if you also want Knife 2 updated.

# Native Multi-Agent Team UI + PTY Staircase & agy Hang Fixes (2026-12-21)

- [x] **PTY staircase & dead Ctrl-C root fix:** `TabModel.stopForeground` restores sane PTY `termios` (`OPOST|ONLCR`, `ISIG|ICANON|ECHO|IEXTEN`, `ICRNL`) and disables bracketed paste (`\e[?2004l`) after killing a raw-mode agent; `knife-input.py` keeps `OPOST|ONLCR` enabled (no `tty.setraw`), catches `SIGTERM`, uses `TCSANOW`, and sanitizes termios on exit; `knife-debate.sh` calls `stty opost onlcr isig icanon echo icrnl` on start, after input, and on exit.
- [x] **Structured events + atomic controls + `agy` timeout:** `knife-debate.sh` & `knife-stream.py` emit append-only NDJSON (`$KNIFE_DEBATE_DIR/events.jsonl`), check `$KNIFE_DEBATE_DIR/control/skip.<agent>` and `control/cancel` inside `track()` so stuck models can be skipped without affecting sibling runs, and pass `--dangerously-skip-permissions --print-timeout ${KNIFE_AGY_TIMEOUT:-180s}` to headless `agy` (still wrapped in `ro()` sandbox for read-only turns).
- [x] **Terminal fallback renderer (`knife-render.py`):** real terminal width word-wrapping (capped at 92 cols), clean ANSI Markdown (headings, bold/italic, inline code, hanging-indent bullets, framed code blocks, tables), single header rule per agent card (no repeated `▌agent` per-line gutter spam or interleaved parallel prose), hidden cursor during status spinner.
- [x] **`KnifeKit` `MultiAgentState.swift` + tests:** pure incremental NDJSON `MultiAgentLogReader` + `MultiAgentSession` / `MultiAgentTurn` models (4 new tests; 80/80 KnifeKit tests pass).
- [x] **Native SwiftUI `MultiAgentPane.swift`:** auto-opens for multi-agent tabs (toggleable to raw Terminal via header button, footer `terminal | team`, or `⌘⌥C`), side-by-side 2-column comparison on wide windows + tabbed switching for 3+ models or narrow widths, editorial Markdown rendering + clickable links + copyable code blocks, collapsible per-agent step ledgers & git diffs, live ticking timers, per-agent **Skip** + **Stop Turn** buttons, Consensus card, clickable **Apply & Review / Apply / Pick Agent / Steer Round… / Keep Plan** bar, and multi-line composer with slash autocomplete, `↑`/`↓` recall, `⌘S` stash, and sidebar prompt inserts.
- [x] **Verified:** `KnifeKit` `swift test` 80/80 pass; expanded multi-agent suite 37/37 pass (including poisoned `-opost -isig` PTY healing, `knife-render.py` wrapping/formatting, `events.jsonl`, and atomic `control/skip.codex`); `make install-mac` installed `/Applications/Knife Terminal.app` (`codesign --verify --deep --strict` OK, all 5 `knife-*` scripts bundled & executable); headless `--qa team` PNG screenshots visually inspected in Dark 2-col, Light 2-col, and Dark 3-agent modes (polished double chevron, light-mode amber contrast, tabular timers, disabled Send button). Not run live in the running app yet (session runs inside Knife).
- [ ] Hands-on after relaunch: open a 2-model or 3-model tab (`Claude + Codex` or `agy + Codex + Claude`), verify native `MultiAgentPane`, try `Columns`/`Tabs`, `Skip` on a slow model, clickable `Apply & Review` / `Steer Round…`, and `Terminal` toggle (`⌘⌥C`).

# Frontier Model Badges + Personal Two-Account Claude Router (`clauto`) (2026-12-21)

- [x] **Per-lab frontier model visibility:** `knife-stream.py`, `knife-debate.sh`, `MultiAgentState.swift`, and `MultiAgentPane.swift` capture both configured and live resolved models across Claude (`settings.json` + `stream-json` `system/init`), Codex (`~/.codex/config.toml`), agy (`~/.gemini/antigravity-cli/settings.json`), and Gemini, displaying model pills in the header bar, agent tab chips, response cards, and terminal renderer.
- [x] **`clauto` personal account router (`apple/Resources/clauto.py`, `clauto-hook.py`, `~/.local/bin/clauto`):**
  - Standard-library only; official `claude` CLI per account (`~/.claude` with `CLAUDE_CONFIG_DIR` unset + `~/.claude-worker` with `CLAUDE_CONFIG_DIR=~/.claude-worker`); no token ever leaves its folder.
  - Zero-cost usage reads via `claude -p "/usage"`, soonest weekly reset picked first; skips signed-out, paid extra usage, `<10%` weekly left (`>=90%`), `>85%` 5h window, full model-specific weekly bucket (e.g. `fable: 100%`), or accounts left earlier before reset.
  - Near-limit auto-handoff: `--settings` installs `clauto-hook.py` (`PostToolUse`/`UserPromptSubmit`/`Stop`) + `--append-system-prompt-file` standing wrap-up instruction; reminds at 90%, wraps up at 95%, coordinates moves serially under `fcntl.flock` (`~/.knife/router/handoff.lock`), max 6 moves/hour, never answers Claude questions, sends plain `SIGTERM`, builds a zero-model-call recap from local JSONL (last 10 user msgs, last 10 replies, edited files, open todos), syncs project memory & folder trust, preserves `--permission-mode`/`--model`, and starts a fresh session on the next account reading the recap.
- [x] **Native Knife integration (`ClaudeAccounts.swift` + multi-account plumbing):**
  - Single Knife Terminal now handles both personal accounts (`~/.claude` and `~/.claude-worker`): `HooksInstaller` hooks both `settings.json` files, `TabTrust` settles both `.claude.json` files, `Projects`, `RecentChats`, and `TranscriptReader` merge both accounts (resuming each chat in its own `CLAUDE_CONFIG_DIR`), `TabModel.agentProcessesByShell` traces 2–3 hops through `clauto`, and `knife-debate.sh` picks the best Claude account automatically on turn 1.
  - Footer `claude: auto ▾` picker shows live `/usage` for both accounts and switches between **Auto Router**, **Account 1**, and **Account 2**; right-click menus (`+ new tab`, project rows) also offer explicit Account 1 / Account 2 picks.
- [x] **Verified:** `test_clauto.py` 26/26 pass (all selection rules, recap/memory/trust sync, and full end-to-end 95% auto-handoff); `test_multi_agent.py` 37/37 pass; `KnifeKit` `swift test` 80/80 pass; live `clauto status` confirmed both real accounts (`Account 1` `wk 60% · 5h 3% · fable:100%`, `Account 2` `wk 7% · 5h 7% · fable:13%`); `make install-mac` installed `/Applications/Knife Terminal.app` (signed, `clauto.py` + `clauto-hook.py` + all 5 `knife-*` scripts executable); updated Retina QA previews visually verified.
- [ ] Hands-on after relaunch: check the `claude: auto ▾` footer menu showing both accounts' live usage, open a new Claude tab (routes via `clauto`), test switching to Account 2 directly, and check frontier model pills in a multi-agent tab.

# Per-Agent Model & Effort Pickers + agy Timeout / Bare `/pair` Fixes (2026-12-21)

- [x] **Shared catalog & per-tab overrides (`apple/macOS/TeamModelCatalog.swift`):** reads live Codex models/reasoning levels from `~/.codex/models_cache.json`, Claude models/efforts from `ChatTranscript`, live `agy models` grouped by family+effort (`Gemini Neon`, `Gemini Carbon`, `Gemini Helium`, `Gemini Hydrogen`, `Orchestrator`, `Claude Opus/Sonnet 5.5`), and Gemini models; persists per-tab choices atomically to `$KNIFE_DEBATE_DIR/overrides.json` with shared `@Published` state so header pills and footer picker stay in instant sync.
- [x] **Interactive UI in both places:**
  - `MultiAgentPane.swift`: top header model pills (`Gemini 4 Neon (XHigh) ▾`, `gpt-6.3-astra · persistent ▾`, etc.) are clickable dropdowns for Model, Effort, Claude Account, and Use CLI Default.
  - `ContentView.swift` (`AgentPicker`): multi-agent footer menu (`agy + codex · auto ▾`) includes a `Model & Effort` section with per-agent submenus.
- [x] **Runner integration (`knife-debate.sh`, `knife-stream.py`):** reads `$S/overrides.json` on every invocation (applying `--model`/`--effort` + account switch for Claude while protecting Haiku triage, `-m`/`-c model_reasoning_effort` on both `codex exec` and `codex exec resume`, `--model`/`--effort` for `agy`, `-m` for `gemini`), adds `/model <agent> <m>` and `/effort <agent> <e>` slash commands, preserves `KNIFE_EFFORT` in resolved model labels, handles bare `/pair`, `/debate`, `/together`, `/auto` as mode switches instead of prompts, and raises default `KNIFE_AGY_TIMEOUT` from `180s` to `600s`.
- [x] **Diagnosed `agy` 3m0s timeout root cause:** `agy --log-file` proved two global MCP servers (`ramp-mcp` and `walden` at `https://walden-dashboard.vercel.app/api/mcp`) hang connecting on cold `agy -p` startup (`MCP: 2 server(s) still connecting after 30s: ramp-mcp, walden`), blocking every headless turn for 5 minutes until `agy`'s internal MCP timeout; paired with the old 3-minute `KNIFE_AGY_TIMEOUT`, every `agy` turn timed out before printing a token.
- [x] **Verified:** `test_multi_agent.py` 45/45 pass (including overrides for all 4 CLIs, triage guard, resumed codex overrides, and bare `/pair`), `test_clauto.py` 26/26 pass, `KnifeKit` `swift test` 80/80 pass; `make install-mac` installed signed `/Applications/Knife Terminal.app` (`codesign --verify --deep --strict` OK); headless `--qa team` PNGs visually verified in dark 2-col, dark 3-agent, and light 2-col.
- [ ] Hands-on after relaunch: click header model pills and bottom-right `AgentPicker` → `Model & Effort` submenus to switch models/efforts live; optionally disable `ramp-mcp`/`walden` MCPs or run `agy server start` to eliminate the 5-minute cold MCP startup stall in `agy`.


# Chief — Multi-Runtime Coding Session Orchestrator (2026-12-24)

Spec: `docs/superpowers/specs/2026-12-24-chief-design.md`  
Phase 1 Plan: `docs/superpowers/plans/2026-12-24-chief-phase1.md`

- [x] **Phase 1.1:** Scaffold `chief/` (Node 22+ TS, zero native deps via `node:sqlite`), domain types & Finder-safe config
- [x] **Phase 1.2:** SQLite store (`~/.knife/chief.sqlite`, WAL, partial unique `action_key`, separate `autonomy` vs `is_focused`)
- [x] **Phase 1.3:** Hard-coded Policy Engine + Zero-Token State Machine + Stall Ladder + Circuit Breaker + tests
- [x] **Phase 1.4:** Git Checkout Collision Detector & Worktree Inspector + temp-repo tests
- [x] **Phase 1.5:** Knife socket verbs (`tab list`, `tab focused`, `tab focus`, `tab open-agent`, `tab close`) + off-main Chief notifier + `KnifeClient`
- [x] **Phase 1.6:** Read adapters for Claude Code (Acc 1 & 2), Antigravity (`conversation_summaries.db` + `lsof +d`), and Codex (`state_5.sqlite` + `queue_1.sqlite` + rollouts)
- [x] **Phase 1.7:** `0600` Unix socket IPC server (`~/.knife/chief.sock`), shadow orchestrator loop, CLI (`chief status --once`), and `launchd` template
- [x] **Phase 1.8:** `KnifeKit` `ChiefModels` + `ChiefFreeze` + `swift test`
- [x] **Phase 1.9:** Knife macOS `ChiefClient`, `ChiefFaces`, `ChiefView`, footer `chief` / `⌘⇧M`, and `TabModel.autoAnswer` suppression guard
- [x] **Phase 1.10:** Headless `--qa chief` renders (light, dark, narrow, 200% scale under `env -i`), `make mac`, and live read-only `chief status --once` smoke check
  - **Phase 1 Review:** `chief` TS typecheck/build clean + 22/22 `vitest` tests pass; `KnifeKit` 83/83 `swift test` pass; `make mac` `BUILD SUCCEEDED` (not installed over running `/Applications/Knife Terminal.app`); live `chief status --once` discovered 18 live threads across Claude (Acc 1 & 2), Antigravity, and Codex in shadow mode; `--qa chief` PNGs verified in dark, light, narrow, and 200% scale under stripped `env -i`.
- [x] **Phase 2:** Enable `live` mode autopilot, Knife `tab type/key/open-agent/close`, `codex queue`, safe `agy` actions, stateless LLM triage brain (`agy --server` + `clauto pick --json` fallback + hourly cap), and full `Needs You` resolution flow
- [x] **Phase 3:** End-to-end Goal orchestration, always-isolated `chief/<slug>` worktrees (`base_ref` + `.vercel/` copy), repo `verify` skill/command gate, independent cross-model critic (`claude` ↔ `agy`/`codex`), concurrency cap (4), automatic finished tab teardown, `Create Draft PR`, `Open Worktree`, and safe `chief gc`
  - **Phases 2–3 Review:** `chief` TS typecheck/build clean + 26/26 `vitest` tests pass (including real git-repo E2E on non-`main` `dev` branch testing spawn → trust clear → verify bounce → cross-model critic bounce → clean teardown → draft PR → worktree GC, plus verify-exhaustion open-tab escalation); `KnifeKit` 83/83 `swift test` pass; `make mac` `BUILD SUCCEEDED`; `--qa chief` dark & light PNGs verified with `Create Draft PR` + `Open Worktree` and improved disabled-button legibility.
- [x] **Install & Launch:** backed up `/Applications/Knife Terminal.app` to `Knife Terminal-backup-20261224-125529.zip`, installed signed build (`codesign --verify --deep --strict` OK), installed & bootstrapped `com.zelig.chief` LaunchAgent (`~/.knife/chief.sock` 0600 live in Shadow Mode, linked `~/.local/bin/chief`), verified `session.json` before relaunch — awaiting Eddie's relaunch of Knife Terminal.
- [x] **Per-Project Chief + File-Overlap Radar + Integration Refinery (`chief/integrate`):**
  - Added `project_integrations` SQLite table + `projectKey` parity with Knife's `Repos.normalize(remote:)` (`github.com/owner/repo`), live sibling file-overlap radar (`projectIntegrator.ts`) with idempotent `overlap_notice` coordination, shared `chief/integrate` worktree merging with combined `verify` + auto-fix bounce (max 2 rounds), `goal.batchCreate`, and `project.{openIntegration,createCombinedPr,syncIntegration,resetIntegration}` RPCs.
  - Added per-project `chief` orchestrator row at the top of each repo group in Knife's sidebar (`ContentView.swift`), project switcher pills, Integration Refinery + File-Overlap Radar card, and multi-line concurrent idea spawner in `ChiefFaces.swift` / `ChiefView.swift`.
  - **Review:** `chief` build + 29/29 `vitest` tests pass (including sibling overlap detection, semantic combined-build break after clean textual merge, and textual conflict detection); `KnifeKit` 84/84 `swift test` pass; `make mac` `BUILD SUCCEEDED`; `--qa chief-project` dark & light PNGs visually verified. Awaiting Eddie's OK to install updated `/Applications/Knife Terminal.app` and bounce `com.zelig.chief`.
- [ ] **Phase 4:** Knife iOS CloudKit mirror + HQ Mac mini (`im-hq-tv-1`) authenticated Tailscale remote adapter

# Usage panel: chat cost + a column per AI account (2026-12-24)

From Zach's desktop app ("i specifically liked the usage limits and costs"); Eddie: "it should work with all my ai
accounts they should be their own column". Tree snapshot from before: `refs/backup/pre-usage-panel`.

- [x] `KnifeKit/AccountUsage.swift` + 5 tests: status line payload, `codex app-server` account/rateLimits/read, `agy usage --json`
- [x] `macOS/UsagePanel.swift`: This chat (context, cost, time, lines), then Claude 1, Claude 2, Codex, Antigravity, Cursor
- [x] Footer `usage`, View › Toggle Usage Panel (⌥⌘U), socket verb `status <tab> <json>`, `--qa usage [--live]`
- [x] `~/.claude/statusline.sh` (outside the repo) forwards its payload to the tab's Knife; backup `.bak-20261224`
- [x] Verified: KnifeKit 89/89, `make mac`, live limits for 4 accounts under `env -i`, PNGs light/dark/narrow/200%, the
  status line's message received whole on a test socket. Not run in the live app.
- [x] Eddie: "yes" to today's totals + a mute button. `KnifeKit/TokenLedger.swift` (+3 tests) counts tokens by model from the
  transcripts, incrementally (4 s first pass, 0.06 s after); its price formula matches Claude Code's recorded costUSD to the cent,
  and today's totals match a separate Python count. Prices are a hand-kept list read 2026-12-24: a new model shows "no price"
- [x] Footer alerts button: off → sets up the hooks; then on ↔ muted (`chime` default; it was already "none" here, so it starts muted)
- [x] KnifeKit 93/93; installed over 1.4.60 (Eddie's OK), previous app: `Knife Terminal-backup-20261224-195034.zip`. Not relaunched, not committed
- [ ] After Eddie relaunches, by hand: cost appears after a reply, "this tab" follows the tab, ⌥⌘U, alerts muted ↔ on
- Cursor's CLI reports no usage: that column links to cursor.com. Codex and agy report no dollar cost.

# Chief for iPhone (2026-12-25)

Spec: `docs/superpowers/specs/2026-12-25-chief-phone-design.md`. Eddie: "do all of it", native iOS, notifications built in, MacBook first, HQ mini only when it sleeps.
Work happens on branch `chief-phone` in `/Volumes/Macbook Pro SSD/Code/.worktrees/chief-phone*`; builds stay on the SSD (main disk had 16 GB free).

- [x] 0. Snapshot of the uncommitted knife-2 work + Chief on `chief-phone`; bundle in `~/Library/Application Support/Knife Terminal/`
- [x] 0b. Spec, shared model `ChiefTalk.swift` + tests
- [x] 1. (214 tests; live run with a real Chief and agent, iCloud faked) Chief daemon: `jobs` mode, question + errand kinds, `job.*` socket calls, `chief job` CLI, repeat collision alerts stopped
- [x] 2. Mac bridge in Knife: iCloud ↔ chief.sock, claim, lease, freshness, roles (merged; 158 KnifeKit tests; fakes only, real iCloud still to prove)
- [x] 3. iPhone app `Chief`: record, threads, approvals, notifications (merged; 50 unit tests, 2 skipped; runs in the "Chief iPhone" simulator, `-ChiefDemo home` for sample data)
- [x] 3b. Signed and installed on EC PRO, 2026-12-25 (Eddie signed in to Xcode). Real iCloud save from the phone works since 12:11: `Invalid bundle ID for container` went away after un-ticking and re-ticking the container on the com.zelig.chief App ID (developer.apple.com, team Zelig), then a rebuild with a fresh profile
- [x] 3c. (merged, seen in pictures, Eddie approved the install; clicking still to check) Knife's Chief screen: Eddie, 2026-12-25: "this is confusing", "i have no idea what they want me to do". Being redone on `chief-phone-mac`; show him before installing
- [x] 4. Eddie said yes 2026-12-25, once the tests pass: chief.sqlite columns + `job_events`, iCloud `ChiefZone` types. Copy the database file first. Still to ask: replacing Knife on the MacBook, anything on the mini
- [ ] 5. (installed 2026-12-25, see `install.log` in `~/Library/Application Support/Knife Terminal/install-2026-12-25/`; check it, then) `jobs` mode, five real requests from the phone
- [x] 5b. Phone update installed 2026-12-25 22:01 (new icon, no notifications). Knife for iPhone needs its own rebuild for Chief's alert texts
- [ ] 6. Mini: Knife signed for the Zelig iCloud container + Chief as `backup`; test with the MacBook asleep
- [ ] 7. Connect `im-department` for company work
- [ ] Knife: an unknown command-line argument should print a line and exit, and a second copy under the same bundle id should refuse to
      restore tabs or clear iCloud records while the first is running (a stray `--help` did both on 2026-12-25)

- [x] Chief for iPhone sends no notifications (Eddie, 2026-12-25): no permission prompt, badge or toggle, and it tells iCloud to delete the "chief-alerts" subscription each time it starts. Macs still write ChiefAlert records; nothing reads them.
- [x] Dropped: Eddie had the phone app removed from his iPhone on 2026-12-26 ("not that useful"). Commands go through EC Pad's AI project now.

# Changelog, and Joseph's changes to Eddie as settings (2026-12-26)

- [x] Knife Terminal › Changelog: history by person, written into the app from git at build time (`apple/changelog.sh`)
- [x] Where Joseph's look replaced Eddie's, a setting that defaults to Eddie's: folder icons (emoji | symbols), app icon (white | black), Mac and iPhone
- [x] Joseph's finished work merged in: new project, typography, sidebar opacity, npm Claude detection, last-query header
- Left out, still in progress in another worktree: default model for new tabs (`feat/default-model`)

# Pin the last prompt to the top of the terminal (2026-12-26)

Joseph: "'stick' my last query to the top of knife window when the command line responses push it off screen". Branch `feat/sticky-prompt`.

- [x] `KnifeKit/StickyPrompt.swift` + 8 tests: finds the latest `❯` row on the terminal; pinned once it's above the screen
- [x] `StickyPromptStrip` in `PromptRail.swift`: two lines at most, all of it on hover, click to go back, drag moves the window
- [x] Steps aside for Claude Code's own pinned row (scrolled up in fullscreen), the find bar, an editor, a team tab
- [x] The rail's jump no longer stops at Claude Code's pinned row instead of the prompt itself
- [x] `--qa sticky` (clicks included, and `--replay` of a real claude's output)
- [ ] By hand in the installed app: drag the window by the strip, hover for the whole prompt

# A color for a whole project in the sidebar (2026-12-26)

Joseph: "allow me to set a color for a whole project in sidebar". Branch `feat/project-color`.

- [x] Right-click › Project Color on a project's header, any of its tabs, or its row in the project list: the named colors, Custom Color…, Default to clear
- [x] Drawn faintly behind the header, its tabs, its row and its recent chats; its icons take the color unless they have their own
- [x] Kept per repo with the typography settings, so clones and worktrees share it; unset by default
- [x] `--qa type --projects` (with `--clicks`: sets and clears it through the real menus)
- [ ] By hand in the installed app: Custom Color…, and dragging tabs and projects that have a color

# Default model for new tabs, and a Settings page (2026-12-26)

Joseph: "clicking + in a project should auto-create with my preferred model - this should be a setting (add a settings page). right click should let me change the model". Branch `feat/default-model`, on top of an earlier session's launch flags.

- [x] Settings window (⌘,): what new tabs start, each agent's model and effort. Typography moves to ⌥⌘,
- [x] A project's `+`, `+ new tab` and ⌘T start it with no chooser; right-click a `+` for any model, that tab only
- [x] Footer `claude on/off` becomes `new tabs: …`, which opens Settings
- [ ] By hand in the installed app: click and right-click a project's `+`

# iPhone: session titles on the left, as a setting (2026-12-26)

- [x] Settings › Appearance › Session Titles: Right (default) or Left, under the repo's name, with the age beside the dot
- [x] Seen in the Simulator with sample data: both sides, light, dark, largest text, dormant sessions; KnifeKit tests pass
- [ ] On a real iPhone

# iPhone: terminal keys behind a button, as a setting (2026-12-26)

- [x] Settings › Appearance › Terminal Keys: Always (default) or On Tap, a keyboard button beside the model that shows and hides the row, and remembers
- [x] Hidden, the keys that answer a waiting session (1 2 3, Submit) still show
- [x] Tapped through in the Simulator with sample data, portrait and landscape; KnifeKit tests pass
- [ ] 1 2 3 on a waiting `job:` tab hardly ever show, hidden row or not: opening the session marks it seen, which clears `attention`


# Sidebar tab group sort setting (2026-12-27)

- [x] `TabGroupSort` in `TabGroups.swift`: `status` (Status, then recent — default), `recent` (Recent activity), `name` (Alphabetical, shell last), `manual` (Don’t resort — pins existing group order so closing a tab or status/activity changes never jump groups)
- [x] Wire into `WindowController` (`regroup()`, `applyTabGroupSort()`), `AppModel` (`setTabGroupSort(_:)`, preserving displayed order in `saveSession`), `SettingsWindow` (`Sidebar` section), `ContentView` (tier/repo header right-click `Sort Groups`), and `AppDelegate` (`View › Sort Tab Groups`)
- [x] Unit tests for `TabGroups.tiers` across all 4 modes, pinned stability, hover freeze, and UserDefaults persistence (19/19 pass); `KnifeKit` `swift test` (199/199 pass)
- [x] `make mac` (`BUILD SUCCEEDED`), visually inspected Settings UI via `--qa new-tabs` (dark + light with `-knife.tabGroupSort manual`), installed signed `/Applications/Knife Terminal.app` (`codesign --verify --deep --strict` OK); not relaunched (session runs inside Knife)
- [ ] Hands-on after relaunch: switch to `Don’t resort` (or `Alphabetical`) in Settings (`⌘,`), `View › Sort Tab Groups`, or right-click a group header and verify groups stay put as agents change status


# Right-click for Claude opened agy (2026-12-28)

- [x] Cause: with agy the default, a +'s right-click listed agy's own "Claude Opus 5.5" at the top level and Claude Code only in a submenu; it ran `agy --model claude-opus-5-5-high`. A project row's "new chat" also followed the default
- [x] A +'s right-click starts each agent in one click, with models in submenus named for the agent (agy's Claude ones say "in agy"); a project row says "new claude chat" and always starts Claude Code
- [x] `make mac` builds, menu rendered with agy and with ask as the default, KnifeKit tests pass
- [ ] Installed, Knife relaunched, and right-clicked for real


# A project's name starts a Claude that watches its tabs (2026-12-31)

Joseph: "remove the whole chief page when i click on a project name", then "instead i want it to automatically spawn a claude session that watches all the live tabs within and shares insights/conflicts".

- [x] Settings › Sidebar › "Click a project’s name to": Open its Chief (default) or Watch it with Claude (`knife.projectNameWatches`; on for Joseph's Mac)
- [x] `Watcher.swift`: one watcher per project; a click shows it, restarts it if its Claude was quit, and it comes back watching after a relaunch. A dormant project folds instead
- [x] `Resources/knife-watch.py`: look / wait / flag. Sleeps with no tokens until a turn ends, a new request, a tab opens or closes (batched 2 min), or two tabs touch one file (at once)
- [x] A watcher's own turns don't chime, glow or push; only `flag` and permission prompts do
- [x] A tab just opened no longer sits under "/" until the next timer (`TabModel.currentCwd`)
- [x] `python3 apple/knife-watch-check.py`; and end to end in a separate Knife with real Claude tabs
- [ ] Hands-on after a push and relaunch


# The watcher is the first row of its project (2027-01-01)

Joseph: "make the watcher tab always pinned to top of project with name Watcher and distinct icon".

- [x] First in its project's group whatever the sort, a drag, or the order opened; stays under active while any other tab of the project is (`TabGroups.tiers`)
- [x] Named "Watcher", with no terminal title after it; a saved "<project> · watcher" becomes "Watcher" at relaunch, a name the user gave it stays
- [x] An eye (`eye.fill`) instead of the folder's icon, with emoji or symbols, and in the zach rows
- [x] Alerts say "<project> · Watcher"; a fresh start after a relaunch takes the project from the folder, not the title
- [x] Grouping rules 12/12 (swiftc against the real TabGroups.swift), KnifeKit tests, knife-watch-check, `make mac`, `--qa type --projects` and `--qa rows`
- [ ] Hands-on after a push and relaunch


# Tab folders, Organize Tabs, and clearer statuses (2027-01-02, branch feat/tab-folders)

Joseph: "maybe we build ai sorting with a human override option?", then "yeah, also make the improvement to how the statuses read in sidebar". Show him screenshots before anything is pushed.

- [x] Statuses: needs you / working… / done (`TabUrgency`), `TabModel.asks` from the reply's closing paragraph (`TurnEnd`), optional Haiku second look (`SecondLook`, off), Mark as Done, counts on folded headers
- [x] Fixed on the way: "ready" stayed after you looked; the idle nag turned a finished tab orange; opening a tab with a permission prompt cleared its status; Esc on a prompt left it waiting
- [x] Folders (`TabFolders`, `TabTier.filed`): menu, drag, quiet line, rename / color / order / ungroup / close, saved with the session
- [x] Organize Tabs (`OrganizeTabs`, `TabOrganizer`): Sonnet proposes, editable, apply, undo; hand-placed tabs stay
- [x] Checks: KnifeKit tests, `sh apple/tab-groups-check.sh`, `--qa tab-folders` (`--check`, `--sheet`, light and dark)
- [ ] Dragging a tab onto a folder and out of it, by hand
- [x] Joseph has seen the screenshots and said yes to the push
- [ ] Not built, not asked for yet: filing new tabs by itself


# Linear issues under the pointer (2027-01-02, branch feat/linear-hover)

Joseph: "i want to add a feature that lets me hover over linear issue names to see what they are".

- [x] Settings › Linear takes a read-only API key (Keychain). No key: nothing changes, nothing is fetched
- [x] In terminals, names of the workspace's real teams are links (`LinearRefs`); rest on one, or on a linear.app address, for a card: title, status, description, assignee, project, priority. A click opens it
- [x] Checks: KnifeKit tests, `--qa linear` (light and dark), both queries accepted by Linear's schema
- [ ] With a real key, in the installed app: connect, hover, leave the window with a card up, click
- [ ] Not covered: the chat view and Team View (SwiftUI text has no hover per word), tab names in the sidebar, the phone
