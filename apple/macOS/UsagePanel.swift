import AppKit
import SwiftUI
import KnifeKit

// ─── Usage panel: this chat's cost, Claude tokens by model, then one column per AI account with its plan limits ───
// From Zach's desktop app. The chat's numbers come from Claude Code's status line (~/.claude/statusline.sh
// sends its payload to the socket: "status <tab> <json>"); each account's limits from its own CLI, asked
// only while the panel is open. Tokens are counted from Claude Code's transcripts (TokenLedger). None of it
// calls a model, and no login token is read here.

/// One AI account in the panel.
struct AccountColumn: Identifiable, Equatable {
    enum State: Equatable { case loading, ready, failed(String), website(String, URL) }
    let id: String
    var title: String
    var plan = ""
    var help = ""
    var windows: [LimitWindow] = []
    var state: State = .loading
    var today: Int?            // tokens since midnight
    var todayDollars: Double?  // at API prices; nil when there is no price for some of it
}

@MainActor
final class UsageStore: ObservableObject {
    static let shared = UsageStore()

    @Published private(set) var chats: [Int: ChatUsage] = [:]                        // tab id → its last reading
    @Published private var reported: [String: (five: LimitWindow?, week: LimitWindow?)] = [:] // Claude account → its last reading from any tab
    @Published private var codex: AccountColumn?
    @Published private var agy: AccountColumn?
    @Published private(set) var today: [String: TokenLedger.ByModel] = [:]              // Claude account → tokens since midnight
    @Published private(set) var chatTokens: (transcript: String, models: TokenLedger.ByModel)?
    private let ledger = TokenLedger()
    private(set) var counting = false
    private var asking = false
    private var asked = Date.distantPast
    private static let every: TimeInterval = 300 // agy takes seconds of CPU to answer

    private init() {
        let home = NSHomeDirectory(), fm = FileManager.default
        if fm.fileExists(atPath: home + "/.codex/auth.json") {
            codex = AccountColumn(id: "codex", title: "Codex", help: "The ChatGPT account the codex CLI is signed in to")
        }
        if fm.fileExists(atPath: home + "/.gemini/antigravity-cli") {
            agy = AccountColumn(id: "agy", title: "Antigravity", help: "The Google account agy is signed in to. Gemini, and the Claude and GPT models it runs, have separate limits")
        }
    }

    /// "status <tab> <json>" on the socket.
    func take(tab id: Int, _ json: String) {
        guard let u = ChatUsage(statusLine: Data(json.utf8)) else { return }
        if chats[id] != u { chats[id] = u }
        guard u.fiveHour != nil || u.weekly != nil, let a = ClaudeAccounts.account(forPath: u.transcript)?.id else { return }
        if reported[a]?.five != u.fiveHour || reported[a]?.week != u.weekly { reported[a] = (u.fiveHour, u.weekly) }
    }

    func forget(tab id: Int) { chats.removeValue(forKey: id) }

    func columns(_ accounts: ClaudeAccounts) -> [AccountColumn] {
        accounts.accounts.map { claude($0, refreshing: accounts.refreshing) } + [codex, agy, Self.cursor].compactMap { $0 }
    }

    private func claude(_ a: ClaudeAccountInfo, refreshing: Bool) -> AccountColumn {
        var c = AccountColumn(id: a.id, title: a.label.replacingOccurrences(of: "Account", with: "Claude"),
                              plan: a.plan.replacingOccurrences(of: "_", with: " "), help: a.email)
        guard a.signedIn else { c.state = .failed("Signed out. Run claude to sign in"); return c }
        let five = a.sessionPct.map { LimitWindow("5h", used: Double($0), resets: UsageLimit.resetDate(in: "limit resets " + a.sessionReset)) }
        let week = a.weekPct.map { LimitWindow("week", used: Double($0), resets: a.weekResetTs.map(Date.init(timeIntervalSince1970:))) }
        c.windows = [LimitWindow.newest(five, reported[a.id]?.five), LimitWindow.newest(week, reported[a.id]?.week)].compactMap { $0 }
        for (model, b) in (a.modelBuckets ?? [:]).sorted(by: { $0.key < $1.key }) { // a model with a weekly limit of its own
            guard let pct = b.pct else { continue }
            c.windows.append(LimitWindow("\(model.capitalized) week", used: Double(pct), resets: b.resetTs.map(Date.init(timeIntervalSince1970:))))
        }
        if let t = today[a.id]?.values.reduce(TokenUse(), +), t.total > 0 {
            c.today = t.total; c.todayDollars = t.priced ? t.dollars : nil
        }
        c.state = !c.windows.isEmpty ? .ready : refreshing ? .loading : .failed("Couldn’t read the limits")
        return c
    }

    /// Cursor's CLI has no usage command; its spend is only on its website.
    private static let cursor: AccountColumn? = {
        guard FileManager.default.fileExists(atPath: NSHomeDirectory() + "/.cursor/cli-config.json"),
              let url = URL(string: "https://cursor.com/dashboard/usage") else { return nil }
        return AccountColumn(id: "cursor", title: "Cursor", help: "Cursor’s CLI doesn’t report usage",
                             state: .website("Only on cursor.com", url))
    }()

    /// Count the transcripts again: today's for every account, and one chat's whole. Only what was
    /// added since the last pass is parsed, so this can run every few seconds.
    func count(chat transcript: String?) {
        guard !counting else { return }
        counting = true
        let roots = ClaudeAccounts.allDirs().map { (id: $0.id, path: $0.filesDir + "/projects") }, ledger = ledger
        Task.detached(priority: .utility) {
            let day = await ledger.since(Calendar.current.startOfDay(for: Date()), roots: roots)
            var chat: TokenLedger.ByModel?
            if let transcript { chat = await ledger.chat(transcript) }
            let whole = chat
            await MainActor.run {
                let s = UsageStore.shared
                s.counting = false
                if s.today != day { s.today = day }
                if let transcript, let whole, s.chatTokens?.transcript != transcript || s.chatTokens?.models != whole { s.chatTokens = (transcript, whole) }
            }
        }
    }

    /// Ask every account again, unless that was done in the last five minutes.
    func refresh(force: Bool = false) {
        guard !asking, force || Date().timeIntervalSince(asked) > Self.every else { return }
        asking = true; asked = Date()
        ClaudeAccounts.shared.refresh(force: force)
        let wantCodex = codex != nil, wantAgy = agy != nil
        Task.detached(priority: .utility) {
            async let x = wantCodex ? Self.askCodex() : nil
            async let g = wantAgy ? Self.askAgy() : nil
            let (codexSays, agySays) = await (x, g)
            await MainActor.run {
                let s = UsageStore.shared
                s.asking = false
                if let r = codexSays { s.codex?.plan = r.plan; s.codex?.windows = r.windows; s.codex?.today = r.today }
                if let w = agySays { s.agy?.windows = w }
                s.codex?.state = codexSays.map { $0.windows.isEmpty ? .failed("No limits reported") : .ready } ?? .failed("Couldn’t read the limits")
                s.agy?.state = agySays.map { $0.isEmpty ? .failed("No limits reported") : .ready } ?? .failed("Couldn’t read the limits")
            }
        }
    }

    nonisolated private static func askAgy() async -> [LimitWindow]? {
        Manifest.run(["agy", "usage", "--json"], timeout: 30).flatMap { LimitWindow.agy(Data($0.utf8)) }
    }

    /// codex answers only while its stdin stays open, so this holds it until the reply or 15 s.
    nonisolated private static func askCodex() async -> (plan: String, windows: [LimitWindow], today: Int?)? {
        let p = Process(), input = Pipe(), output = Pipe()
        p.executableURL = URL(fileURLWithPath: TabModel.userShell())
        p.arguments = ["-lc", "exec codex app-server"]
        p.environment = ProcessInfo.processInfo.environment.merging(["PATH": Manifest.userPATH]) { $1 }
        p.standardInput = input; p.standardOutput = output; p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: killer)
        defer { killer.cancel(); if p.isRunning { p.terminate() }; p.waitUntilExit() }
        let hello = #"{"id":1,"method":"initialize","params":{"clientInfo":{"name":"knife","title":"Knife Terminal","version":"1"}}}"#
            + "\n" + #"{"method":"initialized"}"# + "\n" + #"{"id":3,"method":"account/usage/read"}"#
            + "\n" + #"{"id":2,"method":"account/rateLimits/read"}"# + "\n"
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        do { try input.fileHandleForWriting.write(contentsOf: Data(hello.utf8)) } catch { return nil }
        var buf = Data(), limits: (plan: String, windows: [LimitWindow])?, today: Int?, counted = false
        while true {
            let chunk = output.fileHandleForReading.availableData
            if chunk.isEmpty { return limits.map { ($0.plan, $0.windows, today) } } // it quit, or ran out of time
            buf.append(chunk)
            while let nl = buf.firstIndex(of: 0x0A) {
                let line = Data(buf[buf.startIndex..<nl])
                buf = Data(buf[buf.index(after: nl)...])
                switch (try? JSONSerialization.jsonObject(with: line) as? [String: Any])?["id"] as? Int {
                case 2?: limits = LimitWindow.codex(line); if limits == nil { return nil }
                case 3?: today = LimitWindow.codexToday(line); counted = true // an older codex has no such call; its limits still show
                default: break
                }
                if let l = limits, counted { return (l.plan, l.windows, today) }
            }
        }
    }
}

/// The live panel under the terminal: gathers, and hands plain values to UsageFace.
struct UsagePanel: View {
    @ObservedObject var controller: KnifeWindowController
    @ObservedObject private var store = UsageStore.shared
    @ObservedObject private var accounts = ClaudeAccounts.shared

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { ctx in // resets pass, and the tab's session changes, without a publish
            UsageFace(chat: chat, chatTokens: chatTokens, today: store.today, columns: store.columns(accounts), current: current, now: ctx.date) { store.refresh(force: true) }
        }
        .task(id: chat?.transcript) {
            while !Task.isCancelled {
                if controller.window?.occlusionState.contains(.visible) != false { store.refresh(); store.count(chat: chat?.transcript) }
                try? await Task.sleep(for: .seconds(20))
            }
        }
    }

    /// The active tab's reading, while that chat is still the one in it.
    private var chat: ChatUsage? {
        guard let tab = controller.activeTab, let u = store.chats[tab.id], tab.agents != [.agy], tab.agents != [.codex] else { return nil }
        if let sid = tab.sessionId { return sid == u.sessionId ? u : nil }
        return tab.agent?.codex == false ? u : nil
    }

    private var chatTokens: TokenLedger.ByModel? {
        guard let t = chat?.transcript, let c = store.chatTokens, c.transcript == t else { return nil }
        return c.models
    }

    /// The account the active tab runs on.
    private var current: String? {
        guard let tab = controller.activeTab, !tab.isMultiAgent else { return nil }
        if tab.agents == [.agy] { return "agy" }
        if tab.agents == [.codex] || tab.agent?.codex == true { return "codex" }
        return (chat?.transcript ?? tab.transcriptPath).flatMap { ClaudeAccounts.account(forPath: $0)?.id }
    }
}

/// Drawn from plain values, so `--qa usage` can render it. The height never depends on what has
/// arrived: a change would resize the terminal above it.
struct UsageFace: View {
    let chat: ChatUsage?
    let chatTokens: TokenLedger.ByModel?
    let today: [String: TokenLedger.ByModel]
    let columns: [AccountColumn]
    let current: String?
    let now: Date
    let retry: () -> Void
    @ObservedObject private var theme = AppModel.shared.theme
    @Environment(\.boardScale) private var qaScale

    private var scale: CGFloat { max(theme.textScale, qaScale) }
    private var font: Font { ui(11 * scale) }
    private var line: CGFloat { 17 * scale }
    private func ansi(_ i: Int) -> Color { Color(nsColor: theme.nsColor(theme.current.ansi[i])) }

    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(Color.primary.opacity(0.12)).frame(height: 1)
            GeometryReader { g in
                // every column gets what its rows need, and an equal share of what is left over
                let needs = columns.reduce(Self.chatNeeds + Self.tokenNeeds) { $0 + Self.needs($1) } * scale
                let spare = max(0, g.size.width - needs) / CGFloat(columns.count + 2)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 0) {
                        chatColumn.frame(width: Self.chatNeeds * scale + spare, alignment: .topLeading)
                        tokenColumn.frame(width: Self.tokenNeeds * scale + spare, alignment: .topLeading).overlay(alignment: .leading) { rule }
                        ForEach(columns) { c in
                            column(c).frame(width: Self.needs(c) * scale + spare, alignment: .topLeading).overlay(alignment: .leading) { rule }
                        }
                    }
                }
            }
            .frame(height: line * 5 + 16)
        }
        .font(font).lineLimit(1)
    }

    private var rule: some View { Rectangle().fill(Color.primary.opacity(0.12)).frame(width: 1) }

    private static let chatNeeds: CGFloat = 205
    private static let tokenNeeds: CGFloat = 215
    private static func needs(_ c: AccountColumn) -> CGFloat {
        if case .website = c.state { return 140 }
        return c.windows.contains { $0.label.count > 11 } ? 215 : c.id == "codex" ? 150 : 185
    }

    private func pane<Rows: View>(_ title: String, _ detail: String, here: Bool = false, @ViewBuilder rows: () -> Rows) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text(title).font(ui(11 * scale, bold: true))
                Text(detail).foregroundStyle(theme.muted).truncationMode(.tail)
                Spacer(minLength: 0)
                if here { Text("this tab").foregroundStyle(theme.muted) }
            }
            .frame(height: line)
            rows()
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .frame(maxHeight: .infinity, alignment: .topLeading)
    }

    private var chatColumn: some View {
        pane("This chat", [chat?.model, chat?.effort].compactMap { $0 }.joined(separator: " · ")) {
            if let u = chat {
                if let pct = u.contextPercent {
                    Grid(horizontalSpacing: 8, verticalSpacing: 0) {
                        meter("context", pct, "\(tokens(u.tokens)) of \(tokens(u.windowSize))")
                    }
                    .help("How full this chat’s context window is")
                }
                if let cost = u.cost {
                    fact("cost", cost.formatted(.currency(code: "USD").locale(Locale(identifier: "en_US"))))
                        .help("Claude Code’s estimate for this chat at API prices. On a subscription you aren’t billed this")
                }
                fact("time", "\(span(u.seconds)) · \(span(u.workingSeconds)) working")
                if u.added + u.removed > 0 { fact("lines", "+\(u.added.formatted()) −\(u.removed.formatted())") }
            } else {
                Text("Cost appears after a Claude reply").foregroundStyle(theme.muted).frame(height: line)
                    .help("Claude Code reports what a chat costs. Codex and Antigravity don’t")
            }
        }
    }

    // ─── Claude tokens by model ───

    private struct ModelRow: Identifiable { let id: String; var chat: TokenUse?; var today = TokenUse() }

    /// The costliest models today, the rest folded into "other", then all of them: never more than four rows.
    private var modelRows: [ModelRow] {
        var rows: [String: ModelRow] = [:]
        for models in today.values { for (m, u) in models { rows[m, default: ModelRow(id: m)].today = rows[m, default: ModelRow(id: m)].today + u } }
        for (m, u) in chatTokens ?? [:] { rows[m, default: ModelRow(id: m)].chat = u }
        func rank(_ r: ModelRow) -> (Double, Int, Int) { (r.today.dollars, r.today.total, r.chat?.total ?? 0) }
        let sorted = rows.values.sorted { rank($0) == rank($1) ? $0.id < $1.id : rank($0) > rank($1) }
        func sum(_ name: String, _ of: ArraySlice<ModelRow>) -> ModelRow {
            let chats = of.compactMap(\.chat)
            return ModelRow(id: name, chat: chats.isEmpty ? nil : chats.reduce(TokenUse(), +), today: of.map(\.today).reduce(TokenUse(), +))
        }
        guard sorted.count > 1 else { return sorted }
        return (sorted.count > 3 ? Array(sorted.prefix(2)) + [sum("other", sorted.dropFirst(2))] : sorted) + [sum("all", sorted[...])]
    }

    private var tokenColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            Grid(alignment: .trailing, horizontalSpacing: 6, verticalSpacing: 0) {
                GridRow {
                    Text("Claude tokens").font(ui(11 * scale, bold: true)).fixedSize().gridColumnAlignment(.leading)
                    gap
                    Text("chat").foregroundStyle(theme.muted)
                    Text("today").foregroundStyle(theme.muted).gridCellColumns(2)
                }
                .frame(height: line)
                ForEach(modelRows) { r in
                    modelRow(r)
                }
            }
            if modelRows.isEmpty { Text("Nothing yet today").foregroundStyle(theme.muted).frame(height: line) }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .help("Every Claude chat on this Mac since midnight, both accounts, sub-agents included. Dollars are API prices; on a subscription you aren’t billed this")
    }

    /// Takes up the width the names and numbers leave.
    private var gap: some View { GeometryReader { _ in Color.clear }.frame(height: 1) }

    private func modelRow(_ r: ModelRow) -> some View {
        let chat = r.chat.map { tokens($0.total) }, today = tokens(r.today.total)
        let cost = r.today.priced ? dollars(r.today.dollars) : "no price"
        var spoken = r.id + ", "
        if let chat { spoken += chat + " tokens in this chat, " }
        spoken += today + " today, " + (r.today.priced ? "about " + cost : cost)
        return GridRow {
            Text(r.id).fixedSize()
            gap
            Text(chat ?? "–").foregroundStyle(chat == nil ? theme.muted : AnyShapeStyle(.primary)).fixedSize()
            Text(today).fixedSize()
            Text(cost).foregroundStyle(theme.muted).fixedSize()
        }
        .frame(height: line)
        .help(kinds(r))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
    }

    private func kinds(_ r: ModelRow) -> String {
        func say(_ when: String, _ u: TokenUse) -> String {
            "\(when): \(tokens(u.input)) input, \(tokens(u.output)) output, \(tokens(u.cacheRead)) read from cache, \(tokens(u.cacheWrite)) written to cache"
                + (u.priced ? ", about \(dollars(u.dollars)) at API prices" : "")
        }
        return [r.chat.map { say("This chat", $0) }, say("Today", r.today)].compactMap { $0 }.joined(separator: "\n")
    }

    private func dollars(_ d: Double) -> String {
        d.formatted(.currency(code: "USD").locale(Locale(identifier: "en_US")).precision(.fractionLength(d >= 100 ? 0 : 2)))
    }

    private func column(_ c: AccountColumn) -> some View {
        pane(c.title, c.plan, here: c.id == current) {
            if !c.windows.isEmpty {
                Grid(horizontalSpacing: 8, verticalSpacing: 0) {
                    ForEach(c.windows.prefix(4)) { w in meter(w.label, w.used, w.resets.map(reset) ?? "", resets: w.resets) }
                }
                if let n = c.today, c.windows.count < 4 {
                    fact("today", tokens(n) + (c.todayDollars.map { " · " + dollars($0) } ?? ""))
                        .help(c.id == "codex" ? "Tokens on this ChatGPT account today, as OpenAI counts the day. It doesn’t give a cost"
                                              : "Tokens on this account since midnight, and what they would cost at API prices")
                }
            } else {
                switch c.state {
                case .loading, .ready: Text("Reading limits…").foregroundStyle(theme.muted).frame(height: line)
                case .failed(let why):
                    Text(why).foregroundStyle(theme.muted).frame(height: line)
                    action("Try Again", retry)
                case .website(let why, let url):
                    Text(why).foregroundStyle(theme.muted).frame(height: line)
                    action("Open Cursor Usage") { NSWorkspace.shared.open(url) }
                }
            }
        }
        .help(c.help)
    }

    private func action(_ label: String, _ run: @escaping () -> Void) -> some View {
        Button(action: run) { Text(label).underline().frame(height: 20 * scale).contentShape(Rectangle()) }.buttonStyle(.plain)
    }

    /// label · bar · percent used · detail, as one row of the column's grid.
    private func meter(_ label: String, _ pct: Double, _ detail: String, resets: Date? = nil) -> some View {
        GridRow {
            Text(label).fixedSize().gridColumnAlignment(.leading)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Rectangle().fill(Color.primary.opacity(0.12))
                    Rectangle().fill(ansi(pct >= 85 ? 1 : pct >= 60 ? 3 : 2)).frame(width: g.size.width * pct / 100)
                }
            }
            .frame(minWidth: 24, maxWidth: .infinity).frame(height: 6 * scale)
            Text("\(Int(pct.rounded()))%").monospacedDigit().fixedSize().gridColumnAlignment(.trailing)
            Text(detail).foregroundStyle(theme.muted).fixedSize().gridColumnAlignment(.trailing)
        }
        .frame(height: line)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label.replacingOccurrences(of: "5h", with: "5 hour")), \(Int(pct.rounded())) percent used" + (resets != nil ? ", resets \(detail)" : detail.isEmpty ? "" : ", \(detail)"))
    }

    private func fact(_ label: String, _ value: String) -> some View {
        HStack(spacing: 8) { Text(label); Spacer(minLength: 0); Text(value) }.frame(height: line)
            .accessibilityElement(children: .combine)
    }

    /// When it starts over: a time today, else the day and the hour.
    private func reset(_ d: Date) -> String {
        Calendar.current.isDate(d, inSameDayAs: now) ? d.formatted(.dateTime.hour().minute())
            : d.formatted(.dateTime.weekday(.abbreviated).hour())
    }

    private func tokens(_ n: Int) -> String {
        n >= 1_000_000_000 ? (Double(n) / 1_000_000_000).formatted(.number.precision(.fractionLength(1...2))) + "B"
            : n >= 1_000_000 ? (Double(n) / 1_000_000).formatted(.number.precision(.fractionLength(0...(n >= 100_000_000 ? 0 : 1)))) + "M" : n >= 1000 ? "\(n / 1000)k" : "\(n)"
    }

    private func span(_ s: Double) -> String {
        let m = Int(s / 60)
        return m < 60 ? "\(m)m" : "\(m / 60)h \(m % 60)m"
    }
}
