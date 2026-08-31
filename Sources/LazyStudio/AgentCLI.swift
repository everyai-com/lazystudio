import Foundation
import Darwin

private let agentOutputLimit = 8 * 1024 * 1024

/// Process is not Sendable, so cancellation communicates with the subprocess
/// only through its pid. All mutable state is protected by the lock.
private final class AgentProcessController: @unchecked Sendable {
    enum StopReason {
        case cancelled
        case timedOut
    }

    private let lock = NSLock()
    private var pid: pid_t?
    private var finished = false
    private var stopReason: StopReason?
    private var timeoutWorkItem: DispatchWorkItem?
    private var killWorkItem: DispatchWorkItem?

    func didStart(pid: pid_t, timeout: TimeInterval) {
        lock.lock()
        self.pid = pid
        let shouldStop = stopReason != nil
        let timeoutItem = DispatchWorkItem { [weak self] in
            self?.stop(.timedOut)
        }
        timeoutWorkItem = timeoutItem
        lock.unlock()

        if shouldStop {
            signalAndScheduleKill(pid: pid)
        } else {
            DispatchQueue.global(qos: .utility).asyncAfter(
                deadline: .now() + timeout,
                execute: timeoutItem
            )
        }
    }

    func stop(_ reason: StopReason) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        if stopReason == nil { stopReason = reason }
        let pid = pid
        lock.unlock()

        if let pid { signalAndScheduleKill(pid: pid) }
    }

    func didFinish() -> StopReason? {
        lock.lock()
        finished = true
        pid = nil
        timeoutWorkItem?.cancel()
        killWorkItem?.cancel()
        let reason = stopReason
        lock.unlock()
        return reason
    }

    private func signalAndScheduleKill(pid: pid_t) {
        // SIGTERM gives the CLI a chance to flush logs and clean up children.
        _ = Darwin.kill(pid, SIGTERM)
        let item = DispatchWorkItem {
            // Signal 0 checks that this exact pid is still alive before SIGKILL.
            if Darwin.kill(pid, 0) == 0 { _ = Darwin.kill(pid, SIGKILL) }
        }
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        killWorkItem?.cancel()
        killWorkItem = item
        lock.unlock()
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + 2,
            execute: item
        )
    }
}

private struct AgentCapturedOutput: Sendable {
    let data: Data
    let totalBytes: Int

    var wasTruncated: Bool { totalBytes > data.count }
    var text: String { String(decoding: data, as: UTF8.self) }
}

private struct AgentProcessResult: Sendable {
    let status: Int32
    let stdout: AgentCapturedOutput
    let stderr: AgentCapturedOutput
}

/// Auto-detects AI coding agent CLIs installed on this Mac (Claude Code, Codex,
/// Gemini) and uses them as the editing brain — no API keys, no accounts.
/// Your existing subscription just works.
struct AgentCLI: Identifiable, Sendable {
    let id: String          // "claude", "codex", "gemini"
    let displayName: String
    let path: String

    /// The bearer token stays in the child process environment rather than in
    /// its command line, where it would be visible in `ps` output.
    static let mcpTokenEnvironmentVariable = "LAZYSTUDIO_MCP_TOKEN"

    static var claudeMCPConfiguration: String {
        let config: [String: Any] = [
            "mcpServers": [
                "lazystudio": [
                    "type": "http",
                    "url": MCPServer.endpoint,
                    "headers": [
                        "Authorization": "Bearer ${\(mcpTokenEnvironmentVariable)}",
                    ],
                ],
            ],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: config),
              let json = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return json
    }

    static var codexMCPConfigurationArguments: [String] {
        [
            "-c", "mcp_servers.lazystudio.url=\"\(MCPServer.endpoint)\"",
            "-c", "mcp_servers.lazystudio.bearer_token_env_var=\"\(mcpTokenEnvironmentVariable)\"",
            "-c", "mcp_servers.lazystudio.required=true",
            "-c", "mcp_servers.lazystudio.startup_timeout_sec=15",
            "-c", "mcp_servers.lazystudio.tool_timeout_sec=600",
            "-c", "mcp_servers.lazystudio.default_tools_approval_mode=\"approve\"",
        ]
    }

    private static let candidates: [(id: String, name: String, binary: String)] = [
        ("claude", "Claude Code", "claude"),
        ("codex", "Codex", "codex"),
        ("gemini", "Gemini", "gemini"),
    ]

    private static let searchDirs = [
        "\(NSHomeDirectory())/.local/bin",
        "\(NSHomeDirectory())/.claude/local",
        "/opt/homebrew/bin",
        "/usr/local/bin",
        "\(NSHomeDirectory())/.npm-global/bin",
        "\(NSHomeDirectory())/bin",
    ]

    /// GUI apps don't inherit the shell PATH, so scan known install dirs
    /// and fall back to a login-shell `which`.
    static func detectAll() -> [AgentCLI] {
        candidates.compactMap { c in
            for dir in searchDirs {
                let p = "\(dir)/\(c.binary)"
                if FileManager.default.isExecutableFile(atPath: p) {
                    return AgentCLI(id: c.id, displayName: c.name, path: p)
                }
            }
            if let p = shellWhich(c.binary) {
                return AgentCLI(id: c.id, displayName: c.name, path: p)
            }
            return nil
        }
    }

    private static func shellWhich(_ binary: String) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
        proc.arguments = ["-l", "-c", "command -v \(binary)"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch { return nil }
        let deadline = Date().addingTimeInterval(5)
        while proc.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        guard !proc.isRunning else {
            proc.terminate()
            return nil
        }
        guard proc.terminationStatus == 0 else { return nil }
        let out = String(
            decoding: pipe.fileHandleForReading.readDataToEndOfFile(),
            as: UTF8.self
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        return out.isEmpty ? nil : out
    }

    /// Is this agent actually signed in? (Codex has a real status command;
    /// its exit code is always 0, so parse the text.)
    func isLoggedIn() async -> Bool {
        if id == "claude" {
            do {
                let result = try await runProcess(
                    args: ["auth", "status", "--json"], timeout: 20
                )
                guard result.status == 0,
                      let object = try JSONSerialization.jsonObject(
                        with: result.stdout.data
                      ) as? [String: Any] else { return false }
                return object["loggedIn"] as? Bool == true
            } catch {
                return false
            }
        }
        if id == "gemini" {
            let environment = ProcessInfo.processInfo.environment
            let environmentAuth = [
                "GEMINI_API_KEY",
                "GOOGLE_GENAI_USE_VERTEXAI",
                "GOOGLE_GENAI_USE_GCA",
            ].contains { environment[$0]?.isEmpty == false }
            if environmentAuth { return true }

            let settingsURL = URL(fileURLWithPath:
                "\(NSHomeDirectory())/.gemini/settings.json")
            guard let data = try? Data(contentsOf: settingsURL),
                  let root = try? JSONSerialization.jsonObject(with: data)
                    as? [String: Any],
                  let security = root["security"] as? [String: Any],
                  let auth = security["auth"] as? [String: Any],
                  let selectedType = auth["selectedType"] as? String else {
                return false
            }
            return !selectedType.isEmpty
        }
        guard id == "codex" else { return false }
        // Source of truth when the CLI can't answer: the file-based auth
        // that `codex login` writes (cli_auth_credentials_store = "file").
        let authFileExists = FileManager.default.fileExists(
            atPath: "\(NSHomeDirectory())/.codex/auth.json")

        do {
            let result = try await runProcess(args: ["login", "status"], timeout: 20)
            let out = (result.stdout.text + "\n" + result.stderr.text).lowercased()
            if out.contains("not logged in") { return false }
            if out.contains("logged in") { return true }
            return authFileExists // CLI mute → trust the file
        } catch {
            return authFileExists
        }
    }

    /// Run a one-shot prompt through this agent and return its text output.
    func run(prompt: String) async throws -> String {
        // Cheapest model where the flag is reliable; codex keeps its default —
        // a pinned model id that stops existing breaks every edit.
        let args: [String]
        switch id {
        case "claude": args = ["-p", "--model", "haiku"]
        case "codex":  args = ["exec", "--skip-git-repo-check", "-"]
        // Let Gemini use the account's current default model. Pinning a dated
        // model id makes every edit fail when Google retires that alias.
        case "gemini": args = [prompt]
        default:       args = ["-p", prompt]
        }
        // Claude and Codex explicitly support stdin prompts. This avoids the
        // OS argument-size ceiling for long transcripts and keeps prompts out
        // of process listings. Preserve the argument path for unknown CLIs.
        let stdin = id == "claude" || id == "codex" ? prompt : nil
        return try await runArgs(args, stdin: stdin)
    }

    /// Chat turn with LazyStudio's own MCP server attached — the agent can
    /// call set_keep_ranges etc. and the app updates live (Lovable-style).
    func chat(message: String, followUp: Bool) async throws -> String {
        var args: [String]
        switch id {
        case "claude":
            args = ["-p",
                    "--mcp-config", Self.claudeMCPConfiguration, "--strict-mcp-config",
                    "--max-turns", "8",
                    "--allowedTools", [
                        "mcp__lazystudio__connection_test",
                        "mcp__lazystudio__list_videos",
                        "mcp__lazystudio__get_transcript",
                        "mcp__lazystudio__get_timeline",
                        "mcp__lazystudio__set_keep_ranges",
                        "mcp__lazystudio__capture_frame",
                        "mcp__lazystudio__ai_edit",
                        "mcp__lazystudio__export_video",
                    ].joined(separator: ",")]
        case "codex":
            args = ["exec", "--skip-git-repo-check", "--strict-config"]
                + Self.codexMCPConfigurationArguments + ["-"]
        default:
            args = [message]
        }
        // Never use Claude's global `--continue`: it can attach an unrelated
        // terminal conversation. Each request already includes the current
        // timeline, and therefore remains deterministic and video-scoped.
        _ = followUp
        let stdin = id == "claude" || id == "codex" ? message : nil
        let raw = try await runArgs(args, stdin: stdin, timeout: 660)
        return Self.cleanChatOutput(raw)
    }

    /// Codex exec prefixes logs/banners; keep the substance.
    static func cleanChatOutput(_ raw: String) -> String {
        let junk = ["OpenAI Codex", "workdir:", "model:", "provider:", "approval:",
                    "sandbox:", "reasoning", "tokens used", "session id", "--------"]
        let lines = raw.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { line in
                let l = line.trimmingCharacters(in: .whitespaces)
                if l.hasPrefix("[") { return false }
                return !junk.contains { l.localizedCaseInsensitiveContains($0) }
            }
        return lines.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func runArgs(_ args: [String], stdin: String? = nil,
                         timeout: TimeInterval = 300) async throws -> String {
        let result = try await runProcess(args: args, stdin: stdin, timeout: timeout)
        let text = result.stdout.text
        let stderrText = result.stderr.text
        lslog("agent \(id): exit=\(result.status) out=\(result.stdout.totalBytes)B err=\(result.stderr.totalBytes)B — \(stderrText.prefix(200))")

        if result.stdout.wasTruncated {
            throw AgentError.outputTooLarge(limit: agentOutputLimit)
        }
        if result.status == 0 { return text }

        var detail = text + "\n" + stderrText
        if result.stderr.wasTruncated {
            detail += "\n[stderr truncated at \(agentOutputLimit) bytes]"
        }
        detail = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        if detail.lowercased().contains("keychain")
            || detail.lowercased().contains("credential")
            || detail.lowercased().contains("logged out")
            || detail.lowercased().contains("log in") {
            detail += "\n→ The agent can't unlock its login from inside the app. If macOS shows a keychain prompt, click Always Allow."
        }
        throw AgentError.failed(detail)
    }

    private func runProcess(args: [String], stdin: String? = nil,
                            timeout: TimeInterval) async throws -> AgentProcessResult {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        proc.currentDirectoryURL = FileManager.default.temporaryDirectory
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = (env["PATH"] ?? "")
            + ":/opt/homebrew/bin:/usr/local/bin:\(NSHomeDirectory())/.local/bin:\(NSHomeDirectory())/.npm-global/bin"
        env[Self.mcpTokenEnvironmentVariable] = MCPServer.authorizationToken
        env["MCP_TIMEOUT"] = "15000"
        proc.environment = env

        let out = Pipe()
        let err = Pipe()
        let input = stdin.map { _ in Pipe() }
        proc.standardOutput = out
        proc.standardError = err
        proc.standardInput = input ?? FileHandle.nullDevice

        let controller = AgentProcessController()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try proc.run()
            controller.didStart(pid: proc.processIdentifier, timeout: timeout)

            async let stdout = Self.read(handle: out.fileHandleForReading)
            async let stderr = Self.read(handle: err.fileHandleForReading)
            async let status = Self.waitForExit(proc)
            async let inputWrite: Void = Self.write(
                stdin.map { Data($0.utf8) },
                to: input?.fileHandleForWriting
            )

            let exitStatus = await status
            // Clear the pid as soon as waitpid has reaped it, before awaiting
            // pipe cleanup; otherwise a late cancellation could signal a pid
            // that the OS has already recycled for another process.
            let stopReason = controller.didFinish()
            let capturedOut = await stdout
            let capturedErr = await stderr
            await inputWrite

            if Task.isCancelled || stopReason == .cancelled {
                throw CancellationError()
            }
            if stopReason == .timedOut {
                throw AgentError.timedOut(seconds: Int(timeout))
            }
            return AgentProcessResult(
                status: exitStatus,
                stdout: capturedOut,
                stderr: capturedErr
            )
        } onCancel: {
            controller.stop(.cancelled)
        }
    }

    private static func waitForExit(_ process: Process) async -> Int32 {
        await Task.detached(priority: .utility) {
            process.waitUntilExit()
            return process.terminationStatus
        }.value
    }

    private static func read(handle: FileHandle) async -> AgentCapturedOutput {
        await Task.detached(priority: .utility) {
            var captured = Data()
            var total = 0
            while true {
                do {
                    guard let chunk = try handle.read(upToCount: 64 * 1024),
                          !chunk.isEmpty else { break }
                    total += chunk.count
                    let remaining = max(0, agentOutputLimit - captured.count)
                    if remaining > 0 { captured.append(chunk.prefix(remaining)) }
                } catch {
                    break
                }
            }
            return AgentCapturedOutput(data: captured, totalBytes: total)
        }.value
    }

    private static func write(_ data: Data?, to handle: FileHandle?) async {
        guard let handle else { return }
        await Task.detached(priority: .utility) {
            defer { try? handle.close() }
            guard let data else { return }
            try? handle.write(contentsOf: data)
        }.value
    }

    enum AgentError: LocalizedError {
        case failed(String)
        case timedOut(seconds: Int)
        case outputTooLarge(limit: Int)
        var errorDescription: String? {
            switch self {
            case .failed(let out):
                return "Agent CLI failed: \(out.suffix(400))"
            case .timedOut(let seconds):
                return "Agent CLI timed out after \(seconds) seconds."
            case .outputTooLarge(let limit):
                return "Agent CLI returned more than \(limit / 1_048_576) MB of output."
            }
        }
    }
}
