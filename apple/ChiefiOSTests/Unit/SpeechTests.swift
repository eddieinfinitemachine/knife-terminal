import AVFoundation
import XCTest
@testable import Chief

@MainActor
final class SpeechTests: XCTestCase {
    /// What a killed app leaves behind can be read: the file is never closed here.
    func testAnUnfinishedRecordingCanBeRead() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cut-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let stereo = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        let file = try RecordingFile(url: url, input: stereo)
        XCTAssertEqual(file.format.channelCount, 1)
        for _ in 0..<20 {
            let b = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: stereo, frameCapacity: 4_096))
            b.frameLength = 4_096
            for c in 0..<2 { for i in 0..<4_096 { b.floatChannelData![c][i] = sin(Float(i) * 0.1) * 0.5 } }
            let mono = try XCTUnwrap(file.write(b))
            XCTAssertGreaterThan(RecordingFile.level(mono), 0.5)
        }
        // a different microphone half way through
        let airpods = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        try file.follow(airpods)
        let b = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: airpods, frameCapacity: 1_600)); b.frameLength = 1_600
        XCTAssertNotNil(file.write(b))
        XCTAssertGreaterThan(try AVAudioFile(forReading: url).length, 70_000)
    }

    /// Apple's speech, on a recording given as TEST_RUNNER_CHIEF_SPEECH=<file>: from the file, and as it would arrive live.
    func testWordsFromARecording() async throws {
        guard let path = ProcessInfo.processInfo.environment["CHIEF_SPEECH"] else { throw XCTSkip("set TEST_RUNNER_CHIEF_SPEECH to a recording") }
        let url = URL(fileURLWithPath: path)
        let words = Words.vocabulary([])
        let fromFile = try await LiveSpeech.transcribe(url, vocabulary: words)
        print("SPEECH file:", fromFile)
        XCTAssertTrue(fromFile.localizedCaseInsensitiveContains("coach screen"), fromFile)

        let file = try AVAudioFile(forReading: url)
        var updates = 0
        let live = LiveSpeech(vocabulary: words, onWords: { _, _ in updates += 1 }, onDownload: { _ in }, onFailure: { XCTFail("live words stopped") })
        while file.framePosition < file.length {
            let b = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4_096))
            try file.read(into: b, frameCount: 4_096)
            live.sink.yield(SpeechBuffer(buffer: b))
        }
        try await live.start(from: file.processingFormat)
        let text = await live.finish()
        print("SPEECH live:", text, "updates", updates)
        XCTAssertTrue(text.localizedCaseInsensitiveContains("coach screen"), text)
        XCTAssertGreaterThan(updates, 0)
    }
}
