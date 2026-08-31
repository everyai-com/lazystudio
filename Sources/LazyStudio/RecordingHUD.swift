import AppKit
import SwiftUI

/// Floating "● REC 00:12  [Stop]" pill at the top of the screen while
/// recording — unmistakable feedback that recording is live.
@MainActor
final class RecordingHUDController {
    private var window: NSPanel?
    private var timer: Timer?
    private var startedAt = Date()
    private let model = HUDModel()
    private var elapsedProvider: (@MainActor @Sendable () -> TimeInterval?)?

    func show(on requestedScreen: NSScreen? = nil,
              elapsedProvider: @escaping @MainActor @Sendable () -> TimeInterval? = { nil },
              onStop: @escaping () -> Void,
              onCancel: @escaping () -> Void = {},
              onRetake: @escaping () -> Void = {},
              onAnnotate: @escaping () -> Void = {}) {
        hide()
        guard let screen = requestedScreen ?? NSScreen.main else { return }
        startedAt = Date()
        model.elapsed = "00:00"
        model.retakeCount = 0
        model.isAnnotating = false
        model.onStop = onStop
        model.onCancel = onCancel
        model.onRetake = onRetake
        model.onAnnotate = onAnnotate
        self.elapsedProvider = elapsedProvider

        let hosting = NSHostingController(rootView: HUDView(model: model))
        let panel = NSPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        panel.contentViewController = hosting
        // Never bake the REC pill into the recording itself.
        panel.sharingType = .none
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = true
        panel.setContentSize(hosting.view.fittingSize)

        // Just below the menu bar / notch, centered.
        let f = screen.visibleFrame
        panel.setFrameOrigin(NSPoint(
            x: f.midX - hosting.view.fittingSize.width / 2,
            y: f.maxY - hosting.view.fittingSize.height - 8
        ))
        panel.orderFrontRegardless()
        window = panel

        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.updateElapsed()
            }
        }
        // .common so the counter keeps ticking while menus/drags are open.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func updateElapsed() {
        let elapsed = elapsedProvider?() ?? Date().timeIntervalSince(startedAt)
        let seconds = Int(max(0, elapsed))
        model.elapsed = String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    /// Bump the retake badge and re-fit the pill (the count widens it).
    func noteRetake(count: Int) {
        model.retakeCount = count
        refit()
    }

    /// Reflect draw-mode state in the pill's pen button.
    func setAnnotating(_ on: Bool) {
        model.isAnnotating = on
        refit()
    }

    private func refit() {
        guard let panel = window, let view = panel.contentViewController?.view else { return }
        view.layoutSubtreeIfNeeded()
        let size = view.fittingSize
        let origin = NSPoint(x: panel.frame.midX - size.width / 2, y: panel.frame.origin.y)
        panel.setContentSize(size)
        panel.setFrameOrigin(origin)
    }

    func hide() {
        timer?.invalidate()
        timer = nil
        elapsedProvider = nil
        window?.orderOut(nil)
        window = nil
    }
}

@MainActor
final class HUDModel: ObservableObject {
    @Published var elapsed = "00:00"
    @Published var retakeCount = 0
    @Published var isAnnotating = false
    var onStop: () -> Void = {}
    var onCancel: () -> Void = {}
    var onRetake: () -> Void = {}
    var onAnnotate: () -> Void = {}
}

private struct HUDView: View {
    @ObservedObject var model: HUDModel
    @State private var pulse = false

    var body: some View {
        HStack(spacing: 10) {
            // Loom leads with a solid red stop button.
            Button(action: model.onStop) {
                Image(systemName: "stop.fill")
                    .font(.system(size: 13, weight: .bold))
            }
            .buttonStyle(PillButtonStyle(tint: .red, prominent: true))
            .help("Stop & save (⌘⇧R)")

            // Live status: pulsing dot + timer.
            HStack(spacing: 8) {
                Circle()
                    .fill(.red)
                    .frame(width: 9, height: 9)
                    .shadow(color: .red.opacity(0.8), radius: pulse ? 5 : 1)
                    .opacity(pulse ? 0.35 : 1)
                    .animation(.easeInOut(duration: 0.9).repeatForever(), value: pulse)
                Text(model.elapsed)
                    .font(.system(size: 15, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white)
                    .contentTransition(.numericText())
            }

            Divider().frame(height: 18).overlay(.white.opacity(0.12))

            // Draw on the screen (pen, arrows, boxes, hide sensitive info).
            Button(action: model.onAnnotate) {
                Image(systemName: "pencil.tip.crop.circle")
            }
            .buttonStyle(PillButtonStyle(tint: model.isAnnotating ? .yellow : .white,
                                         prominent: model.isAnnotating))
            .help("Draw on screen (⌘⇧A)")

            // Secondary: retake + discard, icon-only to stay compact.
            Button(action: model.onRetake) {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.uturn.backward")
                    if model.retakeCount > 0 {
                        Text("\(model.retakeCount)").font(.system(size: 12, weight: .bold))
                    }
                }
            }
            .buttonStyle(PillButtonStyle(tint: .white))
            .help("Retake — mark the last take as bad; the AI cuts it (⌘⇧X)")

            Button(action: model.onCancel) {
                Image(systemName: "trash")
            }
            .buttonStyle(PillButtonStyle(tint: .white))
            .help("Discard this recording")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.ultraThinMaterial, in: Capsule())
        .background(.black.opacity(0.55), in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.14)))
        .shadow(color: .black.opacity(0.35), radius: 16, y: 6)
        .padding(8)
        .onAppear { pulse = true }
    }
}

/// Compact, rounded control used across the recording pill — Loom-style.
private struct PillButtonStyle: ButtonStyle {
    var tint: Color
    var prominent: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(prominent ? Color.white : tint)
            .frame(minWidth: 30, minHeight: 26)
            .padding(.horizontal, prominent ? 12 : 8)
            .background(
                Capsule().fill(prominent ? tint.opacity(configuration.isPressed ? 0.75 : 1)
                                         : Color.white.opacity(configuration.isPressed ? 0.22 : 0.12))
            )
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}
