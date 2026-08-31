import SwiftUI
import AppKit
import AVFoundation

/// Legacy standalone window (kept for compatibility) — the real UI lives in
/// LibraryView inside the app shell.
@MainActor
enum LibraryWindow {
    static func show(recorder: RecorderEngine) {
        MainWindow.showVideos()
    }
}

struct VideoItem: Identifiable, Hashable {
    let url: URL
    let date: Date
    var id: URL { url }
    var name: String { url.deletingPathExtension().lastPathComponent }
    var isPolished: Bool {
        url.lastPathComponent.contains("polished") || url.lastPathComponent.contains("edited")
    }
}

@MainActor
final class LibraryModel: ObservableObject {
    @Published var items: [VideoItem] = []
    @Published var selected: VideoItem?
    @Published var thumbnails: [URL: NSImage] = [:]
    @Published var durations: [URL: Double] = [:]
    @Published var isLoading = false
    @Published var errorMessage: String?

    private var metadataTasks: [URL: Task<Void, Never>] = [:]
    private var refreshID = UUID()
    private var pendingMetadata = 0
    private var rejectedFiles = 0

    deinit {
        for task in metadataTasks.values { task.cancel() }
    }

    func refresh(dir: URL) {
        for task in metadataTasks.values { task.cancel() }
        metadataTasks.removeAll()
        let id = UUID()
        refreshID = id
        pendingMetadata = 0
        rejectedFiles = 0
        isLoading = true
        errorMessage = nil

        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            )
        } catch {
            items = []
            isLoading = false
            errorMessage = "The video library couldn’t be opened: \(error.localizedDescription)"
            return
        }

        let candidates = files.filter { $0.pathExtension.lowercased() == "mp4" }
        items = []
        thumbnails = thumbnails.filter { candidates.contains($0.key) }
        durations = durations.filter { candidates.contains($0.key) }
        pendingMetadata = candidates.count
        guard !candidates.isEmpty else {
            isLoading = false
            return
        }

        for url in candidates {
            let task = Task { [weak self] in
                do {
                    let values = try url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
                    guard values.isRegularFile == true else { throw LibraryFileError.notAFile }
                    let asset = AVURLAsset(url: url)
                    let playable = try await asset.load(.isPlayable)
                    let duration = try await CMTimeGetSeconds(asset.load(.duration))
                    let tracks = try await asset.loadTracks(withMediaType: .video)
                    guard playable, duration.isFinite, duration > 0.05, !tracks.isEmpty else {
                        throw LibraryFileError.notPlayable
                    }
                    try Task.checkCancellation()
                    let generator = AVAssetImageGenerator(asset: asset)
                    generator.appliesPreferredTrackTransform = true
                    generator.maximumSize = CGSize(width: 640, height: 640)
                    let time = CMTime(seconds: min(0.4, duration / 2), preferredTimescale: 600)
                    let image = try? await generator.image(at: time).image
                    try Task.checkCancellation()
                    self?.acceptMetadata(
                        url: url,
                        date: values.contentModificationDate ?? .distantPast,
                        duration: duration,
                        image: image.map { NSImage(cgImage: $0, size: .zero) },
                        refreshID: id
                    )
                } catch is CancellationError {
                    return
                } catch {
                    self?.rejectMetadata(url: url, refreshID: id)
                }
            }
            metadataTasks[url] = task
        }
    }

    private func acceptMetadata(url: URL, date: Date, duration: Double,
                                image: NSImage?, refreshID id: UUID) {
        guard refreshID == id else { return }
        durations[url] = duration
        if let image { thumbnails[url] = image }
        items.append(VideoItem(url: url, date: date))
        items.sort { $0.date > $1.date }
        finishMetadata(url: url, refreshID: id)
    }

    private func rejectMetadata(url: URL, refreshID id: UUID) {
        guard refreshID == id else { return }
        rejectedFiles += 1
        finishMetadata(url: url, refreshID: id)
    }

    private func finishMetadata(url: URL, refreshID id: UUID) {
        guard refreshID == id else { return }
        metadataTasks[url] = nil
        pendingMetadata -= 1
        if pendingMetadata == 0 {
            isLoading = false
            if rejectedFiles > 0 {
                let noun = rejectedFiles == 1 ? "video" : "videos"
                errorMessage = "Skipped \(rejectedFiles) \(noun) that macOS couldn’t play."
            }
        }
    }

    private enum LibraryFileError: Error {
        case notAFile, notPlayable
    }
}

struct LibraryView: View {
    /// The session agents (MCP) talk to — mirrors what the UI shows.
    @MainActor static var activeSession: EditSession?
    @MainActor static func adopt(session: EditSession) {
        activeSession = session
        NotificationCenter.default.post(name: .lsAdoptSession, object: session)
    }

    @ObservedObject var recorder: RecorderEngine
    @ObservedObject var editor: AIEditor
    @StateObject private var model = LibraryModel()
    @State private var session: EditSession?
    @State private var sessionLoadTask: Task<Void, Never>?
    @State private var sessionIsLoading = false
    @State private var sessionLoadError: String?
    @State private var confirmDelete: VideoItem?
    @State private var errorText = ""
    @State private var exportedURL: URL?
    @State private var adoptedSession: EditSession?
    @State private var searchText = ""
    @State private var sortOrder = LibrarySort.newest
    @State private var inspectorVisible = true
    @State private var socialCopy: [URL: SocialCopy] = [:]
    @AppStorage("burnCaptions") private var burnCaptions = true
    @AppStorage("socialExport") private var socialExport = true
    @AppStorage("captionStyle") private var captionStyle = EditSession.CaptionStyle.boldPop.rawValue
    @AppStorage("captionSize") private var captionSize = "M"
    @State private var editingLineStart: Double?
    @State private var editingText = ""
    @State private var zoomAmount = 2.0
    @State private var polishNote: String?

    private var activeAgentReady: Bool {
        guard let agent = recorder.activeAgent else { return false }
        return recorder.agentLoggedIn[agent.id] != false
    }

    private enum LibrarySort: String, CaseIterable, Identifiable {
        case newest = "Newest"
        case oldest = "Oldest"
        case name = "Name"
        var id: String { rawValue }
    }

    private struct SocialCopy {
        var title = ""
        var description = ""
        var linkedIn = ""
        var tweet = ""
    }

    private var visibleItems: [VideoItem] {
        let matching = searchText.isEmpty
            ? model.items
            : model.items.filter { $0.name.localizedCaseInsensitiveContains(searchText) }
        switch sortOrder {
        case .newest: return matching.sorted { $0.date > $1.date }
        case .oldest: return matching.sorted { $0.date < $1.date }
        case .name: return matching.sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        }
    }

    /// Strip filesystem-hostile characters from an AI title.
    nonisolated static func fileSafe(_ s: String) -> String {
        s.components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>"))
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Files created beside a video by LazyStudio. They should follow the
    /// video to the Trash instead of accumulating as invisible orphan state.
    nonisolated static func sidecarURLs(for video: URL) -> [URL] {
        ["markers.json", "clicks.json", "lazystudio.json", "srt", "vtt", "txt"].map {
            video.deletingPathExtension().appendingPathExtension($0)
        }
    }

    private var styleBlurb: String {
        switch EditSession.CaptionStyle(rawValue: captionStyle) ?? .boldPop {
        case .boldPop: "Dark rounded box, words pop in as spoken — the TikTok classic."
        case .hormozi: "Big bold text, the spoken word flashes yellow — Hormozi karaoke."
        case .outline: "Bold white with a thick black outline — works on any background."
        case .pill: "Black text on a yellow pill — the CapCut viral look."
        case .minimal: "Small, clean, lowercase — quiet captions for calm videos."
        }
    }

    init(recorder: RecorderEngine) {
        self.recorder = recorder
        self.editor = recorder.aiEditor
    }

    var body: some View {
        Group {
            if let item = model.selected, let session {
                editorScreen(item: item, session: session)
            } else {
                gridView
            }
        }
        .onAppear { model.refresh(dir: recorder.recordingsDirectory) }
        .onReceive(NotificationCenter.default.publisher(for: .lsShowVideos)) { _ in
            model.selected = nil
            model.refresh(dir: recorder.recordingsDirectory)
            // Fresh recording: drop straight into its editor.
            if let newest = model.items.first(where: { !$0.isPolished }) {
                model.selected = newest
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .lsAdoptSession)) { note in
            // An agent (via MCP) started editing a video — show it.
            guard let s = note.object as? EditSession else { return }
            adoptedSession = s
            model.refresh(dir: recorder.recordingsDirectory)
            model.selected = model.items.first { $0.url == s.url }
        }
        .onChange(of: model.selected) { _, item in
            sessionLoadTask?.cancel()
            session?.player.pause()
            errorText = ""
            exportedURL = nil
            sessionLoadError = nil
            sessionIsLoading = false
            guard let item else { session = nil; Self.activeSession = nil; return }
            if let adopted = adoptedSession, adopted.url == item.url {
                session = adopted
                Self.activeSession = adopted
                adoptedSession = nil
                return
            }
            // The chat editor may already hold this video's timeline —
            // reuse it so AI edits made there are visible here.
            if let live = Self.activeSession, live.url == item.url {
                session = live
                return
            }
            let s = EditSession(url: item.url)
            session = s
            sessionIsLoading = true
            sessionLoadTask = Task {
                do {
                    try await validatePlayableVideo(item.url)
                    try Task.checkCancellation()
                    await s.load()
                    try Task.checkCancellation()
                    guard s.duration.isFinite, s.duration > 0.05 else {
                        throw LibraryViewError.sessionLoadFailed
                    }
                    guard model.selected?.url == item.url else { return }
                    Self.activeSession = s
                    sessionIsLoading = false
                } catch is CancellationError {
                    return
                } catch {
                    guard model.selected?.url == item.url else { return }
                    sessionIsLoading = false
                    sessionLoadError = "This video couldn’t be opened for editing. \(error.localizedDescription)"
                }
            }
        }
        .onChange(of: editor.isPolishing) { _, polishing in
            if !polishing { model.refresh(dir: recorder.recordingsDirectory) }
        }
        .confirmationDialog(
            confirmDelete.map { "Move “\($0.name)” to the Trash?" } ?? "Move video to the Trash?",
            isPresented: Binding(get: { confirmDelete != nil },
                                 set: { if !$0 { confirmDelete = nil } })
        ) {
            Button("Move to Trash", role: .destructive) {
                if let item = confirmDelete {
                    do {
                        try FileManager.default.trashItem(at: item.url, resultingItemURL: nil)
                        for sidecar in Self.sidecarURLs(for: item.url)
                            where FileManager.default.fileExists(atPath: sidecar.path) {
                            do {
                                try FileManager.default.trashItem(at: sidecar, resultingItemURL: nil)
                            } catch {
                                lslog("library: couldn't trash a video sidecar")
                            }
                        }
                        ChatStore.shared.clear(for: item.url)
                        confirmDelete = nil
                        if model.selected == item { model.selected = nil }
                        model.refresh(dir: recorder.recordingsDirectory)
                    } catch {
                        confirmDelete = nil
                        errorText = "“\(item.name)” couldn’t be moved to the Trash: \(error.localizedDescription)"
                    }
                }
            }
            Button("Cancel", role: .cancel) { confirmDelete = nil }
        } message: {
            Text("You can recover it from the Trash until the Trash is emptied.")
        }
    }

    private enum LibraryViewError: LocalizedError {
        case notPlayable, sessionLoadFailed, sourceDestinationMatch

        var errorDescription: String? {
            switch self {
            case .notPlayable: "The file has no playable video track."
            case .sessionLoadFailed: "The editor couldn’t read the video timeline."
            case .sourceDestinationMatch: "Choose a different name or folder. Export can’t replace the source recording."
            }
        }
    }

    private func validatePlayableVideo(_ url: URL) async throws {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let asset = AVURLAsset(url: url)
        let playable = try await asset.load(.isPlayable)
        let duration = try await CMTimeGetSeconds(asset.load(.duration))
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard playable, duration.isFinite, duration > 0.05, !tracks.isEmpty else {
            throw LibraryViewError.notPlayable
        }
    }

    private func urlsReferToSameFile(_ lhs: URL, _ rhs: URL) -> Bool {
        let left = lhs.standardizedFileURL.resolvingSymlinksInPath()
        let right = rhs.standardizedFileURL.resolvingSymlinksInPath()
        if left == right { return true }
        guard FileManager.default.fileExists(atPath: right.path),
              let leftID = try? left.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier,
              let rightID = try? right.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        else { return false }
        return String(describing: leftID) == String(describing: rightID)
    }

    private func copyFile(_ url: URL) {
        NSPasteboard.general.clearContents()
        if !NSPasteboard.general.writeObjects([url as NSURL]) {
            errorText = "The file couldn’t be copied to the clipboard."
        }
    }

    private func copyPath(_ url: URL) {
        NSPasteboard.general.clearContents()
        if !NSPasteboard.general.setString(url.path, forType: .string) {
            errorText = "The file path couldn’t be copied to the clipboard."
        }
    }

    /// Save-panel + render for the animated-GIF export.
    private func exportGIF(item: VideoItem, session: EditSession) async {
        let base = Self.fileSafe(item.name)
        let panel = NSSavePanel()
        panel.title = "Export GIF"
        panel.nameFieldStringValue = (base.isEmpty ? item.name : base) + ".gif"
        panel.directoryURL = recorder.recordingsDirectory
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, var dest = panel.url else { return }
        if dest.pathExtension.lowercased() != "gif" { dest.appendPathExtension("gif") }
        do {
            let out = try await session.exportGIF(to: dest)
            exportedURL = out
            model.refresh(dir: recorder.recordingsDirectory)
            NSSound(named: "Glass")?.play()
            NSApp.requestUserAttention(.informationalRequest)
        } catch {
            errorText = "GIF export failed. Your source video is unchanged. \(error.localizedDescription)"
        }
    }

    // MARK: - Library grid (Loom-style)

    private var gridView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Text("My Videos")
                        .font(.title2.bold())
                        .foregroundStyle(Theme.veedInk)
                    Spacer()
                    Picker("Sort videos", selection: $sortOrder) {
                        ForEach(LibrarySort.allCases) { order in
                            Text(order.rawValue).tag(order)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 105)
                    Button {
                        model.refresh(dir: recorder.recordingsDirectory)
                    } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless)
                    .disabled(model.isLoading)
                    .accessibilityLabel("Refresh video library")
                    .help("Refresh video library")
                }
                if !model.items.isEmpty {
                    TextField("Search videos", text: $searchText)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Search videos")
                }
                if let message = model.errorMessage {
                    libraryNotice(message, retry: true)
                }
                if !errorText.isEmpty {
                    libraryNotice(errorText, retry: false)
                }
                if model.isLoading && model.items.isEmpty {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("Checking your videos…")
                            .font(.callout.weight(.medium))
                        Text("Only playable recordings will appear here.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 80)
                } else if model.items.isEmpty {
                    // Empty state is rare — a touch of delight is allowed here.
                    VStack(spacing: 12) {
                        ZStack {
                            Circle()
                                .fill(Theme.accent.opacity(0.1))
                                .frame(width: 84, height: 84)
                            Image(systemName: "film.stack")
                                .font(.system(size: 36))
                                .foregroundStyle(Theme.brandGradient)
                                .symbolEffect(.pulse, options: .repeat(3))
                        }
                        Text("No videos yet")
                            .font(.title3.bold())
                        Text("Hit Record — the AI takes it from there.")
                            .foregroundStyle(.secondary)
                        Button {
                            errorText = ""
                            Task { await recorder.start() }
                        } label: {
                            Label("Start recording", systemImage: "record.circle.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .disabled(recorder.isRecording || editor.isPolishing)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 80)
                } else if visibleItems.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 60)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), spacing: 16)],
                              spacing: 16) {
                        ForEach(visibleItems) { item in
                            videoCard(item)
                        }
                    }
                }
            }
            .padding(18)
        }
        .veedStage()
    }

    private func libraryNotice(_ text: String, retry: Bool) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(text)
                .font(.caption)
                .frame(maxWidth: .infinity, alignment: .leading)
            if retry {
                Button("Try again") { model.refresh(dir: recorder.recordingsDirectory) }
                    .controlSize(.small)
            } else {
                Button {
                    errorText = ""
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Dismiss error")
            }
        }
        .padding(10)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
    }

    private func videoCard(_ item: VideoItem) -> some View {
        VideoCard(item: item, model: model)
    }

    // MARK: - Editor screen

    private struct VideoCard: View {
        let item: VideoItem
        @ObservedObject var model: LibraryModel
        @State private var hovering = false

        var body: some View {
            Button {
                model.selected = item
            } label: {
                VStack(alignment: .leading, spacing: 0) {
                    ZStack {
                        Group {
                            if let thumb = model.thumbnails[item.url] {
                                Image(nsImage: thumb).resizable().scaledToFill()
                            } else {
                                Rectangle().fill(.quaternary)
                                    .overlay(Image(systemName: "film")
                                        .foregroundStyle(.tertiary))
                            }
                        }
                        .frame(height: 124)
                        .clipped()

                        // Hover: darken + play affordance
                        Rectangle()
                            .fill(.black.opacity(hovering ? 0.35 : 0))
                        Image(systemName: "play.circle.fill")
                            .font(.system(size: 38))
                            .foregroundStyle(.white)
                            .opacity(hovering ? 1 : 0)
                            .scaleEffect(hovering ? 1 : 0.7)
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if let d = model.durations[item.url], d > 0 {
                            Text(String(format: "%d:%02d", Int(d) / 60, Int(d) % 60))
                                .font(.caption2.bold().monospacedDigit())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.black.opacity(0.7), in: Capsule())
                                .foregroundStyle(.white)
                                .padding(6)
                        }
                    }
                    .overlay(alignment: .topLeading) {
                        if item.isPolished {
                            Label("AI edited", systemImage: "sparkles")
                                .font(.caption2.bold())
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Theme.brandGradient, in: Capsule())
                                .foregroundStyle(.white)
                                .padding(6)
                        }
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(Theme.veedInk)
                            .lineLimit(1)
                        Text(item.date.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption2)
                            .foregroundStyle(Theme.veedInkSoft)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .background(Theme.veedPanel)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(hovering ? Theme.veedAccent.opacity(0.6) : Theme.veedStroke,
                                      lineWidth: hovering ? 1.5 : 1)
                )
                .shadow(color: hovering ? Theme.veedAccent.opacity(0.22) : .black.opacity(0.08),
                        radius: hovering ? 14 : 7, y: 4)
                .scaleEffect(hovering ? 1.015 : 1)
                // Hover fires constantly — keep it fast, no bounce.
                .animation(.lsSnappy(0.15), value: hovering)
            }
            .buttonStyle(PressableStyle())
            .onHover { hovering = $0 }
            .accessibilityLabel("Open \(item.name)")
            .accessibilityHint("Opens the video editor")
        }
    }

    private func editorScreen(item: VideoItem, session: EditSession) -> some View {
        VStack(spacing: 0) {
            editorTopBar(item: item, session: session)
            Divider().overlay(Theme.veedStroke)

            GeometryReader { geo in
                HStack(alignment: .top, spacing: 0) {
                    // Center: preview on a light-gray VEED canvas, video in a
                    // rounded card, VEED floating tool pill beneath it.
                    VStack(spacing: 14) {
                        ZStack {
                            StyledVideoPreview(session: session, showCaptions: burnCaptions)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .clipShape(RoundedRectangle(cornerRadius: 14))
                                .shadow(color: .black.opacity(0.12), radius: 18, y: 8)

                            if sessionIsLoading {
                                VStack(spacing: 10) {
                                    ProgressView()
                                    Text("Opening video…")
                                        .font(.callout.weight(.medium))
                                }
                                .padding(18)
                                .veedCard(radius: 12)
                            } else if let sessionLoadError {
                                VStack(spacing: 10) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .font(.title2)
                                        .foregroundStyle(.orange)
                                    Text("Video unavailable")
                                        .font(.headline)
                                    Text(sessionLoadError)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.center)
                                        .frame(maxWidth: 340)
                                    HStack {
                                        Button("Back to library") { model.selected = nil }
                                        Button("Try again") { loadSession(item, session: session) }
                                            .buttonStyle(.borderedProminent)
                                    }
                                }
                                .padding(18)
                                .veedCard(radius: 12)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                        floatingToolPill(session)
                    }
                    .padding(18)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .disabled(sessionIsLoading || sessionLoadError != nil)

                    // Right inspector: white VEED tool panel.
                    if inspectorVisible {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 14) {
                                aiPanel(for: item)
                                polishPanel(session)
                                if session.hasCuts { removedPanel(session) }
                                transcriptPanel(session)
                            }
                            .padding(14)
                        }
                        .frame(minWidth: 288, idealWidth: min(348, geo.size.width * 0.32), maxWidth: 380)
                        .background(Theme.veedPanel)
                        .overlay(alignment: .leading) {
                            Rectangle().fill(Theme.veedStroke).frame(width: 1)
                        }
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                    }
                }
            }

            // Full-width VEED timeline dock at the bottom.
            Divider().overlay(Theme.veedStroke)
            timelineDock(session)
                .disabled(sessionIsLoading || sessionLoadError != nil)
        }
        .veedStage()
    }

    private func editorTopBar(item: VideoItem, session: EditSession) -> some View {
        HStack(spacing: 12) {
            Button {
                model.selected = nil
            } label: {
                Label("Library", systemImage: "chevron.left")
                    .font(.callout.weight(.semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.veedInk)

            Text(item.name)
                .font(.headline)
                .foregroundStyle(Theme.veedInk)
                .lineLimit(1)
            if session.hasCuts {
                Text("\(Int(session.keptDuration))s of \(Int(session.duration))s kept")
                    .font(.caption.bold())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Theme.veedAccent.opacity(0.12), in: Capsule())
                    .foregroundStyle(Theme.veedAccent)
            }
            Spacer()
            ShareLink(item: item.url) {
                Image(systemName: "square.and.arrow.up")
            }
            .accessibilityLabel("Share \(item.name)")
            .help("Share video")
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([item.url])
            } label: { Image(systemName: "folder") }
            .accessibilityLabel("Show \(item.name) in Finder")
            .help("Show in Finder")
            Menu {
                Button("Copy file", systemImage: "doc.on.doc") { copyFile(item.url) }
                Button("Copy path", systemImage: "link") { copyPath(item.url) }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel("More file actions")
            Button(role: .destructive) {
                confirmDelete = item
            } label: { Image(systemName: "trash") }
            .accessibilityLabel("Move \(item.name) to Trash")
            Divider().frame(height: 18)
            Button {
                withAnimation(.lsSnappy(0.2)) { inspectorVisible.toggle() }
            } label: {
                Image(systemName: "sidebar.right")
            }
            .buttonStyle(.plain)
            .foregroundStyle(inspectorVisible ? Theme.veedAccent : Theme.veedInkSoft)
            .accessibilityLabel(inspectorVisible ? "Hide editor inspector" : "Show editor inspector")
            .help(inspectorVisible ? "Hide inspector" : "Show inspector")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(Theme.veedPanel)
    }

    /// VEED-style floating transport + edit pill that sits under the preview.
    private func floatingToolPill(_ session: EditSession) -> some View {
        HStack(spacing: 6) {
            toolButton(session.isPlaying ? "pause.fill" : "play.fill",
                       help: session.isPlaying ? "Pause" : "Play (Space)") {
                session.togglePlay()
            }
            .keyboardShortcut(.space, modifiers: [])

            Text(String(format: "%d:%02d / %d:%02d",
                        Int(session.playhead) / 60, Int(session.playhead) % 60,
                        Int(session.duration) / 60, Int(session.duration) % 60))
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(Theme.veedInkSoft)
                .padding(.horizontal, 4)

            veedPillDivider

            toolButton("square.split.diagonal", help: "Split at playhead (S)") {
                Task { await session.splitAtPlayhead() }
            }
            .keyboardShortcut("s", modifiers: [])
            toolButton("arrow.left.to.line.compact", help: "Cut left of playhead (Q)") {
                Task { await session.cutLeftOfPlayhead() }
            }
            .keyboardShortcut("q", modifiers: [])
            toolButton("arrow.right.to.line.compact", help: "Cut right of playhead (W)") {
                Task { await session.cutRightOfPlayhead() }
            }
            .keyboardShortcut("w", modifiers: [])

            veedPillDivider

            toolButton("arrow.uturn.backward", help: "Undo (⌘Z)") {
                Task { await session.undo() }
            }
            .keyboardShortcut("z", modifiers: .command)
            .disabled(!session.canUndo)
            toolButton("arrow.uturn.forward", help: "Redo (⇧⌘Z)") {
                Task { await session.redo() }
            }
            .keyboardShortcut("z", modifiers: [.command, .shift])
            .disabled(!session.canRedo)

            // Hidden speed/step keys preserved from the old strip.
            Group {
                Button("") { session.cyclePlaybackSpeed() }.keyboardShortcut("l", modifiers: [])
                Button("") { session.player.pause() }.keyboardShortcut("k", modifiers: [])
                Button("") { session.nudge(by: -1.0 / 30.0) }.keyboardShortcut(.leftArrow, modifiers: [])
                Button("") { session.nudge(by: 1.0 / 30.0) }.keyboardShortcut(.rightArrow, modifiers: [])
                Button("") { session.nudge(by: -5) }.keyboardShortcut(.leftArrow, modifiers: .shift)
                Button("") { session.nudge(by: 5) }.keyboardShortcut(.rightArrow, modifiers: .shift)
            }
            .buttonStyle(.plain)
            .frame(width: 0, height: 0)
            .opacity(0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Theme.veedPanel, in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.veedStroke, lineWidth: 1))
        .shadow(color: .black.opacity(0.08), radius: 12, y: 4)
    }

    private var veedPillDivider: some View {
        Rectangle().fill(Theme.veedStroke).frame(width: 1, height: 18)
    }

    private func toolButton(_ icon: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
        }
        .buttonStyle(VeedIconButtonStyle())
        .help(help)
    }

    private func loadSession(_ item: VideoItem, session s: EditSession) {
        sessionLoadTask?.cancel()
        sessionLoadError = nil
        sessionIsLoading = true
        sessionLoadTask = Task {
            do {
                try await validatePlayableVideo(item.url)
                try Task.checkCancellation()
                await s.load()
                try Task.checkCancellation()
                guard s.duration.isFinite, s.duration > 0.05 else {
                    throw LibraryViewError.sessionLoadFailed
                }
                guard model.selected?.url == item.url else { return }
                Self.activeSession = s
                sessionIsLoading = false
            } catch is CancellationError {
                return
            } catch {
                guard model.selected?.url == item.url else { return }
                sessionIsLoading = false
                sessionLoadError = "This video couldn’t be opened for editing. \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Polish panel (framed background + cinematic zoom)

    private func selectBackground(_ preset: VideoBackground.Preset, _ session: EditSession) {
        var bg = session.background
        bg.preset = preset
        if preset != .none, bg.padding < 0.02 { bg.padding = 0.06 }
        session.background = bg
    }

    private func polishPanel(_ session: EditSession) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Polish", systemImage: "wand.and.stars")
                .font(.subheadline.bold())
                .foregroundStyle(Theme.veedAccent)

            // Background frame ---------------------------------------------
            Text("Background")
                .font(.caption.bold())
                .foregroundStyle(Theme.veedInkSoft)
            let cols = [GridItem(.adaptive(minimum: 60), spacing: 6)]
            LazyVGrid(columns: cols, alignment: .leading, spacing: 6) {
                ForEach(VideoBackground.Preset.allCases) { preset in
                    let selected = session.background.preset == preset
                    Button {
                        selectBackground(preset, session)
                    } label: {
                        VStack(spacing: 3) {
                            backgroundSwatch(preset)
                            Text(preset.label)
                                .font(.system(size: 9, weight: selected ? .bold : .regular))
                                .lineLimit(1)
                                .foregroundStyle(selected ? Theme.veedAccent : Theme.veedInk)
                        }
                        .padding(4)
                        .background(selected ? Theme.veedAccent.opacity(0.14) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 7))
                        .overlay(RoundedRectangle(cornerRadius: 7)
                            .strokeBorder(selected ? Theme.veedAccent : .clear, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }
            if session.background.isEnabled {
                HStack(spacing: 6) {
                    Image(systemName: "square.resize")
                        .font(.caption2).foregroundStyle(.secondary)
                    Slider(value: Binding(
                        get: { session.background.padding },
                        set: { session.background.padding = $0 }), in: 0.02...0.16)
                    Toggle("Shadow", isOn: Binding(
                        get: { session.background.shadow },
                        set: { session.background.shadow = $0 }))
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .labelsHidden()
                        .help("Drop shadow under the video")
                }
            }

            Divider().padding(.vertical, 2)

            // Cinematic zoom -----------------------------------------------
            Text("Zoom")
                .font(.caption.bold())
                .foregroundStyle(Theme.veedInkSoft)
            HStack(spacing: 6) {
                Text("Amount").font(.caption2).foregroundStyle(.secondary)
                Slider(value: $zoomAmount, in: 1.3...3.5)
                Text(String(format: "%.1f×", zoomAmount))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 6) {
                Button {
                    session.addZoom(atSource: session.playhead, scale: zoomAmount)
                    polishNote = "Zoom added at \(timeLabel(session.playhead))"
                } label: {
                    Label("Zoom here", systemImage: "plus.magnifyingglass")
                        .font(.caption)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .help("Punch in at the playhead, hold, then ease back out")

                if !session.zoomKeyframes.isEmpty {
                    Button {
                        session.clearZooms()
                        polishNote = nil
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(.bordered)
                    .help("Remove all zooms")
                }
            }
            if session.hasRecordedClicks {
                Button {
                    let n = session.applyAutoZoomFromClicks(scale: zoomAmount)
                    polishNote = n > 0
                        ? "Auto-zoom: \(n) move\(n == 1 ? "" : "s") from your clicks"
                        : "No clicks were recorded for this take."
                } label: {
                    Label("Auto-zoom from clicks", systemImage: "sparkles.rectangle.stack")
                        .font(.caption)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.veedAccent)
                .help("Automatically punch in wherever you clicked while recording")
            }
            if !session.zoomKeyframes.isEmpty {
                Text("\(zoomMoveCount(session)) zoom move\(zoomMoveCount(session) == 1 ? "" : "s")")
                    .font(.caption2).foregroundStyle(.tertiary)
            }
            if let polishNote {
                Text(polishNote).font(.caption2).foregroundStyle(Theme.veedAccent)
            }
        }
        .padding(14)
        .veedCard(radius: 12)
    }

    /// A zoom "move" is an in/hold/out group — count the punch-ins, not raw keyframes.
    private func zoomMoveCount(_ session: EditSession) -> Int {
        var count = 0
        var prev = 1.0
        for k in session.zoomKeyframes.sorted(by: { $0.time < $1.time }) {
            if k.scale > 1.05, prev <= 1.05 { count += 1 }
            prev = k.scale
        }
        return max(count, session.zoomKeyframes.isEmpty ? 0 : 1)
    }

    private func timeLabel(_ t: Double) -> String {
        String(format: "%d:%02d", Int(t) / 60, Int(t) % 60)
    }

    private func backgroundSwatch(_ preset: VideoBackground.Preset) -> some View {
        Group {
            if preset == .none {
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(Theme.veedStroke, lineWidth: 1)
                    .overlay(Image(systemName: "slash.circle")
                        .font(.system(size: 12)).foregroundStyle(.secondary))
            } else {
                RoundedRectangle(cornerRadius: 4)
                    .fill(LinearGradient(
                        colors: preset.colors.map { Color(nsColor: $0) },
                        startPoint: .topLeading, endPoint: .bottomTrailing))
                    .overlay(RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(.white.opacity(0.15), lineWidth: 0.5))
            }
        }
        .frame(width: 46, height: 28)
    }

    /// "What the AI removed" — every cut with its reason, restorable.
    private func removedPanel(_ session: EditSession) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("What got cut", systemImage: "scissors")
                .font(.subheadline.bold())
            ForEach(session.segments.filter { !$0.kept }) { seg in
                HStack(spacing: 6) {
                    Text(String(format: "%d:%02d–%d:%02d",
                                Int(seg.start) / 60, Int(seg.start) % 60,
                                Int(seg.end) / 60, Int(seg.end) % 60))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Text(seg.note ?? "cut")
                        .font(.caption)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(.orange.opacity(0.15), in: Capsule())
                    Spacer()
                    Button("Keep") {
                        Task { await session.toggle(seg.id) }
                    }
                    .font(.caption2)
                    .buttonStyle(.borderless)
                }
            }
        }
        .padding(14)
        .veedCard(radius: 12)
    }

    // MARK: - Timeline dock (VEED-style: header, ruler, lanes, scrubber)

    private func timelineDock(_ session: EditSession) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            // Dock header — Split action, playhead time, hint, Fit.
            HStack(spacing: 10) {
                Button {
                    Task { await session.splitAtPlayhead() }
                } label: {
                    Label("Split", systemImage: "square.split.diagonal")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(VeedIconButtonStyle())
                .help("Split at playhead (S)")

                Text(String(format: "%d:%02d", Int(session.playhead) / 60, Int(session.playhead) % 60))
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(Theme.veedInk)
                Text("/ \(String(format: "%d:%02d", Int(session.duration) / 60, Int(session.duration) % 60))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Theme.veedInkSoft)

                Spacer()

                Text("Click a clip to cut/restore · S split · ⌘Z undo")
                    .font(.caption2)
                    .foregroundStyle(Theme.veedInkSoft)
            }

            // Filmstrip lane with cut overlays, trim handles, playhead.
            GeometryReader { geo in
                let w = geo.size.width
                let dur = max(session.duration, 0.1)
                ZStack(alignment: .leading) {
                    HStack(spacing: 0) {
                        ForEach(Array(session.filmstrip.enumerated()), id: \.offset) { _, img in
                            Image(nsImage: img)
                                .resizable()
                                .scaledToFill()
                                .frame(width: w / CGFloat(max(session.filmstrip.count, 1)),
                                       height: 48)
                                .clipped()
                        }
                    }
                    .frame(width: w, height: 48)

                    ForEach(session.segments) { seg in
                        timelineSegment(seg, session: session, width: w, duration: dur)
                    }

                    trimHandle(session, edge: .leading, width: w, duration: dur)
                    trimHandle(session, edge: .trailing, width: w, duration: dur)

                    playhead(width: w, duration: dur, session: session, height: 48)
                }
            }
            .frame(height: 48)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.veedStroke, lineWidth: 1))

            // Caption lane — VEED shows subtitles as their own colored track.
            if !session.transcript.isEmpty {
                captionLane(session)
            }

            // Scrubber: click or drag anywhere to seek.
            GeometryReader { geo in
                let w = geo.size.width
                let dur = max(session.duration, 0.1)
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.veedCanvasDeep)
                    Capsule()
                        .fill(Theme.veedAccent)
                        .frame(width: max(3, w * session.playhead / dur))
                }
                .frame(height: 5)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { v in
                            session.seek(toSource: Double(v.location.x / w) * dur)
                        }
                )
                .accessibilityElement()
                .accessibilityLabel("Video position")
                .accessibilityValue(String(format: "%.1f seconds of %.1f seconds", session.playhead, dur))
                .accessibilityAdjustableAction { direction in
                    let delta = max(1, dur / 20)
                    switch direction {
                    case .increment: session.seek(toSource: min(dur, session.playhead + delta))
                    case .decrement: session.seek(toSource: max(0, session.playhead - delta))
                    @unknown default: break
                    }
                }
            }
            .frame(height: 12)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Theme.veedPanel)
    }

    private func playhead(width w: CGFloat, duration dur: Double,
                          session: EditSession, height: CGFloat) -> some View {
        Rectangle()
            .fill(Theme.veedAccent)
            .frame(width: 2, height: height)
            .overlay(alignment: .top) {
                Circle().fill(Theme.veedAccent).frame(width: 9, height: 9).offset(y: -4)
            }
            .shadow(color: .black.opacity(0.25), radius: 2)
            .offset(x: w * session.playhead / dur - 1)
            .allowsHitTesting(false)
    }

    /// A slim caption track under the filmstrip showing where speech lands.
    private func captionLane(_ session: EditSession) -> some View {
        GeometryReader { geo in
            let w = geo.size.width
            let dur = max(session.duration, 0.1)
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 6).fill(Theme.veedLaneCaption.opacity(0.14))
                ForEach(transcriptLines(session), id: \.start) { line in
                    let x = w * line.start / dur
                    let lw = max(6, w * (line.end - line.start) / dur - 2)
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Theme.veedLaneCaption)
                        .frame(width: lw, height: 14)
                        .overlay(alignment: .leading) {
                            Text(line.text)
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .padding(.horizontal, 4)
                        }
                        .offset(x: x)
                        .onTapGesture { session.seek(toSource: line.start) }
                }
            }
        }
        .frame(height: 18)
    }

    @ViewBuilder
    private func timelineSegment(_ seg: EditSession.Segment, session: EditSession,
                                 width: CGFloat, duration: Double) -> some View {
        let x = width * seg.start / max(duration, 0.1)
        let segmentWidth = max(4, width * seg.length / max(duration, 0.1))
        Rectangle()
            .fill(seg.kept ? Color.clear : Color.black.opacity(0.62))
            .animation(.lsSnappy(0.2), value: seg.kept)
            .overlay {
                Rectangle().strokeBorder(
                    seg.kept ? Color.accentColor : Color.clear,
                    lineWidth: session.hasCuts ? 2 : 0
                )
            }
            .overlay {
                if !seg.kept, segmentWidth > 22 {
                    Image(systemName: "scissors")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.85))
                }
            }
            .frame(width: segmentWidth, height: 44)
            .offset(x: x)
            .contentShape(Rectangle())
            .onTapGesture { Task { await session.toggle(seg.id) } }
            .accessibilityElement()
            .accessibilityLabel(seg.kept ? "Kept timeline segment" : "Cut timeline segment")
            .accessibilityValue(String(format: "%.1f to %.1f seconds", seg.start, seg.end))
            .accessibilityHint(seg.kept ? "Activate to cut this segment" : "Activate to restore this segment")
            .accessibilityAction { Task { await session.toggle(seg.id) } }
            .contextMenu {
                Button(seg.kept ? "Cut this piece" : "Bring it back") {
                    Task { await session.toggle(seg.id) }
                }
                Button("Split here") {
                    session.seek(toSource: (seg.start + seg.end) / 2)
                    Task { await session.splitAtPlayhead() }
                }
                Button("Play from here") {
                    session.seek(toSource: seg.start)
                    session.player.play()
                }
            }
            .help(String(format: "%@ %.1fs–%.1fs — click to %@",
                         seg.kept ? "Keeping" : "Cut", seg.start, seg.end,
                         seg.kept ? "cut it" : "bring it back"))
    }

    private enum TrimEdge { case leading, trailing }
    @State private var trimDrag: CGFloat = 0
    @State private var activeTrimEdge: TrimEdge?

    private func trimDragFor(_ edge: TrimEdge) -> CGFloat {
        activeTrimEdge == edge ? trimDrag : 0
    }

    private func trimHandle(_ session: EditSession, edge: TrimEdge,
                            width: CGFloat, duration: Double) -> some View {
        let isLeading = edge == .leading
        return RoundedRectangle(cornerRadius: 3)
            .fill(.yellow)
            .frame(width: 7, height: 44)
            .offset(x: isLeading ? max(0, trimDragFor(edge))
                                 : width - 7 + min(0, trimDragFor(edge)))
            .frame(maxWidth: .infinity, alignment: isLeading ? .leading : .trailing)
            .gesture(
                DragGesture()
                    .onChanged { v in
                        if edge == activeTrimEdge || activeTrimEdge == nil {
                            activeTrimEdge = edge
                            trimDrag = v.translation.width
                        }
                    }
                    .onEnded { v in
                        let dt = Double(abs(v.translation.width) / width) * duration
                        activeTrimEdge = nil
                        trimDrag = 0
                        Task {
                            if isLeading, v.translation.width > 0 {
                                await session.markCut(from: 0, to: dt)
                            } else if !isLeading, v.translation.width < 0 {
                                await session.markCut(from: duration - dt, to: duration)
                            }
                        }
                    }
            )
            .accessibilityElement()
            .accessibilityLabel(isLeading ? "Trim start" : "Trim end")
            .accessibilityHint("Drag to trim the video")
    }

    // MARK: - Transcript

    private func transcriptPanel(_ session: EditSession) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if session.isTranscribing {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Reading your words…").font(.caption)
                }
            } else if session.transcript.isEmpty {
                Button {
                    Task { await session.loadTranscript() }
                } label: {
                    Label("Edit by transcript", systemImage: "text.quote")
                }
                .font(.caption)
            } else {
                Label("Transcript", systemImage: "text.quote")
                    .font(.subheadline.bold())
                Text("Click a line to jump · ✏️ fix the words (subtitles follow) · ✂️ cut it")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(transcriptLines(session), id: \.start) { line in
                        HStack(alignment: .top, spacing: 6) {
                            Text(String(format: "%d:%02d", Int(line.start) / 60, Int(line.start) % 60))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                                .frame(width: 32, alignment: .trailing)
                            if editingLineStart == line.start {
                                TextField("Subtitle text", text: $editingText, axis: .vertical)
                                    .font(.caption)
                                    .textFieldStyle(.roundedBorder)
                                    .onSubmit {
                                        session.replaceTranscript(
                                            from: line.start, to: line.end, with: editingText)
                                        editingLineStart = nil
                                    }
                                Button {
                                    session.replaceTranscript(
                                        from: line.start, to: line.end, with: editingText)
                                    editingLineStart = nil
                                } label: { Image(systemName: "checkmark.circle.fill") }
                                    .buttonStyle(.borderless)
                                    .help("Save — subtitles use your words")
                                    .accessibilityLabel("Save transcript edit")
                            } else {
                                Text(line.text)
                                    .font(.caption)
                                    .onTapGesture { session.seek(toSource: line.start) }
                                    .help("Click to jump here")
                                Spacer(minLength: 4)
                                Button {
                                    editingText = line.text
                                    editingLineStart = line.start
                                } label: {
                                    Image(systemName: "pencil")
                                }
                                .buttonStyle(.borderless)
                                .help("Fix the words — subtitles and captions use your edit")
                                .accessibilityLabel("Edit transcript line at \(Int(line.start)) seconds")
                                Button {
                                    Task { await session.markCut(from: line.start, to: line.end) }
                                } label: {
                                    Image(systemName: "scissors")
                                }
                                .buttonStyle(.borderless)
                                .help("Cut this line from the video")
                                .accessibilityLabel("Cut transcript line at \(Int(line.start)) seconds")
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .padding(14)
        .veedCard(radius: 12)
    }

    private func transcriptLines(_ session: EditSession) -> [(start: Double, end: Double, text: String)] {
        var lines: [(Double, Double, String)] = []
        var words: [String] = []
        var s: Double? = nil, e = 0.0
        for seg in session.transcript {
            if s == nil { s = seg.start }
            words.append(seg.text)
            e = seg.end
            if e - (s ?? e) >= 6 || words.count >= 14 {
                lines.append((s!, e, words.joined(separator: " ")))
                words = []; s = nil
            }
        }
        if let s, !words.isEmpty { lines.append((s, e, words.joined(separator: " "))) }
        return lines.map { (start: $0.0, end: $0.1, text: $0.2) }
    }

    // MARK: - AI panel

    private func aiPanel(for item: VideoItem) -> some View {
        let copy = socialCopy[item.url] ?? SocialCopy()
        return VStack(alignment: .leading, spacing: 12) {
            Label("LazyStudio AI", systemImage: "sparkles")
                .font(.headline)
                .foregroundStyle(Theme.veedAccent)

            if recorder.agents.isEmpty {
                Text("Connect an AI to edit your videos — it uses your existing subscription, no API keys.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Get Claude Code") {
                    NSWorkspace.shared.open(URL(string: "https://claude.com/claude-code")!)
                }
                Button("Get Codex (ChatGPT)") {
                    NSWorkspace.shared.open(URL(string: "https://openai.com/codex")!)
                }
            } else {
                Picker("Editor brain", selection: $recorder.selectedAgentID) {
                    ForEach(recorder.agents) { agent in
                        Text(agent.displayName).tag(agent.id)
                    }
                }
                .onAppear {
                    if recorder.selectedAgentID.isEmpty {
                        recorder.selectedAgentID = recorder.agents.first?.id ?? ""
                    }
                }
                let loggedIn = recorder.agentLoggedIn[recorder.selectedAgentID]
                HStack(spacing: 6) {
                    Circle()
                        .fill(loggedIn == true ? Color.green
                              : loggedIn == false ? Color.orange : Color.gray)
                        .frame(width: 8, height: 8)
                    Text(loggedIn == true ? "Connected — ready to edit"
                         : loggedIn == false ? "Not logged in yet" : "Checking sign-in…")
                        .font(.caption)
                        .foregroundStyle(loggedIn == true ? .secondary : .primary)
                }
                if loggedIn == false {
                    Button {
                        RecorderEngine.openLogin(for: recorder.selectedAgentID)
                    } label: {
                        Label(recorder.selectedAgentID == "codex"
                              ? "Log in with ChatGPT" : "Log in",
                              systemImage: "person.crop.circle.badge.checkmark")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    Text("Finish the login in Terminal, then come back — this turns green by itself.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                Divider()

                // One AI editing home: the chat. This jumps there with this
                // exact video and timeline — no second, worse edit box here.
                Button {
                    NotificationCenter.default.post(name: .lsOpenChat, object: item.url)
                } label: {
                    Label("Edit with AI", systemImage: "scissors")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.veedAccent)
                .disabled(session == nil || !activeAgentReady)
                Text("Opens the AI editor — chat your changes, watch them land live.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)

                // One-click tighten for the impatient — no chat needed.
                Button {
                    guard let agent = recorder.readyAgent, let session else { return }
                    errorText = ""
                    Task {
                        do {
                            let plan = try await editor.makePlan(url: item.url, agent: agent)
                            socialCopy[item.url] = SocialCopy(
                                title: editor.lastTitle,
                                description: editor.lastDescription,
                                linkedIn: editor.lastLinkedIn,
                                tweet: editor.lastTweet
                            )
                            await session.apply(keep: plan.keep, cuts: plan.cuts)
                        } catch {
                            errorText = "Quick tighten failed: \(error.localizedDescription)"
                        }
                    }
                } label: {
                    Label("Quick tighten", systemImage: "bolt")
                        .frame(maxWidth: .infinity)
                }
                .disabled(editor.isPolishing || session == nil || !activeAgentReady)

                if editor.isPolishing {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(editor.stage).font(.caption)
                    }
                }
                if !errorText.isEmpty {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "info.circle.fill")
                        Text(errorText)
                    }
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .padding(8)
                    .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                }

                // Export is useful even with zero cuts — burning subtitles or
                // making a social-sized file is reason enough.
                if let session {
                    Toggle(isOn: $burnCaptions) {
                        Label("Stylish subtitles in the video", systemImage: "captions.bubble")
                            .font(.caption)
                    }
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    Text("Bold, punchy captions burned in — plus .srt/.vtt files for YouTube either way.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                    if burnCaptions {
                        // Wrapping chips, not a segmented control — five styles
                        // never fit 290pt side-by-side.
                        let columns = [GridItem(.adaptive(minimum: 78), spacing: 6)]
                        LazyVGrid(columns: columns, alignment: .leading, spacing: 6) {
                            ForEach(EditSession.CaptionStyle.allCases) { s in
                                let selected = captionStyle == s.rawValue
                                Button {
                                    captionStyle = s.rawValue
                                } label: {
                                    Text(s.label)
                                        .font(.caption2.weight(selected ? .bold : .regular))
                                        .lineLimit(1)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 5)
                                        .background(
                                            selected ? Theme.veedAccent.opacity(0.16) : Theme.veedCanvasDeep,
                                            in: Capsule()
                                        )
                                        .foregroundStyle(selected ? Theme.veedAccent : Theme.veedInk)
                                        .overlay(Capsule().strokeBorder(
                                            selected ? Theme.veedAccent : .clear, lineWidth: 1))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        Text(styleBlurb)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 8) {
                            Text("Size").font(.caption2).foregroundStyle(.secondary)
                            Picker("", selection: $captionSize) {
                                Text("Small").tag("S")
                                Text("Medium").tag("M")
                                Text("Large").tag("L")
                            }
                            .pickerStyle(.segmented)
                            .controlSize(.mini)
                            .labelsHidden()
                        }
                    }
                    Toggle(isOn: $socialExport) {
                        Label("Optimized for social (1080p)", systemImage: "sparkles.tv")
                            .font(.caption)
                    }
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    Text("1080p H.264 — what social platforms want; sharper after their re-compression, much faster uploads.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button {
                            Task {
                                // Name the file from what was SAID, not
                                // "Recording …": AI title if we have one,
                                // else Apple's on-device model writes one.
                                var name = Self.fileSafe(copy.title)
                                if name.isEmpty, !session.transcript.isEmpty {
                                    let talk = session.transcript.map(\.text).joined(separator: " ")
                                    if let pack = await OnDeviceWriter.socialPack(transcript: talk) {
                                        name = Self.fileSafe(pack.title)
                                        socialCopy[item.url] = SocialCopy(
                                            title: pack.title,
                                            description: pack.description,
                                            linkedIn: pack.linkedin,
                                            tweet: pack.tweet
                                        )
                                    }
                                }
                                if name.isEmpty {
                                    name = item.url.deletingPathExtension().lastPathComponent + " (edited)"
                                }
                                let panel = NSSavePanel()
                                panel.title = "Export video"
                                panel.nameFieldStringValue = name + ".mp4"
                                panel.directoryURL = recorder.recordingsDirectory
                                panel.canCreateDirectories = true
                                guard panel.runModal() == .OK, var dest = panel.url else { return }
                                if dest.pathExtension.lowercased() != "mp4" {
                                    dest.appendPathExtension("mp4")
                                }
                                guard !urlsReferToSameFile(item.url, dest) else {
                                    errorText = LibraryViewError.sourceDestinationMatch.localizedDescription
                                    return
                                }
                                do {
                                    let out = try await session.export(
                                        burnCaptions: burnCaptions, social: socialExport, to: dest)
                                    exportedURL = out
                                    model.refresh(dir: recorder.recordingsDirectory)
                                    // Nudge when a long export finishes in the background.
                                    NSSound(named: "Glass")?.play()
                                    NSApp.requestUserAttention(.informationalRequest)
                                } catch {
                                    errorText = "Export failed. Your source video is unchanged. \(error.localizedDescription)"
                                }
                            }
                        } label: {
                            Label(session.isExporting ? "Exporting…" : "Export video",
                                  systemImage: "square.and.arrow.down")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(session.isExporting)
                        Button("Undo all") { Task { await session.revert() } }
                            .disabled(session.isExporting)
                    }
                    Button {
                        Task { await exportGIF(item: item, session: session) }
                    } label: {
                        Label("Export as GIF", systemImage: "photo.stack")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(session.isExporting)
                    Text("Silent looping GIF of the trimmed clip — perfect for bug repros and chat.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                    if session.isExporting {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Exporting — you can keep working…").font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    // Unmissable "here's your file" card the moment export lands.
                    if let exportedURL {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Saved to \(exportedURL.deletingLastPathComponent().lastPathComponent)")
                                    .font(.caption.bold())
                                Text(exportedURL.lastPathComponent)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                    .fixedSize(horizontal: false, vertical: true)
                                Button {
                                    NSWorkspace.shared.activateFileViewerSelecting([exportedURL])
                                } label: {
                                    Label("Show in Finder", systemImage: "folder")
                                }
                                .controlSize(.small)
                                HStack(spacing: 10) {
                                    ShareLink(item: exportedURL) {
                                        Label("Share", systemImage: "square.and.arrow.up")
                                    }
                                    Button {
                                        copyFile(exportedURL)
                                    } label: {
                                        Label("Copy file", systemImage: "doc.on.doc")
                                    }
                                    Menu {
                                        Button("Copy path", systemImage: "link") {
                                            copyPath(exportedURL)
                                        }
                                    } label: {
                                        Image(systemName: "ellipsis.circle")
                                    }
                                    .menuStyle(.borderlessButton)
                                    .accessibilityLabel("More exported file actions")
                                }
                                .controlSize(.small)
                            }
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.green.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                    }
                }

                if !copy.title.isEmpty || exportedURL != nil {
                    Divider()
                    Text("Post it").font(.caption.bold())
                    if !copy.title.isEmpty {
                        Text(copy.title).font(.caption).textSelection(.enabled).lineLimit(3)
                        HStack {
                            Button("Copy title") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(copy.title, forType: .string)
                            }
                            Button("Copy description") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(copy.description, forType: .string)
                            }
                        }
                        .font(.caption)
                        HStack {
                            if !copy.linkedIn.isEmpty {
                                Button("Copy LinkedIn post") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(copy.linkedIn, forType: .string)
                                }
                            }
                            if !copy.tweet.isEmpty {
                                Button("Copy tweet") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(copy.tweet, forType: .string)
                                }
                            }
                        }
                        .font(.caption)
                    }
                    Button {
                        NSWorkspace.shared.open(URL(string: "https://youtube.com/upload")!)
                    } label: { Label("Open YouTube upload", systemImage: "arrow.up.right.square") }
                    .font(.caption)
                }
            }
        }
        .padding(14)
        .veedCard(radius: 12)
    }
}

/// Live rendering of the burned-subtitle styles over the preview player —
/// same blocks, same pacing, same colors as the real export.
struct CaptionPreviewOverlay: View {
    @ObservedObject var session: EditSession
    @AppStorage("captionStyle") private var styleRaw = EditSession.CaptionStyle.boldPop.rawValue
    // Read so the preview redraws instantly when the size chip changes.
    @AppStorage("captionSize") private var sizeRaw = "M"

    var body: some View {
        // Find where the letterboxed video really is, and pin the caption
        // 7% up from ITS bottom edge — exactly where the export burns it.
        GeometryReader { geo in
            let style = EditSession.CaptionStyle(rawValue: styleRaw) ?? .boldPop
            let vs = session.videoSize
            let scale = min(geo.size.width / vs.width, geo.size.height / vs.height)
            let fitted = CGSize(width: vs.width * scale, height: vs.height * scale)
            let bottomInset = (geo.size.height - fitted.height) / 2 + fitted.height * 0.07

            if let cap = session.liveCaption(at: session.playhead) {
                let visible = cap.words.filter { !style.popIn || $0.spoken }
                if !visible.isEmpty {
                    VStack {
                        Spacer()
                        text(for: visible, style: style, videoHeight: fitted.height)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, style.boxColor != nil ? 12 : 0)
                            .padding(.vertical, style.boxColor != nil ? 6 : 0)
                            .background {
                                if let bg = style.boxColor {
                                    RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: bg))
                                }
                            }
                            .frame(maxWidth: fitted.width * 0.86)
                            .padding(.bottom, bottomInset)
                    }
                    .frame(maxWidth: .infinity)
                }
            }
        }
    }

    private func text(for words: [(text: String, spoken: Bool, current: Bool)],
                      style: EditSession.CaptionStyle, videoHeight: CGFloat) -> some View {
        let joined = words.reduce(Text("")) { acc, w in
            let color: Color = w.current && style.highlight != nil
                ? Color(nsColor: style.highlight!) : Color(nsColor: style.textColor)
            let piece = Text(w.text).foregroundColor(color)
            return acc == Text("") ? piece : acc + Text(" ") + piece
        }
        // Same proportions as the burn: fraction of video height × user size.
        let size = max(9, videoHeight * style.sizeFactor * EditSession.CaptionStyle.sizeMultiplier)
        return joined
            .font(.system(size: size, weight: style.weight == .heavy ? .heavy : .semibold))
            .shadow(color: style.strokes ? .black : .clear, radius: 1, x: 1, y: 1)
            .shadow(color: style.strokes ? .black : .clear, radius: 1, x: -1, y: -1)
    }
}
