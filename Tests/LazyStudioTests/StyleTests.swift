import Foundation
import Testing
import AVFoundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import LazyStudio

@Suite("Zoom math")
struct ZoomMathTests {
    @Test("No keyframes is identity")
    func identity() {
        let s = ZoomMath.sample([], atSource: 5)
        #expect(s.scale == 1)
        #expect(s.center.x == 0.5 && s.center.y == 0.5)
    }

    @Test("Holds the first/last keyframe outside the range")
    func clamping() {
        let frames = [
            ZoomKeyframe(time: 1, scale: 1, centerX: 0.5, centerY: 0.5),
            ZoomKeyframe(time: 2, scale: 2, centerX: 0.3, centerY: 0.7),
        ]
        #expect(ZoomMath.sample(frames, atSource: 0).scale == 1)
        #expect(ZoomMath.sample(frames, atSource: 9).scale == 2)
    }

    @Test("Eases smoothly between keyframes")
    func easing() {
        let frames = [
            ZoomKeyframe(time: 0, scale: 1, centerX: 0.5, centerY: 0.5),
            ZoomKeyframe(time: 1, scale: 3, centerX: 0.5, centerY: 0.5),
        ]
        let mid = ZoomMath.sample(frames, atSource: 0.5).scale
        #expect(mid > 1.5 && mid < 2.5)   // near the linear midpoint, smoothstepped
    }

    @Test("Auto-zoom clusters nearby clicks into one move")
    @MainActor
    func autoZoomClustering() async throws {
        let src = try await StyleTestSupport.makeVideo(seconds: 6, size: CGSize(width: 640, height: 360))
        defer { try? FileManager.default.removeItem(at: src) }
        let session = EditSession(url: src)
        await session.load()
        let clicks = [
            RecordedClick(time: 1.0, x: 0.2, y: 0.2),
            RecordedClick(time: 1.5, x: 0.25, y: 0.25),   // same cluster
            RecordedClick(time: 5.0, x: 0.8, y: 0.8),      // far apart → new cluster
        ]
        let moves = session.autoZoomFromClicks(clicks)
        #expect(moves == 2)
        #expect(!session.zoomKeyframes.isEmpty)
        // Every keyframe is a valid, in-bounds zoom.
        #expect(session.zoomKeyframes.allSatisfy { $0.scale >= 1 && $0.scale <= 5 })
    }
}

@Suite("Styled export")
struct StyledExportTests {
    @Test("Background padding enlarges the exported frame")
    @MainActor
    func backgroundPadsFrame() async throws {
        let src = try await StyleTestSupport.makeVideo(seconds: 2, size: CGSize(width: 640, height: 360))
        defer { try? FileManager.default.removeItem(at: src) }
        let session = EditSession(url: src)
        await session.load()
        session.background = VideoBackground(preset: .midnight, padding: 0.08,
                                             cornerRadius: 0.025, shadow: true)
        session.addZoom(atSource: 1.0, scale: 2.0)

        let out = src.deletingPathExtension().appendingPathExtension("styled.mp4")
        defer {
            try? FileManager.default.removeItem(at: out)
            try? FileManager.default.removeItem(at: src.deletingPathExtension().appendingPathExtension("lazystudio.json"))
        }
        let result = try await session.export(burnCaptions: false, social: false, to: out)

        let asset = AVURLAsset(url: result)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let size = try await track.load(.naturalSize)
        // 360-tall video, padding 0.08 of the shorter side ≈ 28px each side.
        #expect(size.height > 400)
        #expect(size.width > 680)
        let dur = try await CMTimeGetSeconds(asset.load(.duration))
        #expect(dur > 1.5)
    }

    @Test("GIF export writes a valid multi-frame looping GIF")
    @MainActor
    func gifExport() async throws {
        let src = try await StyleTestSupport.makeVideo(seconds: 2, size: CGSize(width: 480, height: 270))
        defer { try? FileManager.default.removeItem(at: src) }
        let session = EditSession(url: src)
        await session.load()
        let out = src.deletingPathExtension().appendingPathExtension("out.gif")
        defer {
            try? FileManager.default.removeItem(at: out)
            try? FileManager.default.removeItem(at: src.deletingPathExtension().appendingPathExtension("lazystudio.json"))
        }
        let result = try await session.exportGIF(to: out, fps: 10, maxWidth: 320)
        let data = try #require(try? Data(contentsOf: result))
        #expect(data.count > 0)
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        #expect(CGImageSourceGetType(source) == UTType.gif.identifier as CFString)
        #expect(CGImageSourceGetCount(source) > 5)   // multiple frames
    }

    @Test("Zoom-only export stays the native size and remains valid")
    @MainActor
    func zoomOnlyExport() async throws {
        let src = try await StyleTestSupport.makeVideo(seconds: 2, size: CGSize(width: 640, height: 360))
        defer { try? FileManager.default.removeItem(at: src) }
        let session = EditSession(url: src)
        await session.load()
        session.addZoom(atSource: 1.0, scale: 2.2)

        let out = src.deletingPathExtension().appendingPathExtension("zoom.mp4")
        defer {
            try? FileManager.default.removeItem(at: out)
            try? FileManager.default.removeItem(at: src.deletingPathExtension().appendingPathExtension("lazystudio.json"))
        }
        let result = try await session.export(burnCaptions: false, social: false, to: out)
        let asset = AVURLAsset(url: result)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let size = try await track.load(.naturalSize)
        #expect(size.width == 640 && size.height == 360)
    }
}

enum StyleTestSupport {
    /// Write a short solid-color H.264 test clip to a temp file.
    static func makeVideo(seconds: Double, size: CGSize) async throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("lazystudio-test-\(UUID().uuidString).mp4")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
                kCVPixelBufferWidthKey as String: Int(size.width),
                kCVPixelBufferHeightKey as String: Int(size.height),
            ])
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)

        let fps = 30
        let total = Int(seconds * Double(fps))
        for frame in 0..<total {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            guard let pool = adaptor.pixelBufferPool else { break }
            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
            guard let buffer = pb else { break }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let ctx = CGContext(
                data: CVPixelBufferGetBaseAddress(buffer),
                width: Int(size.width), height: Int(size.height),
                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
            ) {
                let t = CGFloat(frame) / CGFloat(max(total, 1))
                ctx.setFillColor(CGColor(red: t, green: 0.4, blue: 1 - t, alpha: 1))
                ctx.fill(CGRect(origin: .zero, size: size))
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            let time = CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(fps))
            adaptor.append(buffer, withPresentationTime: time)
        }
        input.markAsFinished()
        await writer.finishWriting()
        return url
    }
}
