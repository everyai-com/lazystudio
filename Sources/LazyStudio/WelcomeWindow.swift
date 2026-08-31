import SwiftUI
import AVFoundation
import Speech
import AppKit

/// The first-run window explains the one permission required to record and
/// offers optional enhancements without blocking the user from the studio.
@MainActor
enum WelcomeWindow {
    private static var window: NSWindow?
    /// Set by RecorderEngine so "Start recording" actually records.
    static var onRecord: (() -> Void)?

    /// Screen Recording is the only permission that blocks a screen recording.
    /// Camera, microphone, and Speech can be enabled later in Settings.
    static var allPermissionsGranted: Bool {
        CGPreflightScreenCaptureAccess()
    }

    static func showIfNeeded() {
        guard !allPermissionsGranted || !UserDefaults.standard.bool(forKey: "welcomed") else { return }
        show()
    }

    static func show() {
        if let window { window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return }
        let hosting = NSHostingController(rootView: WelcomeView())
        let w = NSWindow(contentViewController: hosting)
        w.title = "Welcome to LazyStudio"
        w.styleMask = [.titled, .closable, .fullSizeContentView]
        w.titlebarAppearsTransparent = true
        w.setContentSize(NSSize(width: 500, height: 560))
        w.minSize = NSSize(width: 440, height: 500)
        w.center()
        w.isReleasedWhenClosed = false
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window = w
        UserDefaults.standard.set(true, forKey: "welcomed")
    }

    static func close() {
        window?.close()
        window = nil
    }
}

private struct WelcomeView: View {
    @State private var screenOK = CGPreflightScreenCaptureAccess()
    @State private var cameraStatus = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var microphoneStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    @State private var speechStatus = SFSpeechRecognizer.authorizationStatus()

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Image(systemName: "video.badge.checkmark")
                    .font(.system(size: 44, weight: .medium))
                    .foregroundStyle(Theme.accent)
                    .accessibilityHidden(true)

                VStack(spacing: 7) {
                    Text("Set up LazyStudio")
                        .font(.title2.weight(.semibold))
                    Text("Screen Recording is required. Camera, microphone, and transcription are optional and can be changed any time.")
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: 440)
                }

                VStack(spacing: 2) {
                    permissionRow(
                        title: "Screen Recording",
                        detail: "Required to capture your display",
                        state: screenOK ? .granted : .required,
                        actionTitle: screenOK ? nil : "Allow"
                    ) {
                        requestScreenAccess()
                    }

                    permissionRow(
                        title: "Camera",
                        detail: "Optional camera bubble",
                        state: permissionState(cameraStatus),
                        actionTitle: actionTitle(for: cameraStatus)
                    ) {
                        requestCameraAccess()
                    }

                    permissionRow(
                        title: "Microphone",
                        detail: "Optional voice narration",
                        state: permissionState(microphoneStatus),
                        actionTitle: actionTitle(for: microphoneStatus)
                    ) {
                        requestMicrophoneAccess()
                    }

                    permissionRow(
                        title: "Speech recognition",
                        detail: "Optional on-device transcription for edits",
                        state: speechState,
                        actionTitle: speechActionTitle
                    ) {
                        requestSpeechAccess()
                    }
                }
                .padding(8)
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 14))

                if !screenOK {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "info.circle.fill")
                            .foregroundStyle(Theme.accent)
                            .accessibilityHidden(true)
                        Text("After enabling Screen Recording, macOS may require you to quit and reopen LazyStudio before capture is available.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 4)
                    .accessibilityLabel("Screen Recording help. After enabling permission, macOS may require you to quit and reopen LazyStudio.")
                }

                Button {
                    WelcomeWindow.close()
                    WelcomeWindow.onRecord?()
                } label: {
                    Label("Start recording", systemImage: "record.circle.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.coral)
                .controlSize(.large)
                .disabled(!screenOK)
                .accessibilityHint(screenOK ? "Records your primary display after a short countdown" : "Allow Screen Recording first")

                HStack(spacing: 16) {
                    Button("Refresh permission status") { refreshPermissions() }
                    Button("Open Studio") {
                        WelcomeWindow.close()
                        MainWindow.show()
                    }
                }
                .font(.callout)
            }
            .padding(28)
            .frame(maxWidth: 560)
        }
        .studioStage()
        .onAppear(perform: refreshPermissions)
    }

    private enum PermissionState: Equatable {
        case granted, required, optional, denied

        var icon: String {
            switch self {
            case .granted: "checkmark.circle.fill"
            case .required: "exclamationmark.circle.fill"
            case .optional: "circle"
            case .denied: "xmark.circle.fill"
            }
        }

        var color: Color {
            switch self {
            case .granted: .green
            case .required: Theme.accent
            case .optional: .secondary
            case .denied: .red
            }
        }

        var accessibilityDescription: String {
            switch self {
            case .granted: "Allowed"
            case .required: "Required"
            case .optional: "Optional"
            case .denied: "Not allowed"
            }
        }
    }

    private func permissionRow(
        title: String,
        detail: String,
        state: PermissionState,
        actionTitle: String?,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: state.icon)
                .foregroundStyle(state.color)
                .font(.title3)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.callout.weight(.medium))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if let actionTitle {
                Button(actionTitle, action: action)
                    .controlSize(.small)
                    .accessibilityLabel("\(actionTitle) \(title) permission")
                    .accessibilityHint("\(detail). \(state == .denied ? "Opens System Settings." : "")")
            } else {
                Text(state.accessibilityDescription)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(state.color)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .accessibilityElement(children: .contain)
    }

    private var speechState: PermissionState {
        switch speechStatus {
        case .authorized: .granted
        case .denied, .restricted: .denied
        default: .optional
        }
    }

    private var speechActionTitle: String? {
        speechStatus == .authorized ? nil : (speechStatus == .notDetermined ? "Allow" : "Open Settings")
    }

    private func permissionState(_ status: AVAuthorizationStatus) -> PermissionState {
        switch status {
        case .authorized: .granted
        case .denied, .restricted: .denied
        default: .optional
        }
    }

    private func actionTitle(for status: AVAuthorizationStatus) -> String? {
        status == .authorized ? nil : (status == .notDetermined ? "Allow" : "Open Settings")
    }

    private func refreshPermissions() {
        screenOK = CGPreflightScreenCaptureAccess()
        cameraStatus = AVCaptureDevice.authorizationStatus(for: .video)
        microphoneStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        speechStatus = SFSpeechRecognizer.authorizationStatus()
    }

    private func requestScreenAccess() {
        guard !CGPreflightScreenCaptureAccess() else { return }
        _ = CGRequestScreenCaptureAccess()
        openPrivacyPane("Privacy_ScreenCapture")
    }

    private func requestCameraAccess() {
        if cameraStatus == .notDetermined {
            AVCaptureDevice.requestAccess(for: .video) { _ in
                Task { @MainActor in refreshPermissions() }
            }
        } else {
            openPrivacyPane("Privacy_Camera")
        }
    }

    private func requestMicrophoneAccess() {
        if microphoneStatus == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                Task { @MainActor in refreshPermissions() }
            }
        } else {
            openPrivacyPane("Privacy_Microphone")
        }
    }

    private func requestSpeechAccess() {
        if speechStatus == .notDetermined {
            SFSpeechRecognizer.requestAuthorization { _ in
                Task { @MainActor in refreshPermissions() }
            }
        } else {
            openPrivacyPane("Privacy_SpeechRecognition")
        }
    }

    private func openPrivacyPane(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }
}
