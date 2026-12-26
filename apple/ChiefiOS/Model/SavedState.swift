import Foundation
import KnifeKit

// ─── What this iPhone keeps ───
// One JSON file, written whole: the last known threads and messages (so the app opens to them at once), the outbox
// (so a request survives being killed right after it is sent) and unfinished words. Everything is keyed by record id,
// so receiving or sending the same thing twice changes nothing.

/// Something still to be saved to iCloud. The message itself lives in `SavedState.messages`.
struct OutboxItem: Codable, Identifiable, Equatable {
    enum Work: Codable, Equatable {
        case message(newThread: Bool)     // `id` is the message
        case archive(threadId: String)    // saves the thread with its current `archived`
    }
    var id: String
    var work: Work
    var holdUntil: Date?                  // the undo window: not before this
    var audio: [String] = []              // recordings kept until the words were sent
    var threadSaved = false

    var isMessage: Bool { if case .message = work { return true } else { return false } }
    var isNewThread: Bool { work == .message(newThread: true) }
    func isHeld(_ now: Date) -> Bool { holdUntil.map { $0 > now } ?? false }
}

/// Words that were not sent: typed, taken back, or kept because the recording ended by itself.
struct Draft: Codable, Equatable {
    enum Reason: String, Codable { case typed, undone, interrupted, background, silence, noWords, recovered }
    var text = ""
    var audio: [String] = []
    var reason: Reason = .typed
}

/// A recording that is running. Found at launch, it means the app was closed in the middle of one.
struct OpenRecording: Codable, Equatable {
    var audio: String
    var target: Target
}

/// Where words go: a new thread, or one that exists.
enum Target: Codable, Hashable {
    case new
    case thread(String)

    var threadId: String? { if case .thread(let id) = self { return id } else { return nil } }
    var key: String { threadId ?? "" }
}

struct SavedState: Codable, Equatable {
    var threads: [String: TalkThread] = [:]
    var messages: [String: TalkMessage] = [:]
    var machines: [String: TalkMachine] = [:]
    var outbox: [OutboxItem] = []
    var drafts: [String: Draft] = [:]     // by Target.key
    var recording: OpenRecording?
    var archivedAt: [String: Date] = [:]  // archived on this iPhone: news after that brings the thread back

    // ─── Reading ───

    func messages(in threadId: String) -> [TalkMessage] {
        messages.values.filter { $0.threadId == threadId }.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }

    func pendingMessage(in threadId: String) -> OutboxItem? {
        outbox.last { $0.isMessage && messages[$0.id]?.threadId == threadId }
    }

    func isArchived(_ t: TalkThread) -> Bool {
        guard t.archived || archivedAt[t.id] != nil else { return false }
        guard let at = archivedAt[t.id] else { return true }
        return !messages.values.contains { m in
            m.threadId == t.id && m.role == .chief && m.createdAt > at && [.question, .approval, .result].contains(m.kind)
        }
    }

    /// Recordings something still needs; every other file in the folder can go.
    var audioInUse: Set<String> {
        Set(outbox.flatMap(\.audio) + drafts.values.flatMap(\.audio) + [recording?.audio].compactMap { $0 })
    }

    // ─── What iCloud says ───

    /// Folds fetched records in. The Macs own a thread once it is saved, so the fetched copy wins, except for what
    /// is still on its way out from here. `full` means the whole zone: anything not in it is gone.
    mutating func merge(_ c: ChiefChanges) {
        let unsent = Set(outbox.filter(\.isMessage).map(\.id))
        let unsavedThreads = Set(outbox.filter { $0.isNewThread && !$0.threadSaved }.compactMap { messages[$0.id]?.threadId })
        if c.full {
            let threadIds = Set(c.threads.map(\.id)), messageIds = Set(c.messages.map(\.id))
            threads = threads.filter { threadIds.contains($0.key) || unsavedThreads.contains($0.key) }
            messages = messages.filter { messageIds.contains($0.key) || unsent.contains($0.key) }
            machines = [:]
        }
        for t in c.threads where !unsavedThreads.contains(t.id) {
            var t = t
            if outbox.contains(where: { $0.work == .archive(threadId: t.id) }) { t.archived = threads[t.id]?.archived ?? t.archived }
            threads[t.id] = t
        }
        for m in c.messages where !unsent.contains(m.id) || m.claimedBy != nil { messages[m.id] = m }
        for m in c.machines { machines[m.id] = m }
        for id in c.deletedThreadIds { forget(threadId: id) }
    }

    mutating func forget(threadId: String) {
        let gone = Set(messages.values.filter { $0.threadId == threadId }.map(\.id))
        outbox.removeAll { gone.contains($0.id) || $0.work == .archive(threadId: threadId) }
        messages = messages.filter { !gone.contains($0.key) }
        threads[threadId] = nil
        drafts[threadId] = nil
        archivedAt[threadId] = nil
    }

    // ─── What he says ───

    /// Puts words in the outbox and shows them at once. In a thread with an open question they answer it; an
    /// approval can be answered this way too, but only ever as words: `approved` is set by `Approval` alone.
    @discardableResult
    mutating func say(_ text: String, to target: Target, audio: [String] = [], now: Date, hold: TimeInterval,
                      id: String = UUID().uuidString) -> TalkMessage {
        let ask = target.threadId.flatMap { Transcript.openAsk(messages(in: $0), thread: threads[$0]) }
        let threadId = target.threadId ?? UUID().uuidString
        let message = TalkMessage(id: id, threadId: threadId, role: .you, kind: ask == nil ? .request : .answer,
                                  text: text, replyTo: ask?.id, createdAt: now)
        if target == .new {
            threads[threadId] = TalkThread(id: threadId, title: Self.title(from: text), lastLine: text, createdAt: now, updatedAt: now)
        }
        post(message, newThread: target == .new, audio: audio, hold: hold, now: now)
        return message
    }

    mutating func post(_ message: TalkMessage, newThread: Bool = false, audio: [String] = [], hold: TimeInterval = 0, now: Date) {
        guard messages[message.id] == nil else { return } // the same tap or intent, twice
        messages[message.id] = message
        outbox.append(OutboxItem(id: message.id, work: .message(newThread: newThread),
                                 holdUntil: hold > 0 ? now.addingTimeInterval(hold) : nil, audio: audio))
    }

    /// Takes back a message whose undo window is still open. nil when it is too late.
    mutating func undo(_ messageId: String, now: Date) -> (message: TalkMessage, audio: [String], target: Target)? {
        guard let i = outbox.firstIndex(where: { $0.id == messageId }), outbox[i].isHeld(now), let m = messages[messageId] else { return nil }
        let item = outbox.remove(at: i)
        messages[messageId] = nil
        if item.isNewThread { threads[m.threadId] = nil }
        return (m, item.audio, item.isNewThread ? .new : .thread(m.threadId))
    }

    /// The first words, cut at a word, for the list until the Mac gives the thread a proper title.
    static func title(from text: String) -> String {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard line.count > 60 else { return line }
        let cut = line.prefix(60)
        return String(cut[..<(cut.lastIndex(of: " ") ?? cut.endIndex)]) + "…"
    }
}

/// The folder: state.json, Recordings/, Images/.
struct Disk {
    let folder: URL
    var recordings: URL { folder.appendingPathComponent("Recordings", isDirectory: true) }
    var images: URL { folder.appendingPathComponent("Images", isDirectory: true) }
    private var file: URL { folder.appendingPathComponent("state.json") }

    static var standard: Disk {
        Disk(folder: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Chief", isDirectory: true))
    }

    func prepare() {
        for f in [folder, recordings, images] { try? FileManager.default.createDirectory(at: f, withIntermediateDirectories: true) }
    }

    func load() -> SavedState {
        guard let data = try? Data(contentsOf: file) else { return SavedState() }
        guard var s = try? JSONDecoder().decode(SavedState.self, from: data) else {
            // never write over what can't be read: there may be an unsent request in it
            try? FileManager.default.moveItem(at: file, to: folder.appendingPathComponent("state-unreadable-\(Int(Date().timeIntervalSince1970)).json"))
            return SavedState()
        }
        for (id, m) in s.messages { // the app's folder moves with every update
            if let f = m.imageFile { s.messages[id]?.imageFile = images.appendingPathComponent(f.lastPathComponent) }
        }
        return s
    }

    /// False when it could not be written.
    @discardableResult
    func save(_ s: SavedState) -> Bool {
        guard let data = try? JSONEncoder().encode(s) else { return false }
        return (try? data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])) != nil
    }

    /// iCloud's copy of an image is temporary; this one stays.
    func keepImage(of m: TalkMessage) -> TalkMessage {
        guard let from = m.imageFile, from.deletingLastPathComponent().path != images.path else { return m }
        let to = images.appendingPathComponent(m.id + "." + (from.pathExtension.isEmpty ? "img" : from.pathExtension))
        var kept = m
        try? FileManager.default.removeItem(at: to)
        do { try FileManager.default.copyItem(at: from, to: to); kept.imageFile = to } catch { kept.imageFile = nil }
        return kept
    }

    func audio(_ name: String) -> URL { recordings.appendingPathComponent(name) }

    func removeAudio(notIn used: Set<String>) {
        for f in (try? FileManager.default.contentsOfDirectory(atPath: recordings.path)) ?? [] where !used.contains(f) {
            try? FileManager.default.removeItem(at: audio(f))
        }
    }
}
