import AVFoundation
import Foundation
import OSLog
import Speech

// ─── The microphone, on this iPhone only ───
// One AVAudioEngine tap feeds the file and Apple's on-device speech (SpeechAnalyzer). Nothing here opens a
// connection; the only thing ever fetched is Apple's speech model, by the system. The approach, and the reasons for
// the session settings, come from EC Pad's recorder (ec-pad ECPad/Model/Dictation.swift, VoiceMemo.swift).
// The file is plain PCM in a CAF, which can still be read when the app was killed in the middle of writing it.
// Logs codes and counts, never words.

@MainActor
final class MicCapture: VoiceCapture {
    private static let log = Logger(subsystem: "com.zelig.chief", category: "voice")

    private var engine: AVAudioEngine?
    private var file: RecordingFile?
    private var speech: LiveSpeech?
    private var speechStart: Task<Void, Never>?
    private var speechWorks = false
    private var events = CaptureEvents()
    private var observers: [NSObjectProtocol] = []
    private var engineObserver: NSObjectProtocol?
    private var rebuild: Task<Void, Never>?

    func start(to url: URL, vocabulary: [String], events: CaptureEvents) async throws {
        try await askForMicrophone()
        try Self.configureSession()
        let engine = AVAudioEngine()
        let input = engine.inputNode.outputFormat(forBus: 0)
        guard input.sampleRate > 0, input.channelCount > 0 else { release(); throw CaptureError.noInput }
        let file: RecordingFile
        do { file = try RecordingFile(url: url, input: input) } catch { release(); throw error }
        let speech = LiveSpeech(vocabulary: vocabulary, onWords: events.words, onDownload: events.downloadingModel,
                                onFailure: { [weak self] in self?.speechWorks = false })
        self.events = events; self.file = file; self.speech = speech; speechWorks = false
        do { try run(engine) } catch {
            file.close(); self.file = nil; self.speech = nil; release()
            throw error
        }
        observe()
        // The model may still be on its way: the sound waits in the sink, and the file is written meanwhile.
        speechStart = Task { [weak self] in
            do { try await speech.start(from: file.format); self?.speechWorks = true } catch {
                guard !Task.isCancelled else { return }
                Self.log.error("live words unavailable: \((error as NSError).domain, privacy: .public) \((error as NSError).code, privacy: .public)")
            }
            events.downloadingModel(false)
        }
    }

    func stop() async -> String? {
        rebuild?.cancel(); rebuild = nil
        dropEngine()
        observers.forEach(NotificationCenter.default.removeObserver); observers = []
        file?.close(); file = nil
        release()
        defer { speech = nil; speechStart = nil; events = CaptureEvents() }
        guard let speech, speechWorks else {
            speechStart?.cancel()
            await speech?.cancel()
            return nil
        }
        let text = await speech.finish()
        return speechWorks ? text : nil
    }

    func transcribe(_ url: URL, vocabulary: [String]) async throws -> String { try await LiveSpeech.transcribe(url, vocabulary: vocabulary) }
    func prepare() async {
        let t = await LiveSpeech.transcriber(live: false)
        try? await LiveSpeech.installModel(for: t)
    }

    // ─── The engine ───

    private func run(_ engine: AVAudioEngine) throws {
        guard let file, let speech else { return }
        let input = engine.inputNode.outputFormat(forBus: 0)
        guard input.sampleRate > 0, input.channelCount > 0 else { throw CaptureError.noInput } // mid-change it can read 0 Hz
        try file.follow(input)
        let level = events.level
        Self.tap(engine.inputNode, format: input, file: file, sink: speech.sink) { reading in
            Task { @MainActor in level(reading) }
        }
        engine.prepare()
        do { try engine.start() } catch { engine.inputNode.removeTap(onBus: 0); throw error }
        self.engine = engine
        engineObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.inputChanged() }
        }
    }

    /// Off the main actor on purpose: the block runs on the audio thread.
    nonisolated private static func tap(_ node: AVAudioInputNode, format: AVAudioFormat, file: RecordingFile,
                                        sink: AsyncStream<SpeechBuffer>.Continuation, level: @escaping @Sendable (Float) -> Void) {
        node.installTap(onBus: 0, bufferSize: 4_096, format: format) { buffer, _ in
            guard let mono = file.write(buffer) else { return }
            level(RecordingFile.level(mono))
            sink.yield(SpeechBuffer(buffer: mono))
        }
    }

    private func dropEngine() {
        if let engineObserver { NotificationCenter.default.removeObserver(engineObserver) }
        engineObserver = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
    }

    /// AirPods in or out, a new sample rate: these come in bursts, so one new engine once they settle. If the new
    /// input can't be used, what was said so far is kept.
    private func inputChanged() {
        rebuild?.cancel()
        rebuild = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            guard let self, self.file != nil else { return }
            self.dropEngine()
            do { try self.run(AVAudioEngine()) } catch {
                Self.log.error("no engine after an input change: \((error as NSError).domain, privacy: .public) \((error as NSError).code, privacy: .public)")
                self.events.stoppedBySystem()
            }
        }
    }

    private func observe() {
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
                guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt, AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
                MainActor.assumeIsolated { self?.events.stoppedBySystem() }
            },
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.events.stoppedBySystem() }
            },
        ]
    }

    // ─── Permission and session ───

    private func askForMicrophone() async throws {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return
        case .undetermined: if await AVAudioApplication.requestRecordPermission() { return }
        default: break
        }
        throw CaptureError.microphoneDenied
    }

    /// Play-and-record in the default mode: a tap under the record-only category fails on a real iPhone, and
    /// `.spokenAudio` lets other apps' prompts interrupt. Bluetooth microphones where the iPhone accepts them.
    private static func configureSession() throws {
        let session = AVAudioSession.sharedInstance()
        let choices: [AVAudioSession.CategoryOptions] = [
            [.defaultToSpeaker, .allowBluetoothHFP, .bluetoothHighQualityRecording], [.defaultToSpeaker, .allowBluetoothHFP], [.defaultToSpeaker],
        ]
        var last: Error?
        for options in choices {
            do { try session.setCategory(.playAndRecord, mode: .default, options: options); last = nil; break } catch { last = error }
        }
        if let last { throw last }
        try? session.setAllowHapticsAndSystemSoundsDuringRecording(true) // the tick when it stops
        try session.setActive(true)
    }

    private func release() { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
}

/// One microphone buffer on its way from the audio thread to the analyzer.
struct SpeechBuffer: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer

    /// The engine reuses its buffers once the tap returns.
    static func copy(_ b: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard b.frameLength > 0, let c = AVAudioPCMBuffer(pcmFormat: b.format, frameCapacity: b.frameLength) else { return nil }
        c.frameLength = b.frameLength
        let from = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: b.audioBufferList))
        for (f, t) in zip(from, UnsafeMutableAudioBufferListPointer(c.mutableAudioBufferList)) {
            guard let bytes = f.mData, let into = t.mData else { continue }
            memcpy(into, bytes, Int(min(f.mDataByteSize, t.mDataByteSize)))
        }
        return c
    }
}

/// Mono, 16-bit, at the microphone's rate. Written from the audio thread; `follow` swaps the converter under a lock.
final class RecordingFile: @unchecked Sendable {
    let format: AVAudioFormat     // what is written, measured and transcribed: mono Float32
    private let file: AVAudioFile
    private let lock = NSLock()
    private var input: AVAudioFormat
    private var converter: PCMConverter?

    init(url: URL, input: AVAudioFormat) throws {
        let rate = min(input.sampleRate, 48_000)
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false) else { throw CaptureError.noInput }
        let settings: [String: Any] = [AVFormatIDKey: Int(kAudioFormatLinearPCM), AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
                                       AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
        file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        self.format = format
        self.input = format
        try follow(input)
    }

    func follow(_ new: AVAudioFormat) throws {
        let next: PCMConverter? = new == format ? nil : PCMConverter(from: new, to: format)
        if next == nil, new != format { throw CaptureError.noInput }
        lock.withLock { input = new; converter = next }
    }

    func write(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let c = lock.withLock { converter }
        guard let mono = c.map({ $0.convert(buffer) }) ?? SpeechBuffer.copy(buffer) else { return nil }
        try? file.write(from: mono)
        return mono
    }

    func close() { file.close() }

    /// A buffer's loudness for the ring: −50 dB and below is 0, full scale is 1.
    static func level(_ b: AVAudioPCMBuffer) -> Float {
        guard let s = b.floatChannelData?[0], b.frameLength > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<Int(b.frameLength) { sum += s[i] * s[i] }
        let rms = (sum / Float(b.frameLength)).squareRoot()
        return rms > 0 ? min(1, max(0, (20 * log10(rms) + 50) / 50)) : 0
    }
}

/// Buffers from one PCM format into another, on one thread at a time.
final class PCMConverter: @unchecked Sendable {
    private let converter: AVAudioConverter
    private let format: AVAudioFormat
    private let ratio: Double

    init?(from: AVAudioFormat, to: AVAudioFormat) {
        guard let c = AVAudioConverter(from: from, to: to) else { return nil }
        converter = c; format = to; ratio = to.sampleRate / from.sampleRate
    }

    func convert(_ b: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount((Double(b.frameLength) * ratio).rounded(.up)) + 1) else { return nil }
        var given = false, error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true
            status.pointee = .haveData
            return b
        }
        return error == nil && out.frameLength > 0 ? out : nil
    }
}

/// Apple's on-device speech, live and from a file.
@MainActor
final class LiveSpeech {
    private static let log = Logger(subsystem: "com.zelig.chief", category: "voice")

    nonisolated let sink: AsyncStream<SpeechBuffer>.Continuation
    private let source: AsyncStream<SpeechBuffer>
    private let vocabulary: [String]
    private let onWords: @MainActor (String, String) -> Void
    private let onDownload: @MainActor (Bool) -> Void
    private let onFailure: @MainActor () -> Void
    private var analyzer: SpeechAnalyzer?
    private var results: Task<Void, Never>?
    private var pump: Task<Void, Never>?
    private var settled = "", tail = ""

    init(vocabulary: [String], onWords: @escaping @MainActor (String, String) -> Void, onDownload: @escaping @MainActor (Bool) -> Void,
         onFailure: @escaping @MainActor () -> Void) {
        (source, sink) = AsyncStream<SpeechBuffer>.makeStream(bufferingPolicy: .unbounded)
        self.vocabulary = vocabulary; self.onWords = onWords; self.onDownload = onDownload; self.onFailure = onFailure
    }

    static func transcriber(live: Bool) async -> SpeechTranscriber {
        let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current) ?? Locale(identifier: "en_US")
        return SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: live ? [.volatileResults] : [], attributeOptions: [])
    }

    /// The system downloads its model once; after that this returns at once.
    static func installModel(for t: SpeechTranscriber, onDownload: @MainActor (Bool) -> Void = { _ in }) async throws {
        guard SpeechTranscriber.isAvailable else { throw CaptureError.speechUnavailable }
        guard let request = try await AssetInventory.assetInstallationRequest(supporting: [t]) else { return }
        onDownload(true)
        defer { onDownload(false) }
        try await request.downloadAndInstall()
    }

    private static func context(_ vocabulary: [String]) -> AnalysisContext {
        let c = AnalysisContext()
        c.contextualStrings[.general] = vocabulary
        return c
    }

    func start(from natural: AVAudioFormat) async throws {
        let t = await Self.transcriber(live: true)
        try await Self.installModel(for: t, onDownload: onDownload)
        try Task.checkCancellation()
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [t], considering: natural),
              let converter = PCMConverter(from: natural, to: format) else { throw CaptureError.speechUnavailable }
        let analyzer = SpeechAnalyzer(modules: [t])
        try await analyzer.setContext(Self.context(vocabulary))
        try await analyzer.prepareToAnalyze(in: format)
        try Task.checkCancellation()
        results = Task { [weak self] in
            do {
                for try await r in t.results {
                    guard let self else { return }
                    let text = String(r.text.characters)
                    if r.isFinal { self.settled += text; self.tail = "" } else { self.tail = text }
                    self.onWords(self.settled, self.tail)
                }
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                Self.log.error("live words stopped: \((error as NSError).domain, privacy: .public) \((error as NSError).code, privacy: .public)")
                self?.onFailure()
            }
        }
        let (input, feed) = AsyncStream<AnalyzerInput>.makeStream()
        let source = self.source
        pump = Task.detached {
            for await item in source { if let b = converter.convert(item.buffer) { feed.yield(AnalyzerInput(buffer: b)) } }
            feed.finish()
        }
        self.analyzer = analyzer
        try await analyzer.start(inputSequence: input)
    }

    func finish() async -> String {
        sink.finish()
        await pump?.value
        do { try await analyzer?.finalizeAndFinishThroughEndOfInput() } catch { onFailure() } // then the file is used instead
        await results?.value
        analyzer = nil; pump = nil; results = nil
        return settled + tail
    }

    func cancel() async {
        sink.finish()
        pump?.cancel(); results?.cancel()
        await analyzer?.cancelAndFinishNow()
        analyzer = nil; pump = nil; results = nil
    }

    static func transcribe(_ url: URL, vocabulary: [String]) async throws -> String {
        let t = await transcriber(live: false)
        try await installModel(for: t)
        let analyzer = SpeechAnalyzer(modules: [t])
        try await analyzer.setContext(context(vocabulary))
        let file = try AVAudioFile(forReading: url)
        async let text: String = {
            var all = ""
            for try await r in t.results where r.isFinal { all += String(r.text.characters) }
            return all
        }()
        if let last = try await analyzer.analyzeSequence(from: file) { try await analyzer.finalizeAndFinish(through: last) } else { await analyzer.cancelAndFinishNow() }
        return try await text
    }
}
