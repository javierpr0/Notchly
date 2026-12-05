import XCTest
import AVFoundation
import Speech

@MainActor
final class LocalDictationTests: XCTestCase {
    func testInsertionNeverSubmitsSpeechOrEditedMultilineText() {
        XCTAssertEqual(DictationInsertionPolicy.packet("hello\nworld\r\u{1b}[31m", bracketed: false), "hello world[31m")
        let framed = DictationInsertionPolicy.packet("hello\nworld", bracketed: true)
        XCTAssertEqual(framed, "\u{1b}[200~hello world\u{1b}[201~")
        XCTAssertNil(DictationInsertionPolicy.packet(" \n ", bracketed: false))
    }

    func testSyntheticAudioCaptureBoundsAndDiscard() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1600))
        buffer.frameLength = 1600
        let capture = DictationAudioCapture(maxBytes: 6400, maxSeconds: 0.2)
        XCTAssertEqual(capture.append(buffer), .added)
        XCTAssertEqual(capture.metrics.bytes, 6400)
        XCTAssertEqual(capture.metrics.seconds, 0.1, accuracy: 0.001)
        XCTAssertEqual(capture.append(buffer), .reachedLimit)
        XCTAssertEqual(capture.append(buffer), .stopped)
        capture.discard()
        XCTAssertEqual(capture.metrics.bytes, 0)
        XCTAssertTrue(capture.take().isEmpty)
    }

    func testInstalledOnDeviceModelWithSyntheticSpeech() async throws {
        guard #available(macOS 26.0, *), SpeechTranscriber.isAvailable else { throw XCTSkip("SpeechAnalyzer unavailable") }
        let locale = Locale(identifier: "es_ES")
        let installed = await SpeechTranscriber.installedLocales
        guard installed.contains(where: { Locale.canonicalIdentifier(from: $0.identifier) == Locale.canonicalIdentifier(from: locale.identifier) })
        else { throw XCTSkip("No preinstalled Spanish model; test never downloads assets") }
        let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
        let reserved = try await AssetInventory.reserve(locale: locale)
        do {
            guard await AssetInventory.status(forModules: [transcriber]) == .installed else { throw XCTSkip("Asset unavailable") }
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let file = root.appendingPathComponent("synthetic.aiff")
            let speech = try ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/say"),
                                               arguments: ["-v", "Mónica", "-o", file.path, "Hola, esta es una prueba local de reconocimiento de voz."], directory: root, timeout: 15)
            guard speech.status == 0 else { throw XCTSkip("Installed synthetic speech voice unavailable") }
            let audio = try AVAudioFile(forReading: file)
            let capture = DictationAudioCapture()
            while audio.framePosition < audio.length {
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 2048))
                try audio.read(into: buffer)
                if buffer.frameLength == 0 { break }
                XCTAssertEqual(capture.append(buffer), .added)
            }
            let measurement = capture.metrics
            let started = Date()
            let result = try await LocalSpeechTranscription.transcribe(capture, locale: locale)
            print("DICTATION_FIXTURE audio_seconds=\(measurement.seconds) buffered_bytes=\(measurement.bytes) processing_seconds=\(Date().timeIntervalSince(started))")
            XCTAssertTrue(result.lowercased().contains("prueba") || result.lowercased().contains("hola"), "Expected synthetic Spanish speech")
        } catch {
            if reserved { _ = await AssetInventory.release(reservedLocale: locale) }
            throw error
        }
        if reserved { _ = await AssetInventory.release(reservedLocale: locale) }
    }
}
