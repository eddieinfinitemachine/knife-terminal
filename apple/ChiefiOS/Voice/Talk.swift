import Foundation
import Observation
import OSLog

// ─── One recording at a time: hold a thought, say it ───

/// What the microphone reports while it runs.
struct CaptureEvents {
    var level: @MainActor (Float) -> Void = { _ in }                                 // 0 silence … 1
    var words: @MainActor (_ settled: String, _ tail: String) -> Void = { _, _ in }  // tail: still being recognized
    var downloadingModel: @MainActor (Bool) -> Void = { _ in }                       // the speech model, first use only
    var stoppedBySystem: @MainActor () -> Void = {}                                  // a call, or an input that went away
}

/// The microphone into a file and into on-device speech. `MicCapture` in the app; fakes in tests and demos.
@MainActor
protocol VoiceCapture: AnyObject {
    func start(to file: URL, vocabulary: [String], events: CaptureEvents) async throws
    /// Ends the recording. The live words when they cover all of it, else nil: transcribe the file.
    func stop() async -> String?
    func transcribe(_ file: URL, vocabulary: [String]) async throws -> String
    /// Fetches the speech model ahead of the first recording, if it isn't on the iPhone yet.
    func prepare() async
}

enum CaptureError: Error { case microphoneDenied, noInput, speechUnavailable }

/// A finished recording.
struct Take: Equatable {
    enum Ending: Equatable { case finished, interrupted, background, silence }
    var target: Target
    var text: String?       // nil: the words could not be made out, the recording is all there is
    var audio: String
    var ending: Ending
}

@MainActor
@Observable
final class Talk {
    enum Phase: Equatable { case idle, starting, listening, finishing }
    enum Problem: Equatable {
        case microphoneDenied, couldNotStart, nothingHeard
        var text: String {
            switch self {
            case .microphoneDenied: return "Chief can’t hear you. Allow the microphone in Settings, or type instead."
            case .couldNotStart: return "The microphone didn’t start. Another app may be using it. Try again, or type instead."
            case .nothingHeard: return "Nothing was heard. Try again a little closer."
            }
        }
    }

    private(set) var phase: Phase = .idle
    private(set) var target: Target = .new
    private(set) var settled = ""
    private(set) var tail = ""
    private(set) var level: Float = 0
    private(set) var startedAt: Date?
    private(set) var downloadingModel = false
    private(set) var quiet = false          // nothing heard for a while: still listening, says so
    var problem: Problem?

    /// Told about a recording before it starts and after it ends (nil), so one cut off by a crash is found again.
    @ObservationIgnored var onOpen: (OpenRecording?) -> Void = { _ in }
    @ObservationIgnored var onTake: (Take) -> Void = { _ in }
    @ObservationIgnored var vocabulary: () -> [String] = { [] }

    /// Thinking is allowed: silence only says "still listening", and ends a recording that was plainly forgotten.
    @ObservationIgnored var quietAfter: TimeInterval = 12
    @ObservationIgnored var forgottenAfter: TimeInterval = 120

    @ObservationIgnored private let capture: VoiceCapture
    @ObservationIgnored private let disk: Disk
    @ObservationIgnored private let clock: () -> Date
    @ObservationIgnored private var audio = ""
    @ObservationIgnored private var run = 0
    @ObservationIgnored private var peak: Float = 0
    @ObservationIgnored private var lastHeard = Date()
    @ObservationIgnored private var watcher: Task<Void, Never>?
    @ObservationIgnored private var wantsFinish: Take.Ending?   // let go before the microphone was ready
    @ObservationIgnored private var wantsCancel = false

    private static let log = Logger(subsystem: "com.zelig.chief", category: "voice")

    init(capture: VoiceCapture, disk: Disk, clock: @escaping () -> Date = Date.init) {
        self.capture = capture; self.disk = disk; self.clock = clock
    }

    var isActive: Bool { phase != .idle }
    var words: String { (settled + tail).trimmingCharacters(in: .whitespacesAndNewlines) }

    func start(_ target: Target) async {
        guard phase == .idle else { return }
        run += 1
        let mine = run
        self.target = target
        phase = .starting
        settled = ""; tail = ""; level = 0; peak = 0; quiet = false; problem = nil; startedAt = nil; wantsFinish = nil; wantsCancel = false
        audio = UUID().uuidString + ".caf"
        onOpen(OpenRecording(audio: audio, target: target))
        var events = CaptureEvents()
        events.level = { [weak self] l in
            guard let self, self.run == mine else { return }
            self.level = l; self.peak = max(self.peak, l)
            if l > 0.45 { self.heard() }
        }
        events.words = { [weak self] s, t in
            guard let self, self.run == mine, s != self.settled || t != self.tail else { return }
            self.settled = s; self.tail = t; self.heard()
        }
        events.downloadingModel = { [weak self] d in if self?.run == mine { self?.downloadingModel = d } }
        events.stoppedBySystem = { [weak self] in
            guard let self, self.run == mine else { return }
            Task { await self.finish(.interrupted) }
        }
        do {
            try await capture.start(to: disk.audio(audio), vocabulary: vocabulary(), events: events)
            guard run == mine, phase == .starting else { return }
            phase = .listening
            startedAt = clock(); lastHeard = clock()
            watch(mine)
            if wantsCancel { await cancel() } else if let early = wantsFinish { await finish(early) }
        } catch {
            guard run == mine else { return }
            Self.log.error("could not start: \((error as NSError).domain, privacy: .public) \((error as NSError).code, privacy: .public)")
            problem = (error as? CaptureError) == .microphoneDenied ? .microphoneDenied : .couldNotStart
            close()
        }
    }

    /// Ends the recording and hands over what was said. The recording itself stays until the words are sent.
    func finish(_ ending: Take.Ending = .finished) async {
        if phase == .starting { wantsFinish = ending; return }
        guard phase == .listening else { return }
        let mine = run, name = audio, to = target
        let length = startedAt.map { clock().timeIntervalSince($0) } ?? 0
        phase = .finishing
        watcher?.cancel()
        var text = await capture.stop()
        guard run == mine else { return }
        if text == nil { text = try? await capture.transcribe(disk.audio(name), vocabulary: vocabulary()) }
        guard run == mine else { return }
        let said = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        let empty = Self.isEmpty(said, length: length, peak: peak)
        close(keepOpen: true)
        if empty {
            problem = .nothingHeard
        } else {
            onTake(Take(target: to, text: said?.isEmpty == true ? nil : said, audio: name, ending: ending))
        }
        onOpen(nil) // after the take is safe
    }

    /// Nothing in it worth keeping. A recording with no words is kept unless it is plainly a slip of the thumb.
    static func isEmpty(_ said: String?, length: TimeInterval, peak: Float) -> Bool {
        guard let said else { return length < 1 || peak < 0.1 }      // no transcription: only silence is thrown away
        return said.isEmpty && (length < 3 || peak < 0.45)           // it was transcribed, and there was nothing
    }

    /// Throws the recording away: only ever from the Cancel button.
    func cancel() async {
        guard isActive else { return }
        if phase == .starting { wantsCancel = true; return } // the microphone is opening: it is closed as soon as it has
        run += 1
        watcher?.cancel()
        close()
        _ = await capture.stop()
    }

    private func close(keepOpen: Bool = false) {
        phase = .idle; level = 0; startedAt = nil; quiet = false; downloadingModel = false; wantsFinish = nil
        settled = ""; tail = ""
        if !keepOpen { onOpen(nil) }
    }

    private func heard() { lastHeard = clock(); if quiet { quiet = false } }

    private func watch(_ mine: Int) {
        watcher = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, self.run == mine, self.phase == .listening else { return }
                if await self.checkSilence() { return }
            }
        }
    }

    /// True when the recording was ended for having gone quiet.
    func checkSilence() async -> Bool {
        let silent = clock().timeIntervalSince(lastHeard)
        if silent >= forgottenAfter { await finish(.silence); return true }
        quiet = silent >= quietAfter
        return false
    }

    /// Another go at a recording whose words could not be made out.
    func transcribe(_ name: String) async -> String? {
        let text = try? await capture.transcribe(disk.audio(name), vocabulary: vocabulary())
        return text.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    func prepare() async { await capture.prepare() }
}

/// Tap to start and tap to finish, or hold to talk and let go. Both begin at the touch, so no first word is lost.
struct PressRule {
    static let hold: TimeInterval = 0.45
    private var startedAt: Date?          // the press under way started the recording
    private(set) var pressing = false

    enum Action: Equatable { case start, finish, none }

    mutating func down(active: Bool, now: Date) -> Action {
        pressing = true
        guard !active else { startedAt = nil; return .none }
        startedAt = now
        return .start
    }

    mutating func up(active: Bool, now: Date) -> Action {
        guard pressing else { return .none }
        pressing = false
        defer { startedAt = nil }
        guard let startedAt else { return active ? .finish : .none }
        return now.timeIntervalSince(startedAt) >= Self.hold ? .finish : .none
    }
}
