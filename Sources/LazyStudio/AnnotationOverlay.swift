import AppKit
import SwiftUI

/// Draw on the screen while recording (Screenity-style): pen, highlighter,
/// arrow, rectangle, text, and a "Hide" tool that redacts sensitive content.
/// The drawing canvas IS captured (so marks appear in the recording); the tool
/// palette is excluded from capture (sharingType `.none`), so the toolbar
/// itself never shows up in the video.
enum AnnotationTool: String, CaseIterable, Identifiable {
    case pen, highlighter, arrow, rectangle, text, hide
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .pen: "pencil.tip"
        case .highlighter: "highlighter"
        case .arrow: "arrow.up.right"
        case .rectangle: "rectangle"
        case .text: "textformat"
        case .hide: "eye.slash"
        }
    }
    var label: String {
        switch self {
        case .pen: "Pen"
        case .highlighter: "Marker"
        case .arrow: "Arrow"
        case .rectangle: "Box"
        case .text: "Text"
        case .hide: "Hide"
        }
    }
}

@MainActor
final class AnnotationState: ObservableObject {
    @Published var tool: AnnotationTool = .pen
    @Published var color: NSColor = .systemRed
    /// Wired to the controller so palette buttons act on the canvas.
    var onUndo: () -> Void = {}
    var onClear: () -> Void = {}
    var onDone: () -> Void = {}

    static let palette: [NSColor] = [
        .systemRed, .systemYellow, .systemGreen, .systemBlue, .white, .black,
    ]
}

@MainActor
final class AnnotationOverlayController {
    private var canvas: NSPanel?
    private var palette: NSPanel?
    private var canvasView: AnnotationCanvasView?
    private let state = AnnotationState()
    private(set) var isDrawing = false

    var hasContent: Bool { !(canvasView?.isEmpty ?? true) }

    /// Toggle draw mode. First activation builds the captured canvas; toggling
    /// off makes it click-through so the marks stay visible without blocking
    /// the app underneath.
    func toggle(on screen: NSScreen?) {
        if isDrawing { finish() } else { begin(on: screen) }
    }

    private func begin(on requestedScreen: NSScreen?) {
        guard let screen = requestedScreen ?? NSScreen.main else { return }
        if canvas == nil { buildCanvas(on: screen) }
        canvas?.ignoresMouseEvents = false
        canvasView?.isLive = true
        showPalette(on: screen)
        isDrawing = true
    }

    /// Leave draw mode: keep the marks on screen (still recorded) but let
    /// clicks pass through to the app again.
    func finish() {
        canvasView?.commitPendingText()
        canvas?.ignoresMouseEvents = true
        canvasView?.isLive = false
        palette?.orderOut(nil)
        palette = nil
        isDrawing = false
    }

    /// Tear everything down when the recording ends.
    func end() {
        finish()
        canvas?.orderOut(nil)
        canvas = nil
        canvasView = nil
    }

    private func buildCanvas(on screen: NSScreen) {
        let view = AnnotationCanvasView(frame: NSRect(origin: .zero, size: screen.frame.size),
                                        state: state)
        let panel = NSPanel(contentRect: screen.frame,
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        // Default sharingType (.readOnly) → captured into the recording.
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.contentView = view
        panel.orderFrontRegardless()
        canvas = panel
        canvasView = view

        state.onUndo = { [weak view] in view?.undoLast() }
        state.onClear = { [weak view] in view?.clearAll() }
        state.onDone = { [weak self] in self?.finish() }
    }

    private func showPalette(on screen: NSScreen) {
        guard palette == nil else { return }
        let hosting = NSHostingController(rootView: AnnotationPalette(state: state))
        let panel = NSPanel(contentRect: .zero,
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.contentViewController = hosting
        panel.sharingType = .none            // toolbar never appears in the video
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = .popUpMenu             // above the canvas
        panel.hasShadow = false
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.setContentSize(hosting.view.fittingSize)
        let f = screen.visibleFrame
        panel.setFrameOrigin(NSPoint(x: f.midX - hosting.view.fittingSize.width / 2,
                                     y: f.minY + 40))
        panel.orderFrontRegardless()
        palette = panel
    }
}

/// One committed mark. A single struct covers every tool via a few fields.
private struct DrawnShape {
    let tool: AnnotationTool
    let color: NSColor
    var points: [CGPoint]        // pen / highlighter
    var start: CGPoint
    var end: CGPoint
    var text: String?
    var textOrigin: CGPoint
}

/// The captured drawing surface. All geometry is in bottom-left view points.
private final class AnnotationCanvasView: NSView {
    private let state: AnnotationState
    private var shapes: [DrawnShape] = []
    private var pending: DrawnShape?
    private var textField: NSTextField?
    /// True while draw mode is on (accept mouse); false = click-through display.
    var isLive = false

    var isEmpty: Bool { shapes.isEmpty && pending == nil }

    init(frame: NSRect, state: AnnotationState) {
        self.state = state
        super.init(frame: frame)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func undoLast() {
        if !shapes.isEmpty { shapes.removeLast(); needsDisplay = true }
    }
    func clearAll() {
        shapes.removeAll(); pending = nil; needsDisplay = true
    }
    func commitPendingText() {
        guard let field = textField else { return }
        let text = field.stringValue
        let origin = field.frame.origin
        field.removeFromSuperview()
        textField = nil
        if !text.trimmingCharacters(in: .whitespaces).isEmpty {
            shapes.append(DrawnShape(tool: .text, color: state.color, points: [],
                                     start: origin, end: origin, text: text, textOrigin: origin))
            needsDisplay = true
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard isLive else { return }
        commitPendingText()
        let p = convert(event.locationInWindow, from: nil)
        if state.tool == .text {
            beginText(at: p)
            return
        }
        pending = DrawnShape(tool: state.tool, color: state.color, points: [p],
                             start: p, end: p, text: nil, textOrigin: .zero)
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard isLive, pending != nil else { return }
        let p = convert(event.locationInWindow, from: nil)
        pending?.end = p
        if pending?.tool == .pen || pending?.tool == .highlighter {
            pending?.points.append(p)
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard isLive, let shape = pending else { return }
        pending = nil
        // Ignore stray taps for drag-based tools.
        let dragged = hypot(shape.end.x - shape.start.x, shape.end.y - shape.start.y) > 3
        if shape.tool == .pen || shape.tool == .highlighter || dragged {
            shapes.append(shape)
        }
        needsDisplay = true
    }

    private func beginText(at p: CGPoint) {
        let field = NSTextField(frame: NSRect(x: p.x, y: p.y - 14, width: 260, height: 28))
        field.font = .systemFont(ofSize: 22, weight: .semibold)
        field.textColor = state.color
        field.backgroundColor = NSColor.black.withAlphaComponent(0.25)
        field.isBordered = false
        field.focusRingType = .none
        field.drawsBackground = true
        field.placeholderString = "Type…"
        addSubview(field)
        window?.makeKey()
        window?.makeFirstResponder(field)
        textField = field
    }

    override func draw(_ dirtyRect: NSRect) {
        for shape in shapes { render(shape) }
        if let pending { render(pending) }
    }

    private func render(_ shape: DrawnShape) {
        shape.color.setStroke()
        shape.color.setFill()
        switch shape.tool {
        case .pen:
            strokePolyline(shape.points, width: 4, alpha: 1)
        case .highlighter:
            shape.color.withAlphaComponent(0.35).setStroke()
            strokePolyline(shape.points, width: 22, alpha: 0.35, round: true)
        case .arrow:
            drawArrow(from: shape.start, to: shape.end, color: shape.color)
        case .rectangle:
            let path = NSBezierPath(rect: rect(shape.start, shape.end))
            path.lineWidth = 4
            path.stroke()
        case .hide:
            // Redact: an opaque frosted block over sensitive content.
            let r = rect(shape.start, shape.end)
            NSColor(white: 0.15, alpha: 0.98).setFill()
            let path = NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6)
            path.fill()
        case .text:
            guard let text = shape.text else { return }
            (text as NSString).draw(at: shape.textOrigin, withAttributes: [
                .font: NSFont.systemFont(ofSize: 22, weight: .semibold),
                .foregroundColor: shape.color,
            ])
        }
    }

    private func strokePolyline(_ pts: [CGPoint], width: CGFloat, alpha: CGFloat, round: Bool = false) {
        guard pts.count > 1 else {
            if let p = pts.first {
                NSBezierPath(ovalIn: CGRect(x: p.x - width / 2, y: p.y - width / 2,
                                            width: width, height: width)).fill()
            }
            return
        }
        let path = NSBezierPath()
        path.lineWidth = width
        path.lineCapStyle = round ? .round : .round
        path.lineJoinStyle = .round
        path.move(to: pts[0])
        for p in pts.dropFirst() { path.line(to: p) }
        path.stroke()
    }

    private func rect(_ a: CGPoint, _ b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
    }

    private func drawArrow(from a: CGPoint, to b: CGPoint, color: NSColor) {
        let path = NSBezierPath()
        path.lineWidth = 4
        path.lineCapStyle = .round
        path.move(to: a)
        path.line(to: b)
        path.stroke()
        let angle = atan2(b.y - a.y, b.x - a.x)
        let head: CGFloat = 18
        let wing = CGFloat.pi / 7
        let p1 = CGPoint(x: b.x - head * cos(angle - wing), y: b.y - head * sin(angle - wing))
        let p2 = CGPoint(x: b.x - head * cos(angle + wing), y: b.y - head * sin(angle + wing))
        let headPath = NSBezierPath()
        headPath.move(to: b); headPath.line(to: p1)
        headPath.line(to: p2); headPath.line(to: b)
        headPath.close()
        headPath.fill()
    }
}

/// The floating tool palette (excluded from capture).
private struct AnnotationPalette: View {
    @ObservedObject var state: AnnotationState

    var body: some View {
        HStack(spacing: 8) {
            ForEach(AnnotationTool.allCases) { tool in
                Button {
                    state.tool = tool
                } label: {
                    Image(systemName: tool.symbol)
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 30, height: 28)
                        .background(state.tool == tool ? Color.accentColor : Color.white.opacity(0.12),
                                    in: RoundedRectangle(cornerRadius: 7))
                        .foregroundStyle(state.tool == tool ? Color.white : Color.white.opacity(0.85))
                }
                .buttonStyle(.plain)
                .help(tool.label)
            }

            Divider().frame(height: 20).overlay(.white.opacity(0.15))

            ForEach(Array(AnnotationState.palette.enumerated()), id: \.offset) { _, c in
                let color = Color(nsColor: c)
                Button { state.color = c } label: {
                    Circle()
                        .fill(color)
                        .frame(width: 18, height: 18)
                        .overlay(Circle().strokeBorder(
                            state.color == c ? Color.white : Color.white.opacity(0.25),
                            lineWidth: state.color == c ? 2 : 1))
                }
                .buttonStyle(.plain)
            }

            Divider().frame(height: 20).overlay(.white.opacity(0.15))

            Button { state.onUndo() } label: {
                Image(systemName: "arrow.uturn.backward").frame(width: 28, height: 26)
            }.buttonStyle(.plain).foregroundStyle(.white).help("Undo")
            Button { state.onClear() } label: {
                Image(systemName: "trash").frame(width: 28, height: 26)
            }.buttonStyle(.plain).foregroundStyle(.white).help("Clear all")
            Button { state.onDone() } label: {
                Text("Done").font(.system(size: 13, weight: .semibold))
                    .padding(.horizontal, 10).frame(height: 26)
                    .background(Color.white.opacity(0.18), in: Capsule())
            }.buttonStyle(.plain).foregroundStyle(.white).help("Exit draw mode (⌘⇧A)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.black.opacity(0.7), in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.14)))
        .shadow(color: .black.opacity(0.35), radius: 16, y: 6)
        .padding(8)
    }
}
