import Foundation
import AVFoundation
import Speech

nonisolated enum DictationInsertionPolicy {
    static func packet(_ text: String, bracketed: Bool) -> String? {
        let safe = ShellSafety.sanitizePastedText(text).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard AutocompleteEditingPolicy.valid(safe) else { return nil }
        return TerminalPastePolicy.packet(for: safe, bracketed: bracketed)
    }
}

nonisolated final class DictationAudioCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var buffers: [AVAudioPCMBuffer] = []
    private var bytes = 0
    private var seconds: Double = 0
    private var full = false
    let maxBytes: Int
    let maxSeconds: Double

    init(maxBytes: Int = 24 * 1024 * 1024, maxSeconds: Double = 60) {
        self.maxBytes = max(1, maxBytes)
        self.maxSeconds = max(0.1, maxSeconds)
    }

    enum AppendResult { case added, reachedLimit, stopped }

    func append(_ input: AVAudioPCMBuffer) -> AppendResult {
        lock.lock(); defer { lock.unlock() }
        guard !full else { return .stopped }
        let source = UnsafeMutableAudioBufferListPointer(input.mutableAudioBufferList)
        let size = source.reduce(0) { $0 + Int($1.mDataByteSize) }
        let duration = Double(input.frameLength) / input.format.sampleRate
        guard size > 0, duration.isFinite, duration > 0,
              bytes + size <= maxBytes, seconds + duration <= maxSeconds,
              let copy = AVAudioPCMBuffer(pcmFormat: input.format, frameCapacity: input.frameLength) else {
            full = true
            return .reachedLimit
        }
        copy.frameLength = input.frameLength
        let target = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        guard target.count == source.count else { full = true; return .reachedLimit }
        for index in source.indices {
            guard let src = source[index].mData, let dst = target[index].mData,
                  source[index].mDataByteSize <= target[index].mDataByteSize else { full = true; return .reachedLimit }
            memcpy(dst, src, Int(source[index].mDataByteSize))
        }
        buffers.append(copy)
        bytes += size
        seconds += duration
        return .added
    }

    var metrics: (bytes: Int, seconds: Double) {
        lock.lock(); defer { lock.unlock() }
        return (bytes, seconds)
    }

    func take() -> [AVAudioPCMBuffer] {
        lock.lock(); defer { lock.unlock() }
        full = true
        let value = buffers
        buffers = []
        bytes = 0
        seconds = 0
        return value
    }

    func discard() { _ = take() }
}

@available(macOS 26.0, *)
nonisolated enum LocalSpeechTranscription {
    enum Failure: Error { case unavailable, format, conversion }

    static func transcribe(_ capture: DictationAudioCapture, locale: Locale) async throws -> String {
        try Task.checkCancellation()
        let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
        guard SpeechTranscriber.isAvailable,
              await AssetInventory.status(forModules: [transcriber]) == .installed,
              let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else { throw Failure.unavailable }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let buffers = capture.take()
        guard let source = buffers.first?.format else { return "" }
        let converter = source == format ? nil : AVAudioConverter(from: source, to: format)
        if source != format && converter == nil { throw Failure.format }

        let (stream, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self)
        let read = Task {
            var text = ""
            for try await result in transcriber.results {
                try Task.checkCancellation()
                if result.isFinal {
                    let part = String(result.text.characters)
                    if !text.isEmpty, text.last?.isWhitespace == false, part.first?.isWhitespace == false { text += " " }
                    text += part
                    if text.utf8.count > 32_768 { text = String(text.prefix(16_384)) }
                }
            }
            return text
        }
        do {
            return try await withTaskCancellationHandler {
                try await analyzer.prepareToAnalyze(in: format)
                try await analyzer.start(inputSequence: stream)
                for buffer in buffers {
                    try Task.checkCancellation()
                    if let converter {
                        let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * format.sampleRate / source.sampleRate) + 64)
                        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { throw Failure.conversion }
                        var supplied = false
                        var error: NSError?
                        let status = converter.convert(to: output, error: &error) { _, status in
                            if supplied { status.pointee = .noDataNow; return nil }
                            supplied = true
                            status.pointee = .haveData
                            return buffer
                        }
                        guard status != .error, error == nil else { throw Failure.conversion }
                        if output.frameLength > 0 { continuation.yield(AnalyzerInput(buffer: output)) }
                    } else { continuation.yield(AnalyzerInput(buffer: buffer)) }
                }
                continuation.finish()
                try await analyzer.finalizeAndFinishThroughEndOfInput()
                return try await read.value
            } onCancel: {
                continuation.finish()
                read.cancel()
                Task { await analyzer.cancelAndFinishNow() }
            }
        } catch {
            continuation.finish()
            read.cancel()
            await analyzer.cancelAndFinishNow()
            throw error
        }
    }
}

@available(macOS 26.0, *)
@MainActor
@Observable
final class LocalDictationController {
    struct Model: Identifiable, Equatable {
        let id: String
        let label: String
        let installed: Bool
        let reserved: Bool
    }

    enum Phase: Equatable { case idle, installing, requesting, recording, transcribing, ready }
    var models: [Model] = []
    var selected = ""
    var phase: Phase = .idle
    var text = ""
    var error = false
    var supported = true
    var loaded = false
    var progress: Progress?
    private(set) var recordedBytes = 0
    private(set) var recordedSeconds: Double = 0
    private(set) var processingSeconds: Double?
    private(set) var installationSeconds: Double?
    private(set) var storageDelta: Int64?
    private var operation: Task<Void, Never>?
    private var token = UUID()
    private var engine: AVAudioEngine?
    private var capture: DictationAudioCapture?
    private var tapInstalled = false

    var selectedModel: Model? { models.first { $0.id == selected } }

    func load() async {
        supported = SpeechTranscriber.isAvailable
        defer { loaded = true }
        guard supported else { return }
        let locales = await SpeechTranscriber.supportedLocales
        let installed = await SpeechTranscriber.installedLocales
        let reserved = await AssetInventory.reservedLocales
        let installedIDs = Set(installed.map { Locale.canonicalIdentifier(from: $0.identifier) })
        let reservedIDs = Set(reserved.map { Locale.canonicalIdentifier(from: $0.identifier) })
        models = locales.map {
            Model(id: $0.identifier, label: Locale.current.localizedString(forIdentifier: $0.identifier) ?? $0.identifier,
                  installed: installedIDs.contains(Locale.canonicalIdentifier(from: $0.identifier)), reserved: reservedIDs.contains(Locale.canonicalIdentifier(from: $0.identifier)))
        }.sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
        if selectedModel == nil {
            let preferred = await SpeechTranscriber.supportedLocale(equivalentTo: .current)?.identifier
            selected = preferred ?? models.first?.id ?? ""
        }
    }

    func install() {
        guard phase == .idle || phase == .ready, let model = selectedModel, !model.installed else { return }
        error = false
        phase = .installing
        let request = UUID()
        token = request
        let locale = Locale(identifier: model.id)
        operation = Task {
            let start = Date()
            let before = Self.availableSpace()
            var reserved = false
            do {
                reserved = try await AssetInventory.reserve(locale: locale)
                try Task.checkCancellation()
                guard token == request else { if reserved { _ = await AssetInventory.release(reservedLocale: locale) }; return }
                let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
                if let installation = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                    progress = installation.progress
                    try await installation.downloadAndInstall()
                }
                try Task.checkCancellation()
                guard token == request else { if reserved { _ = await AssetInventory.release(reservedLocale: locale) }; return }
                installationSeconds = Date().timeIntervalSince(start)
                storageDelta = before.flatMap { previous in Self.availableSpace().map { previous - $0 } }
                phase = .idle
                progress = nil
                await load()
            } catch {
                if reserved { _ = await AssetInventory.release(reservedLocale: locale) }
                guard token == request else { return }
                phase = .idle
                progress = nil
                self.error = true
                await load()
            }
        }
    }

    func release() {
        guard phase == .idle || phase == .ready, let model = selectedModel, model.reserved else { return }
        operation = Task {
            _ = await AssetInventory.release(reservedLocale: Locale(identifier: model.id))
            await load()
        }
    }

    func start() {
        guard phase == .idle || phase == .ready, selectedModel?.installed == true else { return }
        phase = .requesting
        error = false
        text = ""
        processingSeconds = nil
        let request = UUID()
        token = request
        let locale = Locale(identifier: selected)
        operation = Task {
            let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
            var newlyReserved = false
            do {
                newlyReserved = try await AssetInventory.reserve(locale: locale)
            } catch {
                guard token == request else { return }
                phase = .idle; self.error = true; return
            }
            guard token == request, !Task.isCancelled,
                  await AssetInventory.status(forModules: [transcriber]) == .installed else {
                if newlyReserved { _ = await AssetInventory.release(reservedLocale: locale) }
                guard token == request else { return }
                phase = .idle; error = true; await load(); return
            }
            let granted: Bool
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: granted = true
            case .notDetermined: granted = await AVCaptureDevice.requestAccess(for: .audio)
            default: granted = false
            }
            guard token == request, !Task.isCancelled else { return }
            guard granted else { phase = .idle; error = true; return }
            do {
                let engine = AVAudioEngine()
                let node = engine.inputNode
                let format = node.outputFormat(forBus: 0)
                guard format.sampleRate > 0, format.channelCount > 0 else { throw LocalSpeechTranscription.Failure.format }
                let capture = DictationAudioCapture()
                self.engine = engine
                self.capture = capture
                node.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, _ in
                    if capture.append(buffer) == .reachedLimit {
                        Task { @MainActor in self?.stop() }
                    }
                }
                tapInstalled = true
                try engine.start()
                phase = .recording
                await load()
            } catch {
                closeMicrophone()
                self.capture?.discard()
                self.capture = nil
                phase = .idle
                self.error = true
            }
        }
    }

    func stop() {
        guard phase == .recording, let capture else { return }
        closeMicrophone()
        self.capture = nil
        let measurement = capture.metrics
        recordedBytes = measurement.bytes
        recordedSeconds = measurement.seconds
        guard recordedSeconds >= 0.25 else { capture.discard(); phase = .idle; return }
        phase = .transcribing
        let request = UUID()
        token = request
        let locale = Locale(identifier: selected)
        operation = Task {
            let start = Date()
            let worker = Task.detached(priority: .userInitiated) { try await LocalSpeechTranscription.transcribe(capture, locale: locale) }
            let result = await withTaskCancellationHandler(operation: { await worker.result }, onCancel: { worker.cancel() })
            guard token == request, !Task.isCancelled else { return }
            processingSeconds = Date().timeIntervalSince(start)
            switch result {
            case .success(let value): text = value; phase = .ready
            case .failure: error = true; phase = .idle
            }
        }
    }

    func cancel() {
        token = UUID()
        operation?.cancel()
        operation = nil
        progress?.cancel()
        progress = nil
        closeMicrophone()
        capture?.discard()
        capture = nil
        phase = .idle
        text = ""
    }

    private func closeMicrophone() {
        if tapInstalled { engine?.inputNode.removeTap(onBus: 0); tapInstalled = false }
        engine?.stop()
        engine = nil
    }

    private static func availableSpace() -> Int64? {
        let capacity = try? FileManager.default.homeDirectoryForCurrentUser.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
        return capacity.map(Int64.init)
    }
}
