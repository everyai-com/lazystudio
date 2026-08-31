import SwiftUI
import AppKit
import AVFoundation

/// Loom-style recorder card: pill rows for sources, one big Start button.
/// The camera bubble floats live (like Loom) so you can position yourself
/// before and during the countdown.
@MainActor
enum MainWindow {
    private static var window: NSWindow?
    static weak var recorder: RecorderEngine?
    private static let delegate = MainWindowDelegate()

    /// Camera preview belongs to the Record screen only.
    static var paneIsRecord = true

    static func show() {
        guard let recorder else { return }
        if paneIsRecord { recorder.updateBubblePreview() }
        if let window { window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return }
        let hosting = NSHostingController(rootView: AppShellView(recorder: recorder))
        let w = NSWindow(contentViewController: hosting)
        w.title = "LazyStudio"
        w.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        w.titlebarAppearsTransparent = true
        // Light VEED editing surface, stable in either system appearance.
        w.appearance = NSAppearance(named: .aqua)
        w.setContentSize(NSSize(width: 980, height: 640))
        w.minSize = NSSize(width: 720, height: 520)
        w.isReleasedWhenClosed = false
        w.delegate = delegate
        w.center()
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window = w
    }

    static func hide() {
        window?.orderOut(nil)
    }

    /// Open the window on My Videos (used right after a recording stops).
    static func showVideos() {
        show()
        NotificationCenter.default.post(name: .lsShowVideos, object: nil)
    }
}

extension Notification.Name {
    static let lsShowVideos = Notification.Name("lazystudio.showVideos")
    static let lsAdoptSession = Notification.Name("lazystudio.adoptSession")
    /// Jump to the AI Edit chat with a specific video (object = URL).
    static let lsOpenChat = Notification.Name("lazystudio.openChat")
}

/// Closing the panel turns off the camera preview (unless recording) —
/// no phantom green light, no idle CPU.
private final class MainWindowDelegate: NSObject, NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        guard let recorder = MainWindow.recorder, !recorder.isRecording else { return }
        recorder.hideBubblePreview()
    }
}

/// AI Edit pane: chat editor (Lovable-style) with a Batch mode tab.
private struct AIEditPane: View {
    let recorder: RecorderEngine
    @State private var mode = "chat"

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $mode) {
                Text("Chat").tag("chat")
                Text("Batch").tag("batch")
            }
            .pickerStyle(.segmented)
            .frame(width: 200)
            .padding(.top, 10)
            if mode == "chat" {
                ChatEditorView(recorder: recorder)
            } else {
                BatchEditView(recorder: recorder)
            }
        }
        .studioStage()
    }
}

/// Full app shell: sidebar navigation like Loom's desktop app.
private struct AppShellView: View {
    let recorder: RecorderEngine
    @State private var pane: Pane = .record

    enum Pane: String, CaseIterable, Identifiable {
        case record = "Record"
        case videos = "My Videos"
        case edit = "AI Edit"
        var id: String { rawValue }
        var icon: String {
            switch self {
            case .record: "record.circle.fill"
            case .videos: "film.stack.fill"
            case .edit: "scissors"
            }
        }
    }

    var body: some View {
        NavigationSplitView {
            List(Pane.allCases, selection: $pane) { p in
                Label {
                    Text(p.rawValue)
                } icon: {
                    Image(systemName: p.icon)
                        .foregroundStyle(pane == p ? Theme.accent : Color.secondary)
                }
                .tag(p)
                .accessibilityLabel("\(p.rawValue) workspace")
            }
            .safeAreaInset(edge: .top) {
                HStack(spacing: 8) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Theme.brandGradient)
                            .frame(width: 30, height: 30)
                        Image(systemName: "video.fill")
                            .font(.footnote)
                            .foregroundStyle(.white)
                    }
                    Text("LazyStudio")
                        .font(.headline)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            }
            .onChange(of: pane) { _, p in
                // Camera on only while you're on the Record screen.
                MainWindow.paneIsRecord = p == .record
                if p == .record { recorder.updateBubblePreview() }
                else { recorder.hideBubblePreview() }
            }
            .navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 230)
            .listStyle(.sidebar)
            .onReceive(NotificationCenter.default.publisher(for: .lsShowVideos)) { _ in
                pane = .videos
            }
            .onReceive(NotificationCenter.default.publisher(for: .lsOpenChat)) { _ in
                pane = .edit
            }
            .accessibilityLabel("LazyStudio navigation")
        } detail: {
            let _ = pane
            switch pane {
            case .record:
                MainView(recorder: recorder)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .videos:
                LibraryView(recorder: recorder)
            case .edit:
                AIEditPane(recorder: recorder)
            }
        }
    }
}

private struct MainView: View {
    @ObservedObject var recorder: RecorderEngine
    @ObservedObject var editor: AIEditor
    @Environment(\.openSettings) private var openSettings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(CameraOverlayController.mirrorKey) private var mirrorCamera = true
    @AppStorage("includeMicrophone") private var savedMicrophone = true
    @AppStorage("includeSystemAudio") private var savedSystemAudio = true
    @AppStorage("showCamera") private var savedCamera = true
    @AppStorage("clickEffects") private var savedClickEffects = true

    init(recorder: RecorderEngine) {
        self.recorder = recorder
        self.editor = recorder.aiEditor
    }

    var body: some View {
        ZStack {
            ScrollView {
                VStack(spacing: 16) {
                    VStack(spacing: 5) {
                    ZStack {
                        Circle()
                            .fill(Theme.brandGradient)
                            .frame(width: 54, height: 54)
                            .shadow(color: Theme.accent.opacity(0.5), radius: 12, y: 4)
                        Image(systemName: "video.fill")
                            .font(.title2)
                            .foregroundStyle(.white)
                    }
                    Text("Ready to record")
                        .font(.title2.weight(.semibold))
                    Text("Your primary display will be captured. Choose the inputs you want included.")
                        .font(.callout)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: 380)
                }
                .padding(.bottom, 6)

                    VStack(spacing: 8) {
                    sourceRow("display", "Screen", detail: selectedScreenSummary, nil)
                    sourceRow("video.fill", "Camera bubble", detail: "Optional", settingBinding($recorder.showCamera, storage: $savedCamera))
                    sourceRow("mic.fill", "Microphone", detail: "Optional", settingBinding($recorder.includeMicrophone, storage: $savedMicrophone))
                    sourceRow("speaker.wave.2.fill", "Computer audio", detail: "Optional", settingBinding($recorder.includeSystemAudio, storage: $savedSystemAudio))
                    sourceRow("cursorarrow.rays", "Click highlights", detail: "Optional", settingBinding($recorder.clickEffects, storage: $savedClickEffects))
                    if recorder.showCamera {
                        sourceRow("arrow.left.arrow.right", "Mirror camera", detail: "Preview only", $mirrorCamera)
                    }
                    areaRow
                    prompterRow
                }

                Button {
                    Task { await recorder.start() }
                } label: {
                    Label("Start Recording", systemImage: "record.circle.fill")
                }
                .buttonStyle(RecordButtonStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(editor.isPolishing || recorder.isRecording)
                .padding(.top, 8)
                .accessibilityHint("Starts recording your primary display after a short countdown")

                // Status / polish progress
                if editor.isPolishing {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(editor.stage)
                    }
                    .font(.callout)
                } else if !recorder.statusMessage.isEmpty,
                          !["Ready", "Saved"].contains(recorder.statusMessage) {
                    Text(recorder.statusMessage)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
                .padding(24)
                .frame(maxWidth: 480)
            .lsCard(radius: 22)
            .overlay(alignment: .topTrailing) {
                Button { openSettings() } label: {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .padding(12)
                .accessibilityLabel("Open recording settings")
                .accessibilityHint("Changes are saved automatically")
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 32)
            }
        }
        .studioStage()
        .onAppear {
            recorder.includeMicrophone = savedMicrophone
            recorder.includeSystemAudio = savedSystemAudio
            recorder.showCamera = savedCamera
            recorder.clickEffects = savedClickEffects
            recorder.updateBubblePreview()
        }
        .onChange(of: recorder.showCamera) { _, _ in
            recorder.updateBubblePreview()
        }
        .onChange(of: mirrorCamera) { _, _ in
            recorder.cameraMirrorChanged()
        }
    }

    /// Full-screen vs. a dragged-out area (Screenity-style region capture).
    private var areaRow: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle().fill(Theme.accent.opacity(0.15)).frame(width: 28, height: 28)
                Image(systemName: "viewfinder")
                    .font(.caption).foregroundStyle(Theme.accent)
            }
            Text(recorder.captureRegion == nil ? "Full screen" : "Selected area")
                .font(.callout.weight(.medium))
            if let region = recorder.captureRegion {
                Text("\(Int(region.rect.width))×\(Int(region.rect.height))")
                    .font(.caption).foregroundStyle(.tertiary)
            }
            Spacer()
            if recorder.captureRegion == nil {
                Button("Choose area…") { Task { await recorder.selectArea() } }
                    .controlSize(.small)
                    .disabled(recorder.isRecording)
            } else {
                Button("Full screen") { recorder.clearRegion() }
                    .controlSize(.small)
                    .disabled(recorder.isRecording)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Recording area")
    }

    /// Teleprompter: floating script that only you can see (never recorded).
    private var prompterRow: some View {
        Button {
            TeleprompterController.shared.toggle()
        } label: {
            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(Theme.accent.opacity(0.15))
                        .frame(width: 28, height: 28)
                    Image(systemName: "text.viewfinder")
                        .font(.caption)
                        .foregroundStyle(Theme.accent)
                }
                Text("Teleprompter")
                    .font(.callout.weight(.medium))
                Spacer()
                Text("invisible to viewers")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(PressableStyle())
        .accessibilityLabel("Toggle teleprompter")
        .accessibilityHint("Shows a script overlay that is excluded from the recording")
    }

    /// Loom-style pill row. Pass nil binding for a fixed label row.
    private func sourceRow(_ icon: String, _ name: String, detail: String, _ on: Binding<Bool>?) -> some View {
        let active = on?.wrappedValue ?? true
        return HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(active ? Theme.accent.opacity(0.15) : Color.gray.opacity(0.12))
                    .frame(width: 28, height: 28)
                Image(systemName: icon)
                    .font(.caption)
                    .foregroundStyle(active ? Theme.accent : .secondary)
            }
            Text(name)
                .font(.callout.weight(.medium))
                .foregroundStyle(active ? .primary : .secondary)
            if !detail.isEmpty {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Spacer()
            if let on {
                Toggle("", isOn: on)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
                    .tint(Theme.accent)
                    .accessibilityLabel("Include \(name)")
                    .accessibilityHint(detail.isEmpty ? "Changes are saved automatically" : "\(detail). Changes are saved automatically")
            } else {
                Image(systemName: "checkmark")
                    .font(.caption.bold())
                    .foregroundStyle(Theme.accent)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
        .animation(reduceMotion ? nil : .lsSnappy(0.15), value: active)
        .accessibilityElement(children: .contain)
    }

    private var selectedScreenSummary: String {
        NSScreen.main?.localizedName ?? "Primary display"
    }

    private func settingBinding(_ value: Binding<Bool>, storage: Binding<Bool>) -> Binding<Bool> {
        Binding(
            get: { value.wrappedValue },
            set: { newValue in
                value.wrappedValue = newValue
                storage.wrappedValue = newValue
            }
        )
    }
}
