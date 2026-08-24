import Foundation
import CoreGraphics

/// When to push in, how far, and on what — derived from where you clicked.
///
/// A screen recording is mostly dead space around whatever you're actually
/// touching. Clicks are the cheapest honest signal of "look here", so every
/// cluster of them becomes one move: ease in just before the first click,
/// hold through the burst, ease out after. Times are in SOURCE seconds (the
/// raw file's clock), so cuts can move underneath a plan without invalidating
/// it.
struct ZoomPlan: Codable, Equatable, Sendable {

    struct Move: Codable, Equatable, Sendable, Identifiable {
        var id = UUID()
        /// Ease-in begins here; fully zoomed by `start + rampIn`.
        var start: Double
        /// Fully back out by here; ease-out begins at `end - rampOut`.
        var end: Double
        var scale: Double
        /// Focus point in video pixels, top-left origin.
        var cx: Double
        var cy: Double

        var rampIn: Double { min(0.5, (end - start) * 0.35) }
        var rampOut: Double { min(0.65, (end - start) * 0.4) }
        var center: CGPoint { CGPoint(x: cx, y: cy) }
    }

    var moves: [Move] = []

    var isEmpty: Bool { moves.isEmpty }

    // MARK: - Evaluation

    /// Smootherstep — zero velocity *and* zero acceleration at both ends, so
    /// a push-in never has the tell-tale linear-zoom lurch.
    private static func ease(_ x: Double) -> Double {
        let t = min(max(x, 0), 1)
        return t * t * t * (t * (t * 6 - 15) + 10)
    }

    /// Zoom factor and focus point at source time `t`.
    /// Returns scale 1 (no zoom) when no move is active.
    func state(at t: Double) -> (scale: Double, center: CGPoint) {
        for m in moves where t >= m.start && t <= m.end {
            let f: Double
            if t < m.start + m.rampIn {
                f = Self.ease((t - m.start) / max(m.rampIn, 0.001))
            } else if t > m.end - m.rampOut {
                f = Self.ease((m.end - t) / max(m.rampOut, 0.001))
            } else {
                f = 1
            }
            return (1 + (m.scale - 1) * f, m.center)
        }
        return (1, .zero)
    }

    // MARK: - Auto-planning

    /// Group clicks into bursts and turn each burst into a move.
    ///
    /// - Parameters:
    ///   - track: the recorded cursor/click track.
    ///   - amount: peak zoom for a move (style's `zoomAmount`).
    ///   - duration: source duration, so moves can't run off the end.
    static func auto(track: CursorTrack, amount: Double, duration: Double) -> ZoomPlan {
        guard !track.clicks.isEmpty, amount > 1.01 else { return ZoomPlan() }
        let diag = (track.width * track.width + track.height * track.height).squareRoot()
        // A new burst starts when you pause, or when you jump somewhere else.
        let maxGap = 2.2
        let maxJump = diag * 0.28

        var clusters: [[CursorTrack.Click]] = []
        for click in track.clicks.sorted(by: { $0.t < $1.t }) {
            if var last = clusters.last, let prev = last.last,
               click.t - prev.t <= maxGap,
               hypot(click.x - prev.x, click.y - prev.y) <= maxJump {
                last.append(click)
                clusters[clusters.count - 1] = last
            } else {
                clusters.append([click])
            }
        }

        var moves: [Move] = []
        for cluster in clusters {
            guard let first = cluster.first, let last = cluster.last else { continue }
            let cx = cluster.reduce(0) { $0 + $1.x } / Double(cluster.count)
            let cy = cluster.reduce(0) { $0 + $1.y } / Double(cluster.count)
            // Lead the click slightly — arriving *with* the click reads as
            // reactive; arriving just before reads as intentional.
            let start = max(0, first.t - 0.45)
            let end = min(duration, last.t + 1.25)
            guard end - start > 1.1 else { continue }
            // A long burst in one spot earns a little extra push.
            let bump = min(0.25, Double(cluster.count - 1) * 0.06)
            moves.append(Move(start: start, end: end, scale: amount + bump, cx: cx, cy: cy))
        }

        // Bouncing out and straight back in looks like a glitch — if two moves
        // nearly touch, make them one and let it ride.
        var merged: [Move] = []
        for m in moves.sorted(by: { $0.start < $1.start }) {
            if var prev = merged.last, m.start - prev.end < 0.9 {
                let wPrev = prev.end - prev.start, wCur = m.end - m.start
                let total = max(wPrev + wCur, 0.001)
                prev.cx = (prev.cx * wPrev + m.cx * wCur) / total
                prev.cy = (prev.cy * wPrev + m.cy * wCur) / total
                prev.end = max(prev.end, m.end)
                prev.scale = min(prev.scale, m.scale)
                merged[merged.count - 1] = prev
            } else {
                merged.append(m)
            }
        }

        return ZoomPlan(moves: merged)
    }
}
