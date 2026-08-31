import AppKit
import AVFoundation
import QuartzCore

/// The "ship polished" layer: a framed background around the video (Screen
/// Studio look) and cinematic zoom keyframes that punch in on the action.
/// Both are stored in the project sidecar and rendered identically in the
/// live preview and the export — one source of truth, `VideoStyle`.

/// A single zoom move. Times are in SOURCE-video seconds (stable across cuts,
/// like the transcript); the exporter remaps them onto the cut timeline.
/// `scale` 1.0 = no zoom. `center` is normalized 0…1 in video space with a
/// top-left origin (the point the zoom is anchored on).
struct ZoomKeyframe: Codable, Identifiable, Equatable {
    var id = UUID()
    var time: Double
    var scale: Double
    var centerX: Double
    var centerY: Double

    var center: CGPoint { CGPoint(x: centerX, y: centerY) }

    enum CodingKeys: String, CodingKey { case time, scale, centerX, centerY }
}

/// One click recorded during capture: `time` in seconds from the start of the
/// recording, `x`/`y` normalized 0…1 in the captured frame (top-left origin).
/// Written to a `<recording>.clicks.json` sidecar and read back to build the
/// AI auto-zoom track.
struct RecordedClick: Codable, Equatable {
    var time: Double
    var x: Double
    var y: Double
}

/// The background frame a video sits inside on export. Padding is a fraction of
/// the video's shorter side; corner radius and shadow are proportional too, so
/// the look holds at any resolution.
struct VideoBackground: Codable, Equatable {
    enum Preset: String, Codable, CaseIterable, Identifiable {
        case none          // raw video, no frame
        case midnight      // deep indigo→violet gradient (the default hero look)
        case sunset        // warm coral→amber
        case ocean         // teal→blue
        case forest        // green→emerald
        case mono          // soft neutral gray, understated
        case white         // clean white studio
        case black         // pure black, maximal contrast

        var id: String { rawValue }
        var label: String {
            switch self {
            case .none: "None"
            case .midnight: "Midnight"
            case .sunset: "Sunset"
            case .ocean: "Ocean"
            case .forest: "Forest"
            case .mono: "Slate"
            case .white: "White"
            case .black: "Black"
            }
        }

        /// Two-stop gradient (top-leading → bottom-trailing). Single-color
        /// looks repeat the color.
        var colors: [NSColor] {
            switch self {
            case .none:
                return [.clear, .clear]
            case .midnight:
                return [NSColor(srgbRed: 0.36, green: 0.32, blue: 0.86, alpha: 1),
                        NSColor(srgbRed: 0.55, green: 0.24, blue: 0.78, alpha: 1)]
            case .sunset:
                return [NSColor(srgbRed: 0.99, green: 0.47, blue: 0.36, alpha: 1),
                        NSColor(srgbRed: 0.98, green: 0.76, blue: 0.30, alpha: 1)]
            case .ocean:
                return [NSColor(srgbRed: 0.16, green: 0.71, blue: 0.80, alpha: 1),
                        NSColor(srgbRed: 0.14, green: 0.42, blue: 0.86, alpha: 1)]
            case .forest:
                return [NSColor(srgbRed: 0.24, green: 0.72, blue: 0.44, alpha: 1),
                        NSColor(srgbRed: 0.10, green: 0.52, blue: 0.44, alpha: 1)]
            case .mono:
                return [NSColor(srgbRed: 0.90, green: 0.91, blue: 0.94, alpha: 1),
                        NSColor(srgbRed: 0.78, green: 0.80, blue: 0.85, alpha: 1)]
            case .white:
                return [NSColor(srgbRed: 0.97, green: 0.97, blue: 0.98, alpha: 1),
                        NSColor(srgbRed: 0.97, green: 0.97, blue: 0.98, alpha: 1)]
            case .black:
                return [.black, .black]
            }
        }
    }

    var preset: Preset = .none
    /// Space around the video as a fraction of its shorter side (0…0.2).
    var padding: Double = 0.06
    /// Corner radius as a fraction of the shorter side (0…0.08).
    var cornerRadius: Double = 0.025
    /// Soft drop shadow under the video card.
    var shadow: Bool = true

    static let off = VideoBackground(preset: .none, padding: 0, cornerRadius: 0, shadow: false)

    var isEnabled: Bool { preset != .none && padding > 0.0005 }
}

/// Sampling + geometry shared by preview and export so a zoom looks the same
/// in both. All pure functions — no side effects, safe to call per frame.
enum ZoomMath {
    /// The interpolated (scale, center) at a given SOURCE time, with smooth
    /// ease-in-out between keyframes. Returns identity (1, center 0.5) when
    /// there are no keyframes.
    static func sample(_ keyframes: [ZoomKeyframe], atSource t: Double)
        -> (scale: Double, center: CGPoint) {
        guard !keyframes.isEmpty else { return (1, CGPoint(x: 0.5, y: 0.5)) }
        let sorted = keyframes.sorted { $0.time < $1.time }
        if t <= sorted[0].time {
            return (sorted[0].scale, sorted[0].center)
        }
        if let last = sorted.last, t >= last.time {
            return (last.scale, last.center)
        }
        for i in 0..<(sorted.count - 1) {
            let a = sorted[i], b = sorted[i + 1]
            if t >= a.time, t <= b.time {
                let span = max(b.time - a.time, 0.0001)
                let raw = (t - a.time) / span
                let e = easeInOut(raw)
                return (
                    a.scale + (b.scale - a.scale) * e,
                    CGPoint(x: a.centerX + (b.centerX - a.centerX) * e,
                            y: a.centerY + (b.centerY - a.centerY) * e)
                )
            }
        }
        return (sorted[0].scale, sorted[0].center)
    }

    /// Smoothstep — the gentle cinematic acceleration/deceleration a hard
    /// linear ramp lacks.
    static func easeInOut(_ x: Double) -> Double {
        let c = min(max(x, 0), 1)
        return c * c * (3 - 2 * c)
    }

    /// Affine transform that scales a layer of `size` by `scale` about the
    /// normalized `center` (top-left origin), keeping the anchored point fixed.
    /// Used for the export CAKeyframeAnimation values.
    static func transform(scale: Double, center: CGPoint, size: CGSize)
        -> CATransform3D {
        // Layer coordinates are bottom-left origin; center.y is top-left.
        let cx = center.x * size.width
        let cy = (1 - center.y) * size.height
        var tf = CATransform3DIdentity
        tf = CATransform3DTranslate(tf, cx, cy, 0)
        tf = CATransform3DScale(tf, scale, scale, 1)
        tf = CATransform3DTranslate(tf, -cx, -cy, 0)
        return tf
    }
}
