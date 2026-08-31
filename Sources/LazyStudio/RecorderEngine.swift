import Foundation
import Combine
@preconcurrency import ScreenCaptureKit
import AVFoundation
import AppKit

/// Drives screen + system audio + microphone recording via ScreenCaptureKit,
/// writing straight to an .mp4 with SCRecordingOutput (macOS 15+).
@MainActor
final class RecorderEngine: NSObject, ObservableObject {
    @Published var isRecording = false
    @Published var includeMicrophone = RecorderEngine.persistedBool("includeMicrophone", default: true) {
        didSet { UserDefaults.standard.set(includeMicrophone, forKey: "includeMicrophone") }
    }
    @Published var includeSystemAudio = RecorderEngine.persistedBool("includeSystemAudio", default: true) {
        didSet { UserDefaults.standard.set(includeSystemAudio, forKey: "includeSystemAudio") }
    }
    @Published var showCamera = RecorderEngine.persistedBool("showCamera", default: true) {
        didSet { UserDefaults.standard.set(showCamera, forKey: "showCamera") }
    }
    @Published var clickEffects = RecorderEngine.persistedBool("clickEffects", default: true) {
        didSet { UserDefaults.standard.set(clickEffects, forKey: "clickEffects") }
    }
    @Published var lastRecordingURL: URL?
    @Published var statusMessage = "Ready"
    @Published var agents: [AgentCLI] = []
    @Published private(set) var isDetectingAgents = false
    @Published private(set) var agentConnectionMessage: [String: String] = [:]
    @Published private(set) var testingAgentID: String?
    @Published var autoPolish = UserDefaults.standard.object(forKey: "autoPolish") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoPolish, forKey: "autoPolish") }
    }
    /// Countdown length before capture (0 = start immediately).
    @Published var countdownSeconds = UserDefaults.standard.object(forKey: "countdownSeconds") as? Int ?? 3 {
        didSet { UserDefaults.standard.set(countdownSeconds, forKey: "countdownSeconds") }
    }
    /// Capture frame rate. 60 is buttery for cursor motion; 30 halves file size.
    @Published var captureFPS = UserDefaults.standard.object(forKey: "captureFPS") as? Int ?? 60 {
        didSet { UserDefaults.standard.set(captureFPS, forKey: "captureFPS") }
    }
    /// Auto-stop after this many minutes (0 = no limit). A safety net so a
    /// forgotten recording doesn't fill the disk.
    @Published var autoStopMinutes = UserDefaults.standard.object(forKey: "autoStopMinutes") as? Int ?? 0 {
        didSet { UserDefaults.standard.set(autoStopMinutes, forKey: "autoStopMinutes") }
    }
    private var autoStopTask: Task<Void, Never>?

    let aiEditor = AIEditor()
    let updater = Updater()

    /// Which detected agent does the editing ("claude" / "codex" / "gemini").
    @Published var selectedAgentID = UserDefaults.standard.string(forKey: "selectedAgent") ?? "" {
        didSet { UserDefaults.standard.set(selectedAgentID, forKey: "selectedAgent") }
    }
    var activeAgent: AgentCLI? {
        agents.first { $0.id == selectedAgentID } ?? agents.first
    }
    var readyAgent: AgentCLI? {
        guard let agent = activeAgent, agentLoggedIn[agent.id] != false else { return nil }
        return agent
    }

    /// agent id → signed in? Refreshed whenever the app becomes active,
    /// so finishing `codex login` in Terminal updates the UI on your way back.
    @Published var agentLoggedIn: [String: Bool] = [:]

    struct RecordingDisplay: Identifiable, Hashable {
        let id: CGDirectDisplayID
        let name: String
    }
    /// A sub-rectangle of a display to record instead of the whole screen.
    /// `rect` is in the display's points with a top-left origin (SCStream's
    /// `sourceRect` convention). nil = full screen.
    struct CaptureRegion: Equatable {
        let displayID: CGDirectDisplayID
        let rect: CGRect
    }
    @Published var captureRegion: CaptureRegion?

    @Published private(set) var availableDisplays: [RecordingDisplay] = []
    @Published var selectedDisplayID = CGDirectDisplayID(UserDefaults.standard.integer(forKey: "selectedDisplayID")) {
        didSet { UserDefaults.standard.set(Int(selectedDisplayID), forKey: "selectedDisplayID") }
    }

    private static func persistedBool(_ key: String, default fallback: Bool) -> Bool {
        guard UserDefaults.standard.object(forKey: key) != nil else { return fallback }
        return UserDefaults.standard.bool(forKey: key)
    }

    func refreshAgentLogins() {
        for agent in agents {
            agentConnectionMessage[agent.id] = "Checking sign-in…"
            Task { [weak self] in
                let ok = await agent.isLoggedIn()
                self?.agentLoggedIn[agent.id] = ok
                self?.agentConnectionMessage[agent.id] = ok ? "Signed in" : "Sign in required"
            }
        }
    }

    /// Re-scan without requiring an app restart after the user installs a CLI.
    func reloadAgents() {
        guard !isDetectingAgents else { return }
        isDetectingAgents = true
        Task { [weak self] in
            let found = await Task.detached(priority: .utility) {
                AgentCLI.detectAll()
            }.value
            guard let self else { return }
            self.agents = found
            self.isDetectingAgents = false
            if !found.contains(where: { $0.id == self.selectedAgentID }) {
                self.selectedAgentID = found.first?.id ?? ""
            }
            let validIDs = Set(found.map(\.id))
            self.agentLoggedIn = self.agentLoggedIn.filter { validIDs.contains($0.key) }
            self.agentConnectionMessage = self.agentConnectionMessage.filter {
                validIDs.contains($0.key)
            }
            self.refreshAgentLogins()
        }
    }

    /// Runs through the same authenticated MCP path used by chat editing. A
    /// one-shot server challenge proves the model actually called the local
    /// tool rather than merely returning a successful-looking sentence.
    func testAgentConnection(_ agent: AgentCLI) {
        guard testingAgentID == nil else { return }
        testingAgentID = agent.id
        agentConnectionMessage[agent.id] = agent.id == "gemini"
            ? "Testing AI planner…"
            : "Testing AI + editing tools…"
        Task { [weak self] in
            guard let self else { return }
            defer { self.testingAgentID = nil }
            do {
                try await self.verifyAgentConnection(agent)
                self.agentLoggedIn[agent.id] = true
                self.agentConnectionMessage[agent.id] = agent.id == "gemini"
                    ? "Connected — AI planner verified"
                    : "Connected — AI and editing tools verified"
            } catch AgentConnectionError.notSignedIn {
                self.agentLoggedIn[agent.id] = false
                self.agentConnectionMessage[agent.id] = "Sign in required"
            } catch {
                self.agentConnectionMessage[agent.id] =
                    "Connection failed: \(error.localizedDescription)"
            }
        }
    }

    func verifyAgentConnection(_ agent: AgentCLI) async throws {
        guard await agent.isLoggedIn() else { throw AgentConnectionError.notSignedIn }
        // Gemini currently powers the deterministic edit planner, but does not
        // expose LazyStudio's live MCP chat tools. Verify the actual planner
        // request path instead of reporting a misleading MCP failure.
        if agent.id == "gemini" {
            let reply = try await agent.run(
                prompt: "Reply with exactly LAZYSTUDIO_CONNECTION_OK and nothing else."
            )
            guard reply.contains("LAZYSTUDIO_CONNECTION_OK") else {
                throw AgentConnectionError.unexpectedReply(String(reply.prefix(240)))
            }
            return
        }
        let challenge = UUID().uuidString
        let reply = try await agent.chat(message: """
            This is a LazyStudio connection test. Call the lazystudio \
            connection_test tool exactly once with challenge \
            "\(challenge)". After the tool succeeds, reply briefly that \
            the connection works.
            """, followUp: false)
        guard MCPServer.shared.consumeConnectionProbe(challenge) else {
            throw AgentConnectionError.toolWasNotCalled(String(reply.prefix(240)))
        }
    }

    private enum AgentConnectionError: LocalizedError {
        case notSignedIn
        case toolWasNotCalled(String)
        case unexpectedReply(String)
        var errorDescription: String? {
            switch self {
            case .notSignedIn: "The AI agent is not signed in."
            case .toolWasNotCalled(let reply):
                "The AI replied without reaching LazyStudio's editing tools. \(reply)"
            case .unexpectedReply(let reply):
                "The AI connection returned an unexpected reply. \(reply)"
            }
        }
    }

    /// Open Terminal with the agent's login command (Codex = ChatGPT account,
    /// Claude Code = Claude account) — no API keys anywhere.
    static func openLogin(for agentID: String) {
        let cmd = switch agentID {
        case "codex": "codex login"
        case "gemini": "gemini"
        default: "claude auth login"
        }
        let script = "tell application \"Terminal\"\nactivate\ndo script \"\(cmd)\"\nend tell"
        var error: NSDictionary?
        NSAppleScript(source: script)?.executeAndReturnError(&error)
    }

    private enum Lifecycle {
        case idle, preparing, countdown, awaitingOutput, recording, stopping, cancelling
    }
    private enum OutputOutcome {
        case success
        case failure(Error)
    }

    private var lifecycle: Lifecycle = .idle
    private var stream: SCStream?
    private var recordingOutput: SCRecordingOutput?
    private var pendingRecordingURL: URL?
    private var captureStarted = false
    private var outputStarted = false
    private var outputStartError: Error?
    private var startContinuation: CheckedContinuation<Void, Error>?
    private var startTimeoutTask: Task<Void, Never>?
    private var outputOutcome: OutputOutcome?
    private var finalizeContinuation: CheckedContinuation<OutputOutcome, Never>?
    private var finalizeTimeoutTask: Task<Void, Never>?
    private var activeScreen: NSScreen?
    private var cancelRequested = false
    private let cameraOverlay = CameraOverlayController()
    private let effectsOverlay = EffectsOverlayController()
    private let recordingHUD = RecordingHUDController()
    private let annotationOverlay = AnnotationOverlayController()
    @Published private(set) var isAnnotating = false
    private var editorObservation: AnyCancellable?

    override init() {
        super.init()
        // Forward AIEditor changes so the menu UI updates.
        editorObservation = aiEditor.objectWillChange
            .merge(with: updater.objectWillChange)
            .sink { [weak self] _ in self?.objectWillChange.send() }
        updater.checkAutomatically()
        // Bubble problems (camera denied, no camera) show in the menu instead
        // of the bubble just silently not appearing.
        cameraOverlay.onProblem = { [weak self] msg in self?.statusMessage = msg }
        WelcomeWindow.onRecord = { [weak self] in
            Task { @MainActor in await self?.start() }
        }
        MainWindow.recorder = self
        MCPServer.shared.start(recorder: self)
        // System-wide hotkeys: ⌘⇧R record/stop, ⌘⇧X retake marker.
        HotKeys.onProblem = { [weak self] msg in self?.statusMessage = msg }
        HotKeys.install()
        HotKeys.onRecordToggle = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                switch self.lifecycle {
                case .recording: await self.stop()
                case .preparing, .countdown, .awaitingOutput: await self.cancelRecording()
                case .idle: await self.start()
                case .stopping, .cancelling: break
                }
            }
        }
        HotKeys.onRetakeMarker = { [weak self] in self?.markRetake() }
        HotKeys.onAnnotateToggle = { [weak self] in self?.toggleAnnotation() }
        // Agent detection shells out (`command -v`), so keep it off the main thread.
        reloadAgents()
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refreshAgentLogins() }
        }
    }

    var recordingsDirectory: URL {
        let dir = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LazyStudio", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - Retake markers (⌘⇧X while recording)

    private var recordingStartedAt: Date?
    private var retakeMarkers: [Double] = []

    /// "That take was bad" — stamp the moment; the AI cuts the flubbed
    /// sentence right before each marker during the edit.
    func markRetake() {
        guard lifecycle == .recording else { return }
        let elapsed = recordingOutput.map { CMTimeGetSeconds($0.recordedDuration) }
        guard let value = elapsed, value.isFinite, value >= 0 else { return }
        retakeMarkers.append(value)
        statusMessage = "Retake marked (\(retakeMarkers.count))"
        recordingHUD.noteRetake(count: retakeMarkers.count)
    }

    /// Sidecar file the editor reads: "<recording>.markers.json"
    static func markersURL(for recording: URL) -> URL {
        recording.deletingPathExtension().appendingPathExtension("markers.json")
    }

    /// "<recording>.clicks.json" — where each click landed, for AI auto-zoom.
    static func clicksURL(for recording: URL) -> URL {
        recording.deletingPathExtension().appendingPathExtension("clicks.json")
    }

    private func saveMarkers(for url: URL) {
        guard !retakeMarkers.isEmpty else { return }
        if let data = try? JSONEncoder().encode(retakeMarkers) {
            try? data.write(to: Self.markersURL(for: url))
        }
    }

    /// Persist the clicks captured by the effects overlay so the editor can
    /// build an auto-zoom track from them later.
    private func saveClicks(for url: URL) {
        let clicks = effectsOverlay.clicks
        guard !clicks.isEmpty else { return }
        if let data = try? JSONEncoder().encode(clicks) {
            try? data.write(to: Self.clicksURL(for: url))
        }
    }

    /// Show/hide the live camera bubble outside of recording so you can
    /// position yourself before pressing Record (Loom-style).
    func updateBubblePreview() {
        if showCamera { cameraOverlay.show() }
        else if !isRecording { cameraOverlay.hide() }
    }

    /// Turn the preview bubble (and camera) off, e.g. when the panel closes.
    func hideBubblePreview() {
        guard !isRecording else { return }
        cameraOverlay.hide()
    }

    /// Let the user drag out a rectangle to record. Stores it as `captureRegion`
    /// (and pins the display), so the next recording captures only that area.
    func selectArea() async {
        guard lifecycle == .idle else { return }
        guard let selection = await RegionSelector.choose(on: NSScreen.main) else { return }
        captureRegion = CaptureRegion(displayID: selection.displayID, rect: selection.rect)
        if selection.displayID != 0 { selectedDisplayID = selection.displayID }
        statusMessage = "Recording area: \(Int(selection.pointSize.width))×\(Int(selection.pointSize.height))"
    }

    func clearRegion() {
        captureRegion = nil
        statusMessage = "Recording full screen"
    }

    func start() async {
        guard lifecycle == .idle else { return }
        lifecycle = .preparing
        cancelRequested = false
        outputStarted = false
        captureStarted = false
        outputStartError = nil
        outputOutcome = nil

        // Fail loudly and helpfully if Screen Recording isn't granted —
        // a silent status line is how recordings get lost.
        guard CGPreflightScreenCaptureAccess() else {
            statusMessage = "Grant Screen Recording first"
            CGRequestScreenCaptureAccess()
            WelcomeWindow.show()
            lifecycle = .idle
            return
        }

        // Ask for mic access up front so recordings aren't silently voiceless.
        if includeMicrophone, AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
        }
        let micDevice = AVCaptureDevice.default(for: .audio)
        let effectiveMicrophone = includeMicrophone
            && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            && micDevice != nil
        let micWarning = includeMicrophone && !effectiveMicrophone
            ? "Microphone unavailable — recording without voice" : nil

        // Same for the camera, so the bubble reliably appears on first use.
        if showCamera, AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: .video)
        }
        guard !cancelRequested else { lifecycle = .idle; return }

        // Loom-style: no confusing picker — just record the whole main screen.
        statusMessage = "Starting…"
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(
                false, onScreenWindowsOnly: true
            )
            let screenByID = Dictionary(uniqueKeysWithValues: NSScreen.screens.compactMap { screen -> (CGDirectDisplayID, NSScreen)? in
                guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
                return (CGDirectDisplayID(number.uint32Value), screen)
            })
            availableDisplays = content.displays.map { display in
                RecordingDisplay(id: display.displayID,
                                 name: screenByID[display.displayID]?.localizedName ?? "Display \(display.displayID)")
            }
            let mainID = Self.displayID(for: NSScreen.main)
            let desiredID = selectedDisplayID == 0 ? mainID : selectedDisplayID
            guard let display = content.displays.first(where: { $0.displayID == desiredID })
                    ?? content.displays.first(where: { $0.displayID == mainID })
                    ?? content.displays.first else {
                statusMessage = "No screen found"
                lifecycle = .idle
                return
            }
            selectedDisplayID = display.displayID
            let selectedScreen = screenByID[display.displayID] ?? NSScreen.main
            activeScreen = selectedScreen
            let filter = SCContentFilter(display: display, excludingWindows: [])
            MainWindow.hide()
            ResultWindow.close()

            // Build the whole pipeline BEFORE the countdown so capture
            // starts the instant it hits zero — no lag after "1".
            let config = SCStreamConfiguration()
            let scale = CGFloat(filter.pointPixelScale)
            // Region capture: crop to the chosen rectangle (clamped to the
            // display), otherwise capture the whole display.
            let contentRect = filter.contentRect
            var regionPoints: CGRect?
            if let region = captureRegion, region.displayID == display.displayID {
                let clamped = region.rect.intersection(
                    CGRect(origin: .zero, size: contentRect.size))
                if clamped.width > 8, clamped.height > 8 {
                    config.sourceRect = clamped
                    regionPoints = clamped
                }
            }
            let capturedPoints = regionPoints ?? contentRect
            let sourceSize = CGSize(width: capturedPoints.width * scale,
                                    height: capturedPoints.height * scale)
            let fitted = Self.captureSize(for: sourceSize)
            config.width = fitted.width
            config.height = fitted.height
            let fps = (captureFPS == 30 || captureFPS == 60) ? captureFPS : 60
            config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
            config.showsCursor = true
            // Social-friendly capture: sRGB so colors don't wash out when
            // platforms convert from display P3; deeper queue = fewer dropped
            // frames during busy scrolling; 48 kHz stereo is what YouTube,
            // TikTok, and Instagram all normalize to.
            config.colorSpaceName = CGColorSpace.sRGB
            config.queueDepth = 8
            config.sampleRate = 48_000
            config.channelCount = 2
            config.capturesAudio = includeSystemAudio
            config.excludesCurrentProcessAudio = true
            config.captureMicrophone = effectiveMicrophone
            if effectiveMicrophone {
                config.microphoneCaptureDeviceID = micDevice?.uniqueID
            }

            let stream = SCStream(filter: filter, configuration: config, delegate: self)

            let url = try makeRecordingURL()

            let recordingConfig = SCRecordingOutputConfiguration()
            recordingConfig.outputURL = url
            recordingConfig.outputFileType = .mp4
            recordingConfig.videoCodecType = .h264

            let output = SCRecordingOutput(configuration: recordingConfig, delegate: self)
            try stream.addRecordingOutput(output)
            self.stream = stream
            self.recordingOutput = output
            self.pendingRecordingURL = url

            // Camera bubble up during the countdown so you can position
            // yourself; 3…2…1, then capture fires immediately.
            lifecycle = .countdown
            if showCamera { cameraOverlay.show(on: selectedScreen) }
            if countdownSeconds > 0 {
                try await CountdownOverlay.run(seconds: countdownSeconds, on: selectedScreen)
            }
            try Task.checkCancellation()
            guard !cancelRequested else { throw CancellationError() }

            lifecycle = .awaitingOutput
            try await stream.startCapture()
            captureStarted = true
            try await waitForRecordingToStart()

            guard lifecycle == .awaitingOutput, !cancelRequested else { throw CancellationError() }
            lifecycle = .recording
            self.isRecording = true
            self.statusMessage = micWarning ?? "Recording…"
            self.recordingStartedAt = Date()
            self.retakeMarkers = []
            scheduleAutoStop()

            if clickEffects { effectsOverlay.start(on: selectedScreen) }
            recordingHUD.show(on: selectedScreen, elapsedProvider: { [weak self] in
                guard let output = self?.recordingOutput else { return nil }
                let seconds = CMTimeGetSeconds(output.recordedDuration)
                return seconds.isFinite ? seconds : nil
            }, onStop: { [weak self] in
                Task { await self?.stop() }
            }, onCancel: { [weak self] in
                Task { await self?.cancelRecording() }
            }, onRetake: { [weak self] in
                self?.markRetake()
            }, onAnnotate: { [weak self] in
                self?.toggleAnnotation()
            })
        } catch is CancellationError {
            await abandonPreparedRecording()
            statusMessage = "Recording cancelled"
            MainWindow.show()
        } catch {
            statusMessage = "Couldn't start: \(error.localizedDescription)"
            await abandonPreparedRecording()
            MainWindow.show()
        }
    }

    func stop() async {
        guard lifecycle == .recording else { return }
        lifecycle = .stopping
        await finishRecording(discard: false)
    }

    /// Enter/leave on-screen draw mode (⌘⇧A or the pen in the REC pill).
    func toggleAnnotation() {
        guard lifecycle == .recording else { return }
        annotationOverlay.toggle(on: activeScreen)
        isAnnotating = annotationOverlay.isDrawing
        recordingHUD.setAnnotating(isAnnotating)
        statusMessage = isAnnotating ? "Draw mode — ⌘⇧A to exit" : "Recording…"
    }

    /// Arm the optional auto-stop safety timer for this recording.
    private func scheduleAutoStop() {
        autoStopTask?.cancel()
        let minutes = autoStopMinutes
        guard minutes > 0 else { return }
        autoStopTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Double(minutes) * 60))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.isRecording else { return }
                self.statusMessage = "Auto-stopped after \(minutes) min"
            }
            await self?.stop()
        }
    }

    private func finishRecording(discard: Bool) async {
        guard let stream, let url = pendingRecordingURL else {
            cleanupAfterStream()
            lifecycle = .idle
            return
        }
        statusMessage = "Finishing…"
        // Kill the recording UI the instant Stop is pressed — the mp4 still
        // needs a few seconds to finalize, but the pill/bubble/spotlight
        // lingering is what makes stopping FEEL slow.
        recordingHUD.hide()
        effectsOverlay.stop()
        cameraOverlay.hide()
        annotationOverlay.end()
        isAnnotating = false
        isRecording = false
        TeleprompterController.shared.isScrolling = false
        do {
            try await stream.stopCapture()
        } catch {
            // SCRecordingOutput still owns the authoritative result. It may
            // successfully finalize even if stopping the stream reported an error.
        }
        let outcome = await waitForFinalization()
        cleanupAfterStream()
        lifecycle = .idle

        if discard {
            do {
                if FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                }
                try? FileManager.default.removeItem(at: Self.markersURL(for: url))
                statusMessage = "Discarded"
            } catch {
                statusMessage = "Couldn't discard: \(error.localizedDescription)"
            }
            MainWindow.show()
            return
        }

        switch outcome {
        case .failure(let error):
            statusMessage = "Recording failed: \(error.localizedDescription)"
            try? FileManager.default.removeItem(at: url)
            MainWindow.show()
        case .success:
            do {
                try await validateRecording(at: url)
                saveMarkers(for: url)
                saveClicks(for: url)
                lastRecordingURL = url
                statusMessage = "Saved"
                MainWindow.showVideos()
                if autoPolish, let agent = readyAgent {
                    Task { await aiEditor.polish(url: url, agent: agent) }
                }
            } catch {
                statusMessage = "Recording invalid: \(error.localizedDescription)"
                try? FileManager.default.removeItem(at: url)
                MainWindow.show()
            }
        }
    }

    /// Re-round the live bubble when the shape changes in Settings.
    func cameraShapeChanged() {
        cameraOverlay.applyShape()
    }

    /// Flip the live bubble when the mirror toggle changes.
    func cameraMirrorChanged() {
        cameraOverlay.applyMirror()
    }

    /// Trash-can on the REC pill: stop and throw the file away.
    func cancelRecording() async {
        switch lifecycle {
        case .preparing:
            cancelRequested = true
        case .countdown:
            cancelRequested = true
            CountdownOverlay.cancelCurrent()
        case .awaitingOutput, .recording:
            lifecycle = .cancelling
            cancelRequested = true
            startTimeoutTask?.cancel()
            startContinuation?.resume(throwing: CancellationError())
            startContinuation = nil
            await finishRecording(discard: true)
        case .idle, .stopping, .cancelling:
            return
        }
    }

    /// Tear down everything tied to a live stream — used by both normal stop
    /// and the stream-died-with-error path, so overlays never get stuck.
    private func cleanupAfterStream() {
        autoStopTask?.cancel()
        autoStopTask = nil
        cameraOverlay.hide()
        effectsOverlay.stop()
        annotationOverlay.end()
        isAnnotating = false
        recordingHUD.hide()
        stream = nil
        recordingOutput = nil
        pendingRecordingURL = nil
        captureStarted = false
        activeScreen = nil
        startTimeoutTask?.cancel()
        startTimeoutTask = nil
        startContinuation = nil
        finalizeTimeoutTask?.cancel()
        finalizeTimeoutTask = nil
        finalizeContinuation = nil
        isRecording = false
    }

    private func abandonPreparedRecording() async {
        guard lifecycle != .stopping, lifecycle != .cancelling else { return }
        CountdownOverlay.cancelCurrent()
        let url = pendingRecordingURL
        if captureStarted, stream != nil {
            lifecycle = .cancelling
            await finishRecording(discard: true)
            return
        }
        cleanupAfterStream()
        lifecycle = .idle
        if let url { try? FileManager.default.removeItem(at: url) }
    }

    private func waitForRecordingToStart() async throws {
        if let outputStartError { throw outputStartError }
        if outputStarted { return }
        try await withCheckedThrowingContinuation { continuation in
            startContinuation = continuation
            startTimeoutTask?.cancel()
            startTimeoutTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: .seconds(15))
                } catch {
                    return
                }
                guard let self, self.startContinuation != nil else { return }
                let error = RecordingLifecycleError.startTimedOut
                self.outputStartError = error
                self.startContinuation?.resume(throwing: error)
                self.startContinuation = nil
                self.startTimeoutTask = nil
            }
        }
    }

    private func waitForFinalization() async -> OutputOutcome {
        if let outputOutcome { return outputOutcome }
        return await withCheckedContinuation { continuation in
            finalizeContinuation = continuation
            finalizeTimeoutTask?.cancel()
            finalizeTimeoutTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: .seconds(30))
                } catch {
                    return
                }
                guard let self, self.finalizeContinuation != nil else { return }
                self.resolveFinalization(.failure(RecordingLifecycleError.finalizationTimedOut))
            }
        }
    }

    private func makeRecordingURL() throws -> URL {
        let directory = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LazyStudio", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let suffix = UUID().uuidString.prefix(8)
        return directory.appendingPathComponent("Recording \(formatter.string(from: Date())) \(suffix).mp4")
    }

    private static func displayID(for screen: NSScreen?) -> CGDirectDisplayID {
        guard let number = screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return 0 }
        return CGDirectDisplayID(number.uint32Value)
    }

    private static func captureSize(for source: CGSize) -> (width: Int, height: Int) {
        let limit = CGSize(width: 3840, height: 2160)
        let ratio = min(1, min(limit.width / max(source.width, 1), limit.height / max(source.height, 1)))
        func even(_ value: CGFloat) -> Int { max(2, Int(value.rounded(.down)) & ~1) }
        return (even(source.width * ratio), even(source.height * ratio))
    }

    private enum ValidationError: LocalizedError {
        case empty, noVideo, noDuration
        var errorDescription: String? {
            switch self {
            case .empty: "The output file is empty"
            case .noVideo: "The output has no video track"
            case .noDuration: "The output has no playable duration"
            }
        }
    }

    private enum RecordingLifecycleError: LocalizedError {
        case startTimedOut, finalizationTimedOut

        var errorDescription: String? {
            switch self {
            case .startTimedOut:
                "macOS did not start the recording output in time. Try recording again."
            case .finalizationTimedOut:
                "macOS did not finish saving the recording in time."
            }
        }
    }

    private func validateRecording(at url: URL) async throws {
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        guard (values.fileSize ?? 0) > 0 else { throw ValidationError.empty }
        let asset = AVURLAsset(url: url)
        guard !(try await asset.loadTracks(withMediaType: .video)).isEmpty else { throw ValidationError.noVideo }
        let duration = try await asset.load(.duration)
        let seconds = CMTimeGetSeconds(duration)
        guard seconds.isFinite, seconds > 0 else { throw ValidationError.noDuration }
    }
}

extension RecorderEngine: SCStreamDelegate {
    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in
            guard self.stream === stream else { return }
            if self.outputOutcome == nil {
                self.resolveFinalization(.failure(error))
            }
            if self.lifecycle == .recording {
                self.lifecycle = .stopping
                await self.finishRecording(discard: false)
            }
        }
    }
}

extension RecorderEngine: SCRecordingOutputDelegate {
    nonisolated func recordingOutputDidStartRecording(_ recordingOutput: SCRecordingOutput) {
        Task { @MainActor in
            guard self.recordingOutput === recordingOutput else { return }
            self.outputStarted = true
            self.startTimeoutTask?.cancel()
            self.startTimeoutTask = nil
            self.startContinuation?.resume()
            self.startContinuation = nil
        }
    }

    nonisolated func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        Task { @MainActor in
            guard self.recordingOutput === recordingOutput else { return }
            if !self.outputStarted {
                self.startTimeoutTask?.cancel()
                self.startTimeoutTask = nil
                self.startContinuation?.resume(throwing: CancellationError())
                self.startContinuation = nil
            }
            self.resolveFinalization(.success)
        }
    }

    nonisolated func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        Task { @MainActor in
            guard self.recordingOutput === recordingOutput else { return }
            self.outputStartError = error
            self.startTimeoutTask?.cancel()
            self.startTimeoutTask = nil
            self.startContinuation?.resume(throwing: error)
            self.startContinuation = nil
            self.resolveFinalization(.failure(error))
            if self.lifecycle == .recording {
                self.lifecycle = .stopping
                await self.finishRecording(discard: false)
            }
        }
    }

    private func resolveFinalization(_ outcome: OutputOutcome) {
        guard outputOutcome == nil else { return }
        outputOutcome = outcome
        finalizeTimeoutTask?.cancel()
        finalizeTimeoutTask = nil
        finalizeContinuation?.resume(returning: outcome)
        finalizeContinuation = nil
    }
}
