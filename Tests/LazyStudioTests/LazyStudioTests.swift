import Foundation
import Testing
@testable import LazyStudio

@Suite("Agent MCP configuration")
struct AgentMCPConfigurationTests {
    @Test("Claude sends the local server token through an environment reference")
    func claudeAuthentication() throws {
        let data = try #require(AgentCLI.claudeMCPConfiguration.data(using: .utf8))
        let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let servers = try #require(root["mcpServers"] as? [String: Any])
        let server = try #require(servers["lazystudio"] as? [String: Any])
        let headers = try #require(server["headers"] as? [String: String])

        #expect(server["url"] as? String == MCPServer.endpoint)
        #expect(headers["Authorization"] ==
            "Bearer ${\(AgentCLI.mcpTokenEnvironmentVariable)}")
        #expect(!AgentCLI.claudeMCPConfiguration.contains(MCPServer.authorizationToken))
    }

    @Test("Codex reads the local server bearer token from the environment")
    func codexAuthentication() {
        let args = AgentCLI.codexMCPConfigurationArguments

        #expect(args.contains("mcp_servers.lazystudio.url=\"\(MCPServer.endpoint)\""))
        #expect(args.contains(
            "mcp_servers.lazystudio.bearer_token_env_var=\"\(AgentCLI.mcpTokenEnvironmentVariable)\""
        ))
        #expect(args.contains("mcp_servers.lazystudio.required=true"))
        #expect(args.contains("mcp_servers.lazystudio.startup_timeout_sec=15"))
        #expect(args.contains("mcp_servers.lazystudio.tool_timeout_sec=600"))
        #expect(args.contains(
            "mcp_servers.lazystudio.default_tools_approval_mode=\"approve\""
        ))
        #expect(!args.joined().contains(MCPServer.authorizationToken))
    }
}

@Suite("Library filenames")
struct LibraryFilenameTests {
    @Test("Filesystem-hostile title characters are removed")
    func removesHostileCharacters() {
        #expect(LibraryView.fileSafe(#"  Bad/File\Name:Test?%*|"<>  "#) == "BadFileNameTest")
    }

    @Test("Unicode and ordinary punctuation remain intact")
    func preservesFriendlyCharacters() {
        #expect(LibraryView.fileSafe("  Launch 🚀 — take 2.  ") == "Launch 🚀 — take 2.")
    }

    @Test("Whitespace-only titles become empty")
    func handlesWhitespaceOnlyTitle() {
        #expect(LibraryView.fileSafe(" \n\t ").isEmpty)
    }

    @Test("All LazyStudio sidecars retain the complete video stem")
    func sidecarNames() {
        let video = URL(fileURLWithPath: "/tmp/Launch.Demo.Final.mp4")
        let names = LibraryView.sidecarURLs(for: video).map(\.lastPathComponent)

        #expect(names == [
            "Launch.Demo.Final.markers.json",
            "Launch.Demo.Final.clicks.json",
            "Launch.Demo.Final.lazystudio.json",
            "Launch.Demo.Final.srt",
            "Launch.Demo.Final.vtt",
            "Launch.Demo.Final.txt",
        ])
    }
}

@MainActor
@Suite("Retake marker sidecars")
struct RetakeMarkerTests {
    @Test("Marker URL replaces only the recording extension")
    func markerURL() {
        let recording = URL(fileURLWithPath: "/tmp/Launch.Demo.Final.MP4")
        #expect(RecorderEngine.markersURL(for: recording).path == "/tmp/Launch.Demo.Final.markers.json")
    }

    @Test("Marker reader round-trips timestamps")
    func markerRoundTrip() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let recording = directory.appendingPathComponent("recording.mp4")
        let expected = [0.0, 4.25, 91.125]
        let data = try JSONEncoder().encode(expected)
        try data.write(to: RecorderEngine.markersURL(for: recording), options: .atomic)

        #expect(AIEditor.retakeMarkers(for: recording) == expected)
    }

    @Test("Missing and malformed marker files are harmless")
    func invalidMarkerFiles() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let missingRecording = directory.appendingPathComponent("missing.mp4")
        #expect(AIEditor.retakeMarkers(for: missingRecording).isEmpty)

        let malformedRecording = directory.appendingPathComponent("malformed.mp4")
        try Data("not-json".utf8).write(to: RecorderEngine.markersURL(for: malformedRecording))
        #expect(AIEditor.retakeMarkers(for: malformedRecording).isEmpty)
    }
}

@Suite("Transcripts")
struct TranscriptTests {
    @Test("Empty transcript has an explicit placeholder")
    func emptyPrompt() {
        #expect(Transcriber.promptText(from: []) == "(no speech detected)")
    }

    @Test("Prompt text groups speech into timestamped readable lines")
    func promptGrouping() {
        let segments = [
            TranscriptSegment(start: 0.25, end: 0.75, text: "Hello"),
            TranscriptSegment(start: 1.0, end: 1.5, text: "world"),
            TranscriptSegment(start: 10.1, end: 10.5, text: "Second"),
            TranscriptSegment(start: 10.6, end: 11.0, text: "line"),
        ]

        #expect(Transcriber.promptText(from: segments) == "[0.2–1.5] Hello world\n[10.1–11.0] Second line")
    }
}

@MainActor
@Suite("AI edit planning")
struct AIEditPlanningTests {
    @Test("Silence report includes leading, internal, and trailing gaps")
    func gapReport() {
        let segments = [
            TranscriptSegment(start: 1.0, end: 2.0, text: "one"),
            TranscriptSegment(start: 3.0, end: 4.0, text: "two"),
        ]

        #expect(AIEditor.gapReport(segments, duration: 5.0) ==
            "0.0–1.0 (1.0s), 2.0–3.0 (1.0s), 4.0–5.0 (1.0s)")
    }

    @Test("Short pauses and overlapping speech do not become gaps")
    func shortAndOverlappingGaps() {
        let segments = [
            TranscriptSegment(start: 0.0, end: 2.0, text: "one"),
            TranscriptSegment(start: 1.5, end: 2.5, text: "overlap"),
            TranscriptSegment(start: 3.2, end: 4.0, text: "short pause"),
        ]

        #expect(AIEditor.gapReport(segments, duration: 4.7) == "none")
    }

    @Test("Edit plan tolerates omitted optional social fields")
    func planDecoding() throws {
        let json = #"{"keep":[{"start":1.5,"end":4.25}],"title":"A title","description":"A description"}"#
        let plan = try JSONDecoder().decode(AIEditor.EditPlan.self, from: Data(json.utf8))

        #expect(plan.keep.count == 1)
        #expect(plan.keep[0].start == 1.5)
        #expect(plan.keep[0].end == 4.25)
        #expect(plan.cuts == nil)
        #expect(plan.linkedin == nil)
        #expect(plan.tweet == nil)
    }

    @Test("SRT timestamps are remapped across multiple kept ranges")
    func srtRemapsCuts() {
        let segments = [
            TranscriptSegment(start: 10.0, end: 11.0, text: "First"),
            TranscriptSegment(start: 14.0, end: 15.0, text: "part"),
            TranscriptSegment(start: 16.0, end: 17.0, text: "cut"),
            TranscriptSegment(start: 20.0, end: 20.5, text: "Second"),
            TranscriptSegment(start: 21.0, end: 21.25, text: "part"),
        ]
        let keep = [
            AIEditor.EditPlan.Range(start: 10.0, end: 15.0),
            AIEditor.EditPlan.Range(start: 20.0, end: 25.0),
        ]

        #expect(AIEditor.srt(segments: segments, keep: keep) == """
        1
        00:00:00,000 --> 00:00:01,000
        First

        2
        00:00:04,000 --> 00:00:06,250
        part Second part

        """)
    }

    @Test("SRT creates a caption after twelve words")
    func srtWordLimit() {
        let segments = (0..<13).map { index in
            TranscriptSegment(
                start: Double(index) * 0.1,
                end: Double(index) * 0.1 + 0.05,
                text: "w\(index + 1)"
            )
        }
        let keep = [AIEditor.EditPlan.Range(start: 0, end: 10)]
        let result = AIEditor.srt(segments: segments, keep: keep)

        #expect(result.contains("w1 w2 w3 w4 w5 w6 w7 w8 w9 w10 w11 w12"))
        #expect(result.contains("\n\n2\n"))
        #expect(result.hasSuffix("w13\n"))
    }

    @Test("SRT skips words outside the kept timeline")
    func srtSkipsCutWords() {
        let segments = [TranscriptSegment(start: 5, end: 6, text: "removed")]
        let keep = [AIEditor.EditPlan.Range(start: 0, end: 4)]

        #expect(AIEditor.srt(segments: segments, keep: keep).isEmpty)
    }
}
