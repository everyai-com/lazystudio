import AppKit
import AVFoundation

/// Floating, borderless, always-on-top camera bubble (Loom / Screen Studio
/// style) that gets baked into the screen recording.
///  • round or rounded-square — double-click the bubble to switch live
///  • three sizes, set in Settings
///  • draggable; remembers where you left it
@MainActor
final class CameraOverlayController: NSObject {
    static let shapeKey = "cameraShape"   // "circle" | "square"
    static let sizeKey = "cameraSize"     // "small" | "medium" | "large"
    private static let originKey = "cameraOrigin"

    private var window: NSPanel?
    private var container: BubbleView?
    /// Shared so the home window's live preview and the recording bubble
    /// show the same camera without fighting over the device.
    static let session = AVCaptureSession()
    private var session: AVCaptureSession { Self.session }
    private static let sessionQueue = DispatchQueue(label: "com.lazystudio.camera-session", qos: .userInitiated)

    /// Configure + start the shared camera (used by the home-window preview).
    static func warmUp() {
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized,
              !session.isRunning else { return }
        nonisolated(unsafe) let s = session
        sessionQueue.async {
            s.beginConfiguration()
            s.sessionPreset = .hd1280x720
            if s.inputs.isEmpty,
               let device = AVCaptureDevice.default(for: .video),
               let input = try? AVCaptureDeviceInput(device: device),
               s.canAddInput(input) {
                s.addInput(input)
            }
            s.commitConfiguration()
            if !s.isRunning { s.startRunning() }
        }
    }

    /// Reports problems (denied permission, no camera) so they surface
    /// in the menu instead of the bubble just silently not appearing.
    var onProblem: (@MainActor @Sendable (String) -> Void)?

    static var bubbleSize: CGFloat {
        switch UserDefaults.standard.string(forKey: sizeKey) ?? "medium" {
        case "small": 160
        case "large": 300
        default: 220
        }
    }

    static var isCircle: Bool {
        (UserDefaults.standard.string(forKey: shapeKey) ?? "circle") == "circle"
    }

    static let mirrorKey = "cameraMirror"
    /// Mirrored (selfie-style) by default — what people expect from Loom.
    static var isMirrored: Bool {
        UserDefaults.standard.object(forKey: mirrorKey) as? Bool ?? true
    }

    private var previewLayer: AVCaptureVideoPreviewLayer?
    /// Observers that keep the camera alive when macOS interrupts it under
    /// recording load (the "camera freezes but audio is fine" bug).
    private var sessionObservers: [NSObjectProtocol] = []

    /// macOS interrupts the AVCaptureSession under CPU/thermal pressure — which
    /// is exactly when we're recording. Without this, the bubble freezes on its
    /// last frame for the rest of the take. Re-arm and restart on the session
    /// queue so it recovers on its own.
    private func installSessionRecovery() {
        removeSessionRecovery()
        let center = NotificationCenter.default
        nonisolated(unsafe) let s = session
        nonisolated(unsafe) let queue = Self.sessionQueue
        let restart: @Sendable (Notification) -> Void = { _ in
            queue.async {
                if !s.isRunning { s.startRunning() }
            }
        }
        sessionObservers = [
            center.addObserver(forName: .AVCaptureSessionRuntimeError,
                               object: session, queue: nil, using: restart),
            center.addObserver(forName: .AVCaptureSessionInterruptionEnded,
                               object: session, queue: nil, using: restart),
            // Some interruptions (e.g. another app grabbing the device) end
            // silently; a wasInterrupted followed by our own poll covers them.
            center.addObserver(forName: .AVCaptureSessionWasInterrupted,
                               object: session, queue: nil, using: restart),
        ]
    }

    private func removeSessionRecovery() {
        for token in sessionObservers { NotificationCenter.default.removeObserver(token) }
        sessionObservers = []
    }

    /// Lock the camera to a steady 30 fps range. Setting only a *min* frame
    /// duration lets the driver ramp down toward ~1 fps under load (looks
    /// frozen); pinning max as well holds a smooth, predictable cadence.
    nonisolated private static func lockFrameRate(on device: AVCaptureDevice) {
        guard (try? device.lockForConfiguration()) != nil else { return }
        let thirty = CMTime(value: 1, timescale: 30)
        device.activeVideoMinFrameDuration = thirty
        device.activeVideoMaxFrameDuration = thirty
        device.unlockForConfiguration()
    }

    /// Flip the live bubble when the mirror setting changes.
    func applyMirror() {
        guard let connection = previewLayer?.connection,
              connection.isVideoMirroringSupported else { return }
        connection.automaticallyAdjustsVideoMirroring = false
        connection.isVideoMirrored = Self.isMirrored
    }

    func show(on requestedScreen: NSScreen? = nil) {
        guard window == nil else {
            window?.orderFrontRegardless()
            // The window may have outlived a session stop (rapid pane switches);
            // make sure the camera is actually running so the bubble isn't blank.
            nonisolated(unsafe) let s = session
            Self.sessionQueue.async { if !s.isRunning { s.startRunning() } }
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            buildWindow(on: requestedScreen)
        case .notDetermined:
            let displayID = Self.displayID(for: requestedScreen ?? NSScreen.main)
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                Task { @MainActor in
                    if granted { self?.buildWindow(on: Self.screen(for: displayID)) }
                    else { self?.onProblem?("Camera denied — no bubble (System Settings → Privacy → Camera)") }
                }
            }
        default:
            onProblem?("Camera denied — no bubble (System Settings → Privacy → Camera)")
        }
    }

    func hide() {
        removeSessionRecovery()
        if let frame = window?.frame {
            UserDefaults.standard.set(NSStringFromPoint(frame.origin), forKey: Self.originKey)
        }
        // Stop the camera whenever the bubble is gone — no phantom green
        // light, no idle CPU burn. (stopRunning blocks; off the main thread.)
        nonisolated(unsafe) let s = session
        Self.sessionQueue.async { if s.isRunning { s.stopRunning() } }
        previewLayer = nil
        // A screenSaver-level non-activating panel can leave a faint ghost with
        // orderOut alone — close() fully removes it. Safe now that show()
        // restarts the session, so the next appearance is never blank.
        window?.orderOut(nil)
        window?.close()
        window = nil
        container = nil
    }

    /// Called from the bubble on double-click and from Settings.
    func applyShape() {
        container?.updateCorners()
    }

    private func buildWindow(on requestedScreen: NSScreen? = nil) {
        let size = Self.bubbleSize
        guard let screen = requestedScreen ?? NSScreen.main else { return }
        // Restore the last position; default to bottom-left like Loom.
        var origin = NSPoint(x: screen.visibleFrame.minX + 24,
                             y: screen.visibleFrame.minY + 24)
        if let saved = UserDefaults.standard.string(forKey: Self.originKey) {
            let p = NSPointFromString(saved)
            let proposed = NSRect(origin: p, size: NSSize(width: size, height: size))
            if screen.visibleFrame.intersects(proposed) { origin = p }
        }
        origin.x = min(max(origin.x, screen.visibleFrame.minX), screen.visibleFrame.maxX - size)
        origin.y = min(max(origin.y, screen.visibleFrame.minY), screen.visibleFrame.maxY - size)
        let rect = NSRect(origin: origin, size: NSSize(width: size, height: size))

        let panel = NSPanel(
            contentRect: rect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let container = BubbleView(frame: NSRect(origin: .zero, size: rect.size))
        container.wantsLayer = true
        container.layer?.masksToBounds = true
        // Crisp white ring like FaceTime / Screen Studio. The floating shadow
        // comes from the panel (hasShadow) so the video layer stays visible —
        // clipping the container is what keeps the camera feed rendering.
        container.layer?.borderWidth = 4
        container.layer?.borderColor = NSColor.white.withAlphaComponent(0.95).cgColor

        let previewLayer = AVCaptureVideoPreviewLayer(session: session)
        previewLayer.frame = container.bounds
        previewLayer.videoGravity = .resizeAspectFill
        container.layer?.addSublayer(previewLayer)
        self.previewLayer = previewLayer
        applyMirror()
        container.updateCorners()

        panel.contentView = container
        panel.orderFrontRegardless()
        self.window = panel
        self.container = container

        nonisolated(unsafe) let session = self.session
        Self.sessionQueue.async { [weak self] in
            session.beginConfiguration()
            session.sessionPreset = .hd1280x720
            var device: AVCaptureDevice?
            if let existing = session.inputs.first as? AVCaptureDeviceInput {
                device = existing.device
            } else if let found = AVCaptureDevice.default(for: .video),
                      let input = try? AVCaptureDeviceInput(device: found),
                      session.canAddInput(input) {
                session.addInput(input)
                device = found
            }
            session.commitConfiguration()
            guard let device else {
                Task { @MainActor in self?.onProblem?("No camera found — recording without bubble") }
                return
            }
            Self.lockFrameRate(on: device)
            if !session.isRunning { session.startRunning() }
        }
        installSessionRecovery()
    }

    private static func displayID(for screen: NSScreen?) -> CGDirectDisplayID {
        guard let number = screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return 0 }
        return CGDirectDisplayID(number.uint32Value)
    }

    private static func screen(for requestedID: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { displayID(for: $0) == requestedID }
    }
}

/// Camera view that supports double-click shape toggling.
private final class BubbleView: NSView {
    func updateCorners() {
        let circle = CameraOverlayController.isCircle
        layer?.cornerRadius = circle ? bounds.width / 2 : bounds.width * 0.12
        layer?.cornerCurve = .continuous
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            let next = CameraOverlayController.isCircle ? "square" : "circle"
            UserDefaults.standard.set(next, forKey: CameraOverlayController.shapeKey)
            updateCorners()
            return
        }
        super.mouseDown(with: event)
    }
}
