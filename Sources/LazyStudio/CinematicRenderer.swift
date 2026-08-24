import Foundation
@preconcurrency import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import AppKit

/// Turns a raw screen capture into the shot people actually want to watch:
/// the screen floating on a backdrop with padding, rounded corners and a real
/// shadow, reframed to any aspect, pushed in on whatever was being clicked,
/// with the cursor drawn back in — smoothed and click-reactive.
///
/// It's one `AVVideoComposition` built from Core Image, so the *same* object
/// drives the live preview and the export. What you scrub is what you ship.
enum CinematicRenderer {

    /// Everything expensive is computed once and shared by every frame.
    /// A class (not a struct) so the per-frame closure captures one pointer;
    /// `@unchecked Sendable` because Core Image objects aren't marked Sendable
    /// but these are immutable after construction and only read.
    /// One drawable cursor shape: art plus the geometry to place it.
    struct CursorArt: @unchecked Sendable {
        let image: CIImage
        let hotX: Double
        let hotY: Double
        let width: Double
        let height: Double
    }

    private final class Context: @unchecked Sendable {
        let style: CinematicStyle
        let track: CursorTrack?
        let plan: ZoomPlan
        let keep: [AIEditor.EditPlan.Range]
        let canvas: CGRect
        let content: CGRect
        let framed: Bool
        let backdrop: CIImage?
        let mask: CIImage?
        let cursors: [CursorArt]
        let ring: CIImage?

        init(style: CinematicStyle, track: CursorTrack?, plan: ZoomPlan,
             keep: [AIEditor.EditPlan.Range], canvas: CGRect, content: CGRect,
             framed: Bool, backdrop: CIImage?, mask: CIImage?,
             cursors: [CursorArt], ring: CIImage?) {
            self.style = style; self.track = track; self.plan = plan
            self.keep = keep; self.canvas = canvas; self.content = content
            self.framed = framed; self.backdrop = backdrop; self.mask = mask
            self.cursors = cursors; self.ring = ring
        }

        /// Composition (edited) time → source-file time, so cursor and zoom
        /// data recorded against the raw take still line up after cuts.
        func sourceTime(_ t: Double) -> Double {
            guard !keep.isEmpty else { return t }
            var remaining = t
            for r in keep {
                let len = r.end - r.start
                if remaining <= len { return r.start + remaining }
                remaining -= len
            }
            return keep.last?.end ?? t
        }
    }

    /// Output canvas for a style — also what the export panel quotes.
    static func canvasSize(source: CGSize, style: CinematicStyle, social: Bool) -> CGSize {
        let ratio = style.aspect.ratio ?? (source.height > 0 ? source.width / source.height : 16.0 / 9)
        // Short side sets the quality tier so a 9:16 short isn't a postage
        // stamp just because 1080 was read as a height.
        let short: CGFloat = social ? 1080 : max(360, min(source.width, source.height))
        var w: CGFloat, h: CGFloat
        if ratio >= 1 { h = short; w = short * ratio } else { w = short; h = short / ratio }
        // H.264 wants even dimensions.
        w = (w / 2).rounded() * 2
        h = (h / 2).rounded() * 2
        return CGSize(width: w, height: h)
    }

    /// Build the composition. Returns nil when the style asks for nothing.
    ///
    /// Async because the composition has to read the asset's tracks first —
    /// the synchronous initializer does that load inline, which stalls
    /// whatever thread asks (and is deprecated as of macOS 15 for exactly
    /// that reason).
    static func videoComposition(
        sourceSize: CGSize,
        style: CinematicStyle,
        track: CursorTrack?,
        plan: ZoomPlan,
        keep: [AIEditor.EditPlan.Range],
        social: Bool,
        asset: AVAsset
    ) async -> AVMutableVideoComposition? {
        guard sourceSize.width > 0, sourceSize.height > 0 else { return nil }
        // A cursor track only helps if the real cursor isn't already baked in.
        let usableTrack: CursorTrack? = {
            guard style.smoothCursor, let track, track.systemCursorHidden,
                  !track.samples.isEmpty else { return nil }
            return track
        }()
        let activePlan = style.autoZoom ? plan : ZoomPlan()
        guard style.reframes || usableTrack != nil || !activePlan.isEmpty else { return nil }

        let canvasSize = canvasSize(source: sourceSize, style: style, social: social)
        let canvas = CGRect(origin: .zero, size: canvasSize)
        let framed = style.backdrop != .none
        let inset = framed ? CGFloat(style.padding) * min(canvasSize.width, canvasSize.height) : 0
        let content = canvas.insetBy(dx: inset, dy: inset)
        let radius = framed
            ? CGFloat(style.cornerRadius) * min(content.width, content.height) : 0

        let ciContext = CIContext(options: [.useSoftwareRenderer: false])
        let backdrop = framed
            ? makeBackdrop(style: style, canvas: canvas, content: content,
                           radius: radius, ciContext: ciContext)
            : nil
        let mask = framed ? makeMask(canvas: canvas, content: content, radius: radius) : nil

        var cursors: [CursorArt] = (usableTrack?.shapes ?? []).compactMap { shape in
            guard let data = Data(base64Encoded: shape.png),
                  let image = CIImage(data: data), image.extent.width > 0
            else { return nil }
            return CursorArt(image: image, hotX: shape.hotX, hotY: shape.hotY,
                             width: shape.width, height: shape.height)
        }
        // Capture hid the real pointer, so if none of the recorded shapes
        // survived we must draw *something* — a video with no cursor at all
        // is worse than a generic arrow.
        if usableTrack != nil, cursors.isEmpty, let fallback = makeArrow() {
            cursors = [fallback]
        }
        let ring = (usableTrack != nil && style.clickPop) ? makeRing() : nil

        let ctx = Context(style: style, track: usableTrack, plan: activePlan, keep: keep,
                          canvas: canvas, content: content, framed: framed,
                          backdrop: backdrop, mask: mask, cursors: cursors, ring: ring)

        guard let comp = try? await AVMutableVideoComposition.videoComposition(
            with: asset,
            applyingCIFiltersWithHandler: { request in
                request.finish(
                    with: render(request.sourceImage,
                                 at: request.compositionTime.seconds, ctx: ctx),
                    context: nil
                )
            }
        ) else { return nil }
        comp.renderSize = canvasSize
        comp.frameDuration = CMTime(value: 1, timescale: 60)
        return comp
    }

    // MARK: - Per-frame

    private static func render(_ source: CIImage, at compTime: Double, ctx: Context) -> CIImage {
        let extent = source.extent
        guard extent.width > 0, extent.height > 0 else { return source }
        let t = ctx.sourceTime(compTime)

        // 1. Cursor goes on in source coordinates, so it zooms with the pixels
        //    underneath it exactly like a real cursor would.
        var image = drawCursor(on: source, extent: extent, at: t, ctx: ctx)

        // 2. Choose the window of the source that ends up on screen: the
        //    target aspect, shrunk by the zoom, centered on the focus point.
        let aspect = ctx.content.width / ctx.content.height
        var bw = extent.width, bh = extent.width / aspect
        if bh > extent.height { bh = extent.height; bw = bh * aspect }

        let (scale, planCenter) = ctx.plan.state(at: t)
        let s = max(1, scale)
        let cw = bw / s, ch = bh / s

        var center = CGPoint(x: extent.midX, y: extent.midY)
        if s > 1.001 {
            var focus = planCenter
            // Drift toward where the pointer actually went, so a zoomed shot
            // doesn't strand the cursor at the edge of frame.
            if ctx.style.followCursor,
               let live = ctx.track?.smoothedPosition(at: t, window: 0.45) {
                focus = CGPoint(x: planCenter.x + (live.x - planCenter.x) * 0.55,
                                y: planCenter.y + (live.y - planCenter.y) * 0.55)
            }
            // Track coords are top-left; Core Image is bottom-left.
            center = CGPoint(x: extent.minX + focus.x, y: extent.maxY - focus.y)
            // Ease the framing back to dead-center as the zoom releases, or
            // the last frame of a move snaps.
            let blend = (scale - 1) / max(s - 1, 0.001)
            center = CGPoint(
                x: extent.midX + (center.x - extent.midX) * blend,
                y: extent.midY + (center.y - extent.midY) * blend
            )
        }
        let cx = min(max(center.x, extent.minX + cw / 2), extent.maxX - cw / 2)
        let cy = min(max(center.y, extent.minY + ch / 2), extent.maxY - ch / 2)
        let crop = CGRect(x: cx - cw / 2, y: cy - ch / 2, width: cw, height: ch)

        // 3. Fit that window into the content rect on the canvas.
        let k = ctx.content.width / crop.width
        image = image
            .cropped(to: crop)
            .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY)
                .concatenating(CGAffineTransform(scaleX: k, y: k))
                .concatenating(CGAffineTransform(translationX: ctx.content.minX,
                                                 y: ctx.content.minY)))

        // 4. Rounded corners over the backdrop.
        guard ctx.framed, let backdrop = ctx.backdrop, let mask = ctx.mask else {
            return image.cropped(to: ctx.canvas)
        }
        let blend = CIFilter.blendWithMask()
        blend.inputImage = image
        blend.backgroundImage = backdrop
        blend.maskImage = mask
        return (blend.outputImage ?? image).cropped(to: ctx.canvas)
    }

    /// Composite the recorded cursor (and its click ring) onto the frame.
    private static func drawCursor(on source: CIImage, extent: CGRect,
                                   at t: Double, ctx: Context) -> CIImage {
        guard let track = ctx.track,
              let pos = track.smoothedPosition(at: t) else { return source }
        var image = source

        // Ring first so the cursor sits on top of it.
        if ctx.style.clickPop, let ring = ctx.ring {
            for click in track.clicks where click.t <= t && t - click.t < 0.5 {
                let u = (t - click.t) / 0.5
                // Roughly four times the cursor at its widest — a tap you
                // notice, not a shockwave across the screen.
                let base = 45.0 * track.scale * ctx.style.cursorSize
                let size = base * (0.3 + 1.5 * eased(u))
                let alpha = max(0, 0.9 * pow(1 - u, 1.5))
                let r = ring.extent
                guard r.width > 0 else { continue }
                let f = size / r.width
                let x = extent.minX + click.x - size / 2
                let y = extent.maxY - click.y - size / 2
                let placed = ring
                    .transformed(by: CGAffineTransform(scaleX: f, y: f))
                    .transformed(by: CGAffineTransform(translationX: x, y: y))
                image = fade(placed, alpha).composited(over: image)
            }
        }

        // The pointer itself, squashed for a beat on each click.
        guard !ctx.cursors.isEmpty else { return image }
        let idx = min(max(track.shapeIndex(at: t) ?? 0, 0), ctx.cursors.count - 1)
        let art = ctx.cursors[idx]
        var mult = ctx.style.cursorSize
        if ctx.style.clickPop, let age = track.timeSinceClick(at: t, within: 0.22) {
            mult *= 1 - 0.16 * sin(.pi * age / 0.22)
        }
        let drawW = art.width * track.scale * mult
        let drawH = art.height * track.scale * mult
        let f = drawW / art.image.extent.width
        let left = pos.x - art.hotX * track.scale * mult
        let top = pos.y - art.hotY * track.scale * mult
        let placed = art.image
            .transformed(by: CGAffineTransform(scaleX: f, y: f))
            .transformed(by: CGAffineTransform(translationX: extent.minX + left,
                                               y: extent.maxY - top - drawH))
        return placed.composited(over: image)
    }

    private static func eased(_ x: Double) -> Double {
        let t = min(max(x, 0), 1)
        return 1 - (1 - t) * (1 - t)
    }

    private static func fade(_ image: CIImage, _ alpha: Double) -> CIImage {
        let f = CIFilter.colorMatrix()
        f.inputImage = image
        f.aVector = CIVector(x: 0, y: 0, z: 0, w: CGFloat(alpha))
        return f.outputImage ?? image
    }

    // MARK: - One-time art

    /// Backdrop plus the drop shadow the screen casts on it.
    private static func makeBackdrop(style: CinematicStyle, canvas: CGRect,
                                     content: CGRect, radius: CGFloat,
                                     ciContext: CIContext) -> CIImage? {
        let w = Int(canvas.width), h = Int(canvas.height)
        guard w > 0, h > 0,
              let cg = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                 bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }

        if style.backdrop == .desktop,
           let wallpaper = desktopWallpaper(canvas: canvas, ciContext: ciContext) {
            cg.draw(wallpaper, in: canvas)
        } else if let (a, b) = style.backdrop.gradient,
                  let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let gradient = CGGradient(colorsSpace: space,
                                            colors: [a.cgColor, b.cgColor] as CFArray,
                                            locations: [0, 1]) {
            cg.drawLinearGradient(gradient, start: CGPoint(x: 0, y: canvas.height),
                                  end: CGPoint(x: canvas.width, y: 0), options: [])
        } else {
            cg.setFillColor(NSColor.black.cgColor)
            cg.fill(canvas)
        }

        // The shadow is cast by a solid rounded rect that the mask will later
        // replace with the video — so only the shadow survives.
        if style.shadow > 0.001 {
            let blur = CGFloat(style.shadow) * min(canvas.width, canvas.height) * 0.055
            let drop = CGFloat(style.shadow) * min(canvas.width, canvas.height) * 0.018
            cg.saveGState()
            cg.setShadow(offset: CGSize(width: 0, height: -drop), blur: blur,
                         color: NSColor.black.withAlphaComponent(0.55 * style.shadow).cgColor)
            cg.setFillColor(NSColor.black.cgColor)
            cg.addPath(CGPath(roundedRect: content, cornerWidth: radius,
                              cornerHeight: radius, transform: nil))
            cg.fillPath()
            cg.restoreGState()
        }

        guard let image = cg.makeImage() else { return nil }
        return CIImage(cgImage: image)
    }

    /// White where the video shows, black where the backdrop does.
    private static func makeMask(canvas: CGRect, content: CGRect, radius: CGFloat) -> CIImage? {
        let w = Int(canvas.width), h = Int(canvas.height)
        guard w > 0, h > 0,
              let cg = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                 bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                 bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return nil }
        cg.setFillColor(NSColor.black.cgColor)
        cg.fill(canvas)
        cg.setFillColor(NSColor.white.cgColor)
        cg.addPath(CGPath(roundedRect: content, cornerWidth: radius,
                          cornerHeight: radius, transform: nil))
        cg.fillPath()
        guard let image = cg.makeImage() else { return nil }
        return CIImage(cgImage: image)
    }

    /// A plain macOS-shaped arrow, for when the recorded cursor art is
    /// missing or undecodable.
    private static func makeArrow() -> CursorArt? {
        let size = 80
        guard let cg = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                 bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        // Top-left tip, pointing down-right, in a y-up context.
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 8, y: 76))
        path.addLine(to: CGPoint(x: 8, y: 12))
        path.addLine(to: CGPoint(x: 26, y: 30))
        path.addLine(to: CGPoint(x: 38, y: 6))
        path.addLine(to: CGPoint(x: 50, y: 12))
        path.addLine(to: CGPoint(x: 38, y: 35))
        path.addLine(to: CGPoint(x: 58, y: 35))
        path.closeSubpath()
        cg.addPath(path)
        cg.setFillColor(NSColor.white.cgColor)
        cg.fillPath()
        cg.addPath(path)
        cg.setStrokeColor(NSColor.black.cgColor)
        cg.setLineWidth(3)
        cg.strokePath()
        guard let image = cg.makeImage() else { return nil }
        return CursorArt(image: CIImage(cgImage: image), hotX: 2, hotY: 2,
                         width: 20, height: 20)
    }

    /// The click ripple, drawn once at high resolution and scaled per frame.
    private static func makeRing() -> CIImage? {
        let size = 256
        guard let cg = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                 bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        let inset: CGFloat = 14
        let circle = CGRect(x: inset, y: inset,
                            width: CGFloat(size) - inset * 2,
                            height: CGFloat(size) - inset * 2)
        // A plain white ring disappears on a white app. Dark halo underneath,
        // white on top — the same trick that keeps the cursor readable.
        cg.setStrokeColor(NSColor.black.withAlphaComponent(0.35).cgColor)
        cg.setLineWidth(inset * 2)
        cg.strokeEllipse(in: circle)
        cg.setStrokeColor(NSColor.white.withAlphaComponent(0.95).cgColor)
        cg.setLineWidth(inset)
        cg.strokeEllipse(in: circle)
        guard let image = cg.makeImage() else { return nil }
        return CIImage(cgImage: image)
    }

    /// The user's own wallpaper, blurred and dimmed — the backdrop that always
    /// matches the video, because it's the same desktop it was recorded on.
    private static func desktopWallpaper(canvas: CGRect, ciContext: CIContext) -> CGImage? {
        guard let screen = NSScreen.main,
              let url = NSWorkspace.shared.desktopImageURL(for: screen),
              let source = CIImage(contentsOf: url) else { return nil }
        let e = source.extent
        guard e.width > 0, e.height > 0 else { return nil }
        // Aspect-fill the canvas, then blur hard so it reads as a backdrop
        // rather than competing with the content.
        let f = max(canvas.width / e.width, canvas.height / e.height)
        let scaled = source.transformed(by: CGAffineTransform(scaleX: f, y: f))
        let centered = scaled.transformed(by: CGAffineTransform(
            translationX: canvas.midX - scaled.extent.midX,
            y: canvas.midY - scaled.extent.midY))
        let blur = CIFilter.gaussianBlur()
        blur.inputImage = centered.clampedToExtent()
        blur.radius = Float(min(canvas.width, canvas.height) * 0.045)
        let dim = CIFilter.colorControls()
        dim.inputImage = blur.outputImage
        dim.brightness = -0.12
        dim.saturation = 1.1
        guard let out = dim.outputImage else { return nil }
        return ciContext.createCGImage(out, from: canvas)
    }
}
