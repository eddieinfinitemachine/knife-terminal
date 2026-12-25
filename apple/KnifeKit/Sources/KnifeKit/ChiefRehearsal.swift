#if os(macOS)
import Foundation

/// `--qa chief-bridge`: the whole way from the phone to Chief and back, with the real bridge on both Macs and stand-ins
/// around it: iCloud in memory, a Chief that does no work on a real Unix socket, git that only answers, and a clock
/// that is moved by hand. Touches no iCloud, no daemon and no project. Prints what happens; false when it isn't what should.
public enum ChiefRehearsal {
    private final class Clock: @unchecked Sendable { var t = Date(timeIntervalSince1970: 1_798_200_000); var start: Date { Date(timeIntervalSince1970: 1_798_200_000) } }
    private struct Git: ChiefGitWork {
        func refresh(_ local: ChiefLocalProject?, to view: TalkProject) async -> ChiefGit.Refresh { .ready(path: local?.path ?? "/mini/" + view.name) }
        func fromGitHub(_ local: ChiefLocalProject?, name: String, remote: String, branch: String?) async -> String? { "~/.knife/github/1a2b3c/" + name }
    }
    private final class Mac: @unchecked Sendable {
        let name: String, chief = FakeChief(), engine: ChiefBridgeEngine, socket: String
        var awake: Bool { get { flag.on } set { flag.on = newValue } }
        private final class Flag: @unchecked Sendable { var on = true }
        private let flag = Flag()
        init(_ id: String, _ name: String, _ role: TalkMachineRole, cloud: FakeChiefCloud, clock: Clock) {
            self.name = name
            socket = NSTemporaryDirectory() + "knife-rehearsal-\(id)-\(getpid()).sock"
            let flag = flag
            engine = ChiefBridgeEngine(me: .init(machine: id, displayName: name, role: role), cloud: cloud, chief: ChiefSocket(path: socket), git: Git(), store: ChiefBridgeMemory(),
                                       projects: { ["tennis", "personal-os"].map { .init(name: $0, path: "/mini/" + $0, remote: "https://github.com/e/\($0).git") } },
                                       awake: { flag.on }, now: { clock.t })
        }
    }

    public static func run(_ print: @escaping (String) -> Void) async -> Bool {
        let clock = Clock(), fake = FakeChiefCloud(), phone = fake.peer(role: "ios")
        let mbp = Mac("mbp", "MacBook", .primary, cloud: fake.peer(role: "mac"), clock: clock)
        let mini = Mac("mini", "HQ mini", .backup, cloud: fake.peer(role: "mac"), clock: clock)
        defer { for m in [mbp, mini] { m.chief.hangUp(); unlink(m.socket) } }
        guard mbp.chief.serve(at: mbp.socket), mini.chief.serve(at: mini.socket) else { print("couldn't open the stand-in sockets"); return false }

        var ok = true, shown = Set<String>(), states: [String: String] = [:], pushes = 0, handed: [String: Int] = [:]
        func say(_ who: String, _ s: String) {
            let t = Int(clock.t.timeIntervalSince(clock.start))
            print(String(format: "%3d:%02d  ", t / 60, t % 60) + who.padding(toLength: 9, withPad: " ", startingAt: 0) + s)
        }
        func check(_ what: String, _ good: Bool) { if !good { ok = false }; print((good ? "        ok       " : "        WRONG    ") + what) }
        /// Both Macs look; then whatever is new in iCloud, at the Chiefs and on the lock screen.
        func look(_ seconds: TimeInterval) async {
            clock.t += seconds
            for m in [mbp, mini] {
                if m.awake { await m.engine.tick(fetch: true) }
                let jobs = m.chief.calls("job.submit")
                for j in jobs.dropFirst(handed[m.name] ?? 0) { say(m.name, "→ Chief: \(j["text"] ?? "")" + (j["projectPath"].map { "  in \($0)" } ?? "")) }
                handed[m.name] = jobs.count
            }
            guard let all = try? await phone.everything() else { return }
            for m in all.messages.sorted(by: { $0.createdAt < $1.createdAt }) where m.role == .chief && shown.insert(m.id).inserted {
                say("Chief", "\(m.kind.rawValue): \(m.text)" + (m.payload.choices.map { "  [" + $0.joined(separator: " | ") + "]" } ?? "") + (m.payload.exact.map { "  «\($0)»" } ?? ""))
            }
            for t in all.threads.sorted(by: { $0.createdAt < $1.createdAt }) {
                let s = t.state.rawValue + (t.machine.map { " on \($0)" } ?? "")
                if states[t.id] != s { states[t.id] = s; say("thread", "“\(t.title)” is \(s)") }
            }
            for p in fake.pushes.dropFirst(pushes) { say("push", "\(p.title): \(p.text)") }
            pushes = fake.pushes.count
        }
        func send(_ text: String, _ thread: String, _ id: String) async {
            say("phone", "“\(text)”")
            try? await phone.save(thread: TalkThread(id: thread, title: text, lastLine: text, createdAt: clock.t, updatedAt: clock.t))
            try? await phone.save(message: TalkMessage(id: id, threadId: thread, role: .you, kind: .request, text: text, createdAt: clock.t))
        }
        func answer(_ thread: String, _ fill: (inout TalkPayload) -> Void) async {
            guard let q = try? await phone.everything().messages.last(where: { $0.threadId == thread && [.question, .approval].contains($0.kind) }) else { return }
            var p = TalkPayload(); p.exact = q.payload.exact; fill(&p)
            say("phone", p.choice.map { "taps “\($0)”" } ?? "approves, with Face ID")
            try? await phone.save(message: TalkMessage(id: q.id + ".answer", threadId: thread, role: .you, kind: .answer, text: p.choice ?? "Send", payload: p, replyTo: q.id, createdAt: clock.t))
        }
        func state(_ thread: String) async -> TalkThread? { try? await phone.everything().threads.first { $0.id == thread } }
        func submitted(_ m: Mac) -> [String] { m.chief.calls("job.submit").compactMap { $0["requestId"] as? String } }

        print("1. The MacBook is awake")
        _ = try? await mbp.engine.publish(projects: [
            TalkProject(name: "tennis", path: "/mbp/tennis", remote: "git@github.com:e/tennis.git", branch: "main", head: "1a2b3c", dirty: 0, unpushed: 0, checkedAt: clock.t),
            TalkProject(name: "personal-os", path: "/mbp/personal-os", remote: "git@github.com:e/personal-os.git", branch: "main", head: "4d5e6f", dirty: 3, unpushed: 2, checkedAt: clock.t)])
        await send("Email Joe that the serve is fixed", "t1", "r1")
        await look(2)
        mbp.chief.emit("started", "t1", at: clock.t, ["projectName": "tennis", "projectPath": "/mbp/tennis", "runtime": "claude", "kind": "errand", "title": "Tell Joe about the serve"])
        mbp.chief.emit("progress", "t1", at: clock.t + 1, ["text": "Writing the email"])
        await look(5)
        mbp.chief.emit("approval", "t1", at: clock.t, ["messageId": "a1", "title": "Email Joe", "exact": "To: Joe. The serve is fixed.", "actionKind": "send"])
        await look(5)
        check("the lock screen doesn't show what is being approved", fake.pushes.last?.text.contains("serve is fixed") == false)
        await answer("t1") { $0.approved = true }
        await look(20)
        check("Chief got the approval, once", mbp.chief.calls("job.answer").compactMap { $0["approved"] as? Bool } == [true])
        mbp.chief.emit("result", "t1", at: clock.t, ["text": "Sent. Joe knows the serve is fixed.", "ok": true])
        await look(5)
        let done = await state("t1")
        check("done on the MacBook; the mini left it alone", done?.state == .done && submitted(mbp) == ["r1"] && submitted(mini).isEmpty)

        print("\n2. The MacBook is asleep; the project is on GitHub in full")
        mbp.awake = false
        mini.chief.preview = ["kind": "code", "projectPath": "/mini/tennis", "projectName": "tennis", "runtime": "claude"]
        await send("Make the volley louder", "t2", "r2")
        await look(3); await look(50)
        check("nobody has it before a minute is up", submitted(mini).isEmpty)
        await look(10)
        check("then the mini does", submitted(mini) == ["r2"])

        print("\n3. The MacBook is asleep and has work that isn't on GitHub")
        mini.chief.preview = ["kind": "code", "projectPath": "/mini/personal-os", "projectName": "personal-os", "runtime": "claude"]
        await send("Fix the calendar", "t3", "r3")
        await look(3); await look(60)
        check("the mini asks instead of starting", submitted(mini) == ["r2"])
        await answer("t3") { $0.choice = ChiefTalk.waitForPrimary }
        await look(5); await look(600)
        check("and waits", submitted(mini) == ["r2"])
        say("MacBook", "wakes up"); mbp.awake = true
        await look(5)
        check("the MacBook takes it", submitted(mbp) == ["r1", "r3"])

        print("\n4. The same, but the GitHub version will do")
        mbp.awake = false
        await send("Change the icon", "t4", "r4")
        await look(3); await look(60)
        await answer("t4") { $0.choice = ChiefTalk.useGitHubVersion }
        await look(5)
        check("the mini runs it on GitHub's version", mini.chief.calls("job.submit").last?["projectPath"] as? String == "~/.knife/github/1a2b3c/personal-os")
        mbp.awake = true
        await look(5)
        check("no request ran twice", Set(submitted(mbp)).isDisjoint(with: submitted(mini)) && submitted(mbp).count == 2 && submitted(mini).count == 2)
        print("\n" + (ok ? "all as it should be" : "NOT as it should be"))
        return ok
    }
}
#endif
