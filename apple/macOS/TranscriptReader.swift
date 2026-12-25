import Foundation
import KnifeKit

/// Reads a tab's agent session transcript so the chat view and the phone can render
/// the conversation instead of the raw screen. Claude Code writes one JSONL per
/// session under ClaudeProjects.dir(for: cwd); Codex CLI under
/// ~/.codex/sessions/Y/M/D/ with the cwd in the first line; agy under
/// ~/.gemini/antigravity-cli/brain/<conversation id>/.system_generated/logs/.
/// A tab's hooks / session id / agy conversation id report its exact transcript;
/// without one, only a live Claude/Codex tab may fall back to the newest unclaimed
/// transcript for the cwd — never an agy tab or a plain shell.
///
/// Whole transcripts are parsed, incrementally: each session keeps a parser and
/// its byte offset, so a refresh reads only what was appended. The phone gets
/// the last 50 messages (CloudKit record size); the Mac chat view gets them all.
enum TranscriptReader {
    private typealias Found = (path: String, mtime: Date, format: ChatTranscript.Parser.Format)
    private static let maxAge: TimeInterval = 86_400 // a session untouched for a day isn't this tab

    /// Where a tab's chat comes from — read on the main actor, then handed to a reader thread.
    struct Source: Sendable {
        var cwd: String?
        var transcript: String?      // exact transcript path from hooks
        var claimed: Set<String>     // other tabs' transcripts: never this tab's fallback
        var sessionId: String? = nil       // resumed Claude session id (resolved off-main to <sid>.jsonl)
        var agyConversation: String? = nil // agy conversation uuid (resolved off-main to agy transcript)
        var allowFallback: Bool = true
        var shellPid: pid_t = 0            // when > 0, fallback runs only if Claude or Codex is live under this shell
    }

    @MainActor static func source(for tab: TabModel, cwd: String?) -> Source {
        let allTabs = AppModel.shared.windows.flatMap(\.tabs)

        // 1. agy tabs: bind strictly to this tab's own agy conversation transcript and NEVER
        //    fall back to newestClaude/newestCodex (which would attach an unrelated sibling session).
        let cmd = tab.opts.restoreCmd ?? tab.opts.cmd
        let agyId = tab.agyConversation ?? AgyConversation.conversation(inCommand: cmd)
        let cmdHead = cmd?.split(separator: " ").first.map(String.init)
        let isAgy = agyId != nil || tab.agents == [.agy] || cmdHead == "agy"
        if isAgy {
            return Source(
                cwd: nil,
                transcript: nil,
                claimed: [],
                agyConversation: agyId,
                allowFallback: false,
                shellPid: 0
            )
        }

        // Collect all other tabs' exact transcripts (both hook-reported and resumed sessionId paths).
        var others: Set<String> = []
        for other in allTabs where other !== tab {
            if let p = other.transcriptPath { others.insert(p) }
            if let sid = other.sessionId, let ocwd = other.lastReportedCwd ?? other.opts.cwd, !ocwd.isEmpty {
                for entry in ClaudeProjects.allDirs(for: ocwd) {
                    others.insert(entry.projectsDir + "/\(sid).jsonl")
                }
            }
        }

        // 2. Hook-reported live transcript.
        if let live = tab.transcriptPath {
            return Source(cwd: cwd, transcript: live, claimed: others, allowFallback: false, shellPid: tab.shellPid)
        }

        // 3. Restored/known Claude session id before its first hook fires: bind strictly to <sid>.jsonl.
        if let sid = tab.sessionId {
            return Source(
                cwd: cwd ?? tab.lastReportedCwd ?? tab.opts.cwd,
                transcript: nil,
                claimed: others,
                sessionId: sid,
                allowFallback: false,
                shellPid: tab.shellPid
            )
        }

        // 4. Fallback (e.g., user launched claude/codex before first hook): gated on live process.
        return Source(cwd: cwd, transcript: nil, claimed: others, allowFallback: true, shellPid: tab.shellPid)
    }

    /// The newest `depth` messages, with the "earlier messages" marker when there are more. A
    /// record holds 1 MB, the screen included: a stretch too big for it is halved until it fits.
    static func chatData(_ src: Source, depth: Int = 50) -> Data? {
        guard let msgs = chat(src)?.msgs else { return nil }
        var n = depth
        while true {
            let page = (msgs.count > n ? [ChatTranscript.earlier] : []) + msgs.suffix(n)
            guard let d = ChatTranscript.encode(page) else { return nil }
            if d.count <= 600_000 || n <= 50 { return d }
            n = max(50, n / 2)
        }
    }

    /// Every message of the tab's transcript, plus which agent wrote it.
    static func chat(_ src: Source) -> (msgs: [ChatMessage], codex: Bool)? {
        transcript(src).map { ($0.msgs, $0.codex) }
    }

    /// chat(_:) plus the transcript file it read, for callers that key on the session (the board's recaps).
    static func transcript(_ src: Source) -> (msgs: [ChatMessage], codex: Bool, path: String)? {
        let best: Found
        if let t = src.transcript, let m = mtime(t) {
            best = (t, m, format(for: t))
        } else if let agyId = src.agyConversation,
                  let t = agyTranscriptPath(for: agyId),
                  let m = mtime(t) {
            best = (t, m, .agy)
        } else if let sid = src.sessionId,
                  let cwd = src.cwd, !cwd.isEmpty,
                  let hit = ClaudeProjects.allDirs(for: cwd).compactMap({ entry -> (String, Date)? in
                      let p = entry.projectsDir + "/\(sid).jsonl"
                      return mtime(p).map { (p, $0) }
                  }).max(by: { $0.1 < $1.1 }) {
            best = (hit.0, hit.1, .claude)
        } else {
            guard src.allowFallback, let cwd = src.cwd, !cwd.isEmpty else { return nil }
            // Never guess a Claude/Codex transcript for a live agy tab or a plain shell.
            if src.shellPid > 0 {
                let liveAgent = TabModel.agentsByShell([src.shellPid])[src.shellPid]
                guard liveAgent == "claude" || liveAgent == "codex" else { return nil }
            }
            guard let found = [newestClaude(cwd, src.claimed), newestCodex(cwd, src.claimed)].compactMap({ $0 })
                .max(by: { $0.mtime < $1.mtime }) else { return nil }
            best = found
        }
        return (parsed(best.path, format: best.format), best.format == .codex, best.path)
    }

    private static func format(for path: String) -> ChatTranscript.Parser.Format {
        if path.contains("/.gemini/antigravity-cli/") { return .agy }
        if path.contains("/.codex/") { return .codex }
        return .claude
    }

    private static func agyTranscriptPath(for conversationId: String) -> String? {
        guard AgyConversation.isConversationId(conversationId) else { return nil }
        let logs = NSHomeDirectory() + "/.gemini/antigravity-cli/brain/\(conversationId)/.system_generated/logs"
        let full = logs + "/transcript_full.jsonl"
        if FileManager.default.fileExists(atPath: full) { return full }
        let compact = logs + "/transcript.jsonl"
        if FileManager.default.fileExists(atPath: compact) { return compact }
        return nil
    }

    // ─── Incremental parse cache: path → parser + bytes consumed ───

    private struct Cached { var parser: ChatTranscript.Parser; var offset: UInt64; var partial: Data; var used: Date }
    private static var cache: [String: Cached] = [:]
    private static let lock = NSLock()

    private static func parsed(_ path: String, format: ChatTranscript.Parser.Format) -> [ChatMessage] {
        lock.lock(); defer { lock.unlock() }
        guard let fh = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? fh.close() }
        let size = (try? fh.seekToEnd()) ?? 0
        var c = cache[path] ?? Cached(parser: .init(format: format), offset: 0, partial: Data(), used: Date())
        if size < c.offset || c.parser.format != format {
            c = Cached(parser: .init(format: format), offset: 0, partial: Data(), used: Date()) // rewritten
        }
        if size > c.offset {
            try? fh.seek(toOffset: c.offset)
            let fresh = (try? fh.readToEnd()) ?? Data()
            var data = c.partial + fresh
            c.offset += UInt64(fresh.count)   // what was read, not the size measured before: the file may have grown in between
            // hold back a trailing line that isn't finished yet
            if let nl = data.lastIndex(of: 0x0A) {
                c.partial = Data(data[data.index(after: nl)...])
                data = Data(data[..<nl])
            } else {
                c.partial = data
                data = Data()
            }
            let lines = data.split(separator: 0x0A).compactMap { String(data: Data($0), encoding: .utf8) }
            c.parser.feed(lines)
        }
        c.used = Date()
        cache[path] = c
        // Past 16 sessions, drop the least recent — but never one read in the last minute. The board
        // reads every open tab every 2 s; a plain LRU smaller than that set evicted each session just
        // before its next read, so every pass re-parsed every transcript from byte 0 (22 tabs ≈ 560 MB)
        // and the board never filled.
        let fresh = Date().addingTimeInterval(-60)
        while cache.count > 16, let old = cache.min(by: { $0.value.used < $1.value.used }), old.value.used < fresh {
            cache[old.key] = nil
        }
        return c.parser.messages
    }

    private static func mtime(_ path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    private static func newestClaude(_ cwd: String, _ claimed: Set<String>) -> Found? {
        var newest: Found?
        for entry in ClaudeProjects.allDirs(for: cwd) {
            let dir = entry.projectsDir
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { continue }
            for name in names where name.hasSuffix(".jsonl") {
                let path = dir + "/" + name
                guard !claimed.contains(path), let m = mtime(path), m.timeIntervalSinceNow > -maxAge else { continue }
                if newest == nil || m > newest!.mtime { newest = (path, m, .claude) }
            }
        }
        return newest
    }

    /// The cwd a Codex session was started in: its first line is session_meta
    /// {"payload":{"cwd":…}}. That line carries the whole base prompt (about 22 KB in
    /// Codex 0.4x), so a small read never reaches its newline.
    static func codexCwd(of path: String) -> String? {
        codexLock.lock(); defer { codexLock.unlock() }
        if let known = codexCwds[path] { return known }
        guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? fh.close() }
        guard let head = try? fh.read(upToCount: 1 << 20), let nl = head.firstIndex(of: 0x0A),
              let meta = (try? JSONSerialization.jsonObject(with: head[..<nl])) as? [String: Any],
              let cwd = (meta["payload"] as? [String: Any])?["cwd"] as? String else { return nil }
        codexCwds[path] = cwd   // the first line never changes
        return cwd
    }
    private static var codexCwds: [String: String] = [:]
    private static let codexLock = NSLock()

    private static func newestCodex(_ cwd: String, _ claimed: Set<String>) -> Found? {
        let fm = FileManager.default
        let fmt = DateFormatter(); fmt.dateFormat = "yyyy/MM/dd"
        var newest: Found?
        for day in [Date(), Date().addingTimeInterval(-maxAge)] { // today + yesterday cover maxAge
            let dir = NSHomeDirectory() + "/.codex/sessions/" + fmt.string(from: day)
            guard let names = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for name in names where name.hasSuffix(".jsonl") {
                let path = dir + "/" + name
                guard !claimed.contains(path), let m = mtime(path), m.timeIntervalSinceNow > -maxAge,
                      newest == nil || m > newest!.mtime, codexCwd(of: path) == cwd else { continue }
                newest = (path, m, .codex)
            }
        }
        return newest
    }
}
