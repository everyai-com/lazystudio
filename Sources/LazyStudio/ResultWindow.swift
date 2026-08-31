import SwiftUI
import AVKit

/// SwiftUI's VideoPlayer (AVKit_SwiftUI) crashes at metadata setup in
/// SwiftPM-built apps — wrap AppKit's AVPlayerView instead.
struct PlayerView: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let v = AVPlayerView()
        v.player = player
        v.controlsStyle = .inline
        v.showsFullScreenToggleButton = true
        return v
    }
    func updateNSView(_ v: AVPlayerView, context: Context) {
        if v.player !== player { v.player = player }
    }
}

/// Pops up the moment a recording stops: watch it, one-click AI clean-up,
/// find the file. Simple enough for a 10-year-old — no Finder digging.
@MainActor
enum ResultWindow {
    private static var window: NSWindow?
    private static let delegate = ResultWindowDelegate()

    static func show(url: URL, recorder: RecorderEngine) {
        close()
        let hosting = NSHostingController(
            rootView: ResultView(url: url, recorder: recorder)
        )
        let w = NSWindow(contentViewController: hosting)
        w.title = "Your video is ready! 🎉"
        w.styleMask = [.titled, .closable, .miniaturizable]
        w.isReleasedWhenClosed = false
        w.delegate = delegate
        w.minSize = NSSize(width: 520, height: 410)
        w.setContentSize(NSSize(width: 620, height: 500))
        w.center()
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window = w
    }

    static func close() {
        window?.contentViewController = nil
        window?.close()
        window = nil
    }

    fileprivate static func didClose(_ closingWindow: NSWindow) {
        guard window === closingWindow else { return }
        window = nil
    }
}

private final class ResultWindowDelegate: NSObject, NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        ResultWindow.didClose(window)
    }
}

private struct ResultView: View {
    let url: URL
    @ObservedObject var recorder: RecorderEngine
    @ObservedObject var editor: AIEditor
    @State private var player: AVPlayer

    init(url: URL, recorder: RecorderEngine) {
        self.url = url
        self.recorder = recorder
        self.editor = recorder.aiEditor
        _player = State(initialValue: AVPlayer(url: url))
    }

    @State private var isPolishingThisRecording = false

    /// `AIEditor` is shared by the whole app. Only adopt its output when it
    /// is the deterministic sibling generated from *this* source; otherwise a
    /// batch/edit job could replace this recording's preview or Finder target.
    private var polishedURL: URL? {
        guard let output = editor.lastPolishedURL,
              output.standardizedFileURL == expectedPolishedURL.standardizedFileURL
        else { return nil }
        return output
    }

    private var expectedPolishedURL: URL {
        url.deletingPathExtension().appendingPathExtension("polished.mp4")
    }

    private var showingPolished: Bool { polishedURL != nil }

    var body: some View {
        VStack(spacing: 14) {
            PlayerView(player: player)
                .aspectRatio(16 / 9, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 12))

            if isPolishingThisRecording {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(editor.stage.isEmpty ? "Polishing your recording…" : editor.stage)
                        .font(.title3)
                }
                .padding(.vertical, 6)
            } else if showingPolished {
                VStack(spacing: 4) {
                    Text("✨ All cleaned up!")
                        .font(.title3.bold())
                    if !editor.lastTitle.isEmpty {
                        Text(editor.lastTitle)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            HStack(spacing: 12) {
                if !showingPolished, !isPolishingThisRecording {
                    Button {
                        guard let agent = recorder.readyAgent else { return }
                        isPolishingThisRecording = true
                        Task {
                            await editor.polish(url: url, agent: agent)
                            isPolishingThisRecording = false
                        }
                    } label: {
                        Label("Make it awesome", systemImage: "wand.and.stars")
                            .font(.title3.bold())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accent)
                    .disabled(recorder.readyAgent == nil)
                    .help(recorder.readyAgent == nil
                          ? "Install and sign in to Claude Code, Codex, or Gemini first"
                          : "AI removes silences and mistakes for you")
                }

                Button {
                    NSWorkspace.shared.activateFileViewerSelecting(
                        [polishedURL ?? url]
                    )
                } label: {
                    Label("Show my video", systemImage: "folder")
                        .padding(.vertical, 6)
                }
                .controlSize(.large)

                Button {
                    ResultWindow.close()
                    MainWindow.show()
                } label: {
                    Text("Done")
                        .padding(.vertical, 6)
                }
                .controlSize(.large)
            }

            if recorder.agents.isEmpty {
                Text("Want magic clean-up? Ask a grown-up to install Claude Code or Codex 🙂")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(18)
        .frame(width: 560)
        .onChange(of: editor.lastPolishedURL) { _, polished in
            if let polished,
               polished.standardizedFileURL == expectedPolishedURL.standardizedFileURL {
                player.pause()
                player = AVPlayer(url: polished)
                player.play()
            }
        }
        .onAppear { player.play() }
        .onDisappear {
            player.pause()
            player.replaceCurrentItem(with: nil)
        }
    }
}
