import SwiftUI
import AppKit
import Combine
import Darwin

@main
struct LazyStudioApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var recorder = RecorderEngine()

    var body: some Scene {
        MenuBarExtra {
            MenuView()
                .environmentObject(recorder)
                // AppKit owns termination/reopen callbacks while SwiftUI owns
                // the engine. Connect them as soon as either scene is built.
                .onAppear { appDelegate.attach(recorder) }
        } label: {
            Image(systemName: recorder.isRecording ? "record.circle.fill" : "record.circle")
                .symbolRenderingMode(.hierarchical)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView()
                .environmentObject(recorder)
                .onAppear { appDelegate.attach(recorder) }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private weak var recorder: RecorderEngine?
    private var statusObservation: AnyCancellable?
    private var lastPresentedRecording: URL?
    private var isReplyingToTermination = false

    /// SwiftUI constructs `RecorderEngine`; AppKit needs this reference for
    /// safe quit handling and to present the completion window.
    @MainActor
    func attach(_ recorder: RecorderEngine) {
        guard self.recorder !== recorder else { return }
        self.recorder = recorder
        statusObservation?.cancel()
        statusObservation = recorder.$statusMessage
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self, weak recorder] status in
                guard status == "Saved", let recorder else { return }
                self?.presentResultIfNeeded(for: recorder)
            }
    }

    @MainActor
    private func presentResultIfNeeded(for recorder: RecorderEngine) {
        guard let url = recorder.lastRecordingURL,
              FileManager.default.fileExists(atPath: url.path),
              lastPresentedRecording?.standardizedFileURL != url.standardizedFileURL
        else { return }
        lastPresentedRecording = url
        ResultWindow.show(url: url, recorder: recorder)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Headless caption test: `LazyStudio --test-captions <video>` runs the
        // real transcribe → burn → export pipeline and quits. Dev-only.
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "--test-captions") {
            NSApp.setActivationPolicy(.prohibited)
            guard args.count > i + 1 else {
                fputs("Usage: LazyStudio --test-captions <video>\n", stderr)
                exit(64)
            }
            let url = URL(fileURLWithPath: args[i + 1])
            guard FileManager.default.isReadableFile(atPath: url.path) else {
                fputs("TEST FAILED: video is not readable: \(url.path)\n", stderr)
                exit(66)
            }
            Task { @MainActor in
                let session = EditSession(url: url)
                await session.load()
                if let error = session.loadError {
                    print("TEST FAILED: couldn't load video: \(error)")
                    exit(1)
                }
                var waited = 0
                while session.isTranscribing || session.transcript.isEmpty {
                    try? await Task.sleep(for: .milliseconds(200))
                    waited += 1
                    if let error = session.transcriptionError {
                        print("TEST FAILED: transcription: \(error)")
                        exit(1)
                    }
                    if waited > 600 { print("TEST FAILED: transcript timeout"); exit(1) }
                }
                print("TEST transcript words: \(session.transcript.count)")
                do {
                    let out = try await session.export(burnCaptions: true, social: true)
                    guard FileManager.default.fileExists(atPath: out.path) else {
                        print("TEST FAILED: export reported success but no file was written")
                        exit(1)
                    }
                    print("TEST exported: \(out.path)")
                } catch {
                    print("TEST FAILED: \(error)")
                    exit(1)
                }
                exit(0)
            }
            return
        }
        // End-to-end AI diagnostic: login → CLI request → authenticated MCP
        // tool call. Useful for release smoke tests and support without opening
        // or modifying a recording.
        if let i = args.firstIndex(of: "--test-ai-connection") {
            NSApp.setActivationPolicy(.prohibited)
            guard args.count > i + 1 else {
                fputs("Usage: LazyStudio --test-ai-connection <claude|codex|gemini>\n", stderr)
                exit(64)
            }
            let requestedID = args[i + 1]
            Task { @MainActor in
                let recorder = MainWindow.recorder ?? RecorderEngine()
                let agents = await Task.detached(priority: .utility) {
                    AgentCLI.detectAll()
                }.value
                guard let agent = agents.first(where: { $0.id == requestedID }) else {
                    print("TEST FAILED: \(requestedID) is not installed")
                    exit(69)
                }
                do {
                    try await recorder.verifyAgentConnection(agent)
                    print("TEST AI CONNECTION OK: \(agent.displayName)")
                    exit(0)
                } catch {
                    print("TEST FAILED: \(error.localizedDescription)")
                    exit(1)
                }
            }
            return
        }
        // Only one copy at a time — relaunching just pings the running one.
        if let bundleIdentifier = Bundle.main.bundleIdentifier, !bundleIdentifier.isEmpty {
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
                .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
            if let runningCopy = others.first {
                // A second launch should feel like a Dock click, never like a
                // silently failed command. Hand focus to the existing instance.
                runningCopy.unhide()
                runningCopy.activate()
                NSApp.terminate(nil)
                return
            }
        }
        // Real app: Dock icon + menu bar ⏺, so it's always findable.
        NSApp.setActivationPolicy(.regular)
        // Recorder is created by the SwiftUI scene; open the home window
        // on the next runloop tick once it exists.
        DispatchQueue.main.async {
            if WelcomeWindow.allPermissionsGranted {
                MainWindow.show()
            } else {
                WelcomeWindow.showIfNeeded()
            }
        }
    }

    // Closing the window must not quit the app — it lives in the Dock
    // and menu bar until you actually hit Quit.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// ScreenCaptureKit needs a moment to flush its movie atomically. Quitting
    /// immediately here can leave a zero-byte or unplayable recording behind.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isReplyingToTermination, let recorder, recorder.isRecording else {
            return .terminateNow
        }
        isReplyingToTermination = true
        Task { @MainActor [weak self, weak recorder] in
            await recorder?.stop()
            self?.isReplyingToTermination = false
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    // Clicking the Dock icon brings up the home window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        MainWindow.show()
        return true
    }
}
