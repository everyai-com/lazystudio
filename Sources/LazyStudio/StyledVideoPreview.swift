import SwiftUI
import AVFoundation
import AVKit

/// A plain, controls-less video surface (AVPlayerLayer). The editor's transport
/// lives in the floating tool pill, so the preview shows only the picture —
/// which lets us scale and clip it for the zoom + framed-background look.
struct VideoLayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> PlayerLayerNSView {
        let v = PlayerLayerNSView()
        v.playerLayer.player = player
        v.playerLayer.videoGravity = .resizeAspect
        return v
    }

    func updateNSView(_ v: PlayerLayerNSView, context: Context) {
        if v.playerLayer.player !== player { v.playerLayer.player = player }
    }

    final class PlayerLayerNSView: NSView {
        let playerLayer = AVPlayerLayer()
        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer = CALayer()
            playerLayer.frame = bounds
            playerLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
            layer?.addSublayer(playerLayer)
        }
        required init?(coder: NSCoder) { fatalError() }
        override func layout() {
            super.layout()
            playerLayer.frame = bounds
        }
    }
}

/// The "ship polished" preview: the video sits in a framed background and a
/// live zoom punches in on the action — geometry matched to `styleComposition`
/// so what you see is what exports.
struct StyledVideoPreview: View {
    @ObservedObject var session: EditSession
    var showCaptions: Bool

    var body: some View {
        GeometryReader { geo in
            let vs = session.videoSize
            let bg = session.background
            let shorter = min(vs.width, vs.height)
            let padV = bg.isEnabled ? shorter * CGFloat(bg.padding) : 0
            let renderSize = CGSize(width: vs.width + padV * 2, height: vs.height + padV * 2)
            let scale = min(geo.size.width / renderSize.width, geo.size.height / renderSize.height)
            let renderFitted = CGSize(width: renderSize.width * scale, height: renderSize.height * scale)
            let originX = (geo.size.width - renderFitted.width) / 2
            let originY = (geo.size.height - renderFitted.height) / 2
            let cardSize = CGSize(width: vs.width * scale, height: vs.height * scale)
            let cornerR = bg.isEnabled ? shorter * CGFloat(bg.cornerRadius) * scale : 0
            let zoom = session.zoomSample(atSource: session.playhead)

            ZStack(alignment: .topLeading) {
                Color.black
                if bg.isEnabled {
                    LinearGradient(
                        colors: bg.preset.colors.map { Color(nsColor: $0) },
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    )
                    .frame(width: renderFitted.width, height: renderFitted.height)
                    .offset(x: originX, y: originY)
                }

                card(cardSize: cardSize, cornerR: cornerR, zoom: zoom,
                     shadowRadius: bg.isEnabled && bg.shadow ? max(6, padV * scale * 0.5) : 0)
                    .position(x: originX + padV * scale + cardSize.width / 2,
                              y: originY + padV * scale + cardSize.height / 2)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }

    private func card(cardSize: CGSize, cornerR: CGFloat,
                      zoom: (scale: Double, center: CGPoint),
                      shadowRadius: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: cornerR)
            .fill(Color.black)
            .overlay {
                VideoLayerView(player: session.player)
                    .scaleEffect(max(zoom.scale, 1),
                                 anchor: UnitPoint(x: zoom.center.x, y: zoom.center.y))
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerR))
            .overlay {
                if showCaptions {
                    CaptionPreviewOverlay(session: session).allowsHitTesting(false)
                }
            }
            .frame(width: cardSize.width, height: cardSize.height)
            .shadow(color: shadowRadius > 0 ? .black.opacity(0.4) : .clear,
                    radius: shadowRadius, y: shadowRadius > 0 ? 3 : 0)
    }
}
