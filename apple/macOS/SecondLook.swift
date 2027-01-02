import Foundation
import KnifeKit

// ─── Did a finished turn leave you something to do, when its last words hold no question? ───
// TurnEnd settles most of it for free. Two more places an ask is found: the transcripts of tabs saved
// before asks were kept, once, at launch; and, when Settings says so, Haiku's read of the turn that just
// ended, through the session board's own recaps (RecapStore), so opening the board doesn't pay for it again.

@MainActor
enum SecondLook {
    /// Off to begin with: one short Haiku call for each finished turn that didn't end in a question.
    static let key = "knife.secondLook"
    static var on: Bool { UserDefaults.standard.bool(forKey: key) }

    static func at(_ tab: TabModel) {
        guard on, tab.transcriptPath != nil, !tab.isWatcher, tab.opts.guest == nil else { return }
        let source = TranscriptReader.source(for: tab, cwd: nil)
        Task {
            // off the main thread: a transcript can be many megabytes. By now its last message is written.
            let read = await Task.detached(priority: .utility) { TranscriptReader.transcript(source) }.value
            guard let read, !tab.working, !tab.asks else { return }
            RecapStore.shared.rewrite(key: read.path, messages: Array(read.msgs.suffix(40)), status: RecapStore.status(.ready))
        }
    }

    /// A recap says something is waiting on you.
    static func found(transcript: String) {
        for tab in AppModel.shared.windows.flatMap(\.tabs) where tab.transcriptPath == transcript { tab.foundAsk() }
    }

    /// Restored Claude tabs whose saved state doesn't say: the last words in each one's transcript.
    static func backfill(_ tabs: [TabModel]) {
        let unknown = tabs.compactMap { t -> (Int, String, String)? in
            guard t.opts.asks == nil, !t.isWatcher, let cwd = t.opts.cwd,
                  let sid = TabTier.resumedSession(in: t.opts.restoreCmd) else { return nil }
            return (t.id, cwd, sid)
        }
        guard !unknown.isEmpty else { return }
        Task {
            let asking = await Task.detached(priority: .utility) { Set(unknown.filter { asks(session: $0.2, cwd: $0.1) }.map(\.0)) }.value
            for t in tabs where asking.contains(t.id) { t.foundAsk() }
        }
    }

    nonisolated static func asks(session: String, cwd: String) -> Bool {
        for entry in ClaudeProjects.allDirs(for: cwd) {
            guard let f = FileHandle(forReadingAtPath: entry.projectsDir + "/\(session).jsonl") else { continue }
            defer { try? f.close() }
            let end = (try? f.seekToEnd()) ?? 0, size: UInt64 = 512 * 1024
            try? f.seek(toOffset: end > size ? end - size : 0)
            return TurnEnd.asks(TurnEnd.lastReply(inTail: String(decoding: (try? f.readToEnd()) ?? Data(), as: UTF8.self)))
        }
        return false
    }
}
