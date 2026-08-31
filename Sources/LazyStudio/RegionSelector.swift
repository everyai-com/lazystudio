import AppKit

/// Drag-to-pick a rectangle of the screen to record (Screenity-style area
/// capture). Returns the chosen rect already converted to the display's own
/// point space with a top-left origin (SCStream's `sourceRect` convention),
/// or nil if the user pressed Escape / clicked without dragging.
@MainActor
enum RegionSelector {
    struct Selection: Sendable {
        let displayID: CGDirectDisplayID
        /// Display-relative, top-left origin, in points.
        let rect: CGRect
        /// Original size in AppKit points (for a friendly status message).
        let pointSize: CGSize
    }

    private static var panel: NSPanel?
    private static var continuation: CheckedContinuation<Selection?, Never>?

    static func choose(on requestedScreen: NSScreen? = nil) async -> Selection? {
        guard panel == nil, let screen = requestedScreen ?? NSScreen.main else { return nil }
        return await withCheckedContinuation { cont in
            continuation = cont
            let view = SelectionView(screen: screen) { selection in
                finish(selection)
            }
            let p = NSPanel(contentRect: screen.frame,
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
            p.level = .screenSaver
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = false
            p.sharingType = .none        // never captured itself
            p.contentView = view
            p.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            p.makeFirstResponder(view)
            panel = p
        }
    }

    private static func finish(_ selection: Selection?) {
        panel?.orderOut(nil)
        panel = nil
        continuation?.resume(returning: selection)
        continuation = nil
    }

    /// The dimmed capture-region picker. Drag to draw; Return/enter or mouse-up
    /// on a real rectangle confirms; Escape cancels.
    private final class SelectionView: NSView {
        private let screenFrame: NSRect
        private let displayID: CGDirectDisplayID
        private let onFinish: (Selection?) -> Void
        private var origin: NSPoint?
        private var current: NSRect?

        init(screen: NSScreen, onFinish: @escaping (Selection?) -> Void) {
            self.screenFrame = screen.frame
            let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            self.displayID = CGDirectDisplayID(number?.uint32Value ?? 0)
            self.onFinish = onFinish
            super.init(frame: NSRect(origin: .zero, size: screen.frame.size))
            wantsLayer = true
        }
        required init?(coder: NSCoder) { fatalError() }

        override var acceptsFirstResponder: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            origin = convert(event.locationInWindow, from: nil)
            current = nil
            needsDisplay = true
        }
        override func mouseDragged(with event: NSEvent) {
            guard let origin else { return }
            let p = convert(event.locationInWindow, from: nil)
            current = NSRect(x: min(origin.x, p.x), y: min(origin.y, p.y),
                             width: abs(p.x - origin.x), height: abs(p.y - origin.y))
            needsDisplay = true
        }
        override func mouseUp(with event: NSEvent) {
            confirm()
        }
        override func keyDown(with event: NSEvent) {
            switch event.keyCode {
            case 53: onFinish(nil)                  // Escape
            case 36, 76: confirm()                  // Return / keypad enter
            default: super.keyDown(with: event)
            }
        }

        private func confirm() {
            guard let r = current, r.width > 8, r.height > 8 else { onFinish(nil); return }
            // This view fills the screen (view-local == screen-local points,
            // bottom-left origin). Convert to display top-left origin.
            let topLeft = CGRect(x: r.minX, y: screenFrame.height - r.maxY,
                                 width: r.width, height: r.height)
            onFinish(Selection(displayID: displayID, rect: topLeft,
                               pointSize: r.size))
        }

        override func draw(_ dirtyRect: NSRect) {
            NSColor.black.withAlphaComponent(0.35).setFill()
            bounds.fill()
            guard let r = current else {
                drawHint()
                return
            }
            // Punch a clear hole where the selection is.
            let ctx = NSGraphicsContext.current?.cgContext
            ctx?.setBlendMode(.clear)
            ctx?.fill(r)
            ctx?.setBlendMode(.normal)

            NSColor.controlAccentColor.setStroke()
            let path = NSBezierPath(rect: r)
            path.lineWidth = 2
            path.stroke()

            let label = "\(Int(r.width)) × \(Int(r.height))"
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold),
                .foregroundColor: NSColor.white,
            ]
            let size = (label as NSString).size(withAttributes: attrs)
            let badge = NSRect(x: r.midX - size.width / 2 - 6,
                               y: max(r.maxY + 6, 6), width: size.width + 12, height: size.height + 6)
            NSColor.black.withAlphaComponent(0.7).setFill()
            NSBezierPath(roundedRect: badge, xRadius: 5, yRadius: 5).fill()
            (label as NSString).draw(at: NSPoint(x: badge.minX + 6, y: badge.minY + 3), withAttributes: attrs)
        }

        private func drawHint() {
            let hint = "Drag to choose an area to record · Return to confirm · Esc to cancel"
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 15, weight: .medium),
                .foregroundColor: NSColor.white,
            ]
            let size = (hint as NSString).size(withAttributes: attrs)
            (hint as NSString).draw(
                at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY),
                withAttributes: attrs)
        }
    }
}
