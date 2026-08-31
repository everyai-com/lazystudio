import SwiftUI

/// LazyStudio design system — one place for the brand look.
enum Theme {
    /// VEED-family palette: an indigo accent on a light canvas, red only for
    /// Record. Restraint is the taste — one accent, one signal red.
    static let accent = Color(red: 0.404, green: 0.361, blue: 0.945)   // indigo
    static let accentDeep = Color(red: 0.318, green: 0.271, blue: 0.855)
    static let coral = Color(red: 0.95, green: 0.30, blue: 0.25)
    static let coralDeep = Color(red: 0.78, green: 0.17, blue: 0.16)

    static var brandGradient: LinearGradient {
        LinearGradient(colors: [accent, accentDeep],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    static var recordGradient: LinearGradient {
        LinearGradient(colors: [coral, coralDeep],
                       startPoint: .top, endPoint: .bottom)
    }

    /// One place for readable text over the studio surface. These are kept
    /// deliberately neutral so the recording state is the only urgent color.
    static let surface = Color(red: 0.13, green: 0.12, blue: 0.11)
    static let elevatedSurface = Color(red: 0.17, green: 0.16, blue: 0.145)

    // MARK: - VEED light editor palette
    // The editing surfaces (editor, library, chat) use a light, product-grade
    // look modeled on VEED: light-gray canvas, white tool panels, an indigo
    // accent, and near-black ink. Kept separate from the dark record chrome so
    // each can evolve independently.
    /// App-wide light canvas behind panels.
    static let veedCanvas = Color(red: 0.953, green: 0.957, blue: 0.965)
    /// Slightly deeper canvas for the timeline dock / preview stage.
    static let veedCanvasDeep = Color(red: 0.929, green: 0.933, blue: 0.945)
    /// White panels and cards.
    static let veedPanel = Color.white
    /// Hairline borders between light surfaces.
    static let veedStroke = Color(red: 0.886, green: 0.898, blue: 0.918)
    /// Near-black primary ink and muted secondary ink.
    static let veedInk = Color(red: 0.114, green: 0.129, blue: 0.161)
    static let veedInkSoft = Color(red: 0.416, green: 0.447, blue: 0.502)
    /// Indigo brand accent (VEED "Magic Tools" purple family).
    static let veedAccent = Color(red: 0.404, green: 0.361, blue: 0.945)
    static let veedAccentDeep = Color(red: 0.318, green: 0.271, blue: 0.855)
    /// Timeline lane tints.
    static let veedLaneVideo = Color(red: 0.180, green: 0.192, blue: 0.243)
    static let veedLaneCaption = Color(red: 0.478, green: 0.573, blue: 0.988)
    static let veedLaneAudio = Color(red: 0.965, green: 0.549, blue: 0.612)

    static var veedAccentGradient: LinearGradient {
        LinearGradient(colors: [veedAccent, veedAccentDeep],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

extension Theme {
    /// The "dark studio" stage: charcoal-indigo with a soft key light from
    /// the top. Content (thumbnails, player) becomes the brightest thing on
    /// screen — the eye goes to the video, not the chrome.
    struct Studio: View {
        var body: some View {
            Theme.veedCanvas.ignoresSafeArea()
        }
    }
}

extension View {
    /// Put this screen on the light VEED canvas (forces a light scheme so
    /// system `.primary`/`.secondary` render as dark ink).
    func studioStage() -> some View {
        ZStack { Theme.Studio(); self }
            .tint(Theme.accent)
            .preferredColorScheme(.light)
    }

    /// Put this screen on the light VEED editing canvas. Forces a light
    /// color scheme so `.primary`/`.secondary` render as dark ink.
    func veedStage() -> some View {
        ZStack {
            Theme.veedCanvas.ignoresSafeArea()
            self
        }
        .tint(Theme.veedAccent)
        .preferredColorScheme(.light)
    }

    /// A clean white VEED panel/card with a hairline border and soft shadow.
    func veedCard(radius: CGFloat = 14, padding: CGFloat? = nil) -> some View {
        modifier(VeedCardBackground(radius: radius, padding: padding))
    }
}

/// White card used across the VEED light editing surfaces.
struct VeedCardBackground: ViewModifier {
    var radius: CGFloat = 14
    var padding: CGFloat? = nil

    func body(content: Content) -> some View {
        content
            .padding(padding ?? 0)
            .background(Theme.veedPanel, in: RoundedRectangle(cornerRadius: radius))
            .overlay(
                RoundedRectangle(cornerRadius: radius)
                    .strokeBorder(Theme.veedStroke, lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.05), radius: 10, y: 3)
    }
}

/// VEED-style pill control used in floating toolbars and dock headers.
struct VeedIconButtonStyle: ButtonStyle {
    var prominent = false
    var tint: Color = Theme.veedInk

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(prominent ? Color.white : tint)
            .frame(minWidth: 30, minHeight: 30)
            .padding(.horizontal, prominent ? 12 : 7)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(prominent
                          ? AnyShapeStyle(Theme.veedAccentGradient)
                          : AnyShapeStyle(Color.black.opacity(configuration.isPressed ? 0.10 : 0.05)))
            )
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

extension Animation {
    /// Strong ease-out (cubic-bezier 0.23,1,0.32,1) — built-in curves are too
    /// weak; UI motion stays under 300ms and never eases in.
    static func lsSnappy(_ duration: Double = 0.18) -> Animation {
        .timingCurve(0.23, 1, 0.32, 1, duration: duration)
    }
}

/// Press feedback for plain/card buttons: instant, on press — not on release.
struct PressableStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.82 : 1)
            .scaleEffect(reduceMotion || !configuration.isPressed ? 1 : 0.975)
            .animation(reduceMotion ? nil : .lsSnappy(0.12), value: configuration.isPressed)
    }
}

/// Soft elevated card used across panels.
struct CardBackground: ViewModifier {
    var radius: CGFloat = 14

    func body(content: Content) -> some View {
        content
            // Clean white VEED card: hairline border + soft shadow.
            .background(Theme.veedPanel, in: RoundedRectangle(cornerRadius: radius))
            .overlay(
                RoundedRectangle(cornerRadius: radius)
                    .strokeBorder(Theme.veedStroke, lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.06), radius: 14, y: 5)
    }
}

extension View {
    func lsCard(radius: CGFloat = 14) -> some View {
        modifier(CardBackground(radius: radius))
    }
}

/// The big glowing Record button.
struct RecordButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.title3.bold())
            .foregroundStyle(.white)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity)
            .background(Theme.recordGradient, in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.25), lineWidth: 1))
            .shadow(color: Theme.coral.opacity(configuration.isPressed ? 0.2 : 0.45),
                    radius: configuration.isPressed ? 6 : 14, y: 4)
            .opacity(configuration.isPressed ? 0.9 : 1)
            .scaleEffect(reduceMotion || !configuration.isPressed ? 1 : 0.97)
            .animation(reduceMotion ? nil : .spring(duration: 0.25), value: configuration.isPressed)
    }
}
