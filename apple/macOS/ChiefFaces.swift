import AppKit
import SwiftUI
import KnifeKit

// ─── The Chief screen, drawn identically by ChiefView and `--qa chief` ───
// It answers, in this order: what needs me, what is Chief working on, how do I give it something to do.
// Everything else is one quiet line, or not there. The words and the rules are in KnifeKit's ChiefWords.

struct ChiefActions {
    var give: ([String], String?, String) -> Void = { _, _, _ in }   // jobs, project, agent
    var act: (ChiefAsk, ChiefAsk.Act) -> Void = { _, _ in }
    var answer: (ChiefAsk, String) -> Void = { _, _ in }
    var choose: (ChiefAsk, String) -> Void = { _, _ in }             // the project a job is for
    var stop: (ChiefGoal) -> Void = { _ in }
    var openTab: (Int) -> Void = { _ in }
    var openURL: (URL) -> Void = { _ in }
    var combined: (ChiefClient.Combined, String) -> Void = { _, _ in }
    var setMode: (ChiefMode) -> Void = { _ in }
    var setAutonomy: (ChiefThread, ChiefAutonomy) -> Void = { _, _ in }
    var showProject: (String?) -> Void = { _ in }
    var start: () -> Void = {}
    var hideProblem: () -> Void = {}
    var showHistory: () -> Void = {}
}

/// Status inks that read on either background (4.5:1 at the sizes used here).
enum ChiefInk {
    static func amber(dark: Bool) -> Color { dark ? Color(red: 0.96, green: 0.68, blue: 0.22) : Color(red: 0.66, green: 0.33, blue: 0) }
    static func red(dark: Bool) -> Color { dark ? Color(red: 0.97, green: 0.46, blue: 0.46) : Color(red: 0.72, green: 0.11, blue: 0.14) }
}

/// What he is typing on this screen. ChiefView keeps it, so nothing is lost when he looks at a tab in between.
struct ChiefDrafts: Equatable {
    var job = ""
    var project = ""           // "": Chief works out which one
    var agent = "auto"
    var answers: [String: String] = [:]
}

struct ChiefFace: View {
    let snapshot: ChiefSnapshot
    /// Everything that needs him, in the order to show it.
    let asks: [ChiefAsk]
    let projectKey: String?
    var projectName: String?
    let link: ChiefLink
    var starting = false
    var problem: String?
    var busy: Set<String> = []
    var titles: [Int: String] = [:]
    @Binding var drafts: ChiefDrafts
    @State var showsTabs = false
    @State var showsOlder = false
    let actions: ChiefActions

    @ObservedObject private var theme = AppModel.shared.theme
    @Environment(\.boardScale) private var scale
    @FocusState private var writing: Bool

    private var amber: Color { ChiefInk.amber(dark: theme.isDark) }
    private var fill: Color { Color.primary.opacity(theme.isDark ? 0.055 : 0.035) }
    private var line: Color { Color.primary.opacity(theme.isDark ? 0.14 : 0.12) }
    /// Quiet text that still reads: the theme's muted grey is under 4.5:1 on white.
    private var soft: AnyShapeStyle { theme.isDark ? theme.muted : AnyShapeStyle(Color.primary.opacity(0.68)) }
    private var paper: Color { Color(nsColor: theme.nsColor(theme.current.background)) }

    private var here: (project: ChiefProjectIntegration?, goals: [ChiefGoal], threads: [ChiefThread]) { snapshot.scoped(to: projectKey) }
    private var asksHere: [ChiefAsk] { projectKey == nil ? asks : asks.filter { $0.projectKey == projectKey } }
    private var jobs: [ChiefGoal] {
        let asking = Set(asks.compactMap(\.goalId))
        return here.goals.filter { !asking.contains($0.id) }
    }
    private var newJobs: [String] {
        drafts.job.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24 * scale) {
                header
                if link.isDown { downNote }
                if let problem { problemNote(problem) }
                VStack(alignment: .leading, spacing: 24 * scale) {
                    needsYou
                    yourTabs
                    jobList
                    composer
                    combined
                    footer
                }
                .opacity(link.isDown ? 0.5 : 1)
                .disabled(link.isDown)
            }
            .padding(.horizontal, 20).padding(.vertical, 16)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .id(projectKey) // another project starts at the top, where what needs him is
        .background(paper)
    }

    // ─── Which project, and how Chief is doing ───

    private var header: some View {
        ZachFlow(hSpacing: 12, vSpacing: 6) {
            Text("Chief").font(ui(16 * scale, bold: true)).accessibilityAddTraits(.isHeader)
            menu(projectKey == nil ? "All projects" : projectName ?? here.project?.repoName ?? "This project", label: "Project shown") {
                Button("All Projects") { actions.showProject(nil) }
                Divider()
                ForEach(snapshot.projects.sorted { $0.repoName.localizedStandardCompare($1.repoName) == .orderedAscending }) { p in
                    let n = asks.filter { $0.projectKey == p.projectKey }.count
                    Button(n == 0 ? p.repoName : "\(p.repoName) · \(ChiefWords.needYou(n))") { actions.showProject(p.projectKey) }
                }
            }
            if link.isDown || link == .connecting {
                quiet(status)
            } else {
                menu(status, label: "Chief’s status") {
                    Button { actions.setMode(.jobs) } label: { check("Do the Jobs I Give It", snapshot.mode == .jobs) }
                    Button { actions.setMode(.shadow) } label: { check("Only Watch", snapshot.mode == .shadow) }
                }
            }
        }
    }

    private var status: String {
        switch link {
        case .connecting: return "Connecting…"
        case .off: return starting ? "Starting…" : "Not running"
        case .stuck: return starting ? "Starting…" : "Not answering"
        case .slow: return "Slow to answer"
        case .running: break
        }
        let n = here.goals.filter(\.isUnderWay).count
        return switch snapshot.mode {
        case .shadow: "Only watching"
        case .live: "Acting on all your tabs"
        case .jobs: n == 0 ? "Ready" : n == 1 ? "Working on 1 job" : "Working on \(n) jobs"
        }
    }

    private var downNote: some View {
        VStack(alignment: .leading, spacing: 10 * scale) {
            Text((link == .off ? "Chief isn’t running, so it can’t take jobs or go on with them." : "Chief is running but has stopped answering.")
                 + (snapshot.ts > 0 ? " Below is how things stood." : ""))
                .font(ui(12.5 * scale)).fixedSize(horizontal: false, vertical: true)
            button(starting ? "Starting…" : link == .off ? "Start Chief" : "Restart Chief", main: true) { actions.start() }.disabled(starting)
        }
    }

    private func problemNote(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(text).font(ui(12.5 * scale)).foregroundStyle(ChiefInk.red(dark: theme.isDark))
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            textButton("Hide") { actions.hideProblem() }
        }
    }

    // ─── What needs me? ───

    @ViewBuilder
    private var needsYou: some View {
        let elsewhere = asks.count - asksHere.count
        if !asksHere.isEmpty || elsewhere > 0 {
            VStack(alignment: .leading, spacing: 10 * scale) {
                if !asksHere.isEmpty {
                    title("Needs you")
                    ForEach(asksHere) { ask in askCard(ask, first: ask.id == asksHere.first?.id) }
                }
                if elsewhere > 0 {
                    textButton(elsewhere == 1 ? "Something in another project needs you" : "\(elsewhere) things in other projects need you") { actions.showProject(nil) }
                }
            }
        }
    }

    private func askCard(_ ask: ChiefAsk, first: Bool) -> some View {
        let answer = Binding(get: { drafts.answers[ask.id] ?? ask.suggestion ?? "" }, set: { drafts.answers[ask.id] = $0 })
        let written = answer.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 8 * scale) {
            Text(ask.sentence).font(ui(13.5 * scale, bold: true)).fixedSize(horizontal: false, vertical: true)
            if let quote = ask.quote, !quote.isEmpty, ask.showsAll {
                Text(quote)
                    .font(Font.custom("JetBrainsMono-Regular", size: 11.5 * scale))
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 10)
                    .overlay(alignment: .leading) { Rectangle().fill(line).frame(width: 2) }
            } else if let quote = ask.quote, !quote.isEmpty {
                Text(quote)
                    .font(ask.isCode ? Font.custom("JetBrainsMono-Regular", size: 11.5 * scale) : ui(12.5 * scale))
                    .lineLimit(8).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 10)
                    .overlay(alignment: .leading) { Rectangle().fill(line).frame(width: 2) }
            }
            Text(ask.explains).font(ui(12 * scale)).foregroundStyle(soft).fixedSize(horizontal: false, vertical: true)
            if busy.contains(ask.id) {
                quiet("Working on it…").frame(minHeight: 28)
            } else {
                let picks = ask.choices.filter { if case .choose = $0.act { true } else { false } }
                if !picks.isEmpty { choices(ask, picks, first: false) }
                if ask.takesAnswer {
                    quiet(picks.isEmpty ? "Your answer" : "Or write your own answer")
                    TextField("", text: answer, axis: .vertical)
                        .textFieldStyle(.plain).font(ui(13 * scale)).lineLimit(1...6).padding(8)
                        .background(RoundedRectangle(cornerRadius: 6).fill(paper))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(line, lineWidth: 1))
                        .accessibilityLabel("Your answer to: \(ask.sentence)")
                }
                ZachFlow(hSpacing: 8, vSpacing: 8) {
                    if ask.takesAnswer {
                        button("Send Answer", main: first && !written.isEmpty) { actions.answer(ask, written) }.disabled(written.isEmpty)
                    }
                    choices(ask, ask.choices.filter { !picks.contains($0) }, first: first && !ask.takesAnswer)
                }
            }
        }
        .padding(14 * scale)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(fill))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(amber.opacity(0.5), lineWidth: 1))
    }

    private func choices(_ ask: ChiefAsk, _ list: [ChiefAsk.Choice], first: Bool) -> some View {
        ZachFlow(hSpacing: 8, vSpacing: 8) {
            ForEach(list) { choice in
                if choice.act == .chooseProject {
                    menu(choice.title, label: choice.title, boxed: true) {
                        ForEach(snapshot.projects) { p in Button(p.repoName) { actions.choose(ask, p.projectKey) } }
                    }
                } else {
                    button(choice.title, main: first && choice.id == list.first?.id && choice.act != .stop && choice.act != .decline) { actions.act(ask, choice.act) }
                }
            }
        }
    }

    // ─── What is Chief working on, and what did it just finish? ───

    @ViewBuilder
    private var jobList: some View {
        let active = jobs.filter(\.isActive), day = snapshot.ts - 24 * 3_600_000
        let ended = jobs.filter { !$0.isActive }.sorted { $0.updatedAt > $1.updatedAt }
        let recent = ended.filter { $0.updatedAt > day }.prefix(3)
        let underWay = active.filter(\.isUnderWay), waiting = active.filter { !$0.isUnderWay }
        if !underWay.isEmpty { rows("Working on", underWay) }
        if !waiting.isEmpty { rows("Waiting to start", waiting) }
        if !ended.isEmpty {
            VStack(alignment: .leading, spacing: 8 * scale) {
                if showsOlder || !recent.isEmpty { rows("Finished", showsOlder ? ended : Array(recent)) }
                if ended.count > recent.count {
                    textButton(showsOlder ? "Show fewer finished jobs" : "Show \(ended.count - recent.count) earlier \(ended.count - recent.count == 1 ? "job" : "jobs")") { showsOlder.toggle() }
                }
            }
        }
    }

    private func rows(_ name: String, _ jobs: [ChiefGoal]) -> some View {
        VStack(alignment: .leading, spacing: 4 * scale) {
            title(name)
            ForEach(jobs) { job in
                jobRow(job)
                if job.id != jobs.last?.id { Rectangle().fill(line).frame(height: 1) }
            }
        }
    }

    private func jobRow(_ job: ChiefGoal) -> some View {
        let worker = snapshot.threads.first { $0.goalId == job.id }
        let agent = worker?.runtime ?? ChiefRuntime(rawValue: job.preferredRuntime)
        let project = projectKey == nil ? snapshot.projects.first { $0.projectKey == job.projectKey || $0.repoPath == job.repoPath }?.repoName : nil
        let time = job.isActive ? ChiefWords.span(snapshot.ts - job.createdAt) : "\(ChiefWords.span(snapshot.ts - job.updatedAt)) ago"
        let facts = [agent?.displayName, project, time, job.isFromPhone ? "from a note" : nil].compactMap { $0 }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 4 * scale) {
            Text(job.asked).font(ui(13 * scale)).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            if !job.isActive, let ending = job.summary, !ending.isEmpty {
                Text(ending).font(ui(12.5 * scale)).foregroundStyle(soft).lineLimit(3).fixedSize(horizontal: false, vertical: true)
            }
            ZachFlow(hSpacing: 12, vSpacing: 2) {
                Text(job.stateWords(mode: snapshot.mode)).font(ui(12 * scale, bold: true))
                    .foregroundStyle(job.status == "failed" ? AnyShapeStyle(ChiefInk.red(dark: theme.isDark)) : AnyShapeStyle(.primary))
                Text(facts).font(ui(12 * scale)).foregroundStyle(soft)
                if let tab = worker?.knifeTabId, job.isActive { textButton("Open its tab") { actions.openTab(tab) } }
                if let url = job.prUrl.flatMap(URL.init(string:)) { textButton("Open the draft") { actions.openURL(url) } }
                if job.status == "queued" || job.status == "running" || (job.isFromPhone && job.isActive) {
                    textButton("Stop") { actions.stop(job) }.accessibilityLabel("Stop “\(job.asked)”")
                }
            }
        }
        .padding(.vertical, 6 * scale)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // ─── How do I give it something to do? ───

    private var composer: some View {
        let jobs = newJobs
        return VStack(alignment: .leading, spacing: 8 * scale) {
            title("Give Chief a job")
            // Sized by the text itself: a TextEditor alone takes all the height there is
            Text(drafts.job.isEmpty ? " " : drafts.job + " ").font(ui(13.5 * scale))
                .frame(maxWidth: .infinity, minHeight: 40 * scale, alignment: .topLeading).padding(.horizontal, 5)
                .fixedSize(horizontal: false, vertical: true).hidden()
                .overlay(alignment: .topLeading) {
                    if drafts.job.isEmpty {
                        Text("For example: fix the date filter on the sales page").font(ui(13.5 * scale)).foregroundStyle(soft)
                            .padding(.leading, 5).allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .overlay {
                    TextEditor(text: $drafts.job).font(ui(13.5 * scale)).scrollContentBackground(.hidden).scrollDisabled(true)
                        .focused($writing).accessibilityLabel("Give Chief a job")
                }
                .padding(.horizontal, 5).padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: 8).fill(fill))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(writing ? theme.accentColor : line, lineWidth: writing ? 2 : 1))
                .contentShape(Rectangle())
                .onTapGesture { writing = true }
            ZachFlow(hSpacing: 14, vSpacing: 8) {
                button(jobs.count > 1 ? "Give Chief \(jobs.count) Jobs" : "Give to Chief", main: !jobs.isEmpty && asksHere.isEmpty) {
                    actions.give(jobs, projectKey ?? (drafts.project.isEmpty ? nil : drafts.project), drafts.agent)
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(jobs.isEmpty)
                if projectKey == nil {
                    menu("Project: " + (snapshot.projects.first { $0.projectKey == drafts.project }?.repoName ?? "Chief decides"), label: "Project for this job") {
                        Button("Chief Decides") { drafts.project = "" }
                        Divider()
                        ForEach(snapshot.projects) { p in Button(p.repoName) { drafts.project = p.projectKey } }
                    }
                }
                menu("Agent: " + (ChiefRuntime(rawValue: drafts.agent)?.displayName ?? "Chief decides"), label: "Agent for this job") {
                    Button("Chief Decides") { drafts.agent = "auto" }
                    ForEach(ChiefRuntime.allCases, id: \.self) { r in Button(r.displayName) { drafts.agent = r.rawValue } }
                }
                if !jobs.isEmpty { quiet("⌘↩ sends · one job per line") }
            }
            if snapshot.mode == .shadow, !link.isDown, link != .connecting {
                ZachFlow(hSpacing: 10, vSpacing: 4) {
                    quiet("Chief is only watching. A job you give it now waits until you turn jobs on.")
                    textButton("Turn on jobs") { actions.setMode(.jobs) }
                }
            } else if asksHere.isEmpty, self.jobs.isEmpty, jobs.isEmpty {
                quiet("Chief hands it to an agent in a separate copy of the project, checks the result, and asks you here if it needs something.")
            }
        }
    }

    // ─── Finished jobs put together in one copy ───

    @ViewBuilder
    private var combined: some View {
        let projects = projectKey == nil ? snapshot.projects : here.project.map { [$0] } ?? []
        ForEach(projects.filter { $0.mergedBranches.count > 1 || [.merging, .verifying, .fixing].contains($0.status) }) { p in
            let names = p.mergedBranches.map { "“\(ChiefWords.short($0.title, 50))”" }
            VStack(alignment: .leading, spacing: 8 * scale) {
                title(projectKey == nil ? "Finished jobs together, \(p.repoName)" : "Finished jobs together")
                if [.merging, .verifying, .fixing].contains(p.status) {
                    Text("Chief is putting the finished jobs into one copy and checking that they work together.").font(ui(13 * scale))
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("\(ListFormatter.localizedString(byJoining: names)) work together in one copy and pass their checks. You can put them on GitHub as one draft; nothing goes live.")
                        .font(ui(13 * scale)).fixedSize(horizontal: false, vertical: true)
                    if busy.contains(p.projectKey) {
                        quiet("Working on it…").frame(minHeight: 28)
                    } else {
                        ZachFlow(hSpacing: 8, vSpacing: 8) {
                            if let url = p.prUrl.flatMap(URL.init(string:)) {
                                button("Open the Draft") { actions.openURL(url) }
                            } else {
                                button("Make One Draft on GitHub") { actions.combined(.createCombinedPr, p.projectKey) }
                            }
                            button("Open the Combined Copy") { actions.combined(.openIntegration, p.projectKey) }
                            ConfirmButton(title: "Empty the Copy…", question: "Empty the combined copy?",
                                          detail: "Each finished job keeps its own work. Changes made only in the combined copy are lost.",
                                          confirm: "Empty the Copy") { actions.combined(.resetIntegration, p.projectKey) } label: { boxed($0) }
                        }
                    }
                }
            }
        }
    }

    // ─── His own tabs: is all well? ───

    @ViewBuilder
    private var yourTabs: some View {
        let tabs = snapshot.ownTabs(in: projectKey), live = snapshot.mode == .live
        if let check = snapshot.tabCheck(in: projectKey) {
            VStack(alignment: .leading, spacing: 6 * scale) {
                title("Your tabs")
                Text(check).font(ui(12.5 * scale)).fixedSize(horizontal: false, vertical: true)
                ForEach(snapshot.sharedFolders(titles: titles).filter { f in tabs.contains { $0.repoPath == f.path } }) { f in
                    Text("\(f.tabs.count) are working in the same files (\(f.name)) and can overwrite each other’s changes:")
                        .font(ui(12.5 * scale)).foregroundStyle(amber).fixedSize(horizontal: false, vertical: true)
                    ZachFlow(hSpacing: 14, vSpacing: 2) {
                        ForEach(f.tabs) { tab in textButton(tab.title) { actions.openTab(tab.id) } }
                    }
                }
                textButton("\(showsTabs ? "▾" : "▸") \(live ? "Tabs Chief can act on" : "Show each tab")") { showsTabs.toggle() }
                    .accessibilityLabel(live ? "Tabs Chief can act on" : "Show each tab")
                    .accessibilityValue(showsTabs ? "shown" : "hidden")
                if showsTabs {
                    ForEach(tabs) { t in
                        HStack(spacing: 10) {
                            Button { actions.openTab(t.knifeTabId!) } label: {
                                HStack(spacing: 10) {
                                    Text(titles[t.knifeTabId!] ?? t.title).lineLimit(1)
                                    Text(t.state.label).foregroundStyle(soft).fixedSize()
                                    Spacer(minLength: 0)
                                }
                                .font(ui(12.5 * scale)).frame(minHeight: 28).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            if live { // the only mode in which it changes anything
                                Toggle("Chief may act", isOn: Binding(get: { t.autonomy == .auto }, set: { actions.setAutonomy(t, $0 ? .auto : .handsOff) }))
                                    .toggleStyle(.switch).controlSize(.mini).font(ui(12 * scale))
                            }
                        }
                    }
                }
            }
        }
    }

    // ─── The rest: what Chief did ───

    @ViewBuilder
    private var footer: some View {
        if snapshot.recentAudit.contains(where: { $0.words != nil }) { textButton("History") { actions.showHistory() } }
    }

    // ─── Pieces ───

    private func title(_ s: String) -> some View {
        Text(s).font(ui(13 * scale, bold: true)).accessibilityAddTraits(.isHeader)
    }

    private func quiet(_ s: String) -> some View {
        Text(s).font(ui(12 * scale)).foregroundStyle(soft).fixedSize(horizontal: false, vertical: true)
    }

    private func check(_ s: String, _ on: Bool) -> some View {
        on ? Text("✓ " + s) : Text("    " + s)
    }

    private func button(_ s: String, main: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) { boxed(s, main: main) }.buttonStyle(.plain)
    }

    private func boxed(_ s: String, main: Bool = false) -> some View {
        ChiefBox(text: s, main: main, fill: fill, line: line)
    }

    private func textButton(_ s: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(s).font(ui(12 * scale)).underline(pattern: .solid, color: .primary.opacity(0.3))
                .multilineTextAlignment(.leading).frame(minHeight: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func menu<C: View>(_ s: String, label: String, boxed isBoxed: Bool = false, @ViewBuilder items: () -> C) -> some View {
        Menu(content: items) {
            if isBoxed { boxed(s + " ▾") } else {
                Text(s + " ▾").font(ui(12 * scale)).foregroundStyle(soft).frame(minHeight: 28).contentShape(Rectangle())
            }
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel(label).accessibilityValue(s)
    }
}

/// A button's box: 28 pt high at least, greyed when it can't be pressed.
private struct ChiefBox: View {
    let text: String
    let main: Bool
    let fill: Color
    let line: Color
    @ObservedObject private var theme = AppModel.shared.theme
    @Environment(\.boardScale) private var scale
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        let solid = main && enabled
        Text(text).font(ui(12 * scale, bold: main))
            .padding(.horizontal, 11 * scale).padding(.vertical, 5 * scale).frame(minHeight: 28)
            .foregroundStyle(solid ? (theme.isDark ? Color.black.opacity(0.92) : .white) : .primary.opacity(0.92))
            .background(RoundedRectangle(cornerRadius: 6).fill(solid ? theme.accentColor : fill))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(solid ? .clear : line, lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 6))
            .contentShape(.focusEffect, RoundedRectangle(cornerRadius: 6))
    }
}

/// A button that asks before it does something that can't be undone.
private struct ConfirmButton<L: View>: View {
    let title: String
    let question: String
    let detail: String
    let confirm: String
    let action: () -> Void
    @ViewBuilder let label: (String) -> L
    @State private var asking = false

    var body: some View {
        Button { asking = true } label: { label(title) }
            .buttonStyle(.plain)
            .confirmationDialog(question, isPresented: $asking) {
                Button(confirm, role: .destructive, action: action)
                Button("Cancel", role: .cancel) {}
            } message: { Text(detail) }
    }
}
