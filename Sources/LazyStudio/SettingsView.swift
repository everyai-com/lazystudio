import SwiftUI
import ServiceManagement
import AppKit

struct SettingsView: View {
    @EnvironmentObject var recorder: RecorderEngine
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @AppStorage(CameraOverlayController.shapeKey) private var cameraShape = "circle"
    @AppStorage(CameraOverlayController.sizeKey) private var cameraSize = "medium"
    @AppStorage("includeMicrophone") private var savedMicrophone = true
    @AppStorage("includeSystemAudio") private var savedSystemAudio = true
    @AppStorage("showCamera") private var savedCamera = true
    @AppStorage("clickEffects") private var savedClickEffects = true

    var body: some View {
        Form {
            Section("Recording") {
                Text("Changes are saved automatically and apply to the next recording.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Microphone", isOn: microphoneBinding)
                    .accessibilityHint("Includes your voice when microphone access is allowed")
                Toggle("Computer audio", isOn: systemAudioBinding)
                    .accessibilityHint("Includes sound played by your Mac")
                Toggle("Camera bubble", isOn: cameraBinding)
                    .accessibilityHint("Adds your camera to the recording when camera access is allowed")
                if recorder.showCamera {
                    Picker("Bubble Shape", selection: $cameraShape) {
                        Text("Round").tag("circle")
                        Text("Square").tag("square")
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: cameraShape) { _, _ in recorder.cameraShapeChanged() }
                    Picker("Bubble Size", selection: $cameraSize) {
                        Text("Small").tag("small")
                        Text("Medium").tag("medium")
                        Text("Large").tag("large")
                    }
                    .pickerStyle(.segmented)
                    Text("Tip: double-click the bubble while recording to switch shape; drag it anywhere.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Toggle("Highlight cursor and clicks", isOn: clickEffectsBinding)
                if recorder.clickEffects {
                    Text("Clicks are also remembered for one-tap Auto-zoom in the editor.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Picker("Countdown", selection: $recorder.countdownSeconds) {
                    Text("Off").tag(0)
                    Text("3s").tag(3)
                    Text("5s").tag(5)
                    Text("10s").tag(10)
                }
                .pickerStyle(.segmented)
                Picker("Frame rate", selection: $recorder.captureFPS) {
                    Text("30 fps").tag(30)
                    Text("60 fps").tag(60)
                }
                .pickerStyle(.segmented)
                .help("60 fps is smoothest; 30 fps roughly halves the file size.")
                Picker("Auto-stop", selection: $recorder.autoStopMinutes) {
                    Text("No limit").tag(0)
                    Text("5 min").tag(5)
                    Text("10 min").tag(10)
                    Text("15 min").tag(15)
                    Text("30 min").tag(30)
                }
                LabeledContent("Recordings folder") {
                    Text(recorder.recordingsDirectory.path)
                        .textSelection(.enabled)
                        .foregroundStyle(.secondary)
                }
                Button("Open recordings folder") {
                    NSWorkspace.shared.open(recorder.recordingsDirectory)
                }
            }

            Section("AI Polish") {
                Toggle("Auto-polish after recording", isOn: $recorder.autoPolish)
                if recorder.isDetectingAgents {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Looking for Claude Code, Codex, and Gemini…")
                    }
                    .font(.caption)
                } else if recorder.agents.isEmpty {
                    Text("No compatible AI agent was found. Install Claude Code, Codex, or Gemini, then refresh. Your recordings still work without AI polish.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("Refresh AI agents") { recorder.reloadAgents() }
                } else {
                    Picker("Editor brain", selection: $recorder.selectedAgentID) {
                        ForEach(recorder.agents) { agent in
                            Text(agent.displayName).tag(agent.id)
                        }
                    }
                    if let agent = recorder.agents.first(where: {
                        $0.id == recorder.selectedAgentID
                    }) ?? recorder.agents.first {
                        let signedIn = recorder.agentLoggedIn[agent.id]
                        let testing = recorder.testingAgentID == agent.id
                        HStack(alignment: .top, spacing: 8) {
                            if testing {
                                ProgressView().controlSize(.small)
                            } else {
                                Circle()
                                    .fill(signedIn == true ? Color.green
                                          : signedIn == false ? Color.orange : Color.gray)
                                    .frame(width: 8, height: 8)
                                    .padding(.top, 4)
                            }
                            Text(recorder.agentConnectionMessage[agent.id]
                                 ?? "Checking sign-in…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        HStack {
                            Button(testing ? "Testing…" : "Test AI connection") {
                                recorder.testAgentConnection(agent)
                            }
                            .disabled(recorder.testingAgentID != nil || signedIn == false)
                            if signedIn == false {
                                Button("Sign in") {
                                    RecorderEngine.openLogin(for: agent.id)
                                }
                            }
                            Button("Refresh") { recorder.reloadAgents() }
                                .disabled(recorder.testingAgentID != nil)
                        }
                        Text(agent.path)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.tertiary)
                            .textSelection(.enabled)
                    }
                    Text("Transcription uses Apple Speech. The selected agent prepares the edit, including silence cuts, retake removal, and publishing copy.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("General") {
                Toggle("Start at Login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, on in
                        do {
                            if on { try SMAppService.mainApp.register() }
                            else { try SMAppService.mainApp.unregister() }
                        } catch {
                            launchAtLogin = SMAppService.mainApp.status == .enabled
                        }
                    }
                Text("LazyStudio remains available from the menu bar when its main window is closed.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Updates") {
                LabeledContent("Version", value: recorder.updater.currentVersion)
                HStack {
                    Button("Check for Updates") {
                        Task { await recorder.updater.check() }
                    }
                    Text(recorder.updater.status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 500, idealWidth: 540, minHeight: 500, idealHeight: 560)
        .onAppear(perform: applySavedRecordingChoices)
    }

    private var microphoneBinding: Binding<Bool> {
        persistentBinding($savedMicrophone, keyPath: \RecorderEngine.includeMicrophone)
    }

    private var systemAudioBinding: Binding<Bool> {
        persistentBinding($savedSystemAudio, keyPath: \RecorderEngine.includeSystemAudio)
    }

    private var cameraBinding: Binding<Bool> {
        persistentBinding($savedCamera, keyPath: \RecorderEngine.showCamera)
    }

    private var clickEffectsBinding: Binding<Bool> {
        persistentBinding($savedClickEffects, keyPath: \RecorderEngine.clickEffects)
    }

    private func persistentBinding(
        _ storedValue: Binding<Bool>,
        keyPath: ReferenceWritableKeyPath<RecorderEngine, Bool>
    ) -> Binding<Bool> {
        Binding(
            get: { recorder[keyPath: keyPath] },
            set: { newValue in
                recorder[keyPath: keyPath] = newValue
                storedValue.wrappedValue = newValue
            }
        )
    }

    private func applySavedRecordingChoices() {
        recorder.includeMicrophone = savedMicrophone
        recorder.includeSystemAudio = savedSystemAudio
        recorder.showCamera = savedCamera
        recorder.clickEffects = savedClickEffects
    }
}
