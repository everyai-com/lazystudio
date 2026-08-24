import Foundation
import AppKit

/// Where the mouse was, and when it was clicked, for the whole recording.
///
/// Screen recordings bake the cursor into the pixels, which makes it tiny on
/// a retina capture, jittery, and impossible to react to. So we hide the real
/// cursor during capture and write this sidecar instead — then the renderer
/// draws the cursor back in at whatever size, smoothed, with a click pop, and
/// uses the click times to decide where to zoom.
///
/// All coordinates are in *video pixels*, top-left origin — the same space as
/// the recorded frames — so nothing has to know about screens at render time.
struct CursorTrack: Codable, Sendable {

    struct Sample: Codable, Sendable {
        var t: Double
        var x: Double
        var y: Double
        /// Index into `images`; -1 when the cursor shape wasn't captured.
        var img: Int
    }

    struct Click: Codable, Sendable {
        var t: Double
        var x: Double
        var y: Double
    }

    /// A distinct cursor shape (arrow, I-beam, resize…) seen during the take.
    struct Shape: Codable, Sendable {
        /// PNG bytes, base64 — a handful of ~32px images, so this stays small.
        var png: String
        /// Hotspot and size in *points* (the renderer scales by screen scale).
        var hotX: Double
        var hotY: Double
        var width: Double
        var height: Double
    }

    var width: Double
    var height: Double
    /// Backing scale of the recorded display (2 on retina).
    var scale: Double
    /// Was the real cursor hidden during capture? If not, drawing our own
    /// would give you two cursors — the renderer checks this.
    var systemCursorHidden: Bool
    var shapes: [Shape] = []
    var samples: [Sample] = []
    var clicks: [Click] = []

    static func url(for recording: URL) -> URL {
        recording.deletingPathExtension().appendingPathExtension("cursor.json")
    }

    static func load(for recording: URL) -> CursorTrack? {
        guard let data = try? Data(contentsOf: url(for: recording)) else { return nil }
        return try? JSONDecoder().decode(CursorTrack.self, from: data)
    }

    func save(for recording: URL) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        try? data.write(to: Self.url(for: recording))
    }

    // MARK: - Lookup

    /// Raw position at time `t` (linear between samples).
    func position(at t: Double) -> CGPoint? {
        guard !samples.isEmpty else { return nil }
        if t <= samples[0].t { return CGPoint(x: samples[0].x, y: samples[0].y) }
        guard let last = samples.last else { return nil }
        if t >= last.t { return CGPoint(x: last.x, y: last.y) }
        var lo = 0, hi = samples.count - 1
        while lo + 1 < hi {
            let mid = (lo + hi) / 2
            if samples[mid].t <= t { lo = mid } else { hi = mid }
        }
        let a = samples[lo], b = samples[hi]
        let span = b.t - a.t
        let f = span > 0 ? (t - a.t) / span : 0
        return CGPoint(x: a.x + (b.x - a.x) * f, y: a.y + (b.y - a.y) * f)
    }

    /// Which cursor shape is showing at `t`.
    func shapeIndex(at t: Double) -> Int? {
        guard !samples.isEmpty else { return nil }
        var lo = 0, hi = samples.count - 1
        if t <= samples[0].t { return samples[0].img >= 0 ? samples[0].img : nil }
        while lo + 1 < hi {
            let mid = (lo + hi) / 2
            if samples[mid].t <= t { lo = mid } else { hi = mid }
        }
        let i = samples[lo].img
        return i >= 0 ? i : nil
    }

    /// Position with the human jitter taken out: a symmetric time-weighted
    /// average over a short window. Wide enough to kill hand tremor, narrow
    /// enough that fast flicks still feel fast.
    func smoothedPosition(at t: Double, window: Double = 0.09) -> CGPoint? {
        guard position(at: t) != nil else { return nil }
        let steps = 6
        var sx = 0.0, sy = 0.0, sw = 0.0
        for i in -steps...steps {
            let dt = window * Double(i) / Double(steps)
            guard let p = position(at: t + dt) else { continue }
            // Triangular weights — nearby samples dominate.
            let w = 1.0 - abs(Double(i)) / Double(steps + 1)
            sx += p.x * w; sy += p.y * w; sw += w
        }
        guard sw > 0 else { return nil }
        return CGPoint(x: sx / sw, y: sy / sw)
    }

    /// Seconds since the most recent click at or before `t` (nil if none close).
    func timeSinceClick(at t: Double, within: Double = 0.5) -> Double? {
        var best: Double?
        for c in clicks where c.t <= t && t - c.t <= within {
            best = min(best ?? .greatestFiniteMagnitude, t - c.t)
        }
        return best
    }
}

// MARK: - Recording the track

/// Samples the mouse at 60 Hz while a take is rolling.
///
/// Deliberately polls `NSEvent.mouseLocation` instead of installing a global
/// event monitor: monitors need Accessibility permission and silently deliver
/// nothing without it, which would leave every recording with an empty track
/// and no explanation. Polling needs no permission at all.
@MainActor
final class CursorTrackRecorder {
    private var timer: Timer?
    private var track: CursorTrack?
    private var started: Date?
    private var wasPressed = false
    private var tick = 0
    /// TIFF hash → index in `shapes`, so a shape is stored once per take.
    private var shapeIndex: [Int: Int] = [:]
    private var currentShape = -1

    /// - Parameters:
    ///   - screen: the recorded display's frame in global (bottom-left) points.
    ///   - pixelSize: the recorded video's pixel dimensions.
    ///   - cursorHidden: whether capture is running with `showsCursor = false`.
    func start(screen: CGRect, pixelSize: CGSize, cursorHidden: Bool) {
        stop()
        let scale = screen.width > 0 ? pixelSize.width / screen.width : 2
        track = CursorTrack(width: pixelSize.width, height: pixelSize.height,
                            scale: scale, systemCursorHidden: cursorHidden)
        started = Date()
        wasPressed = false
        tick = 0
        shapeIndex = [:]
        currentShape = -1

        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.sample(screen: screen, scale: scale) }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func sample(screen: CGRect, scale: Double) {
        guard var track, let started else { return }
        let t = Date().timeIntervalSince(started)
        let m = NSEvent.mouseLocation
        // Global bottom-left points → this display's top-left video pixels.
        let x = (m.x - screen.minX) * scale
        let y = (screen.maxY - m.y) * scale

        // Shape changes are rare; polling them at 10 Hz is plenty and keeps
        // the 60 Hz path to two float writes.
        tick += 1
        if tick % 6 == 0 { currentShape = captureShape() }

        track.samples.append(.init(t: t, x: x, y: y, img: currentShape))

        let pressed = NSEvent.pressedMouseButtons != 0
        if pressed && !wasPressed {
            track.clicks.append(.init(t: t, x: x, y: y))
        }
        wasPressed = pressed
        self.track = track
    }

    /// Rasterize the live system cursor once per distinct shape.
    private func captureShape() -> Int {
        guard var track else { return -1 }
        let cursor = NSCursor.currentSystem ?? NSCursor.arrow
        let image = cursor.image
        guard let tiff = image.tiffRepresentation else { return currentShape }
        let hash = tiff.hashValue
        if let existing = shapeIndex[hash] { return existing }
        guard let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:])
        else { return currentShape }
        let idx = track.shapes.count
        track.shapes.append(.init(png: png.base64EncodedString(),
                                  hotX: cursor.hotSpot.x, hotY: cursor.hotSpot.y,
                                  width: image.size.width, height: image.size.height))
        shapeIndex[hash] = idx
        self.track = track
        return idx
    }

    /// Stop sampling and hand back the take (nil if nothing was captured).
    @discardableResult
    func stop() -> CursorTrack? {
        timer?.invalidate()
        timer = nil
        let result = track
        track = nil
        started = nil
        return result
    }
}
