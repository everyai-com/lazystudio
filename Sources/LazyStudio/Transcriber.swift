import Foundation
import Speech
import AVFoundation

/// On-device transcription with Apple's Speech framework — free, private,
/// nothing to install. Produces timestamped segments for the AI edit pass.
struct TranscriptSegment: Sendable {
    let start: TimeInterval
    let end: TimeInterval
    let text: String
}

enum Transcriber {
    /// Speech recognition aborts the whole process at the OS level if the app's
    /// Info.plist lacks NSSpeechRecognitionUsageDescription. The shipping bundle
    /// has it; guarding here turns a would-be crash (e.g. in a bare test host)
    /// into a recoverable error.
    static var isAvailable: Bool {
        Bundle.main.object(forInfoDictionaryKey: "NSSpeechRecognitionUsageDescription") != nil
    }

    static func transcribe(url: URL) async throws -> [TranscriptSegment] {
        guard isAvailable else { throw TranscriberError.unavailable }
        // macOS 26+: Apple's SpeechAnalyzer (~2% WER, beats Whisper).
        // Falls back to the classic on-device engine on older systems or any
        // analyzer error. The compiler guard keeps older Xcode SDKs buildable,
        // where the macOS 26 SpeechAnalyzer symbols do not exist at all.
#if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            do {
                let segs = try await transcribeModern(url: url)
                if !segs.isEmpty { return segs }
            } catch {
                lslog("SpeechAnalyzer failed; trying the classic on-device recognizer: \(error.localizedDescription)")
            }
        }
#endif
        return try await transcribeLegacy(url: url)
    }

#if compiler(>=6.2)
    @available(macOS 26.0, *)
    private static func transcribeModern(url: URL) async throws -> [TranscriptSegment] {
        let locale = await SpeechTranscriber.supportedLocale(
            equivalentTo: Locale.current
        ) ?? Locale(identifier: "en_US")
        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [],
            attributeOptions: [.audioTimeRange]
        )
        // First run downloads the on-device model.
        if let request = try await AssetInventory.assetInstallationRequest(
            supporting: [transcriber]
        ) {
            try await request.downloadAndInstall()
        }
        let preparedAudio = try await prepareAudioForAnalyzer(from: url)
        defer {
            if let temporaryURL = preparedAudio.temporaryURL {
                try? FileManager.default.removeItem(at: temporaryURL)
            }
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])

        let collector = Task { () -> [TranscriptSegment] in
            var segs: [TranscriptSegment] = []
            for try await result in transcriber.results where result.isFinal {
                for run in result.text.runs {
                    guard let timeRange = run.audioTimeRange else { continue }
                    let word = String(result.text[run.range].characters)
                        .trimmingCharacters(in: .whitespaces)
                    guard !word.isEmpty else { continue }
                    segs.append(TranscriptSegment(
                        start: timeRange.start.seconds,
                        end: timeRange.end.seconds,
                        text: word
                    ))
                }
            }
            return segs.sorted { $0.start < $1.start }
        }
        // A child created with Task { } is unstructured: it otherwise outlives
        // this function when analysis, finalization, or the caller fails.
        defer { collector.cancel() }

        do {
            if let lastSample = try await analyzer.analyzeSequence(from: preparedAudio.file) {
                try await analyzer.finalizeAndFinish(through: lastSample)
            } else {
                await analyzer.cancelAndFinishNow()
            }
            return try await collector.value
        } catch {
            // Closing the analyzer terminates its result stream; cancelling the
            // collector alone is not sufficient on every framework code path.
            collector.cancel()
            await analyzer.cancelAndFinishNow()
            throw error
        }
    }

    /// `AVAudioFile` cannot open an MP4 movie container directly. Extract its
    /// audio track to a temporary M4A first so SpeechAnalyzer receives a format
    /// Core Audio can decode. Standalone audio files avoid the extra export.
    @available(macOS 26.0, *)
    private static func prepareAudioForAnalyzer(
        from source: URL
    ) async throws -> (file: AVAudioFile, temporaryURL: URL?) {
        if let file = try? AVAudioFile(forReading: source) {
            return (file, nil)
        }

        let temporaryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("LazyStudio-transcription-\(UUID().uuidString)")
            .appendingPathExtension("m4a")
        do {
            let asset = AVURLAsset(url: source)
            guard !(try await asset.loadTracks(withMediaType: .audio)).isEmpty,
                  let exporter = AVAssetExportSession(
                    asset: asset, presetName: AVAssetExportPresetAppleM4A
                  ) else {
                throw TranscriberError.noAudioTrack
            }
            try await exporter.export(to: temporaryURL, as: .m4a)
            return (try AVAudioFile(forReading: temporaryURL), temporaryURL)
        } catch {
            try? FileManager.default.removeItem(at: temporaryURL)
            throw error
        }
    }
#endif

    private static func transcribeLegacy(url: URL) async throws -> [TranscriptSegment] {
        let status = await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { cont.resume(returning: $0) }
        }
        guard status == .authorized else {
            throw TranscriberError.notAuthorized
        }
        guard let recognizer = SFSpeechRecognizer(), recognizer.isAvailable else {
            throw TranscriberError.unavailable
        }
        guard recognizer.supportsOnDeviceRecognition else {
            throw TranscriberError.onDeviceRecognitionUnavailable
        }

        let request = SFSpeechURLRecognitionRequest(url: url)
        // Never let Speech silently upload the recording for server recognition.
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.addsPunctuation = true

        let state = LegacyRecognitionState()
        let timeout = await legacyTimeout(for: url)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard state.install(continuation: continuation) else { return }

                let recognitionTask = recognizer.recognitionTask(with: request) { result, error in
                    if let result, result.isFinal {
                        let segments = result.bestTranscription.segments.map {
                            TranscriptSegment(
                                start: $0.timestamp,
                                end: $0.timestamp + $0.duration,
                                text: $0.substring
                            )
                        }
                        state.finish(with: .success(segments))
                    } else if let error {
                        state.finish(with: .failure(error))
                    }
                }
                state.install(recognitionTask: recognitionTask)

                let timeoutTask = Task {
                    do {
                        try await Task.sleep(for: .seconds(timeout))
                    } catch {
                        return
                    }
                    state.finish(with: .failure(TranscriberError.timedOut(timeout)))
                }
                state.install(timeoutTask: timeoutTask)
            }
        } onCancel: {
            state.finish(with: .failure(CancellationError()))
        }
    }

    /// Long recordings get proportionally more processing time, while corrupt
    /// inputs and framework hangs remain bounded. Six hours also accommodates
    /// unusually long Loom-style recordings without an unbounded continuation.
    private static func legacyTimeout(for url: URL) async -> TimeInterval {
        let fallback: TimeInterval = 15 * 60
        let duration = (try? await CMTimeGetSeconds(AVURLAsset(url: url).load(.duration))) ?? .nan
        guard duration.isFinite, duration >= 0 else { return fallback }
        return min(max(2 * 60, duration * 3 + 60), 6 * 60 * 60)
    }

    /// Word-level segments grouped into readable ~10s lines for the LLM prompt.
    static func promptText(from segments: [TranscriptSegment]) -> String {
        guard !segments.isEmpty else { return "(no speech detected)" }
        var lines: [String] = []
        var lineStart = segments[0].start
        var lineEnd = segments[0].end
        var words: [String] = []
        for seg in segments {
            if seg.end - lineStart > 10, !words.isEmpty {
                lines.append(String(format: "[%.1f–%.1f] %@", lineStart, lineEnd, words.joined(separator: " ")))
                words = []
                lineStart = seg.start
            }
            words.append(seg.text)
            lineEnd = seg.end
        }
        if !words.isEmpty {
            lines.append(String(format: "[%.1f–%.1f] %@", lineStart, lineEnd, words.joined(separator: " ")))
        }
        return lines.joined(separator: "\n")
    }

    enum TranscriberError: LocalizedError {
        case notAuthorized
        case unavailable
        case noAudioTrack
        case onDeviceRecognitionUnavailable
        case timedOut(TimeInterval)

        var errorDescription: String? {
            switch self {
            case .notAuthorized: "Speech recognition permission denied (System Settings → Privacy)."
            case .unavailable: "Speech recognition unavailable on this Mac."
            case .noAudioTrack: "This video doesn't contain an audio track to transcribe."
            case .onDeviceRecognitionUnavailable:
                "On-device speech recognition is unavailable for this language. Change the Mac's language/region to a downloaded Speech language, then try again; the recording was not sent to a server."
            case .timedOut(let seconds):
                "On-device transcription did not finish within \(Self.formattedDuration(seconds)). Try a shorter recording or split the file and try again."
            }
        }

        private static func formattedDuration(_ seconds: TimeInterval) -> String {
            let minutes = max(1, Int(ceil(seconds / 60)))
            return minutes == 1 ? "1 minute" : "\(minutes) minutes"
        }
    }

    /// Serializes the framework callback, timeout, and task cancellation. Speech
    /// may invoke its callback concurrently (and even while returning the task),
    /// so a plain captured Boolean is a data race under Swift concurrency.
    private final class LegacyRecognitionState: @unchecked Sendable {
        typealias Continuation = CheckedContinuation<[TranscriptSegment], any Error>

        private let lock = NSLock()
        private var continuation: Continuation?
        private var recognitionTask: SFSpeechRecognitionTask?
        private var timeoutTask: Task<Void, Never>?
        private var terminalResult: Result<[TranscriptSegment], any Error>?

        /// Returns false when cancellation won before the continuation was
        /// installed. In that case the continuation is resumed immediately.
        func install(continuation newContinuation: Continuation) -> Bool {
            lock.lock()
            if let terminalResult {
                lock.unlock()
                newContinuation.resume(with: terminalResult)
                return false
            }
            continuation = newContinuation
            lock.unlock()
            return true
        }

        func install(recognitionTask newTask: SFSpeechRecognitionTask) {
            lock.lock()
            if terminalResult != nil {
                lock.unlock()
                newTask.cancel()
                return
            }
            recognitionTask = newTask
            lock.unlock()
        }

        func install(timeoutTask newTask: Task<Void, Never>) {
            lock.lock()
            if terminalResult != nil {
                lock.unlock()
                newTask.cancel()
                return
            }
            timeoutTask = newTask
            lock.unlock()
        }

        func finish(with result: Result<[TranscriptSegment], any Error>) {
            lock.lock()
            guard terminalResult == nil else {
                lock.unlock()
                return
            }

            terminalResult = result
            let continuation = continuation
            self.continuation = nil
            let recognitionTask = recognitionTask
            self.recognitionTask = nil
            let timeoutTask = timeoutTask
            self.timeoutTask = nil
            lock.unlock()

            // Framework/task cleanup happens outside the lock because either
            // cancellation API is allowed to synchronously invoke callbacks.
            recognitionTask?.cancel()
            timeoutTask?.cancel()
            continuation?.resume(with: result)
        }
    }
}
