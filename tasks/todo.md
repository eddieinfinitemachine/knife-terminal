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
