import SwiftUI
import AppKit

/// The menu bar is the fast path: begin a recording or open the fuller studio.
struct MenuView: View {
    @EnvironmentObject var recorder: RecorderEngine
    @Environment(\.openSettings) private var openSettings
    @AppStorage("includeMicrophone") private var savedMicrophone = true
    @AppStorage("includeSystemAudio") private var savedSystemAudio = true
    @AppStorage("showCamera") private var savedCamera = true
    @AppStorage("clickEffects") private var savedClickEffects = true

    private var screenPermissionGranted: Bool { CGPreflightScreenCaptureAccess() }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 9) {
                Image(systemName: "video.fill")
                    .foregroundStyle(Theme.accent)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text("LazyStudio")
                        .font(.headline)
                    Text(recorder.isRecording ? "Recording in progress" : "Screen recorder")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            if !screenPermissionGranted {
                permissionRecovery
            }

            Button {
                prepareRecorder()
                Task {
                    if recorder.isRecording {
                        await recorder.stop()
                    } else {
                        await recorder.start()
                    }
                }
            } label: {
                Label(
                    recorder.isRecording ? "Stop recording" : "Start recording",
                    systemImage: recorder.isRecording ? "stop.fill" : "record.circle.fill"
                )
                .font(.headline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            }
            .buttonStyle(.borderedProminent)
            .tint(recorder.isRecording ? Theme.coral : Theme.accentDeep)
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(recorder.aiEditor.isPolishing || (!screenPermissionGranted && !recorder.isRecording))
            .accessibilityHint(recorder.isRecording ? "Finishes and saves the current recording" : "Records your primary display after a short countdown")

            if recorder.aiEditor.isPolishing {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(recorder.aiEditor.stage)
                }
                .font(.callout)
            } else if !recorder.statusMessage.isEmpty, recorder.statusMessage != "Ready" {
                Text(recorder.statusMessage)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Divider()

            Button {
                MainWindow.show()
            } label: {
                Label("Open Studio", systemImage: "rectangle.inset.filled")
            }
            .accessibilityHint("Opens recording setup and editing tools")

            Button {
                MainWindow.showVideos()
            } label: {
                Label("My Videos", systemImage: "film.stack")
            }
            .accessibilityHint("Opens your recorded videos")

            if let url = recorder.lastRecordingURL {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } label: {
                    Label("Show last recording in Finder", systemImage: "folder")
                }
                .accessibilityHint("Reveals the most recently saved video")
            }

            if let agent = recorder.readyAgent, !recorder.aiEditor.isPolishing,
               let url = recorder.lastRecordingURL {
                Button {
                    Task { await recorder.aiEditor.polish(url: url, agent: agent) }
                } label: {
                    Label("Polish last recording", systemImage: "wand.and.stars")
                }
                .accessibilityHint("Uses \(agent.displayName) to prepare an edit")
            }

            aiStatus

            if let version = recorder.updater.updateAvailable {
                Button {
                    Task { await recorder.updater.installUpdate() }
                } label: {
                    Label(
                        recorder.updater.isWorking ? recorder.updater.status : "Install update \(version)",
                        systemImage: "arrow.down.circle.fill"
                    )
                }
                .disabled(recorder.updater.isWorking)
            }

            Divider()

            HStack {
                Button { openSettings() } label: {
                    Image(systemName: "gearshape")
                }
                .accessibilityLabel("Open settings")
                .accessibilityHint("Changes are saved automatically")

                Spacer()

                Button { NSApp.terminate(nil) } label: {
                    Label("Quit LazyStudio", systemImage: "power")
                }
                .accessibilityHint("Stops the app after any active recording is handled")
            }
        }
        .buttonStyle(.borderless)
        .padding(14)
        .frame(width: 290)
        .onAppear(perform: prepareRecorder)
    }

    private var permissionRecovery: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Theme.accent)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("Screen Recording access is required")
                    .font(.callout.weight(.semibold))
                Text("Allow it in System Settings, then reopen LazyStudio if macOS asks.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Review permissions") {
                    WelcomeWindow.show()
                }
                .font(.caption.weight(.medium))
            }
        }
        .padding(10)
        .background(Theme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var aiStatus: some View {
        HStack(spacing: 6) {
            Image(systemName: "sparkles")
                .foregroundStyle(recorder.agents.isEmpty ? .secondary : Theme.accent)
                .accessibilityHidden(true)
            if let agent = recorder.activeAgent {
                Text("Auto-polish: \(agent.displayName)")
            } else {
                Text("AI polish is unavailable")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if !recorder.agents.isEmpty {
                Toggle("Auto-polish", isOn: $recorder.autoPolish)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
                    .accessibilityLabel("Auto-polish after recording")
            }
        }
        .font(.caption)
        .accessibilityElement(children: .contain)
    }

    private func prepareRecorder() {
        recorder.includeMicrophone = savedMicrophone
        recorder.includeSystemAudio = savedSystemAudio
        recorder.showCamera = savedCamera
        recorder.clickEffects = savedClickEffects
    }
}
