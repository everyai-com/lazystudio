import Foundation
@preconcurrency import AVFoundation
import AppKit
import Darwin
import ImageIO
import UniformTypeIdentifiers

/// The recording IS the project: a list of keep/cut segments over the raw
/// file. The AI drafts the list, clicks revise it, nothing is destructive
/// until Export. Preview plays the live composition of kept segments.
@MainActor
final class EditSession: ObservableObject {
    struct Segment: Identifiable {
        let id = UUID()
        var start: Double
        var end: Double
        var kept: Bool
        /// Why the AI cut this piece ("silence", "retake"…), if it did.
        var note: String?
        var length: Double { end - start }
    }

    let url: URL
    let player = AVPlayer()
    @Published var duration: Double = 0
    /// Natural pixel size — the preview uses it to find where the video
    /// actually sits inside the letterboxed player.
    @Published var videoSize = CGSize(width: 16, height: 9)
    @Published var segments: [Segment] = []
    /// "Ship polished" style: a framed background and cinematic zoom moves.
    /// Rendered identically in the live preview and the export.
    @Published var background = VideoBackground.off { didSet { persistProject() } }
    @Published var zoomKeyframes: [ZoomKeyframe] = []
    @Published var isExporting = false
    @Published var filmstrip: [NSImage] = []
    @Published var transcript: [TranscriptSegment] = []
    @Published var isTranscribing = false
    @Published private(set) var transcriptionError: String?
    @Published private(set) var loadError: String?
    @Published private(set) var lastEditError: String?
    /// Playhead position in SOURCE time (pre-cut coordinates for the strip).
    @Published var playhead: Double = 0
    @Published var isPlaying = false
    private var timeObserver: Any?
    private var loadTask: Task<Void, Never>?
    private var hasLoaded = false
    private var transcriptionTask: Task<[TranscriptSegment], Error>?
    private var transcriptionTaskID: UUID?
    private var transcriptHasLoaded = false

    var hasCuts: Bool { segments.contains { !$0.kept } }
    /// Any framing/zoom active — decides whether export needs a video composition.
    var hasStyle: Bool { background.isEnabled || !zoomKeyframes.isEmpty }
    /// The (scale, center) the zoom is at for a given SOURCE moment — the live
    /// preview reads this every frame so a zoom looks the same as it exports.
    func zoomSample(atSource t: Double) -> (scale: Double, center: CGPoint) {
        ZoomMath.sample(zoomKeyframes, atSource: t)
    }
    var keptRanges: [AIEditor.EditPlan.Range] {
        segments.filter(\.kept).map { .init(start: $0.start, end: $0.end) }
    }
    var keptDuration: Double { segments.filter(\.kept).reduce(0) { $0 + $1.length } }

    init(url: URL) { self.url = url }

    func load() async {
        if hasLoaded { return }
        if let loadTask {
            await loadTask.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performLoad()
        }
        loadTask = task
        await task.value
        loadTask = nil
    }

    private func performLoad() async {
        let asset = AVURLAsset(url: url)
        do {
            duration = try await CMTimeGetSeconds(asset.load(.duration))
            guard duration.isFinite, duration > 0 else { throw SessionError.invalidSource }
            loadError = nil
        } catch {
            duration = 0
            segments = []
            loadError = error.localizedDescription
            return
        }
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let naturalSize = try? await track.load(.naturalSize),
           naturalSize.width > 0, naturalSize.height > 0 {
            let transform = (try? await track.load(.preferredTransform)) ?? .identity
            let displayedRect = CGRect(origin: .zero, size: naturalSize).applying(transform)
            let displayedSize = CGSize(width: abs(displayedRect.width),
                                       height: abs(displayedRect.height))
            videoSize = displayedSize.width > 0 && displayedSize.height > 0
                ? displayedSize : naturalSize
        }
        if !restoreProject() {
            segments = [Segment(start: 0, end: duration, kept: true)]
        }
        player.replaceCurrentItem(with: AVPlayerItem(asset: asset))
        loadFilmstrip()
        installPlayheadObserver()
        hasLoaded = true
        // Auto-transcript: subtitles are just there, no button hunting.
        if !transcriptHasLoaded { Task { await loadTranscript() } }
    }

    // MARK: - Durable project state

    /// The raw recording stays untouched. Edits live in a small, versioned
    /// sidecar and are atomically replaced after every user-visible mutation.
    private struct ProjectState: Codable {
        static let currentVersion = 1
        let version: Int
        let sourceDuration: Double
        let segments: [ProjectSegment]
        let transcript: [ProjectTranscriptSegment]
        let transcriptHasLoaded: Bool
        // Added after v1 shipped — optional so older sidecars still decode.
        var background: VideoBackground?
        var zoom: [ZoomKeyframe]?
    }

    private struct ProjectSegment: Codable {
        let start: Double
        let end: Double
        let kept: Bool
        let note: String?
    }

    private struct ProjectTranscriptSegment: Codable {
        let start: Double
        let end: Double
        let text: String
    }

    private var projectURL: URL {
        url.deletingPathExtension().appendingPathExtension("lazystudio.json")
    }

    @discardableResult
    private func restoreProject() -> Bool {
        guard let data = try? Data(contentsOf: projectURL),
              let saved = try? JSONDecoder().decode(ProjectState.self, from: data),
              saved.version == ProjectState.currentVersion,
              saved.sourceDuration.isFinite,
              abs(saved.sourceDuration - duration) < 0.25,
              !saved.segments.isEmpty else { return false }

        let ordered = saved.segments.sorted { $0.start < $1.start }
        var restored: [Segment] = []
        var cursor = 0.0
        for item in ordered {
            guard item.start.isFinite, item.end.isFinite,
                  item.start >= -0.001, item.end <= duration + 0.001,
                  item.end - item.start > 0.001,
                  abs(item.start - cursor) < 0.06 else { return false }
            let start = max(0, item.start)
            let end = min(duration, item.end)
            restored.append(Segment(start: start, end: end, kept: item.kept, note: item.note))
            cursor = end
        }
        guard abs(cursor - duration) < 0.06 else { return false }

        let restoredTranscript = saved.transcript.compactMap { item -> TranscriptSegment? in
            guard item.start.isFinite, item.end.isFinite,
                  item.start >= 0, item.end >= item.start,
                  item.start <= duration, !item.text.isEmpty else { return nil }
            return TranscriptSegment(start: item.start, end: min(item.end, duration), text: item.text)
        }.sorted { $0.start < $1.start }

        segments = restored
        transcript = restoredTranscript
        transcriptHasLoaded = saved.transcriptHasLoaded
        if let bg = saved.background { background = bg }
        if let z = saved.zoom {
            zoomKeyframes = z.filter {
                $0.time.isFinite && $0.time >= 0 && $0.time <= duration + 0.5
                    && $0.scale.isFinite && $0.scale >= 1 && $0.scale <= 6
            }.sorted { $0.time < $1.time }
        }
        return true
    }

    private func persistProject() {
        guard duration.isFinite, duration > 0, !segments.isEmpty else { return }
        let saved = ProjectState(
            version: ProjectState.currentVersion,
            sourceDuration: duration,
            segments: segments.map {
                ProjectSegment(start: $0.start, end: $0.end, kept: $0.kept, note: $0.note)
            },
            transcript: transcript.map {
                ProjectTranscriptSegment(start: $0.start, end: $0.end, text: $0.text)
            },
            transcriptHasLoaded: transcriptHasLoaded,
            background: background,
            zoom: zoomKeyframes
        )
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(saved)
            try data.write(to: projectURL, options: .atomic)
        } catch {
            // Keep editing in memory, but expose the durability failure instead
            // of silently promising that the project was saved.
            lastEditError = "Couldn't save this edit: \(error.localizedDescription)"
        }
    }

    // MARK: - Playhead / seek / play-pause

    private func installPlayheadObserver() {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 30), queue: .main
        ) { [weak self] t in
            Task { @MainActor in
                guard let self else { return }
                self.playhead = self.sourceTime(fromPlayer: t.seconds)
                self.isPlaying = self.player.rate != 0
            }
        }
    }

    /// Player time (composition skips cuts) → source-video time.
    func sourceTime(fromPlayer t: Double) -> Double {
        guard hasCuts else { return t }
        var remaining = t
        for r in keptRanges {
            let len = r.end - r.start
            if remaining <= len { return r.start + remaining }
            remaining -= len
        }
        return duration
    }

    /// Source-video time → player time; nil if that moment is cut.
    func playerTime(fromSource t: Double) -> Double? {
        guard hasCuts else { return t }
        var acc = 0.0
        for r in keptRanges {
            if t >= r.start && t <= r.end { return acc + (t - r.start) }
            if t < r.start { return acc }   // inside a cut → snap to next kept
            acc += r.end - r.start
        }
        return nil
    }

    /// Click anywhere on the strip to jump there.
    func seek(toSource t: Double) {
        let target = playerTime(fromSource: min(max(t, 0), duration)) ?? 0
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero)
        playhead = t
    }

    /// Spacebar.
    func togglePlay() {
        if player.rate != 0 { player.pause() } else { player.play() }
    }

    /// A row of thumbnails across the whole video, drawn under the strip.
    private func loadFilmstrip(count: Int = 14) {
        let url = url, duration = duration
        guard duration > 0 else { return }
        Task.detached(priority: .utility) {
            let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 160, height: 160)
            gen.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
            gen.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
            // Batch request: the generator decodes all frames in one optimized
            // pass instead of one awaited seek-and-decode per thumbnail.
            let times = (0..<count).map {
                CMTime(seconds: duration * (Double($0) + 0.5) / Double(count),
                       preferredTimescale: 600)
            }
            var byTime: [Double: NSImage] = [:]
            for await result in gen.images(for: times) {
                if let cg = try? result.image {
                    byTime[result.requestedTime.seconds] = NSImage(cgImage: cg, size: .zero)
                }
            }
            let final = times.compactMap { byTime[$0.seconds] }
            await MainActor.run { [weak self] in self?.filmstrip = final }
        }
    }

    /// Mark [from, to] as cut, splitting whatever segments it crosses.
    /// Used by the trim handles and the transcript's per-line delete.
    func markCut(from s: Double, to e: Double) async {
        await load()
        let s = max(0, min(s, duration)), e = max(s, min(e, duration))
        guard e - s > 0.05 else { return }
        pushUndo()
        var out: [Segment] = []
        for seg in segments {
            if seg.end <= s || seg.start >= e { out.append(seg); continue }
            if seg.start < s { out.append(Segment(start: seg.start, end: s, kept: seg.kept)) }
            out.append(Segment(start: max(seg.start, s), end: min(seg.end, e), kept: false))
            if seg.end > e { out.append(Segment(start: e, end: seg.end, kept: seg.kept)) }
        }
        segments = out.filter { $0.length > 0.05 }
        persistProject()
        await rebuildPreview()
    }

    /// On-device transcript so lines can be deleted like text (Loom-style).
    func loadTranscript() async {
        do {
            _ = try await ensureTranscript()
        } catch {
            // `transcriptionError` is published for the UI and export surfaces
            // it as a real error when captions were explicitly requested.
        }
    }

    @discardableResult
    private func ensureTranscript() async throws -> [TranscriptSegment] {
        if transcriptHasLoaded { return transcript }

        let task: Task<[TranscriptSegment], Error>
        let id: UUID
        if let existing = transcriptionTask, let existingID = transcriptionTaskID {
            task = existing
            id = existingID
        } else {
            id = UUID()
            let source = url
            task = Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                return try await Transcriber.transcribe(url: source)
            }
            transcriptionTask = task
            transcriptionTaskID = id
            isTranscribing = true
            transcriptionError = nil
        }

        do {
            let result = try await task.value.sorted { $0.start < $1.start }
            transcript = result
            transcriptHasLoaded = true
            transcriptionError = nil
            if transcriptionTaskID == id {
                transcriptionTask = nil
                transcriptionTaskID = nil
                isTranscribing = false
            }
            persistProject()
            return result
        } catch {
            if transcriptionTaskID == id {
                transcriptionTask = nil
                transcriptionTaskID = nil
                isTranscribing = false
            }
            transcriptionError = error.localizedDescription
            throw error
        }
    }

    /// Turn an AI keep-plan into visible kept/cut segments, labeling each
    /// cut with the AI's reason so the editor can show WHY.
    func apply(keep: [AIEditor.EditPlan.Range], cuts: [AIEditor.EditPlan.Cut]? = nil) async {
        await load()
        let normalized: [AIEditor.EditPlan.Range]
        do {
            normalized = try Self.normalizeKeepRanges(keep, duration: duration)
            lastEditError = nil
        } catch {
            lastEditError = error.localizedDescription
            return
        }
        pushUndo()
        var segs: [Segment] = []
        var cursor = 0.0
        func reason(for s: Double, _ e: Double) -> String? {
            let mid = (s + e) / 2
            return cuts?.first { mid >= $0.start && mid <= $0.end }?.reason
        }
        for r in normalized {
            let s = max(cursor, min(r.start, duration))
            let e = max(s, min(r.end, duration))
            if s > cursor + 0.05 {
                segs.append(Segment(start: cursor, end: s, kept: false, note: reason(for: cursor, s)))
            }
            if e > s { segs.append(Segment(start: s, end: e, kept: true)) }
            cursor = max(cursor, e)
        }
        if cursor < duration - 0.05 {
            segs.append(Segment(start: cursor, end: duration, kept: false, note: reason(for: cursor, duration)))
        }
        segments = segs
        persistProject()
        await rebuildPreview()
    }

    // MARK: - Undo / redo (value-type snapshots — cheap, reliable)

    @Published var canUndo = false
    @Published var canRedo = false
    private var undoStack: [[Segment]] = []
    private var redoStack: [[Segment]] = []

    private func pushUndo() {
        undoStack.append(segments)
        if undoStack.count > 100 { undoStack.removeFirst() }
        redoStack.removeAll()
        canUndo = true
        canRedo = false
    }

    func undo() async {
        await load()
        guard let prev = undoStack.popLast() else { return }
        redoStack.append(segments)
        segments = prev
        canUndo = !undoStack.isEmpty
        canRedo = true
        persistProject()
        await rebuildPreview()
    }

    func redo() async {
        await load()
        guard let next = redoStack.popLast() else { return }
        undoStack.append(segments)
        segments = next
        canUndo = true
        canRedo = !redoStack.isEmpty
        persistProject()
        await rebuildPreview()
    }

    /// Split the segment under the playhead (OpenCut/CapCut "S") — then any
    /// piece can be cut or kept on its own.
    func splitAtPlayhead() async {
        await load()
        let t = playhead
        guard let i = segments.firstIndex(where: { t > $0.start + 0.15 && t < $0.end - 0.15 })
        else { return }
        pushUndo()
        let seg = segments[i]
        segments[i] = Segment(start: seg.start, end: t, kept: seg.kept, note: seg.note)
        segments.insert(Segment(start: t, end: seg.end, kept: seg.kept, note: seg.note), at: i + 1)
        persistProject()
        await rebuildPreview()
    }

    /// OpenCut "Q": cut everything from the previous boundary to the playhead.
    /// Park the playhead where the good take resumes, hit Q, dead air gone.
    func cutLeftOfPlayhead() async {
        await load()
        let t = playhead
        guard let i = segments.firstIndex(where: { t > $0.start + 0.15 && t < $0.end - 0.15 })
        else { return }
        pushUndo()
        let seg = segments[i]
        segments[i] = Segment(start: seg.start, end: t, kept: false, note: "cut to here")
        segments.insert(Segment(start: t, end: seg.end, kept: seg.kept, note: seg.note), at: i + 1)
        persistProject()
        await rebuildPreview()
    }

    /// OpenCut "W": cut from the playhead to the next boundary.
    func cutRightOfPlayhead() async {
        await load()
        let t = playhead
        guard let i = segments.firstIndex(where: { t > $0.start + 0.15 && t < $0.end - 0.15 })
        else { return }
        pushUndo()
        let seg = segments[i]
        segments[i] = Segment(start: seg.start, end: t, kept: seg.kept, note: seg.note)
        segments.insert(Segment(start: t, end: seg.end, kept: false, note: "cut from here"), at: i + 1)
        persistProject()
        await rebuildPreview()
    }

    /// J/K/L-style speed control: L cycles 1×→1.5×→2×, K pauses.
    func cyclePlaybackSpeed() {
        let next: Float = switch player.rate {
        case 0..<1.2: 1.5
        case 1.2..<1.8: 2.0
        default: 1.0
        }
        player.rate = next
    }

    func nudge(by seconds: Double) {
        seek(toSource: playhead + seconds)
    }

    /// Click a segment to cut it or bring it back.
    func toggle(_ id: Segment.ID) async {
        await load()
        guard let i = segments.firstIndex(where: { $0.id == id }) else { return }
        pushUndo()
        segments[i].kept.toggle()
        persistProject()
        await rebuildPreview()
    }

    func revert() async {
        await load()
        guard duration > 0 else { return }
        pushUndo()
        segments = [Segment(start: 0, end: duration, kept: true)]
        persistProject()
        await rebuildPreview()
    }

    // MARK: - Zoom keyframes ("punch in on the action")

    /// A zoom move is really two keyframes: a fast punch-in and, unless another
    /// zoom follows, a punch-out back to full frame — so the emphasis reads as
    /// a deliberate beat, not a permanent crop. `center` is normalized video
    /// space (0…1, top-left origin).
    func addZoom(atSource t: Double, scale: Double = 2.0,
                 center: CGPoint = CGPoint(x: 0.5, y: 0.5),
                 hold: Double = 1.6, ramp: Double = 0.5) {
        let t = max(0, min(t, duration))
        let s = min(max(scale, 1), 5)
        let cx = min(max(center.x, 0), 1), cy = min(max(center.y, 0), 1)
        var frames = zoomKeyframes.filter { abs($0.time - t) > 0.08 }
        frames.append(ZoomKeyframe(time: max(0, t - ramp), scale: 1, centerX: cx, centerY: cy))
        frames.append(ZoomKeyframe(time: t, scale: s, centerX: cx, centerY: cy))
        let outAt = min(duration, t + hold)
        if outAt < duration - 0.15 {
            frames.append(ZoomKeyframe(time: outAt, scale: s, centerX: cx, centerY: cy))
            frames.append(ZoomKeyframe(time: min(duration, outAt + ramp),
                                       scale: 1, centerX: cx, centerY: cy))
        }
        zoomKeyframes = frames.sorted { $0.time < $1.time }
        persistProject()
    }

    /// Replace the whole zoom track — used by the AI auto-zoom pass and the
    /// MCP tool, which hand over a finished set of keyframes.
    func setZoomKeyframes(_ frames: [ZoomKeyframe]) {
        zoomKeyframes = frames.filter {
            $0.time.isFinite && $0.scale.isFinite && $0.scale >= 1 && $0.scale <= 6
        }.map {
            ZoomKeyframe(time: max(0, min($0.time, duration)),
                         scale: min(max($0.scale, 1), 5),
                         centerX: min(max($0.centerX, 0), 1),
                         centerY: min(max($0.centerY, 0), 1))
        }.sorted { $0.time < $1.time }
        persistProject()
    }

    func removeZoom(_ id: ZoomKeyframe.ID) {
        zoomKeyframes.removeAll { $0.id == id }
        persistProject()
    }

    func clearZooms() {
        guard !zoomKeyframes.isEmpty else { return }
        zoomKeyframes = []
        persistProject()
    }

    /// Turn recorded click positions into a zoom track — the "record lazily,
    /// ship polished" auto-zoom. Clicks close in time collapse into one hold.
    @discardableResult
    func autoZoomFromClicks(_ clicks: [RecordedClick], scale: Double = 2.0) -> Int {
        guard duration > 0 else { return 0 }
        // Group clicks within 2.5s of each other into a single sustained zoom.
        let ordered = clicks.filter { $0.time >= 0 && $0.time <= duration }
            .sorted { $0.time < $1.time }
        guard !ordered.isEmpty else { return 0 }
        struct Cluster { var start: Double; var end: Double; var x: Double; var y: Double; var n: Int }
        var clusters: [Cluster] = []
        for c in ordered {
            if var last = clusters.last, c.time - last.end <= 2.5 {
                last.end = c.time
                last.x += c.x; last.y += c.y; last.n += 1
                clusters[clusters.count - 1] = last
            } else {
                clusters.append(Cluster(start: c.time, end: c.time, x: c.x, y: c.y, n: 1))
            }
        }
        var frames: [ZoomKeyframe] = []
        let ramp = 0.45
        for cl in clusters {
            let cx = cl.x / Double(cl.n), cy = cl.y / Double(cl.n)
            let inStart = max(0, cl.start - ramp - 0.15)
            let inEnd = max(inStart + 0.1, cl.start - 0.15)
            let outStart = min(duration, cl.end + 0.9)
            let outEnd = min(duration, outStart + ramp)
            frames.append(ZoomKeyframe(time: inStart, scale: 1, centerX: cx, centerY: cy))
            frames.append(ZoomKeyframe(time: inEnd, scale: scale, centerX: cx, centerY: cy))
            frames.append(ZoomKeyframe(time: outStart, scale: scale, centerX: cx, centerY: cy))
            frames.append(ZoomKeyframe(time: outEnd, scale: 1, centerX: cx, centerY: cy))
        }
        setZoomKeyframes(frames)
        return clusters.count
    }

    /// Load the recording's click sidecar and turn it into a zoom track.
    /// Returns how many zoom moments were created (0 if no clicks were saved).
    @discardableResult
    func applyAutoZoomFromClicks(scale: Double = 2.0) -> Int {
        let sidecar = RecorderEngine.clicksURL(for: url)
        guard let data = try? Data(contentsOf: sidecar),
              let clicks = try? JSONDecoder().decode([RecordedClick].self, from: data),
              !clicks.isEmpty else { return 0 }
        return autoZoomFromClicks(clicks, scale: scale)
    }

    var hasRecordedClicks: Bool {
        FileManager.default.fileExists(atPath: RecorderEngine.clicksURL(for: url).path)
    }

    private func rebuildPreview() async {
        let asset = AVURLAsset(url: url)
        guard hasCuts else {
            player.replaceCurrentItem(with: AVPlayerItem(asset: asset))
            return
        }
        do {
            let comp = try await Self.composition(asset: asset, keep: keptRanges)
            player.replaceCurrentItem(with: AVPlayerItem(asset: comp))
            player.play()
            lastEditError = nil
        } catch {
            player.pause()
            player.replaceCurrentItem(with: nil)
            lastEditError = error.localizedDescription
        }
    }

    static func normalizeKeepRanges(
        _ raw: [AIEditor.EditPlan.Range], duration: Double
    ) throws -> [AIEditor.EditPlan.Range] {
        guard duration.isFinite, duration > 0 else { throw SessionError.invalidSource }
        var ranges = raw.compactMap { range -> AIEditor.EditPlan.Range? in
            guard range.start.isFinite, range.end.isFinite else { return nil }
            let start = min(max(0, range.start), duration)
            let end = min(max(0, range.end), duration)
            guard end - start > 0.001 else { return nil }
            return .init(start: start, end: end)
        }.sorted { lhs, rhs in
            lhs.start == rhs.start ? lhs.end < rhs.end : lhs.start < rhs.start
        }

        guard !ranges.isEmpty else { throw SessionError.nothingKept }
        var merged: [AIEditor.EditPlan.Range] = []
        for range in ranges {
            if let last = merged.last, range.start <= last.end + 0.001 {
                merged[merged.count - 1] = .init(start: last.start, end: max(last.end, range.end))
            } else {
                merged.append(range)
            }
        }
        ranges = merged
        guard ranges.reduce(0.0, { $0 + ($1.end - $1.start) }) > 0.01 else {
            throw SessionError.nothingKept
        }
        return ranges
    }

    static func composition(asset: AVURLAsset, keep: [AIEditor.EditPlan.Range]) async throws -> AVMutableComposition {
        let composition = AVMutableComposition()
        let duration = try await CMTimeGetSeconds(asset.load(.duration))
        let normalized = try normalizeKeepRanges(keep, duration: duration)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard !videoTracks.isEmpty else { throw SessionError.noVideoTrack }

        struct TrackPair {
            let source: AVAssetTrack
            let destination: AVMutableCompositionTrack
            let sourceRange: CMTimeRange
        }
        var pairs: [TrackPair] = []
        for track in videoTracks + audioTracks {
            if let compTrack = composition.addMutableTrack(
                withMediaType: track.mediaType,
                preferredTrackID: kCMPersistentTrackID_Invalid
            ) {
                if track.mediaType == .video,
                   let transform = try? await track.load(.preferredTransform) {
                    compTrack.preferredTransform = transform
                }
                let sourceRange = try await track.load(.timeRange)
                pairs.append(TrackPair(source: track, destination: compTrack, sourceRange: sourceRange))
            }
        }
        var cursor = CMTime.zero
        for range in normalized {
            let requested = CMTimeRange(
                start: CMTime(seconds: range.start, preferredTimescale: 600),
                end: CMTime(seconds: range.end, preferredTimescale: 600)
            )
            for pair in pairs {
                let intersection = CMTimeRangeGetIntersection(requested, otherRange: pair.sourceRange)
                guard intersection.isValid, !intersection.isEmpty,
                      intersection.duration > .zero else { continue }
                // A track may start later than the asset (or end slightly
                // earlier). Preserve that gap instead of shifting it and
                // desynchronizing audio from video.
                let insertionTime = cursor + (intersection.start - requested.start)
                try pair.destination.insertTimeRange(intersection, of: pair.source, at: insertionTime)
            }
            cursor = cursor + requested.duration
        }
        guard composition.duration.isValid, composition.duration > .zero else {
            throw SessionError.nothingKept
        }
        return composition
    }

    /// Render exactly what the strip shows → "(edited).mp4" next to the raw
    /// file. Always writes an .srt; optionally burns styled subtitles in.
    func export(burnCaptions: Bool = false, social: Bool = false,
                to destination: URL? = nil) async throws -> URL {
        guard !isExporting else { throw SessionError.exportInProgress }
        isExporting = true
        defer { isExporting = false }
        await load()
        guard loadError == nil, duration > 0 else { throw SessionError.invalidSource }
        let normalized = try Self.normalizeKeepRanges(keptRanges, duration: duration)
        if burnCaptions {
            let captions: [TranscriptSegment]
            do {
                captions = try await ensureTranscript()
            } catch {
                throw SessionError.captionsUnavailable(error.localizedDescription)
            }
            guard !captions.isEmpty else {
                throw SessionError.captionsUnavailable("No speech was detected in this video.")
            }
        } else if transcriptionTask != nil {
            // An automatic transcription is already in flight. Reuse it for
            // sidecars, but never block a caption-free export on its failure.
            _ = try? await ensureTranscript()
        }

        let comp = try await Self.composition(asset: AVURLAsset(url: url), keep: normalized)
        let output = destination ?? url.deletingPathExtension().appendingPathExtension("edited.mp4")
        // Social: 1080p H.264 — retina captures are 4–5K wide and platforms
        // just re-compress them badly; a clean 1080p upload looks sharper on
        // YouTube/TikTok/Instagram and is a fraction of the size.
        let preset = social ? AVAssetExportPreset1920x1080 : AVAssetExportPresetHighestQuality
        let wantsCaptions = burnCaptions && !transcript.isEmpty
        let videoComposition: AVVideoComposition?
        if wantsCaptions || hasStyle {
            videoComposition = try await styleComposition(for: comp, captions: wantsCaptions)
        } else {
            videoComposition = nil
        }
        try await Self.exportComposition(
            comp, presetName: preset, sourceURL: url,
            destination: output, videoComposition: videoComposition
        )

        // Sidecar captions for YouTube (.srt) and web players (.vtt) either way.
        if !transcript.isEmpty {
            let srt = AIEditor.srt(segments: transcript, keep: normalized)
            do {
                try srt.write(to: output.deletingPathExtension().appendingPathExtension("srt"),
                              atomically: true, encoding: .utf8)
            // WebVTT is the same cue list with dot milliseconds and a header.
                let vtt = "WEBVTT\n\n" + srt.replacingOccurrences(
                    of: #"(\d{2}:\d{2}:\d{2}),(\d{3})"#, with: "$1.$2", options: .regularExpression
                )
                try vtt.write(to: output.deletingPathExtension().appendingPathExtension("vtt"),
                              atomically: true, encoding: .utf8)
            } catch {
                throw SessionError.sidecarFailed(output: output, reason: error.localizedDescription)
            }
        }
        return output
    }

    /// Export the kept timeline as an animated GIF — great for bug repros and
    /// chat. GIFs ignore audio and captions; background/zoom aren't baked in
    /// (they need the video compositor), so this renders the clean trimmed clip
    /// scaled down and looping. Writes to a hidden staging file, then swaps in.
    func exportGIF(to destination: URL, fps: Double = 15, maxWidth: CGFloat = 640) async throws -> URL {
        guard !isExporting else { throw SessionError.exportInProgress }
        isExporting = true
        defer { isExporting = false }
        await load()
        guard loadError == nil, duration > 0 else { throw SessionError.invalidSource }
        let normalized = try Self.normalizeKeepRanges(keptRanges, duration: duration)
        let comp = try await Self.composition(asset: AVURLAsset(url: url), keep: normalized)
        let compDur = CMTimeGetSeconds(comp.duration)
        guard compDur.isFinite, compDur > 0 else { throw SessionError.nothingKept }

        let gen = AVAssetImageGenerator(asset: comp)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: maxWidth, height: 4096)
        // A little tolerance keeps frame extraction fast and smooth.
        let tol = CMTime(seconds: 1.0 / (fps * 2), preferredTimescale: 600)
        gen.requestedTimeToleranceBefore = tol
        gen.requestedTimeToleranceAfter = tol

        let step = 1.0 / fps
        let frameCount = min(600, max(1, Int(compDur / step)))
        let delay = step

        let directory = destination.deletingLastPathComponent()
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDir),
              isDir.boolValue else { throw SessionError.invalidDestination }
        let stem = destination.deletingPathExtension().lastPathComponent
        let staging = directory.appendingPathComponent(".\(stem).lazystudio-\(UUID().uuidString).gif")
        defer { try? FileManager.default.removeItem(at: staging) }

        guard let dest = CGImageDestinationCreateWithURL(
            staging as CFURL, UTType.gif.identifier as CFString, frameCount, nil
        ) else { throw SessionError.gifFailed }
        CGImageDestinationSetProperties(dest, [
            kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]
        ] as CFDictionary)
        let frameProps = [
            kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay]
        ] as CFDictionary

        var wrote = 0
        for i in 0..<frameCount {
            try Task.checkCancellation()
            let t = CMTime(seconds: Double(i) * step, preferredTimescale: 600)
            guard let cg = try? await gen.image(at: t).image else { continue }
            CGImageDestinationAddImage(dest, cg, frameProps)
            wrote += 1
        }
        guard wrote > 0, CGImageDestinationFinalize(dest) else { throw SessionError.gifFailed }

        let result = staging.path.withCString { s in
            destination.path.withCString { d in Darwin.rename(s, d) }
        }
        if result != 0 {
            let code = errno
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code),
                          userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(code))])
        }
        return destination
    }

    /// Render beside the destination and atomically rename only after the
    /// staged file has proved to be a readable, non-empty video. POSIX rename
    /// on one volume replaces an old output in a single filesystem operation.
    static func exportComposition(
        _ composition: AVAsset,
        presetName: String,
        sourceURL: URL,
        destination: URL,
        videoComposition: AVVideoComposition? = nil
    ) async throws {
        let source = sourceURL.standardizedFileURL.resolvingSymlinksInPath()
        let output = destination.standardizedFileURL.resolvingSymlinksInPath()
        guard source.path != output.path else { throw SessionError.destinationIsSource }
        if let sourceID = try? source.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier as? NSObject,
           let outputID = try? output.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier as? NSObject,
           sourceID.isEqual(outputID) {
            throw SessionError.destinationIsSource
        }

        let directory = destination.deletingLastPathComponent()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { throw SessionError.invalidDestination }
        let stem = destination.deletingPathExtension().lastPathComponent
        let staging = directory.appendingPathComponent(
            ".\(stem).lazystudio-\(UUID().uuidString).mp4"
        )
        defer { try? FileManager.default.removeItem(at: staging) }

        guard let exporter = AVAssetExportSession(asset: composition, presetName: presetName) else {
            throw AIEditor.PolishError.exportFailed
        }
        exporter.videoComposition = videoComposition
        try Task.checkCancellation()
        try await exporter.export(to: staging, as: .mp4)
        try Task.checkCancellation()

        let values = try staging.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true, (values.fileSize ?? 0) > 0 else {
            throw SessionError.invalidStagedExport
        }
        let stagedAsset = AVURLAsset(url: staging)
        let stagedDuration = try await CMTimeGetSeconds(stagedAsset.load(.duration))
        let stagedVideoTracks = try await stagedAsset.loadTracks(withMediaType: .video)
        guard stagedDuration.isFinite, stagedDuration > 0, !stagedVideoTracks.isEmpty else {
            throw SessionError.invalidStagedExport
        }

        let result = staging.path.withCString { stagedPath in
            destination.path.withCString { destinationPath in
                Darwin.rename(stagedPath, destinationPath)
            }
        }
        if result != 0 {
            let code = errno
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [
                NSLocalizedDescriptionKey: String(cString: strerror(code))
            ])
        }
    }

    // MARK: - Tasteful burned-in subtitles

    /// The five caption looks that dominate social in 2026 — see export panel.
    enum CaptionStyle: String, CaseIterable, Identifiable {
        case boldPop   // dark rounded box, white heavy text, word pop-in (TikTok)
        case hormozi   // huge white + black stroke, active word yellow (karaoke)
        case outline   // classic bold white with thick black outline, no box
        case pill      // yellow pill background, black text (CapCut style)
        case minimal   // small clean lowercase, subtle, no animation

        var id: String { rawValue }
        var label: String {
            switch self {
            case .boldPop: "Bold Pop"
            case .hormozi: "Hormozi"
            case .outline: "Outline"
            case .pill: "Yellow Pill"
            case .minimal: "Minimal"
            }
        }
        var uppercased: Bool { self != .minimal }
        var weight: NSFont.Weight { self == .minimal ? .semibold : .heavy }
        var sizeFactor: CGFloat {
            switch self {
            case .hormozi: 0.055
            case .minimal: 0.032
            default: 0.045
            }
        }
        var strokes: Bool { self == .boldPop || self == .hormozi || self == .outline }
        var textColor: NSColor { self == .pill ? .black : .white }
        var boxColor: NSColor? {
            switch self {
            case .boldPop: NSColor.black.withAlphaComponent(0.55)
            case .pill: NSColor.systemYellow
            default: nil
            }
        }
        /// Words appear as they're spoken vs whole block at once.
        var popIn: Bool { self == .boldPop }
        /// Karaoke: the word being spoken flips to this color.
        var highlight: NSColor? { self == .hormozi ? .systemYellow : nil }

        static var current: CaptionStyle {
            CaptionStyle(rawValue: UserDefaults.standard.string(forKey: "captionStyle") ?? "") ?? .boldPop
        }

        /// User size choice (S/M/L) — scales both export burn and live preview.
        static var sizeMultiplier: CGFloat {
            switch UserDefaults.standard.string(forKey: "captionSize") {
            case "S": 0.75
            case "L": 1.3
            default: 1.0
            }
        }
    }

    /// Replace the spoken words between two source timestamps with new text —
    /// the new words share the same time span, spaced evenly. This is how
    /// "edit the subtitles" works without touching audio.
    func replaceTranscript(from start: Double, to end: Double, with text: String) {
        let newWords = text.split(separator: " ").map(String.init).filter { !$0.isEmpty }
        var kept = transcript.filter { $0.end <= start || $0.start >= end }
        transcriptHasLoaded = true
        guard !newWords.isEmpty else {
            transcript = kept
            persistProject()
            return
        }
        let span = max(end - start, 0.3)
        let per = span / Double(newWords.count)
        let inserted = newWords.enumerated().map { i, w in
            TranscriptSegment(start: start + per * Double(i),
                              end: start + per * Double(i + 1),
                              text: w)
        }
        kept.append(contentsOf: inserted)
        transcript = kept.sorted { $0.start < $1.start }
        persistProject()
    }

    /// Clip transcript intervals against kept ranges before remapping. Requiring
    /// both endpoints to survive drops words that cross an edit boundary.
    static func remappedTranscriptSegments(
        _ segments: [TranscriptSegment], keep: [AIEditor.EditPlan.Range]
    ) -> [TranscriptSegment] {
        let orderedKeep = keep.sorted { $0.start < $1.start }
        var result: [TranscriptSegment] = []
        var offset = 0.0
        for range in orderedKeep {
            guard range.start.isFinite, range.end.isFinite, range.end > range.start else { continue }
            for segment in segments {
                let start = max(segment.start, range.start)
                let end = min(segment.end, range.end)
                guard end > start else { continue }
                result.append(TranscriptSegment(
                    start: offset + (start - range.start),
                    end: offset + (end - range.start),
                    text: segment.text
                ))
            }
            offset += range.end - range.start
        }
        return result.sorted { lhs, rhs in
            lhs.start == rhs.start ? lhs.end < rhs.end : lhs.start < rhs.start
        }
    }

    struct CaptionWord { let start: Double; let text: String }
    struct CaptionBlock {
        let start: Double
        var end: Double
        let words: [CaptionWord]
    }

    /// What the caption looks like at this moment of playback — the editor
    /// overlays it live so picking a style shows instantly, before export.
    struct LiveCaption {
        /// (word, already spoken, is the word being spoken right now)
        let words: [(text: String, spoken: Bool, current: Bool)]
    }

    func liveCaption(at sourceT: Double) -> LiveCaption? {
        guard !transcript.isEmpty, let t = playerTime(fromSource: sourceT) else { return nil }
        guard let block = captionBlocks().first(where: { t >= $0.start && t < $0.end })
        else { return nil }
        let starts = block.words.map(\.start)
        return LiveCaption(words: block.words.enumerated().map { i, w in
            let next = i + 1 < starts.count ? starts[i + 1] : block.end
            return (w.text, w.start <= t, w.start <= t && t < next)
        })
    }

    /// Short 3–5 word blocks, like good social captions — not paragraphs.
    /// Splits on real pauses and sentence ends so blocks read naturally,
    /// and keeps per-word timing for the TikTok-style pop-in.
    func captionBlocks() -> [CaptionBlock] {
        var blocks: [CaptionBlock] = []
        var words: [CaptionWord] = []
        var s: Double?
        var e = 0.0
        func flush() {
            guard let bs = s, !words.isEmpty else { return }
            blocks.append(CaptionBlock(start: bs, end: max(e, bs + 0.9), words: words))
            words = []; s = nil
        }
        for seg in Self.remappedTranscriptSegments(transcript, keep: keptRanges) {
            let rs = seg.start, re = seg.end
            // A real pause ends the block — captions shouldn't linger over silence.
            if s != nil, rs - e > 0.8 { flush() }
            if s == nil { s = rs }
            let clean = seg.text.trimmingCharacters(in: .whitespaces)
            words.append(CaptionWord(
                start: rs,
                text: CaptionStyle.current.uppercased ? clean.uppercased() : clean
            ))
            e = re
            let endsSentence = seg.text.hasSuffix(".") || seg.text.hasSuffix("?")
                || seg.text.hasSuffix("!") || seg.text.hasSuffix(",")
            if words.count >= 5 || e - (s ?? e) >= 2.2 || endsSentence { flush() }
        }
        flush()
        // Never two blocks on screen at once.
        for i in blocks.indices.dropLast() where blocks[i].end > blocks[i + 1].start {
            blocks[i].end = blocks[i + 1].start
        }
        return blocks
    }

    /// Builds the export video composition: a framed background, cinematic zoom
    /// on the video layer, and burned-in captions — whichever are active. The
    /// live preview (`StyledVideoPreview`) mirrors this geometry exactly.
    private func styleComposition(for comp: AVMutableComposition, captions: Bool) async throws -> AVMutableVideoComposition {
        let videoComp = try await AVMutableVideoComposition.videoComposition(withPropertiesOf: comp)
        let contentSize = videoComp.renderSize
        guard contentSize.width > 1, contentSize.height > 1 else { return videoComp }

        // Frame geometry: the video sits at `videoRect` inside `renderSize`.
        // Padding is rounded to a whole pixel so the render stays H.264-even.
        let bg = background
        let shorter = min(contentSize.width, contentSize.height)
        let pad = (bg.isEnabled ? (shorter * CGFloat(bg.padding)).rounded() : 0)
        let renderSize = CGSize(width: contentSize.width + pad * 2,
                                height: contentSize.height + pad * 2)
        let videoRect = CGRect(x: pad, y: pad, width: contentSize.width, height: contentSize.height)
        let cornerR = bg.isEnabled ? shorter * CGFloat(bg.cornerRadius) : 0
        videoComp.renderSize = renderSize

        let parent = CALayer()
        parent.frame = CGRect(origin: .zero, size: renderSize)

        // Gradient (or solid) background filling the whole canvas.
        if bg.isEnabled {
            let grad = CAGradientLayer()
            grad.frame = parent.frame
            grad.colors = bg.preset.colors.map(\.cgColor)
            grad.startPoint = CGPoint(x: 0, y: 1)   // visually top-leading…
            grad.endPoint = CGPoint(x: 1, y: 0)     // …to bottom-trailing
            parent.addSublayer(grad)

            if bg.shadow {
                let shadow = CALayer()
                shadow.frame = videoRect
                shadow.backgroundColor = NSColor.black.cgColor
                shadow.cornerRadius = cornerR
                shadow.shadowColor = NSColor.black.cgColor
                shadow.shadowOpacity = 0.4
                shadow.shadowRadius = max(6, pad * 0.5)
                shadow.shadowOffset = CGSize(width: 0, height: -pad * 0.2)
                parent.addSublayer(shadow)
            }
        }

        // The video card: a clipped, rounded container the video layer fills.
        let clip = CALayer()
        clip.frame = videoRect
        clip.masksToBounds = true
        clip.cornerRadius = cornerR
        parent.addSublayer(clip)

        let videoLayer = CALayer()
        videoLayer.frame = CGRect(origin: .zero, size: contentSize)
        clip.addSublayer(videoLayer)

        // Cinematic zoom: sample the eased track densely (in composition time,
        // remapped through cuts) into a transform keyframe animation.
        if !zoomKeyframes.isEmpty {
            let compDur = CMTimeGetSeconds(comp.duration)
            if compDur.isFinite, compDur > 0.1 {
                let steps = min(1500, max(2, Int(compDur * 20)))
                var values: [NSValue] = []
                var keyTimes: [NSNumber] = []
                for i in 0...steps {
                    let frac = Double(i) / Double(steps)
                    let src = sourceTime(fromPlayer: frac * compDur)
                    let s = ZoomMath.sample(zoomKeyframes, atSource: src)
                    values.append(NSValue(caTransform3D:
                        ZoomMath.transform(scale: s.scale, center: s.center, size: contentSize)))
                    keyTimes.append(NSNumber(value: frac))
                }
                let anim = CAKeyframeAnimation(keyPath: "transform")
                anim.values = values
                anim.keyTimes = keyTimes
                anim.duration = compDur
                anim.calculationMode = .linear
                anim.beginTime = AVCoreAnimationBeginTimeAtZero
                anim.isRemovedOnCompletion = false
                anim.fillMode = .forwards
                videoLayer.add(anim, forKey: "zoom")
            }
        }

        guard captions, !transcript.isEmpty else {
            videoComp.animationTool = AVVideoCompositionCoreAnimationTool(
                postProcessingAsVideoLayer: videoLayer, in: parent
            )
            return videoComp
        }

        // Captions are positioned within the video rect (not the padding) and
        // sized from the video's own height, so the look matches the preview.
        let size = contentSize
        let style = CaptionStyle.current
        let fontSize = max(18, size.height * style.sizeFactor * CaptionStyle.sizeMultiplier)
        let font = NSFont.systemFont(ofSize: fontSize, weight: style.weight)
        var attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: style.textColor,
        ]
        if style.strokes {
            attrs[.strokeColor] = NSColor.black
            attrs[.strokeWidth] = -3.0
        }
        // Karaoke variant of the same word, in the highlight color.
        var highlightAttrs = attrs
        if let hi = style.highlight { highlightAttrs[.foregroundColor] = hi }
        let spaceW = ("  " as NSString).size(withAttributes: [.font: font]).width
        let lineH = fontSize * 1.35
        let maxLineW = size.width * 0.86
        let padX = fontSize * 0.7
        let padY = fontSize * 0.45

        func fade(_ from: Float, _ to: Float, at t: Double, dur: Double) -> CABasicAnimation {
            let a = CABasicAnimation(keyPath: "opacity")
            a.fromValue = from
            a.toValue = to
            a.duration = dur
            a.beginTime = AVCoreAnimationBeginTimeAtZero + max(t, 0.001)
            a.fillMode = .forwards
            a.isRemovedOnCompletion = false
            return a
        }

        // CATextLayer silently renders nothing inside AVAssetExportSession, so
        // words are pre-rendered to bitmaps and shown via plain CALayers.
        func rasterize(_ string: String, _ attrs: [NSAttributedString.Key: Any]) -> (image: CGImage, size: CGSize)? {
            let str = NSAttributedString(string: string, attributes: attrs)
            var s = str.size()
            s = CGSize(width: ceil(s.width) + 8, height: ceil(s.height) + 8)
            let scale: CGFloat = 2
            guard let ctx = CGContext(
                data: nil, width: Int(s.width * scale), height: Int(s.height * scale),
                bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
            ctx.scaleBy(x: scale, y: scale)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            str.draw(at: NSPoint(x: 4, y: 4))
            NSGraphicsContext.restoreGraphicsState()
            guard let img = ctx.makeImage() else { return nil }
            return (img, s)
        }

        for block in captionBlocks() {
            // Measure every word, wrap into up to two centered lines.
            let measured = block.words.map { w in
                (word: w, width: (w.text as NSString).size(withAttributes: attrs).width)
            }
            var lines: [[(word: CaptionWord, width: CGFloat)]] = [[]]
            var lineW: CGFloat = 0
            for m in measured {
                if lineW > 0, lineW + spaceW + m.width > maxLineW {
                    lines.append([]); lineW = 0
                }
                lines[lines.count - 1].append(m)
                lineW += (lineW > 0 ? spaceW : 0) + m.width
            }
            let lineWidths = lines.map { line in
                line.reduce(CGFloat(0)) { $0 + $1.width } + spaceW * CGFloat(max(0, line.count - 1))
            }
            let blockW = (lineWidths.max() ?? 0) + padX * 2
            let blockH = lineH * CGFloat(lines.count) + padY * 2

            // Container (a rounded backdrop when the style wants one)…
            let box = CALayer()
            box.frame = CGRect(x: videoRect.minX + (size.width - blockW) / 2,
                               y: videoRect.minY + size.height * 0.07,
                               width: blockW, height: blockH)
            if let bg = style.boxColor {
                box.backgroundColor = bg.cgColor
                box.cornerRadius = min(blockH / 4, fontSize * 0.5)
            }
            box.opacity = 0
            box.add(fade(0, 1, at: block.start, dur: 0.12), forKey: "in")
            box.add(fade(1, 0, at: block.end, dur: 0.1), forKey: "out")
            parent.addSublayer(box)

            // …and each word pops in the moment it's spoken (TikTok-style).
            var wordIndex = 0
            for (li, line) in lines.enumerated() {
                var x = (blockW - lineWidths[li]) / 2
                // CALayer y grows upward: first line sits at the top.
                let y = blockH - padY - lineH * CGFloat(li + 1)
                for m in line {
                    defer { wordIndex += 1 }
                    guard let (img, imgSize) = rasterize(m.word.text, attrs) else { continue }
                    let text = CALayer()
                    text.contents = img
                    text.contentsScale = 2
                    // -4 offsets the rasterization padding so glyphs align.
                    let frame = CGRect(x: x - 4, y: y - 4 + (lineH - imgSize.height + 8) / 2,
                                       width: imgSize.width, height: imgSize.height)
                    text.frame = frame
                    text.opacity = 0
                    let inAt = style.popIn ? max(block.start, m.word.start) : block.start
                    text.add(fade(0, 1, at: inAt, dur: 0.08), forKey: "in")
                    text.add(fade(1, 0, at: block.end, dur: 0.1), forKey: "out")
                    box.addSublayer(text)

                    // Karaoke: yellow copy of the word on top while it's spoken.
                    if style.highlight != nil,
                       let (hiImg, _) = rasterize(m.word.text, highlightAttrs) {
                        let next = wordIndex + 1 < block.words.count
                            ? block.words[wordIndex + 1].start : block.end
                        let hi = CALayer()
                        hi.contents = hiImg
                        hi.contentsScale = 2
                        hi.frame = frame
                        hi.opacity = 0
                        hi.add(fade(0, 1, at: max(block.start, m.word.start), dur: 0.05), forKey: "in")
                        hi.add(fade(1, 0, at: next, dur: 0.08), forKey: "out")
                        box.addSublayer(hi)
                    }
                    x += m.width + spaceW
                }
            }
        }

        videoComp.animationTool = AVVideoCompositionCoreAnimationTool(
            postProcessingAsVideoLayer: videoLayer, in: parent
        )
        return videoComp
    }

    enum SessionError: LocalizedError {
        case invalidSource
        case exportInProgress
        case noVideoTrack
        case nothingKept
        case destinationIsSource
        case invalidDestination
        case invalidStagedExport
        case captionsUnavailable(String)
        case sidecarFailed(output: URL, reason: String)
        case gifFailed

        var errorDescription: String? {
            switch self {
            case .invalidSource:
                "This video couldn't be opened or has no playable duration."
            case .exportInProgress:
                "This video is already exporting. Wait for it to finish before exporting again."
            case .noVideoTrack:
                "This file doesn't contain a video track."
            case .nothingKept:
                "The edit removes the entire video. Keep at least one moment before exporting."
            case .destinationIsSource:
                "Choose a different export name so the original recording stays safe."
            case .invalidDestination:
                "The export folder doesn't exist or isn't a folder."
            case .invalidStagedExport:
                "The exported video couldn't be validated, so the previous file was left untouched."
            case .captionsUnavailable(let reason):
                "Captions aren't available: \(reason)"
            case .sidecarFailed(let output, let reason):
                "The video was saved as \(output.lastPathComponent), but its caption file couldn't be saved: \(reason)"
            case .gifFailed:
                "The GIF couldn't be created from this video."
            }
        }
    }
}
