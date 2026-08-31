import Foundation
import Network
@preconcurrency import AVFoundation
import AppKit

/// Local MCP server (Palmier-style): Claude Code / Codex connect to
/// http://127.0.0.1:19790/mcp and edit your videos with small tools —
/// the strip in the app updates live. Localhost only.
@MainActor
final class MCPServer {
    static let shared = MCPServer()
    nonisolated static let port: UInt16 = 19790
    nonisolated static let endpoint = "http://127.0.0.1:\(port)/mcp"

    /// A new credential is generated for every app launch. MCP clients must send
    /// `Authorization: Bearer <token>`; keeping the token out of the URL avoids
    /// leaking it through URL histories and access logs.
    nonisolated static let authorizationToken: String = {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }()
    nonisolated static var authorizationHeaderValue: String {
        "Bearer \(authorizationToken)"
    }
    nonisolated static var authorizationGuidance: String {
        "Send the HTTP header Authorization: \(authorizationHeaderValue)"
    }

    private static let maximumHeaderBytes = 32 * 1024
    private static let maximumBodyBytes = 1024 * 1024
    private static let maximumConnections = 16
    private static let requestTimeout: Duration = .seconds(15)

    weak var recorder: RecorderEngine?
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var completedConnectionProbes: Set<String> = []

    /// Consumes proof that an agent reached the authenticated tool endpoint.
    /// The one-shot challenge prevents a stale previous test from passing.
    func consumeConnectionProbe(_ challenge: String) -> Bool {
        completedConnectionProbes.remove(challenge) != nil
    }

    func start(recorder: RecorderEngine) {
        self.recorder = recorder
        guard listener == nil else { return }
        do {
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = NWEndpoint.hostPort(
                host: "127.0.0.1", port: NWEndpoint.Port(rawValue: Self.port)!
            )
            let l = try NWListener(using: params)
            l.newConnectionHandler = { conn in
                Task { @MainActor in self.serve(conn) }
            }
            l.stateUpdateHandler = { [weak self, weak l] state in
                guard case .failed(let error) = state else { return }
                Task { @MainActor in
                    guard let self, let l, self.listener === l else { return }
                    self.listener = nil
                    NSLog("MCP server stopped: \(error)")
                }
            }
            l.start(queue: .main)
            listener = l
        } catch {
            NSLog("MCP server failed to start: \(error)")
        }
    }

    // MARK: - HTTP plumbing (single POST endpoint, JSON in/out)

    private struct HTTPRequest {
        let method: String
        let target: String
        let version: String
        let headers: [String: String]
        let body: Data
    }

    private enum RequestParseResult {
        case incomplete
        case complete(HTTPRequest)
        case failure(status: Int, message: String)
    }

    private struct RPCReply {
        let status: Int
        let body: Data?
    }

    private struct ToolResult {
        let content: [[String: Any]]
        let isError: Bool
    }

    private func serve(_ conn: NWConnection) {
        guard connections.count < Self.maximumConnections else {
            conn.start(queue: .main)
            sendHTTP(conn, status: 503, body: Self.httpError("Server busy"))
            return
        }
        let id = ObjectIdentifier(conn)
        connections[id] = conn
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard case .failed = state else {
                if case .cancelled = state {
                    Task { @MainActor in self?.connections[id] = nil }
                }
                return
            }
            Task { @MainActor in
                self?.connections[id] = nil
                conn?.cancel()
            }
        }
        conn.start(queue: .main)
        receive(conn, buffer: Data())
        Task { [weak self, weak conn] in
            try? await Task.sleep(for: Self.requestTimeout)
            guard let self, let conn, self.connections[id] != nil else { return }
            self.sendHTTP(conn, status: 408, body: Self.httpError("Request timeout"))
        }
    }

    private func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, done, error in
            Task { @MainActor in
                var buf = buffer
                if let data {
                    guard buf.count <= Self.maximumHeaderBytes + Self.maximumBodyBytes - data.count else {
                        self.sendHTTP(conn, status: 413, body: Self.httpError("Request too large"))
                        return
                    }
                    buf.append(data)
                }
                if error != nil {
                    self.finish(conn)
                    return
                }
                switch Self.parseRequest(buf) {
                case .complete(let request):
                    guard let validationError = Self.validate(request) else {
                        let reply = await self.handle(request.body)
                        self.sendHTTP(conn, status: reply.status, body: reply.body)
                        return
                    }
                    self.sendHTTP(conn, status: validationError.status,
                                  body: Self.httpError(validationError.message),
                                  extraHeaders: validationError.status == 401
                                    ? ["WWW-Authenticate": "Bearer realm=\"LazyStudio MCP\""] : [:])
                case .failure(let status, let message):
                    self.sendHTTP(conn, status: status, body: Self.httpError(message))
                case .incomplete where done:
                    self.sendHTTP(conn, status: 400, body: Self.httpError("Incomplete request"))
                case .incomplete:
                    self.receive(conn, buffer: buf)
                }
            }
        }
    }

    private static func parseRequest(_ data: Data) -> RequestParseResult {
        let marker = Data("\r\n\r\n".utf8)
        guard let headerEnd = data.range(of: marker) else {
            return data.count > maximumHeaderBytes
                ? .failure(status: 431, message: "Headers too large") : .incomplete
        }
        guard headerEnd.lowerBound <= maximumHeaderBytes else {
            return .failure(status: 431, message: "Headers too large")
        }
        let headerData = data[..<headerEnd.lowerBound]
        guard let head = String(data: headerData, encoding: .ascii) else {
            return .failure(status: 400, message: "Headers must be ASCII")
        }
        let lines = head.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            return .failure(status: 400, message: "Missing request line")
        }
        let requestParts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard requestParts.count == 3, requestParts.allSatisfy({ !$0.isEmpty }) else {
            return .failure(status: 400, message: "Malformed request line")
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex else {
                return .failure(status: 400, message: "Malformed header")
            }
            let name = line[..<colon].lowercased()
            guard name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else {
                return .failure(status: 400, message: "Malformed header name")
            }
            guard headers[name] == nil else {
                return .failure(status: 400, message: "Duplicate header")
            }
            headers[name] = line[line.index(after: colon)...]
                .trimmingCharacters(in: .whitespaces)
        }
        guard headers["transfer-encoding"] == nil else {
            return .failure(status: 400, message: "Transfer-Encoding is not supported")
        }
        guard let rawLength = headers["content-length"], !rawLength.isEmpty,
              rawLength.allSatisfy(\.isNumber), let length64 = UInt64(rawLength) else {
            return .failure(status: 411, message: "A valid Content-Length is required")
        }
        guard length64 <= UInt64(maximumBodyBytes) else {
            return .failure(status: 413, message: "Request body too large")
        }
        let length = Int(length64)
        let body = data[headerEnd.upperBound...]
        guard body.count <= length else {
            return .failure(status: 400, message: "Unexpected bytes after request body")
        }
        guard body.count == length else { return .incomplete }
        return .complete(HTTPRequest(
            method: String(requestParts[0]), target: String(requestParts[1]),
            version: String(requestParts[2]), headers: headers, body: Data(body)
        ))
    }

    private static func validate(_ request: HTTPRequest) -> (status: Int, message: String)? {
        guard request.version == "HTTP/1.1" else { return (505, "HTTP/1.1 is required") }
        guard request.method == "POST" else { return (405, "Only POST is allowed") }
        guard request.target == "/mcp" else { return (404, "Not found") }
        let allowedHosts = ["127.0.0.1:\(port)", "localhost:\(port)"]
        guard let host = request.headers["host"]?.lowercased(), allowedHosts.contains(host) else {
            return (403, "Invalid Host")
        }
        guard request.headers["origin"] == nil else {
            return (403, "Browser-originated requests are not allowed")
        }
        guard let contentType = request.headers["content-type"]?.lowercased(),
              contentType.split(separator: ";", maxSplits: 1).first?
                .trimmingCharacters(in: .whitespaces) == "application/json" else {
            return (415, "Content-Type must be application/json")
        }
        guard request.headers["authorization"] == authorizationHeaderValue else {
            return (401, "Unauthorized")
        }
        return nil
    }

    private static func httpError(_ message: String) -> Data {
        (try? JSONSerialization.data(withJSONObject: ["error": message])) ?? Data("{}".utf8)
    }

    private func sendHTTP(_ conn: NWConnection, status: Int, body: Data?,
                          extraHeaders: [String: String] = [:]) {
        guard connections[ObjectIdentifier(conn)] != nil || status == 503 else { return }
        let reasons = [
            200: "OK", 202: "Accepted", 400: "Bad Request", 401: "Unauthorized",
            403: "Forbidden", 404: "Not Found", 405: "Method Not Allowed",
            408: "Request Timeout", 411: "Length Required", 413: "Payload Too Large",
            415: "Unsupported Media Type", 431: "Request Header Fields Too Large",
            500: "Internal Server Error", 503: "Service Unavailable",
            505: "HTTP Version Not Supported",
        ]
        let payload = body ?? Data()
        var head = "HTTP/1.1 \(status) \(reasons[status] ?? "Error")\r\n"
        head += "Content-Type: application/json\r\nContent-Length: \(payload.count)\r\n"
        head += "Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n"
        for (name, value) in extraHeaders { head += "\(name): \(value)\r\n" }
        head += "\r\n"
        var response = Data(head.utf8)
        response.append(payload)
        conn.send(content: response, completion: .contentProcessed { [weak self, weak conn] _ in
            Task { @MainActor in
                guard let self, let conn else { return }
                self.finish(conn)
            }
        })
    }

    private func finish(_ conn: NWConnection) {
        connections[ObjectIdentifier(conn)] = nil
        conn.cancel()
    }

    // MARK: - JSON-RPC / MCP

    private func handle(_ body: Data) async -> RPCReply {
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: body)
        } catch {
            return RPCReply(status: 200, body: Self.rpcError(id: NSNull(), code: -32700,
                                                              message: "Parse error"))
        }
        guard let req = object as? [String: Any], req["jsonrpc"] as? String == "2.0",
              let method = req["method"] as? String, !method.isEmpty else {
            return RPCReply(status: 200, body: Self.rpcError(id: NSNull(), code: -32600,
                                                              message: "Invalid Request"))
        }
        let id = req["id"]
        let isNotification = id == nil
        guard req["params"] == nil || req["params"] is [String: Any] else {
            return RPCReply(status: isNotification ? 202 : 200, body: isNotification ? nil : Self.rpcError(
                id: id ?? NSNull(), code: -32602, message: "Invalid params"))
        }
        let params = req["params"] as? [String: Any] ?? [:]

        func reply(_ result: Any) -> Data {
            var msg: [String: Any] = ["jsonrpc": "2.0", "result": result]
            if let id { msg["id"] = id }
            return (try? JSONSerialization.data(withJSONObject: msg)) ?? Data("{}".utf8)
        }

        switch method {
        case "initialize":
            let data = reply([
                "protocolVersion": "2025-06-18",
                "capabilities": ["tools": [:] as [String: Any]],
                "serverInfo": ["name": "lazystudio", "version": "1.0"],
            ])
            return RPCReply(status: isNotification ? 202 : 200, body: isNotification ? nil : data)
        case "notifications/initialized":
            return RPCReply(status: 202, body: nil)
        case "ping":
            let data = reply([:] as [String: Any])
            return RPCReply(status: isNotification ? 202 : 200, body: isNotification ? nil : data)
        case "tools/list":
            let data = reply(["tools": Self.toolDefs])
            return RPCReply(status: isNotification ? 202 : 200, body: isNotification ? nil : data)
        case "tools/call":
            guard let name = params["name"] as? String, !name.isEmpty,
                  params["arguments"] == nil || params["arguments"] is [String: Any] else {
                return RPCReply(status: isNotification ? 202 : 200, body: isNotification ? nil : Self.rpcError(
                    id: id ?? NSNull(), code: -32602, message: "Invalid tool parameters"))
            }
            let args = params["arguments"] as? [String: Any] ?? [:]
            let result = await call(tool: name, args: args)
            let data = reply(["content": result.content, "isError": result.isError])
            return RPCReply(status: isNotification ? 202 : 200, body: isNotification ? nil : data)
        default:
            return RPCReply(status: isNotification ? 202 : 200, body: isNotification ? nil : Self.rpcError(
                id: id ?? NSNull(), code: -32601, message: "Method not found"))
        }
    }

    private static func rpcError(id: Any, code: Int, message: String) -> Data {
        let object: [String: Any] = [
            "jsonrpc": "2.0", "id": id,
            "error": ["code": code, "message": message],
        ]
        return (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
    }

    private static let toolDefs: [[String: Any]] = [
        ["name": "connection_test",
         "description": "Verify the authenticated LazyStudio connection. Call this only when LazyStudio asks for a connection test, passing the exact challenge it supplied.",
         "annotations": ["readOnlyHint": true,
                         "destructiveHint": false,
                         "idempotentHint": true,
                         "openWorldHint": false],
         "inputSchema": ["type": "object",
                         "properties": ["challenge": ["type": "string"]],
                         "required": ["challenge"]]],
        ["name": "list_videos",
         "description": "List all LazyStudio recordings, newest first: file name, date, duration in seconds, whether it's a raw recording or an edited export.",
         "inputSchema": ["type": "object", "properties": [:] as [String: Any]]],
        ["name": "get_transcript",
         "description": "On-device speech transcript of a video as timestamped lines. Use the exact file name from list_videos.",
         "inputSchema": ["type": "object",
                         "properties": ["video": ["type": "string", "description": "file name from list_videos"]],
                         "required": ["video"]]],
        ["name": "get_timeline",
         "description": "Current keep/cut plan of the video open in the LazyStudio editor: segments with start, end, kept; plus kept vs total seconds.",
         "inputSchema": ["type": "object",
                         "properties": ["video": ["type": "string"]],
                         "required": ["video"]]],
        ["name": "set_keep_ranges",
         "description": "Replace the cut plan for a video with keep-ranges (seconds). The editor strip in the app updates live. Returns the resulting delta. Ranges must be ascending and non-overlapping.",
         "inputSchema": ["type": "object",
                         "properties": [
                            "video": ["type": "string"],
                            "ranges": ["type": "array",
                                       "items": ["type": "array",
                                                 "items": ["type": "number"],
                                                 "minItems": 2, "maxItems": 2]],
                         ],
                         "required": ["video", "ranges"]]],
        ["name": "capture_frame",
         "description": "Capture a PNG frame of the video at a timestamp (seconds) so you can see the visuals.",
         "inputSchema": ["type": "object",
                         "properties": ["video": ["type": "string"],
                                        "time": ["type": "number"]],
                         "required": ["video", "time"]]],
        ["name": "ai_edit",
         "description": "Run LazyStudio's built-in AI edit on a video: transcribe, plan cuts with the user's configured agent, and apply them to the live editor. Optional instruction guides the edit.",
         "inputSchema": ["type": "object",
                         "properties": ["video": ["type": "string"],
                                        "instruction": ["type": "string"]],
                         "required": ["video"]]],
        ["name": "export_video",
         "description": "Render the current keep/cut plan of this video to <name>.edited.mp4 and return its path.",
         "inputSchema": ["type": "object",
                         "properties": ["video": ["type": "string"]],
                         "required": ["video"]]],
        ["name": "set_background",
         "description": "Put the video inside a framed background (Screen Studio look) for a more polished result. preset is one of: none, midnight, sunset, ocean, forest, mono, white, black. padding 0.02–0.16 is the border thickness as a fraction of the video's shorter side. The app preview updates live.",
         "inputSchema": ["type": "object",
                         "properties": [
                            "video": ["type": "string"],
                            "preset": ["type": "string",
                                       "enum": ["none", "midnight", "sunset", "ocean", "forest", "mono", "white", "black"]],
                            "padding": ["type": "number"],
                            "shadow": ["type": "boolean"],
                         ],
                         "required": ["video", "preset"]]],
        ["name": "set_zoom",
         "description": "Replace the cinematic zoom track. Each keyframe is {time (seconds, source video), scale (1.0 = no zoom, up to 5), centerX & centerY (0..1, top-left origin) the point to zoom on}. Build a move as a fast ramp up, a hold, then a ramp back to scale 1. Pass an empty array to clear all zooms.",
         "inputSchema": ["type": "object",
                         "properties": [
                            "video": ["type": "string"],
                            "keyframes": ["type": "array",
                                          "items": ["type": "object",
                                                    "properties": [
                                                        "time": ["type": "number"],
                                                        "scale": ["type": "number"],
                                                        "centerX": ["type": "number"],
                                                        "centerY": ["type": "number"]],
                                                    "required": ["time", "scale"]]],
                         ],
                         "required": ["video", "keyframes"]]],
        ["name": "auto_zoom",
         "description": "Automatically build a zoom track from where the user clicked while recording (the 'record lazily, ship polished' auto-zoom). scale defaults to 2.0. Returns how many zoom moves were created.",
         "inputSchema": ["type": "object",
                         "properties": ["video": ["type": "string"],
                                        "scale": ["type": "number"]],
                         "required": ["video"]]],
    ]

    private func url(for name: String) -> URL? {
        // Tool arguments are identifiers, never paths. Standardization plus
        // symlink resolution is still required because a seemingly safe entry
        // inside the recordings folder could itself be a symlink to elsewhere.
        guard !name.isEmpty, name == URL(fileURLWithPath: name).lastPathComponent,
              !name.contains("/"), !name.contains("\\"), name != ".", name != "..",
              name.lowercased().hasSuffix(".mp4"),
              let recordingsDirectory = recorder?.recordingsDirectory else { return nil }
        let dir = recordingsDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let candidate = dir.appendingPathComponent(name, isDirectory: false)
            .standardizedFileURL.resolvingSymlinksInPath()
        let dirComponents = dir.pathComponents
        guard candidate.pathComponents.count == dirComponents.count + 1,
              Array(candidate.pathComponents.prefix(dirComponents.count)) == dirComponents,
              candidate.pathExtension.lowercased() == "mp4",
              (try? candidate.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        else { return nil }
        return candidate
    }

    /// The live editor session for this video if it's open, otherwise a freshly
    /// loaded one adopted into the app so style edits show immediately.
    private func styledSession(for u: URL) async -> EditSession {
        if let s = LibraryView.activeSession, s.url == u { return s }
        let session = EditSession(url: u)
        await session.load()
        LibraryView.adopt(session: session)
        return session
    }

    private func text(_ s: String) -> ToolResult {
        ToolResult(content: [["type": "text", "text": s]], isError: false)
    }

    private func toolError(_ s: String) -> ToolResult {
        ToolResult(content: [["type": "text", "text": s]], isError: true)
    }

    private func call(tool: String, args: [String: Any]) async -> ToolResult {
        switch tool {
        case "connection_test":
            guard let challenge = args["challenge"] as? String,
                  challenge.count >= 8, challenge.count <= 100 else {
                return toolError("Invalid connection challenge")
            }
            completedConnectionProbes.insert(challenge)
            return text("LazyStudio connection verified.")

        case "list_videos":
            guard let dir = recorder?.recordingsDirectory else { return toolError("No recorder") }
            let files = ((try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
                .filter { $0.pathExtension == "mp4" }
                .compactMap { url(for: $0.lastPathComponent) }
                .sorted {
                    let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                    let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                    return a > b
                }
            var lines: [String] = []
            for f in files.prefix(30) {
                let d = (try? await CMTimeGetSeconds(AVURLAsset(url: f).load(.duration))) ?? 0
                let kind = f.lastPathComponent.contains("edited") || f.lastPathComponent.contains("polished") ? "edited" : "raw"
                lines.append("\(f.lastPathComponent) · \(Int(d))s · \(kind)")
            }
            return text(lines.isEmpty ? "No recordings yet." : lines.joined(separator: "\n"))

        case "get_transcript":
            guard let u = url(for: args["video"] as? String ?? "") else { return toolError("Video not found") }
            do {
                let segs = try await Transcriber.transcribe(url: u)
                return text(segs.isEmpty ? "(no speech)" : Transcriber.promptText(from: segs))
            } catch { return toolError("Transcription failed: \(error.localizedDescription)") }

        case "get_timeline":
            guard let u = url(for: args["video"] as? String ?? "") else { return toolError("Video not found") }
            if let s = LibraryView.activeSession, s.url == u {
                let rows = s.segments.map {
                    String(format: "%.2f–%.2f %@", $0.start, $0.end, $0.kept ? "KEEP" : "cut")
                }
                return text(rows.joined(separator: "\n")
                    + String(format: "\nkept %.1fs of %.1fs", s.keptDuration, s.duration))
            }
            let d = (try? await CMTimeGetSeconds(AVURLAsset(url: u).load(.duration))) ?? 0
            return text(String(format: "0.00–%.2f KEEP (no cuts yet)\nkept %.1fs of %.1fs", d, d, d))

        case "set_keep_ranges":
            guard let u = url(for: args["video"] as? String ?? "") else { return toolError("Video not found") }
            // Models send ranges as [[0,10]] OR [{"start":0,"end":10}] —
            // accept both; rejecting a valid edit over shape is how
            // "the AI isn't working" happens.
            var ranges: [AIEditor.EditPlan.Range] = []
            if let raw = args["ranges"] as? [[Any]] {
                ranges = raw.compactMap { pair in
                    guard pair.count == 2,
                          let a = (pair[0] as? NSNumber)?.doubleValue,
                          let b = (pair[1] as? NSNumber)?.doubleValue, b > a else { return nil }
                    return .init(start: a, end: b)
                }
            } else if let raw = args["ranges"] as? [[String: Any]] {
                ranges = raw.compactMap { dict in
                    guard let a = (dict["start"] as? NSNumber)?.doubleValue,
                          let b = (dict["end"] as? NSNumber)?.doubleValue, b > a else { return nil }
                    return .init(start: a, end: b)
                }
            }
            guard !ranges.isEmpty else {
                return toolError("Bad ranges — send [[startSec, endSec], …] or [{\"start\":s,\"end\":e}, …] with end > start")
            }
            let session: EditSession
            if let s = LibraryView.activeSession, s.url == u {
                session = s
            } else {
                session = EditSession(url: u)
                await session.load()
                LibraryView.adopt(session: session)
            }
            let before = session.keptDuration
            await session.apply(keep: ranges)
            NSApp.activate(ignoringOtherApps: true)
            return text(String(format: "Applied. kept %.1fs → %.1fs (of %.1fs). The app strip is updated.",
                               before, session.keptDuration, session.duration))

        case "capture_frame":
            guard let u = url(for: args["video"] as? String ?? "") else { return toolError("Video not found") }
            let t = (args["time"] as? NSNumber)?.doubleValue ?? 0
            let gen = AVAssetImageGenerator(asset: AVURLAsset(url: u))
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 800, height: 800)
            guard let cg = try? await gen.image(at: CMTime(seconds: t, preferredTimescale: 600)).image,
                  let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
            else { return toolError("Couldn't capture frame") }
            return ToolResult(content: [["type": "image", "data": png.base64EncodedString(),
                                         "mimeType": "image/png"]], isError: false)

        case "ai_edit":
            guard let u = url(for: args["video"] as? String ?? "") else { return toolError("Video not found") }
            guard let recorder, let agent = recorder.readyAgent else {
                return toolError("No AI agent installed/selected")
            }
            let session: EditSession
            if let s = LibraryView.activeSession, s.url == u {
                session = s
            } else {
                session = EditSession(url: u)
                await session.load()
                LibraryView.adopt(session: session)
            }
            do {
                let plan = try await recorder.aiEditor.makePlan(
                    url: u, agent: agent,
                    instruction: args["instruction"] as? String
                )
                await session.apply(keep: plan.keep, cuts: plan.cuts)
                let cutList = (plan.cuts ?? []).map {
                    String(format: "%.1f-%.1f %@", $0.start, $0.end, $0.reason)
                }.joined(separator: "; ")
                return text(String(format: "Edited with %@. kept %.1fs of %.1fs. cuts: %@. title: %@",
                                   agent.displayName, session.keptDuration,
                                   session.duration, cutList, plan.title))
            } catch {
                return toolError("AI edit failed: \(error.localizedDescription)")
            }

        case "export_video":
            guard let u = url(for: args["video"] as? String ?? "") else { return toolError("Video not found") }
            let session: EditSession
            if let s = LibraryView.activeSession, s.url == u { session = s }
            else { session = EditSession(url: u); await session.load() }
            do {
                // Honor the same subtitle/social switches as the export panel.
                let d = UserDefaults.standard
                let out = try await session.export(
                    burnCaptions: d.object(forKey: "burnCaptions") as? Bool ?? true,
                    social: d.object(forKey: "socialExport") as? Bool ?? true
                )
                return text("Exported: \(out.path)")
            } catch { return toolError("Export failed: \(error.localizedDescription)") }

        case "set_background":
            guard let u = url(for: args["video"] as? String ?? "") else { return toolError("Video not found") }
            guard let presetRaw = args["preset"] as? String,
                  let preset = VideoBackground.Preset(rawValue: presetRaw) else {
                return toolError("Bad preset — one of: none, midnight, sunset, ocean, forest, mono, white, black")
            }
            let session = await styledSession(for: u)
            var bg = session.background
            bg.preset = preset
            if let p = (args["padding"] as? NSNumber)?.doubleValue {
                bg.padding = min(max(p, 0.02), 0.2)
            } else if preset != .none, bg.padding < 0.02 {
                bg.padding = 0.06
            }
            if let s = args["shadow"] as? Bool { bg.shadow = s }
            session.background = bg
            NSApp.activate(ignoringOtherApps: true)
            return text(preset == .none
                        ? "Background removed."
                        : "Background set to \(preset.label). The app preview is updated.")

        case "set_zoom":
            guard let u = url(for: args["video"] as? String ?? "") else { return toolError("Video not found") }
            guard let raw = args["keyframes"] as? [[String: Any]] else {
                return toolError("Bad keyframes — send an array of {time, scale, centerX, centerY}")
            }
            let frames: [ZoomKeyframe] = raw.compactMap { dict in
                guard let t = (dict["time"] as? NSNumber)?.doubleValue,
                      let s = (dict["scale"] as? NSNumber)?.doubleValue else { return nil }
                return ZoomKeyframe(
                    time: t, scale: s,
                    centerX: (dict["centerX"] as? NSNumber)?.doubleValue ?? 0.5,
                    centerY: (dict["centerY"] as? NSNumber)?.doubleValue ?? 0.5)
            }
            let session = await styledSession(for: u)
            session.setZoomKeyframes(frames)
            NSApp.activate(ignoringOtherApps: true)
            return text(frames.isEmpty ? "Zoom cleared."
                        : "Applied \(session.zoomKeyframes.count) zoom keyframes. The app preview is updated.")

        case "auto_zoom":
            guard let u = url(for: args["video"] as? String ?? "") else { return toolError("Video not found") }
            let session = await styledSession(for: u)
            let scale = (args["scale"] as? NSNumber)?.doubleValue ?? 2.0
            let n = session.applyAutoZoomFromClicks(scale: scale)
            NSApp.activate(ignoringOtherApps: true)
            return n > 0
                ? text("Auto-zoom created \(n) zoom move\(n == 1 ? "" : "s") from recorded clicks.")
                : toolError("No clicks were recorded for this video, so there's nothing to auto-zoom on.")

        default:
            return toolError("Unknown tool \(tool)")
        }
    }
}
