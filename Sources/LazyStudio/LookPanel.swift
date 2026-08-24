import SwiftUI
import AppKit

/// The "make it look good" panel: backdrop, framing, aspect, auto-zoom and
/// cursor. Everything here is non-destructive and shows up in the player the
/// moment you touch it — the preview runs the exact composition the export
/// will run, so there's no "render and hope".
struct LookPanel: View {
    @ObservedObject var session: EditSession
    @State private var expanded = true

    private var style: CinematicStyle { session.style }

    /// Every control writes through here so persistence, re-planning and the
    /// live preview all happen in one place.
    private func update(_ change: (inout CinematicStyle) -> Void) {
        var next = session.style
        change(&next)
        session.apply(style: next)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.lsSnappy()) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Label("Look", systemImage: "wand.and.stars")
                        .font(.subheadline.bold())
                    Spacer()
                    Text(sizeLabel)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)

            if expanded {
                presets
                Divider().opacity(0.4)
                backdrops
                aspects
                if style.backdrop != .none { framing }
                Divider().opacity(0.4)
                zoom
                Divider().opacity(0.4)
                cursor
            }
        }
        .padding(12)
        .lsCard(radius: 12)
    }

    /// "1080 × 1920" — what you're actually about to export.
    private var sizeLabel: String {
        let s = CinematicRenderer.canvasSize(source: session.videoSize,
                                             style: style, social: true)
        return "\(Int(s.width))×\(Int(s.height))"
    }

    // MARK: Presets

    private var presets: some View {
        VStack(alignment: .leading, spacing: 6) {
            let columns = [GridItem(.adaptive(minimum: 76), spacing: 6)]
            LazyVGrid(columns: columns, alignment: .leading, spacing: 6) {
                ForEach(CinematicStyle.presets) { preset in
                    Button { session.apply(style: preset.style) } label: {
                        VStack(spacing: 3) {
                            Image(systemName: preset.symbol).font(.caption)
                            Text(preset.label)
                                .font(.caption2)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(Color.white.opacity(0.07),
                                    in: RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                    .help(preset.blurb)
                }
            }
        }
    }

    // MARK: Backdrop

    private var backdrops: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Backdrop").font(.caption2).foregroundStyle(.secondary)
            let columns = [GridItem(.adaptive(minimum: 40), spacing: 6)]
            LazyVGrid(columns: columns, alignment: .leading, spacing: 6) {
                ForEach(CinematicStyle.Backdrop.allCases) { option in
                    let selected = style.backdrop == option
                    Button { update { $0.backdrop = option } } label: {
                        swatch(option)
                            .frame(height: 26)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .strokeBorder(selected ? Theme.accent : .white.opacity(0.15),
                                                  lineWidth: selected ? 2 : 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .help(option.label)
                }
            }
            Text(style.backdrop == .none
                 ? "Raw frame, edge to edge — no padding, no corners, no shadow."
                 : style.backdrop.label)
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }

    @ViewBuilder
    private func swatch(_ option: CinematicStyle.Backdrop) -> some View {
        switch option {
        case .none:
            ZStack {
                Color.black.opacity(0.5)
                Image(systemName: "slash.circle").font(.caption2).foregroundStyle(.secondary)
            }
        case .desktop:
            ZStack {
                LinearGradient(colors: [.teal, .indigo],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                Image(systemName: "photo").font(.caption2).foregroundStyle(.white)
            }
        default:
            let colors = option.swatch.map { Color(nsColor: $0) }
            LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
        }
    }

    // MARK: Aspect

    private var aspects: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Shape").font(.caption2).foregroundStyle(.secondary)
            Picker("", selection: Binding(
                get: { style.aspect },
                set: { value in update { $0.aspect = value } }
            )) {
                ForEach(CinematicStyle.Aspect.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .controlSize(.mini)
            .labelsHidden()
            Text(style.aspect.hint).font(.caption2).foregroundStyle(.tertiary)
            if style.aspect == .vertical || style.aspect == .portrait {
                Text("Reframed by cropping around the zoom, not by squashing — so text stays readable.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: Framing

    private var framing: some View {
        VStack(alignment: .leading, spacing: 4) {
            slider("Padding", value: Binding(
                get: { style.padding },
                set: { v in update { $0.padding = v } }
            ), range: 0...0.18, format: { "\(Int($0 * 100))%" })
            slider("Corners", value: Binding(
                get: { style.cornerRadius },
                set: { v in update { $0.cornerRadius = v } }
            ), range: 0...0.06, format: { "\(Int($0 * 1000))" })
            slider("Shadow", value: Binding(
                get: { style.shadow },
                set: { v in update { $0.shadow = v } }
            ), range: 0...1, format: { "\(Int($0 * 100))%" })
        }
    }

    // MARK: Zoom

    private var zoom: some View {
        VStack(alignment: .leading, spacing: 5) {
            Toggle(isOn: Binding(
                get: { style.autoZoom },
                set: { v in update { $0.autoZoom = v } }
            )) {
                Label("Auto-zoom on clicks", systemImage: "plus.magnifyingglass")
                    .font(.caption)
            }
            .toggleStyle(.switch)
            .controlSize(.mini)
            .disabled(session.clickCount == 0)

            if session.clickCount == 0 {
                Text("No click track on this recording. Record again with LazyStudio 0.21+ and zooms plan themselves.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if style.autoZoom {
                Text("\(session.zoomPlan.moves.count) moves from \(session.clickCount) clicks — eased in and out, never linear.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                slider("Strength", value: Binding(
                    get: { style.zoomAmount },
                    set: { v in update { $0.zoomAmount = v } }
                ), range: 1.2...2.8, format: { String(format: "%.1f×", $0) })
                Toggle(isOn: Binding(
                    get: { style.followCursor },
                    set: { v in update { $0.followCursor = v } }
                )) {
                    Text("Drift toward the cursor").font(.caption)
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
            }
        }
    }

    // MARK: Cursor

    private var cursor: some View {
        VStack(alignment: .leading, spacing: 5) {
            Toggle(isOn: Binding(
                get: { style.smoothCursor },
                set: { v in update { $0.smoothCursor = v } }
            )) {
                Label("Smooth cursor", systemImage: "cursorarrow.motionlines")
                    .font(.caption)
            }
            .toggleStyle(.switch)
            .controlSize(.mini)
            .disabled(!session.hasCursorData)

            if !session.hasCursorData {
                Text("This take has the cursor baked into the pixels. New recordings hide it and redraw it here instead.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if style.smoothCursor {
                slider("Size", value: Binding(
                    get: { style.cursorSize },
                    set: { v in update { $0.cursorSize = v } }
                ), range: 1...3, format: { String(format: "%.1f×", $0) })
                Toggle(isOn: Binding(
                    get: { style.clickPop },
                    set: { v in update { $0.clickPop = v } }
                )) {
                    Text("Ripple on click").font(.caption)
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
            }
        }
    }

    // MARK: Bits

    private func slider(_ label: String, value: Binding<Double>,
                        range: ClosedRange<Double>,
                        format: @escaping (Double) -> String) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(width: 54, alignment: .leading)
            Slider(value: value, in: range)
                .controlSize(.mini)
            Text(format(value.wrappedValue))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.tertiary)
                .frame(width: 36, alignment: .trailing)
        }
    }
}
