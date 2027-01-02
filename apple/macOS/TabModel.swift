import AppKit
import Combine
import SwiftTerm
import KnifeKit

struct TabOptions {
    var cwd: String?
    var cmd: String?
    var title: String?       // fixed title (project name, "man ls", …) — OSC titles don't override it
    var shownTitle: String?   // restored display title
    var context: String?      // restored context line (see TabModel.context)
    var contextPinned = false
    var restoreCmd: String?
    var deferCmd = false      // restored dormant: cmd waits until the tab is opened (TabTier.defersRestore)
    var lastActivity: Date?   // restored from the session file, or now for a tab opened to work in
    var workStatus = WorkStatus.idle // restored from the session file (WorkStatus(saved:))
    var guest: String?       // a session shared with us (collaborative mode): mirrored tab id, no local process
    var machine: String?     // set on a guest that is one of our own other Macs' sessions: which Mac runs it
    var folder: String?      // the folder it's listed in (TabFolders), nil for under its repo
    var placed = false       // put where it is by hand, in a folder or out of one: Organize Tabs leaves it there
    var asks: Bool?          // restored TabModel.asks; nil from files written before it existed
    var watches: String?     // a project's watcher (Watcher.swift): the TabGroupID.key of the project it watches
}

enum TabStatus {
    case idle, working, ready, needsInput
}

@MainActor
final class TabModel: NSObject, ObservableObject, Identifiable {
    let id: Int
    let view: KnifeTermView
    @Published var emoji: String
    var opts: TabOptions // cmd/restoreCmd follow the tab when its agents change
    @Published var title: String
    /// What the session is on, shown after the name as "name | context". For a tab whose
    /// name is fixed (a project tab, or a renamed one) it's Claude Code's terminal title —
    /// its own running summary of the conversation — unless the user wrote one in rename.
    @Published var context: String?
    /// Sub-agents and background shell commands still running after the agent's turn ended.
    @Published var background = BackgroundWork()
    var renamed = false          // the user named a plain shell: its terminal titles now feed `context`
    var contextPinned = false    // the user wrote the context: terminal titles no longer replace it
    var titleIsFixed: Bool { opts.title != nil || renamed }
    var displayTitle: String { context.map { "\(title) | \($0)" } ?? title }
    var isWatcher: Bool { opts.watches != nil }
    /// What an alert calls it: away from the sidebar "Watcher" doesn't say whose.
    var alertTitle: String { isWatcher ? "\(repoGroup.name) · \(title)" : title }
    @Published var working = false {
        didSet {
            guard working != oldValue else { return }
            workingSince = working ? Date() : nil
            if !working { activity = nil; idleSince = Date() }
        }
    }
    var idleSince: Date?       // when its last turn ended
    @Published var remoteNote: String? // a guest tab's local echo: what was typed and hasn't come back from the host yet (Collab.note)
    var needsYou = false       // a permission prompt is up (its Notification), until the next hook event
    var workingSince: Date?    // when this turn began, for elapsed time
    var lastPrompt: String?    // what the turn was asked (UserPromptSubmit)
    var activity: String?      // the tool it is running now (PreToolUse): "Bash · make mac"

    /// A copy of this Claude session in a tab of its own: the same context, a new session id.
    var fork: TabOptions? {
        guard agents == [.claude], opts.guest == nil, let sid = sessionId else { return nil }
        return TabOptions(cwd: sessionCwd ?? currentCwd ?? opts.cwd, cmd: "claude --resume \(sid) --fork-session",
                          title: opts.title, restoreCmd: "claude -c", lastActivity: Date(),
                          folder: opts.folder, placed: opts.folder != nil)
    }

    static func shortAge(_ since: Date) -> String {
        let s = max(0, Int(-since.timeIntervalSinceNow))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m" }
        if s < 86400 { return "\(s / 3600)h" }
        return "\(s / 86400)d"
    }

    var statusText: String? {
        if limited { return "limit" }
        if needsYou || askPending { return "needs you" }
        if working { return "working" + (workingSince.map { " " + Self.shortAge($0) } ?? "") }
        return idleSince.map { (attention ? "done " : "") + Self.shortAge($0) }
    }
    @Published var attention = false
    @Published var status: TabStatus = .idle
    /// The last turn ended by asking you something (TurnEnd, or a second look's recap). Unlike `attention` it
    /// stays once you've looked: until your next prompt, or until you mark the tab done.
    @Published var asks = false
    var asksDismissed = false    // marked done: this turn isn't asked about again

    /// Where it stands, as its row says it.
    var urgency: TabUrgency {
        .of(needsYou: status == .needsInput || askPending || asks, working: working || status == .working, attention: attention)
    }
    /// A finished turn: whether it left you something to answer.
    func turnEnded(asking: Bool) { asksDismissed = false; if asks != asking { asks = asking } }
    /// What a later look at the same turn found. Never takes an ask back.
    func foundAsk() { if !asks, !asksDismissed, !working, status != .working, !isWatcher { asks = true; moveWorkStatus(.needsYou) } }
    /// The row's "Mark as Done".
    func markDone() {
        asks = false; asksDismissed = true
        if status == .needsInput || status == .ready { status = .idle }
        seen(); moveWorkStatus(.picked(.done))
        AppModel.shared.tabStateChanged(self); AppModel.shared.saveSessionSoon()
    }
    /// The sidebar's written status. Hooks move it (`moveWorkStatus`) and the user picks it; a
    /// pick holds until the next hook moves it. Separate from `status`, which drives the dot and groups.
    @Published private(set) var workStatus = WorkStatus.idle

    /// Every hook can land here (each tool call): publish only a change, and save it.
    func moveWorkStatus(_ event: WorkStatus.Event) {
        let next = workStatus.after(event)
        guard next != workStatus else { return }
        workStatus = next
        AppModel.shared.saveSessionSoon()
    }
    /// Last hook event, keystroke, or open; orders the sidebar's groups. Deliberately not
    /// @Published: it moves on every keystroke, which mustn't redraw the sidebar.
    var lastActivity: Date?
    /// The sidebar group: the repo (or folder) the shell is in. Worked out when the cwd changes —
    /// at open, on an OSC 7, and on the app's 15 s timer — never per render.
    @Published private(set) var repoGroup = TabGroupID.shell
    private var repoGroupCwd: String??   // the cwd repoGroup was worked out for; nil = not yet

    func refreshRepoGroup() {
        let cwd = currentCwd ?? opts.cwd
        guard repoGroupCwd != .some(cwd) else { return }
        repoGroupCwd = .some(cwd)
        let g = TabGroupID.of(cwd: cwd)
        if g != repoGroup { repoGroup = g }
    }

    /// Read on every regroup; the app's 15 s timer regroups, so a tab slides to dormant once its day is up.
    var groupMember: TabGroupMember {
        // an old question doesn't hold a tab in active: it keeps its "needs you" in dormant, which says how many
        let live = TabUrgency.of(needsYou: status == .needsInput || askPending, working: working || status == .working, attention: attention)
        return TabGroupMember(id: id, group: repoGroup, urgency: urgency, lastActivity: lastActivity,
                              tier: .of(urgency: live, lastActivity: lastActivity),
                              folder: isWatcher ? nil : TabFolders.list[opts.folder]?.group,
                              watcher: isWatcher)
    }
    /// Looked at: "waiting for you" goes — on the Mac running it too, when this mirrors a session there.
    func seen() { if attention { attention = false }; Collab.shared.seen(self) }
    /// The agent running here: its "<model> · <effort>" as of the latest turn, and whether it is
    /// Codex. nil in a plain shell. Kept by the footer's model button while the tab is active.
    @Published var agent: (label: String?, codex: Bool)?
    var limited = false {      // the turn ended on a usage limit (StopFailure rate_limit)
        didSet { if limited { armResume() } else { disarmResume() } }
    }
    var sessionId: String?     // claude's session, from its hooks — restore resumes exactly this one
    var sessionCwd: String?    // where that session started (SessionStart) — its worktree, under `claude --worktree`; resume runs there
    /// agy's conversation in this tab, from the presence lock agy holds (AgyTitles) or the command it was restored
    /// with — restore resumes exactly this one. Kept when a later look finds nothing; not @Published.
    var agyConversation: String?
    private var perfWatch: AnyCancellable?   // Perf.tabChanges, only with perfLog on
    var transcriptPath: String? // the agent's live transcript, from its hooks — the chat view reads exactly this one
    var lastReply: String?     // claude's last message at Stop, for the push
    @Published var agents: [Agent] = [] // what this tab runs: one CLI, a debate's list, or none (plain shell)
    @Published var mode: TeamMode = .auto // with two or more agents: decide per prompt, always debate, or always work together
    @Published var showRawTerminal = false // for multi-agent tabs: native MultiAgentPane by default, toggleable to raw PTY
    var isMultiAgent: Bool { agents.count > 1 }
    var debateDir: String? { Agent.debateDir(opts.cmd ?? opts.restoreCmd) }
    var used: Set<Agent> = []           // agents this tab has run, so switching back resumes instead of starting over
    let stamp = Int(Date().timeIntervalSince1970) // names this tab's debate history
    var cols = 80
    var rows = 25
    var lastReportedCwd: String? // OSC 7, when the shell emits it
    var shellPid: pid_t { view.process?.shellPid ?? 0 }

    /// The agent command a dormant restored tab hasn't run yet: its shell is up, its agent isn't.
    private(set) var deferredCmd: String?

    /// Start the agent a dormant restored tab was holding back. False when there was nothing to start.
    @discardableResult
    func startDeferred() -> Bool {
        guard let cmd = deferredCmd else { return false }
        deferredCmd = nil
        view.send(txt: cmd + "\r")
        return true
    }

    /// Run `deliver` when this tab's agent can take it: at once, or — for a dormant tab that hadn't
    /// started its agent — after starting it and seeing its process come up. The command line goes
    /// in first, so what's delivered can't land on the bare shell prompt; if the agent never comes
    /// up it's dropped rather than run as a shell command.
    func whenAgentUp(_ deliver: @escaping () -> Void) {
        guard startDeferred() else { deliver(); return }
        let pid = shellPid
        Task { @MainActor in
            for _ in 0..<60 where Self.agentsByShell([pid])[pid] == nil {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            guard Self.agentsByShell([pid])[pid] != nil else { return }
            try? await Task.sleep(nanoseconds: 4_000_000_000)   // its input box isn't up the instant its process is
            deliver()
        }
    }

    /// Which of these shells has an agent running under it, in one pass over the
    /// process table (under a millisecond). A pgrep per tab is a subprocess per
    /// tab — far too slow for a timer, and the answers wouldn't share an instant.
    ///
    /// Identification is by executable path, not process name: see AgentProcess.
    nonisolated static func agentsByShell(_ shells: Set<pid_t>) -> [pid_t: String] {
        agentProcessesByShell(shells).mapValues(\.agent)
    }

    /// agentsByShell with the agent's own pid: the first agent found under each shell (including
    /// 2–3 hops deep when `claude` runs inside the `clauto` personal account router).
    nonisolated static func agentProcessesByShell(_ shells: Set<pid_t>) -> [pid_t: (agent: String, pid: pid_t)] {
        var out: [pid_t: (agent: String, pid: pid_t)] = [:]
        guard !shells.isEmpty else { return out }
        let cap = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard cap > 0 else { return out }
        var pids = [pid_t](repeating: 0, count: Int(cap) / MemoryLayout<pid_t>.size + 64)
        let got = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard got > 0 else { return out }
        var ppidOf: [pid_t: pid_t] = [:]
        var infos: [(pid: pid_t, parent: pid_t, info: proc_bsdshortinfo)] = []
        let size = Int32(MemoryLayout<proc_bsdshortinfo>.size)
        for pid in pids.prefix(Int(got) / MemoryLayout<pid_t>.size) where pid > 0 {
            var info = proc_bsdshortinfo()
            guard proc_pidinfo(pid, Int32(PROC_PIDT_SHORTBSDINFO), 0, &info, size) == size else { continue }
            let parent = pid_t(info.pbsi_ppid)
            ppidOf[pid] = parent
            infos.append((pid, parent, info))
        }
        func owningShell(_ parent: pid_t) -> pid_t? {
            if shells.contains(parent) { return parent }
            if let gp = ppidOf[parent] {
                if shells.contains(gp) { return gp }
                if let ggp = ppidOf[gp], shells.contains(ggp) { return ggp }
            }
            return nil
        }
        var buf = [CChar](repeating: 0, count: 4096)
        for item in infos {
            guard let sh = owningShell(item.parent), out[sh] == nil else { continue }
            let path = proc_pidpath(item.pid, &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : ""
            if let agent = AgentProcess.agent(path: path, startedAs: comm(item.info)) { out[sh] = (agent, item.pid) }
        }
        return out
    }

    /// Every claude / codex / agy process whose parent passes `parentIn`, in one pass over the process table.
    /// `parentIn` is asked before the process's path is read, so a narrow filter keeps the pass cheap.
    /// agy also by the name it was started under: after agy updates itself, one that was already running runs
    /// a binary renamed to ~/.local/bin/agy.<n>.old and then removed, so it has no path at all (seen with 1.5.23).
    nonisolated static func agentProcesses(parentIn: (pid_t) -> Bool) -> [(pid: pid_t, parent: pid_t, agent: String)] {
        var out: [(pid: pid_t, parent: pid_t, agent: String)] = []
        let cap = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard cap > 0 else { return out }
        var pids = [pid_t](repeating: 0, count: Int(cap) / MemoryLayout<pid_t>.size + 64)
        let got = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard got > 0 else { return out }
        for pid in pids.prefix(Int(got) / MemoryLayout<pid_t>.size) where pid > 0 {
            var info = proc_bsdshortinfo()
            let size = Int32(MemoryLayout<proc_bsdshortinfo>.size)
            guard proc_pidinfo(pid, Int32(PROC_PIDT_SHORTBSDINFO), 0, &info, size) == size else { continue }
            let parent = pid_t(info.pbsi_ppid)
            guard parentIn(parent) else { continue }
            var buf = [CChar](repeating: 0, count: 4096)
            let path = proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : ""
            if let agent = AgentProcess.agent(path: path, startedAs: comm(info)) { out.append((pid, parent, agent)) }
        }
        return out
    }

    private nonisolated static func comm(_ info: proc_bsdshortinfo) -> String {
        var c = info.pbsi_comm
        return withUnsafeBytes(of: &c) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    /// Current working directory of the shell, for session restore + context files.
    var currentCwd: String? {
        let pid = shellPid
        guard pid > 0 else { return lastReportedCwd }
        let cwd = Self.cwdOf(pid: pid) ?? lastReportedCwd
        // a shell just forked is still in the app's own folder, "/": read then, the tab would sit under "/" until the next timer
        if cwd == "/", -opened.timeIntervalSinceNow < 5 { return opts.cwd ?? NSHomeDirectory() }
        return cwd
    }
    private let opened = Date()

    /// The kernel knows the shell's cwd; asking it costs microseconds, where
    /// spawning lsof costs ~100ms — and the board probes every tab every tick.
    nonisolated static func cwdOf(pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        if proc_pidinfo(pid, Int32(PROC_PIDVNODEPATHINFO), 0, &info, size) == size {
            var path = info.pvi_cdir.vip_path
            let s = withUnsafeBytes(of: &path) { raw in
                raw.baseAddress.map { String(cString: $0.assumingMemoryBound(to: CChar.self)) } ?? ""
            }
            if !s.isEmpty { return s }
        }
        return cwdViaLsof(pid: pid)
    }

    nonisolated static func cwdViaLsof(pid: pid_t) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        p.arguments = ["-a", "-p", String(pid), "-d", "cwd", "-Fn"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        do { try p.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let out = String(data: data, encoding: .utf8) else { return nil }
        for line in out.split(separator: "\n") where line.hasPrefix("n") {
            return String(line.dropFirst())
        }
        return nil
    }

    init(id: Int, opts: TabOptions) {
        self.id = id
        self.opts = opts
        self.emoji = opts.cwd != nil ? Emoji.forPath(opts.cwd) : "🔪"
        self.title = opts.shownTitle ?? opts.title ?? (opts.cwd.map { ($0 as NSString).lastPathComponent } ?? "shell \(id)")
        self.context = opts.context
        self.contextPinned = opts.contextPinned
        self.view = KnifeTermView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        super.init()
        lastActivity = opts.lastActivity
        workStatus = opts.workStatus
        asks = opts.asks ?? false
        agents = Agent.detect(opts.restoreCmd ?? opts.cmd)
        agyConversation = AgyConversation.conversation(inCommand: opts.restoreCmd ?? opts.cmd)
        used = Set(agents)
        let launch = opts.cmd.map { Agent.launcherBody($0) ?? $0 }
        if let m = launch?.firstMatch(of: #/KNIFE_MODE=([a-z]+)/#), let was = TeamMode(rawValue: String(m.1)) { mode = was }
        view.processDelegate = self
        if Perf.on { perfWatch = objectWillChange.sink { _ in Perf.tabChanges &+= 1 } }
        AppModel.shared.theme.style(terminal: view)

        var env = Self.shellEnvironment()
        AgentAuth.apply(to: &env) // per-agent sign-in choice: plan login vs API key (Agent Accounts)
        AgentAuth.wrapShell(&env, shell: Self.userShell()) // …and again after the shell's own startup files
        env["KNIFE_TAB"] = String(id)
        let envList = env.map { "\($0.key)=\($0.value)" }

        let shell = Self.userShell()
        var cwd = opts.cwd ?? NSHomeDirectory()
        if !FileManager.default.fileExists(atPath: cwd) { cwd = NSHomeDirectory() }
        if opts.guest == nil {
            if let cmd = opts.cmd, TrustKeeper.runsClaude(cmd) { TrustKeeper.shared.settle(cwd) } // answer the trust prompt before it appears
            view.startProcess(executable: shell, args: ["-l"], environment: envList, execName: nil, currentDirectory: cwd)
        }
        refreshRepoGroup() // before the first render, so a new tab lands in its group at once

        if let cmd = opts.cmd, opts.guest == nil {
            if opts.deferCmd {
                deferredCmd = cmd
                sessionId = TabTier.resumedSession(in: cmd)   // "resume chat" finds this tab instead of opening a second one
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    self?.view.send(txt: cmd + "\r")
                }
            }
        }
        // Typing acknowledges a finished or waiting session. It doesn't mean Claude
        // stopped — clearing "working" on every key made a busy tab flap between
        // groups while you typed ahead. Esc and ^C do stop it, and an interrupt
        // sends no Stop hook, so those clear it.
        view.onUserInput = { [weak self] in
            guard let self else { return }
            let wasDormant = self.groupMember.tier == .dormant
            self.lastActivity = Date()
            self.limited = false
            if self.askIdle != nil { self.armAsk() } // a key while a question is up restarts its idle clock
            if self.status != .working, self.status != .idle { self.status = .idle } // per keystroke: publish only a change
            if self.attention {
                self.attention = false
                AppModel.shared.tabStateChanged(self)
            } else if wasDormant {
                AppModel.shared.tabStateChanged(self)
            }
        }
        view.onInterrupt = { [weak self] in
            self?.limited = false
            if let self, self.status == .needsInput { self.status = .idle } // Esc on a permission prompt answers it,
            if let self, self.askPending { self.askEnded() }                // and on a question cancels it; no hook says so
            guard let self, self.working || self.status == .working else { return }
            self.working = false
            self.status = .idle
            self.moveWorkStatus(.interrupted)
            AppModel.shared.tabStateChanged(self)
        }
        view.onBell = { [weak self] in
            guard let self else { return }
            AppModel.shared.bellRang(in: self)
        }
        view.onOutput = { [weak self] in
            guard let self else { return }
            if self.sessionPid == 0 { self.sessionPid = self.shellPid } // remembered for terminate(), when the shell may already be gone
            AppModel.shared.sync?.tabOutput(self)
            ShellFollower.outputLanded(in: self)
        }
    }

    /// What a shell we start inherits, for tabs and mini terminals alike: the launcher's
    /// terminal identity scrubbed (launched from Ghostty the app inherits
    /// TERM_PROGRAM=ghostty, GHOSTTY_*, and a TERMINFO with only xterm-ghostty —
    /// shell integrations keyed on those would misfire).
    static func shellEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("CLAUDE_CODE_") && !$0.key.hasPrefix("GHOSTTY_") }
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["TERM_PROGRAM"] = "KnifeTerminal"
        env["TERM_PROGRAM_VERSION"] = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        env["TERMINFO"] = nil
        if env["LANG"] == nil { env["LANG"] = "en_US.UTF-8" }
        env["KNIFE_SOCK"] = Instance.socketPath        // hooks and knife-job.sh answer this app
        if let dir = Instance.claudeConfigDir { env["CLAUDE_CONFIG_DIR"] = dir }  // `claude` here is this app's account
        return env
    }

    nonisolated static func userShell() -> String {
        if let pw = getpwuid(getuid()), let sh = pw.pointee.pw_shell, let s = String(validatingUTF8: sh), !s.isEmpty { return s }
        return ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
    }

    /// Everything started in this tab is in the shell's session, even helpers that
    /// were reparented to launchd. SwiftTerm only signals the shell, so a helper
    /// that never handles SIGHUP (a busy-looping MCP server) outlives the tab.
    /// Session, not tty: once the shell exits the kernel detaches the tty from
    /// what it left behind, but the session id stays.
    private var sessionPid: pid_t = 0
    static func pids(inSession sid: pid_t) -> [pid_t] {
        guard sid > 0 else { return [] }
        var buf = [pid_t](repeating: 0, count: 8192)
        let bytes = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &buf, Int32(buf.count * MemoryLayout<pid_t>.size))
        return buf.prefix(max(0, Int(bytes)) / MemoryLayout<pid_t>.size).filter { $0 > 0 && getsid($0) == sid }
    }

    /// True when the shell itself is in the foreground (no agent running in front of it).
    var atPrompt: Bool {
        guard let fd = view.process?.childfd, fd >= 0, shellPid > 0 else { return true }
        return tcgetpgrp(fd) == shellPid
    }

    /// Change what this tab runs *in place*: the running agent is stopped, `command` is typed into the same
    /// shell, and the terminal — scrollback, cwd, claude's session — is left exactly as it is.
    func switchAgents(to set: [Agent], command: String?, restore: String?) {
        // Claude's TUI lives on the terminal's alternate screen, which vanishes when it exits — so what was
        // on it is replayed from its transcript into the normal screen, where it stays in scrollback.
        let leavingClaude = agents == [.claude]
        deferredCmd = nil // a dormant tab's agent, not started yet, is replaced rather than started 0.6 s from now
        let src = TranscriptReader.source(for: self, cwd: currentCwd ?? opts.cwd)
        agents = set; used.formUnion(set)
        if set.count > 1 { showRawTerminal = false }
        opts.cmd = command; opts.restoreCmd = restore
        view.keepScrollback = true // the incoming agent's startup clear must not wipe the tab
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in self?.view.keepScrollback = false }
        Task {
            let replay = leavingClaude ? await Task.detached { Self.replay(of: src) }.value : nil
            stopForeground { [weak self] in
                guard let self else { return }
                if let replay { self.view.getTerminal().feed(text: replay); self.view.send(txt: "\r") } // fresh prompt below it
                DispatchQueue.main.asyncAfter(deadline: .now() + (replay == nil ? 0 : 0.4)) { [weak self] in
                    if let command { self?.view.send(txt: command + "\r") }
                    AppModel.shared.saveSessionSoon()
                }
            }
        }
    }

    /// The tail of the Claude conversation as terminal text (orange gutter, like the multi-agent view).
    nonisolated static func replay(of src: TranscriptReader.Source) -> String? {
        guard let msgs = TranscriptReader.chat(src)?.msgs else { return nil }
        let recent = msgs.filter { $0.kind != .tool && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.suffix(14)
        guard !recent.isEmpty else { return nil }
        let orange = "\u{1b}[38;5;208m", dim = "\u{1b}[2m", bold = "\u{1b}[1m", off = "\u{1b}[0m"
        var out = "\r\n\(dim)── earlier in this tab: the Claude conversation (last \(recent.count) messages) ──\(off)\r\n"
        for m in recent {
            var t = m.text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\r\n", with: "\n")
            if t.count > 1500 { t = String(t.prefix(1500)) + " …" }
            let body = t.replacingOccurrences(of: "\n", with: "\r\n")
            out += m.kind == .user ? "\(orange)\(bold)›\(off) \(bold)\(body)\(off)\r\n\r\n" : "\(orange)▌\(off) \(body)\r\n\r\n"
        }
        return out + "\(dim)── end of the Claude conversation ──\(off)\r\n"
    }

    /// SIGTERM the foreground process group (the agent, or the debate loop and its agents), wait for the
    /// shell prompt, undo any terminal modes the agent left on, then call `done`.
    private func stopForeground(_ done: @escaping () -> Void) {
        guard !atPrompt, let fd = view.process?.childfd else { return done() }
        let pg = tcgetpgrp(fd)
        if pg > 0 { kill(-pg, SIGTERM) }
        var tries = 0
        func poll() {
            tries += 1
            if atPrompt || tries > 25 {
                if !atPrompt, pg > 0 { kill(-pg, SIGKILL) }
                // Restore sane PTY termios: killing a raw-mode TUI (agy, claude, codex, knife-input)
                // leaves -opost and -isig set (zsh zle only restores icanon/echo), which causes
                // staircase newlines and dead Ctrl-C for every command launched next.
                var t = termios()
                if tcgetattr(fd, &t) == 0 {
                    t.c_iflag = (t.c_iflag | tcflag_t(ICRNL)) & ~tcflag_t(INLCR | IGNCR)
                    t.c_oflag |= tcflag_t(OPOST | ONLCR)
                    t.c_lflag |= tcflag_t(ISIG | ICANON | ECHO | ECHOE | ECHOK | IEXTEN)
                    _ = tcsetattr(fd, TCSANOW, &t)
                }
                // mouse / focus / bracketed-paste reporting and a hidden cursor — what an agent can leave on.
                // Nothing that moves the cursor or clears (no margin reset, no screen switch): the scrollback must survive.
                view.getTerminal().feed(text: "\u{1b}[?1000l\u{1b}[?1002l\u{1b}[?1003l\u{1b}[?1006l\u{1b}[?1004l\u{1b}[?2004l\u{1b}[?25h")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: done) // let the shell draw its prompt first
            } else { DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: poll) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: poll)
    }

    func terminate() {
        if sessionPid == 0 { sessionPid = shellPid }
        Self.terminate(view.process, session: sessionPid)
    }

    /// Hang up a shell and make sure nothing it started outlives it (tabs and mini terminals).
    static func terminate(_ process: LocalProcess?, session sid: pid_t) {
        let left = pids(inSession: sid)
        let shell = process?.running == true ? process?.shellPid ?? 0 : 0
        process?.terminate()
        // SwiftTerm's terminate sends the shell SIGTERM, which an interactive zsh ignores, then
        // stops watching it — so a closed tab's shell, its claude and every MCP server under it
        // lived on with no tab (41 of them after a day). SIGHUP is what a closing terminal means:
        // zsh exits and takes its jobs with it. Then reap it (SwiftTerm no longer does), or each
        // closed tab leaves a zombie. Only while it was still running: an exited shell was reaped.
        if shell > 0 {
            kill(shell, SIGHUP)
            DispatchQueue.global(qos: .utility).async { var status: Int32 = 0; waitpid(shell, &status, 0) }
        }
        guard !left.isEmpty else { return }
        // Give them 2s to exit on SIGHUP, then SIGKILL whatever is left. A
        // detached sh, so the sweep still runs when the app itself is quitting.
        // Only what is still the same process: on 2026-12-26 Knife was reopened at once, macOS had
        // given the new tabs' agents the old ones' pids, and this killed most of the restored sessions.
        // ponytail: takes nohup'd jobs with it.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", sweep, "sh", left.map(String.init).joined(separator: ",")]
        try? p.run()
    }

    /// `$1`: pids. Kills, 2s on, those whose start time is what it was: a pid alone may be someone else's by then.
    nonisolated static let sweep = """
        export LC_ALL=C; was=$(ps -o pid=,lstart= -p "$1"); sleep ${2:-2}
        ps -o pid=,lstart= -p "$1" | while IFS= read -r line; do
          case "$was" in *"$line"*) set -- $line; kill -9 "$1" 2>/dev/null;; esac
        done
        """

    /// `/model opus`, `/effort high`: a settings command typed into Claude Code from a menu, a
    /// shortcut or the phone. Ctrl+S around it stashes a half-typed prompt and brings it back,
    /// so the draft is not sent along with the command. One at a time: a second waits out the
    /// first's restore, or its stash would be that restore. Refused while a question or
    /// permission prompt is up — the Enter would answer it.
    // ponytail: the restore is a fixed 1s later; if /model stops on its cache warning the draft
    // stays stashed (Ctrl+S brings it back). Watch the screen for the prompt if that bites.
    func agentCommand(_ line: String) {
        if view.remoteSend != nil { view.typeLine(line); return } // a guest tab: the Mac running it does all this
        let wait = max(agentFreeAt.timeIntervalSinceNow, view.typing ? 0.3 : 0)
        if wait > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in self?.agentCommand(line) }
            return
        }
        guard ScreenPrompt.parse(view.plainScreen()) == nil else { NSSound.beep(); return }
        agentFreeAt = Date(timeIntervalSinceNow: 1.3)
        view.send(txt: "\u{13}")
        view.typeLine(line)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.view.send(txt: "\u{13}") }
    }
    private var agentFreeAt = Date.distantPast

    // ─── Resume at reset: a turn that ended on the usage limit picks up by itself once the limit
    // lifts — "continue" typed a minute after the time Claude Code's limit line names ("… resets
    // 11pm (America/New_York)"). A key in the tab or a new turn clears `limited` and calls it off;
    // the footer's `limit:` button turns the whole thing off. Wall-clock deadline: a Mac asleep at
    // the reset resumes when it wakes.
    private var resumeTimer: DispatchWorkItem?
    @Published var resumeAt: Date? // when "continue" goes in; the footer shows it
    static var resumeAtReset: Bool { UserDefaults.standard.object(forKey: "resumeAtReset") as? Bool ?? true }

    private func armResume() {
        disarmResume()
        guard opts.guest == nil, Self.resumeAtReset else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2)) // the limit line lands in the transcript about when the hook fires
            let src = TranscriptReader.source(for: self, cwd: currentCwd ?? opts.cwd)
            let last = await Task.detached { TranscriptReader.chat(src)?.msgs.last { $0.kind == .assistant }?.text }.value
            guard limited, resumeTimer == nil, let reset = last.flatMap({ UsageLimit.resetDate(in: $0) }) else { return }
            let at = reset.addingTimeInterval(60)
            let w = DispatchWorkItem { [weak self] in
                guard let self, self.limited, Self.resumeAtReset else { return }
                self.resumeTimer = nil; self.resumeAt = nil
                if ScreenPrompt.parse(self.view.plainScreen()) == nil { self.view.typeLine("continue") }
            }
            resumeTimer = w; resumeAt = at
            DispatchQueue.main.asyncAfter(wallDeadline: .now() + max(0, at.timeIntervalSinceNow), execute: w)
        }
    }
    private func disarmResume() {
        resumeTimer?.cancel(); resumeTimer = nil
        if resumeAt != nil { resumeAt = nil }
    }

    // ─── Question auto-continue: an AskUserQuestion nobody touches for `questionTimeout` seconds
    // (default 300; `defaults write com.cwandt.knifeterminal questionTimeout -float 0` turns it off)
    // takes its first option — the recommended one — like Claude Code's own idle timeout, which
    // never runs under Remote Control. Only a picker whose options end in "Chat about this" is
    // answered, so permission prompts are never touched.
    private var askIdle: DispatchWorkItem?
    @Published private(set) var askPending = false
    @Published var askDeadline: Date? // when the pending question auto-picks; the footer counts down to it
    static var questionTimeout: TimeInterval { UserDefaults.standard.object(forKey: "questionTimeout") as? Double ?? 300 }

    func askStarted() { if !askPending { askPending = true }; armAsk() }
    /// Every hook that isn't a Notification lands here (each tool call): publish only a change.
    func askEnded() { if askPending { askPending = false }; askIdle?.cancel(); askIdle = nil; if askDeadline != nil { askDeadline = nil } }

    private func armAsk() {
        askIdle?.cancel()
        guard askPending, Self.questionTimeout > 0 else { if askDeadline != nil { askDeadline = nil }; return }
        let w = DispatchWorkItem { [weak self] in self?.askIdle = nil; self?.askDeadline = nil; self?.autoAnswer(ticks: 6, last: nil) }
        askIdle = w
        askDeadline = Date(timeIntervalSinceNow: Self.questionTimeout)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.questionTimeout, execute: w)
    }

    /// 1 picks the first option (a lone single-select submits on it); a later question or the
    /// review screen follows a second later, where 1 picks or submits again. ponytail: a
    /// multi-select question shows the same title after the toggle, so the loop stops there.
    private func autoAnswer(ticks: Int, last: String?) {
        guard !ChiefClient.shared.shouldSuppressAutoAnswer(tabId: id) else { return }
        guard askPending, ticks > 0, let p = ScreenPrompt.parse(view.plainScreen()),
              p.options.last?.hasPrefix("Chat about this") == true || p.options.first == "Submit answers", // the review screen
              p.title != last else { return }
        view.send(txt: "1")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.autoAnswer(ticks: ticks - 1, last: p.title) }
    }
}

extension TabModel: LocalProcessTerminalViewDelegate {
    nonisolated func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.cols = newCols; self.rows = newRows
            AppModel.shared.sync?.tabOutput(self)
        }
    }

    nonisolated func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
        DispatchQueue.main.async { [weak self] in self?.applyTitle(title) }
    }

    /// A title from what runs in the tab: a terminal title (Claude Code's running summary) or agy's conversation
    /// title (AgyTitles). A fixed name (project tab, renamed) keeps it and takes it as its context line, unless
    /// the user wrote that; otherwise it becomes the name. Nothing is published when nothing changes.
    func applyTitle(_ title: String) {
        guard !title.isEmpty else { return }
        if titleIsFixed {
            guard !contextPinned, let c = Self.contextLine(from: title, name: self.title, cwd: opts.cwd),
                  c != context else { return }
            context = c
        } else {
            guard title != self.title else { return }
            self.title = title
        }
        AppModel.shared.tabStateChanged(self)
        AppModel.shared.saveSessionSoon()
    }

    /// Claude Code titles the terminal with a short summary of the conversation ("✳ Fix the
    /// sidebar rename"). The glyph goes; a title that's just the program's or the shell's name,
    /// the tab's own name, or its directory says nothing and is ignored (the last real one stays).
    static func contextLine(from title: String, name: String, cwd: String?) -> String? {
        var s = title.trimmingCharacters(in: .whitespaces)
        while let f = s.first, !(f.isLetter || f.isNumber) { s.removeFirst() }
        s = s.trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty else { return nil }
        let generic: Set<String> = ["claude code", "claude", "zsh", "bash", "fish", "sh", "-zsh", "-bash"]
        if generic.contains(s.lowercased()) || s.caseInsensitiveCompare(name) == .orderedSame { return nil }
        if let cwd, s == cwd || s == (cwd as NSString).abbreviatingWithTildeInPath || s.hasSuffix("/" + (cwd as NSString).lastPathComponent) { return nil }
        return s
    }

    nonisolated func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        DispatchQueue.main.async { [weak self] in
            if let directory, let url = URL(string: directory), url.isFileURL {
                self?.lastReportedCwd = url.path
                self?.refreshRepoGroup()
            }
        }
    }

    nonisolated func processTerminated(source: TerminalView, exitCode: Int32?) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            AppModel.shared.processExited(tabId: self.id)
        }
    }
}
