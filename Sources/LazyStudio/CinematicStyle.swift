import Foundation
import AppKit

/// How a recording gets *framed* on export — the Screen Studio look:
/// a padded, rounded, shadowed screen floating on a backdrop, reframed to
/// whatever aspect the platform wants, with the cursor drawn (not baked) so
/// it can be smoothed and made click-reactive.
///
/// Values live in UserDefaults so the last look you liked is the next
/// recording's default, and get copied into the per-video project file so an
/// old edit reopens exactly as you left it.
struct CinematicStyle: Codable, Equatable, Sendable {

    // MARK: Backdrop

    enum Backdrop: String, Codable, CaseIterable, Identifiable, Sendable {
        case none          // raw frame, edge to edge (what we shipped before)
        case desktop       // your actual desktop wallpaper, blurred
        case sunset, ocean, forest, grape, mono, ink
        case white, black

        var id: String { rawValue }

        var label: String {
            switch self {
            case .none: "None"
            case .desktop: "Wallpaper"
            case .sunset: "Sunset"
            case .ocean: "Ocean"
            case .forest: "Forest"
            case .grape: "Grape"
            case .mono: "Mono"
            case .ink: "Ink"
            case .white: "White"
            case .black: "Black"
            }
        }

        /// Two-stop diagonal gradient; nil for the pass-through and photo cases.
        var gradient: (NSColor, NSColor)? {
            func c(_ r: Int, _ g: Int, _ b: Int) -> NSColor {
                NSColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255,
                        blue: CGFloat(b) / 255, alpha: 1)
            }
            switch self {
            case .sunset: return (c(255, 154, 108), c(214, 93, 177))
            case .ocean:  return (c(86, 165, 255), c(58, 74, 214))
            case .forest: return (c(122, 199, 141), c(24, 106, 96))
            case .grape:  return (c(157, 122, 255), c(72, 52, 168))
            case .mono:   return (c(240, 240, 243), c(198, 200, 208))
            case .ink:    return (c(46, 48, 58), c(16, 17, 22))
            case .white:  return (.white, .white)
            case .black:  return (c(8, 8, 10), c(8, 8, 10))
            case .none, .desktop: return nil
            }
        }

        /// Swatch for the picker chips.
        var swatch: [NSColor] {
            if let g = gradient { return [g.0, g.1] }
            return self == .desktop ? [.systemTeal, .systemIndigo] : [.clear, .clear]
        }
    }

    // MARK: Output shape

    enum Aspect: String, Codable, CaseIterable, Identifiable, Sendable {
        case original, wide, square, vertical, portrait

        var id: String { rawValue }

        var label: String {
            switch self {
            case .original: "Original"
            case .wide: "16:9"
            case .square: "1:1"
            case .vertical: "9:16"
            case .portrait: "4:5"
            }
        }

        var hint: String {
            switch self {
            case .original: "Whatever the screen was"
            case .wide: "YouTube, landing pages"
            case .square: "Feed posts"
            case .vertical: "Shorts, Reels, TikTok"
            case .portrait: "Instagram feed"
            }
        }

        /// width / height, or nil to keep the source's own ratio.
        var ratio: CGFloat? {
            switch self {
            case .original: nil
            case .wide: 16.0 / 9
            case .square: 1
            case .vertical: 9.0 / 16
            case .portrait: 4.0 / 5
            }
        }
    }

    // MARK: Fields

    var backdrop: Backdrop = .none
    var aspect: Aspect = .original
    /// Fraction of the canvas's short side left as breathing room (0…0.2).
    var padding: Double = 0.055
    /// Screen corner rounding, as a fraction of the content's short side.
    var cornerRadius: Double = 0.022
    /// 0 = flat, 1 = a deep Screen-Studio drop shadow.
    var shadow: Double = 0.65

    /// Auto-zoom into click clusters.
    var autoZoom = true
    /// How far in the auto-zoom pushes (1.2 = gentle, 2.4 = aggressive).
    var zoomAmount: Double = 1.75
    /// While zoomed, drift toward where the cursor actually is.
    var followCursor = true

    /// Draw the recorded cursor ourselves — smoothed, resizable, click-reactive.
    /// Requires a recording made with the system cursor hidden.
    var smoothCursor = true
    /// Cursor scale multiplier (1 = actual size).
    var cursorSize: Double = 1.6
    /// Ring + squash on every click.
    var clickPop = true

    /// Style is doing nothing at all — skip the whole render pass.
    var isIdentity: Bool {
        backdrop == .none && aspect == .original && padding == 0
            && cornerRadius == 0 && shadow == 0 && !autoZoom && !smoothCursor
    }

    /// True when the frame itself is being reshaped (vs. only cursor work).
    /// Padding, corners and shadow only exist inside a backdrop, so they can't
    /// on their own justify a render pass that would change nothing.
    var reframes: Bool {
        backdrop != .none || aspect != .original
    }

    // MARK: Presets — one click to a whole look

    struct Preset: Identifiable {
        let id: String
        let label: String
        let symbol: String
        let blurb: String
        let style: CinematicStyle
    }

    static let presets: [Preset] = [
        .init(id: "raw", label: "Raw", symbol: "rectangle",
              blurb: "Untouched screen. No frame, no zoom.",
              style: {
                  var s = CinematicStyle()
                  s.backdrop = .none; s.padding = 0; s.cornerRadius = 0
                  s.shadow = 0; s.autoZoom = false; s.smoothCursor = false
                  return s
              }()),
        .init(id: "demo", label: "Product demo", symbol: "sparkles",
              blurb: "Floating window on a gradient, auto-zoom on clicks.",
              style: {
                  var s = CinematicStyle()
                  s.backdrop = .ocean; s.aspect = .wide; s.padding = 0.06
                  s.cornerRadius = 0.024; s.shadow = 0.7
                  s.autoZoom = true; s.zoomAmount = 1.8
                  return s
              }()),
        .init(id: "short", label: "Vertical short", symbol: "iphone",
              blurb: "9:16, punched in hard so text is readable on a phone.",
              style: {
                  var s = CinematicStyle()
                  s.backdrop = .ink; s.aspect = .vertical; s.padding = 0.035
                  s.cornerRadius = 0.02; s.shadow = 0.55
                  s.autoZoom = true; s.zoomAmount = 2.3; s.cursorSize = 2.0
                  return s
              }()),
        .init(id: "docs", label: "Tutorial", symbol: "book",
              blurb: "Clean light backdrop, gentle zooms, big readable cursor.",
              style: {
                  var s = CinematicStyle()
                  s.backdrop = .mono; s.aspect = .wide; s.padding = 0.05
                  s.cornerRadius = 0.02; s.shadow = 0.45
                  s.autoZoom = true; s.zoomAmount = 1.5; s.cursorSize = 1.8
                  return s
              }()),
    ]

    // MARK: Persistence

    private static let key = "cinematicStyle"

    static var saved: CinematicStyle {
        guard let data = UserDefaults.standard.data(forKey: key),
              let s = try? JSONDecoder().decode(CinematicStyle.self, from: data)
        else { return CinematicStyle() }
        return s
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }
}
