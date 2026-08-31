import Foundation
import AppKit

/// A conservative GitHub Releases updater. A release is installed only after
/// its bundle identity and Developer ID team match the currently running app.
@MainActor
final class Updater: ObservableObject {
    static let repo = "everyai-com/lazystudio"

    @Published var status = ""
    @Published var updateAvailable: String?
    @Published var isWorking = false

    private var releaseAssetURL: URL?
    private let expectedAssetName = "LazyStudio.zip"
    private let maximumArchiveBytes: Int64 = 1_500_000_000
    private let maximumExpandedBytes: Int64 = 3_000_000_000

    var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    }

    func checkAutomatically() {
        let last = UserDefaults.standard.double(forKey: "lastUpdateCheck")
        guard Date().timeIntervalSince1970 - last > 86_400 else { return }
        Task { await check(quiet: true) }
    }

    func check(quiet: Bool = false) async {
        if !quiet { status = "Checking…" }

        do {
            let endpoint = try validURL("https://api.github.com/repos/\(Self.repo)/releases/latest")
            var request = URLRequest(url: endpoint)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("LazyStudio/\(currentVersion)", forHTTPHeaderField: "User-Agent")
            request.timeoutInterval = 30

            let (data, response) = try await URLSession.shared.data(for: request)
            try validateHTTP(response, expectedStatus: 200)
            let release = try JSONDecoder().decode(Release.self, from: data)
            let latest = release.tagName.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
            guard Self.versionComponents(latest) != nil else {
                throw UpdateError.invalidReleaseVersion
            }
            // Only throttle checks that actually reached and decoded GitHub.
            // An offline launch should retry next time instead of suppressing
            // update checks for a full day.
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "lastUpdateCheck")

            guard isNewer(latest, than: currentVersion) else {
                updateAvailable = nil
                releaseAssetURL = nil
                if !quiet { status = "Up to date (\(currentVersion))" }
                return
            }

            guard let asset = release.assets.first(where: { $0.name == expectedAssetName }) else {
                throw UpdateError.missingReleaseAsset(expectedAssetName)
            }
            guard asset.downloadURL.scheme == "https" else {
                throw UpdateError.insecureDownloadURL
            }

            updateAvailable = latest
            releaseAssetURL = asset.downloadURL
            status = "Version \(latest) available"
        } catch {
            updateAvailable = nil
            releaseAssetURL = nil
            if !quiet { status = "Update check failed: \(error.localizedDescription)" }
        }
    }

    func installUpdate() async {
        guard let version = updateAvailable, let assetURL = releaseAssetURL, !isWorking else { return }
        guard !recorderIsBusy else {
            status = "Finish the recording or export before updating"
            return
        }

        isWorking = true
        defer { isWorking = false }
        status = "Downloading \(version)…"

        let fileManager = FileManager.default
        let workDirectory = fileManager.temporaryDirectory
            .appendingPathComponent("LazyStudio-update-\(UUID().uuidString)", isDirectory: true)
        var downloadedArchive: URL?
        defer {
            if let downloadedArchive { try? fileManager.removeItem(at: downloadedArchive) }
            try? fileManager.removeItem(at: workDirectory)
        }

        do {
            try fileManager.createDirectory(at: workDirectory, withIntermediateDirectories: true)
            var request = URLRequest(url: assetURL)
            request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
            request.setValue("LazyStudio/\(currentVersion)", forHTTPHeaderField: "User-Agent")
            request.timeoutInterval = 300
            let (archive, response) = try await URLSession.shared.download(for: request)
            downloadedArchive = archive
            try validateHTTP(response, expectedStatus: 200)
            try validateArchiveSize(archive)
            try validateArchivePaths(archive)

            let extractionDirectory = workDirectory.appendingPathComponent("extracted", isDirectory: true)
            try fileManager.createDirectory(at: extractionDirectory, withIntermediateDirectories: true)
            try run("/usr/bin/ditto", ["-x", "-k", archive.path, extractionDirectory.path])

            let candidate = extractionDirectory.appendingPathComponent("LazyStudio.app", isDirectory: true)
            try validateCandidate(candidate, expectedVersion: version)

            // Recording can begin while a large update is downloading. Recheck
            // immediately before touching the running application bundle.
            guard !recorderIsBusy else { throw UpdateError.recorderBusy }

            let installedApp = Bundle.main.bundleURL.standardizedFileURL
            guard installedApp.pathExtension == "app" else { throw UpdateError.notRunningFromAppBundle }
            let expectedTeam = try trustedTeamIdentifier(for: installedApp)
            try verifySignature(of: candidate, expectedTeam: expectedTeam)

            status = "Installing…"
            let backup = try replaceInstalledApp(
                installedApp,
                with: candidate,
                expectedVersion: version,
                expectedTeam: expectedTeam
            )

            do {
                try scheduleRelaunch(of: installedApp)
            } catch {
                try? rollBack(installedApp: installedApp, backup: backup)
                throw error
            }

            // Keep the hidden backup beside the app. It permits manual recovery
            // if the new process fails after this process has exited.
            status = "Relaunching…"
            NSApp.terminate(nil)
        } catch {
            status = "Update failed: \(error.localizedDescription)"
        }
    }

    private var recorderIsBusy: Bool {
        guard let recorder = MainWindow.recorder else { return false }
        return recorder.isRecording || recorder.aiEditor.isPolishing
    }

    private func replaceInstalledApp(
        _ installedApp: URL,
        with candidate: URL,
        expectedVersion: String,
        expectedTeam: String
    ) throws -> URL {
        let fileManager = FileManager.default
        let parent = installedApp.deletingLastPathComponent()
        guard fileManager.isWritableFile(atPath: parent.path) else {
            throw UpdateError.installLocationNotWritable
        }

        let identifier = UUID().uuidString
        let staged = parent.appendingPathComponent(".LazyStudio-update-\(identifier).app", isDirectory: true)
        let backup = parent.appendingPathComponent(".LazyStudio-backup-\(identifier).app", isDirectory: true)
        var movedCurrentApp = false

        do {
            // ditto preserves signed bundle metadata. Staging beside the app also
            // ensures the final moves occur on one volume.
            try run("/usr/bin/ditto", [candidate.path, staged.path])
            try validateCandidate(staged, expectedVersion: expectedVersion)
            try verifySignature(of: staged, expectedTeam: expectedTeam)

            try fileManager.moveItem(at: installedApp, to: backup)
            movedCurrentApp = true
            try fileManager.moveItem(at: staged, to: installedApp)
            try validateCandidate(installedApp, expectedVersion: expectedVersion)
            try verifySignature(of: installedApp, expectedTeam: expectedTeam)
            return backup
        } catch {
            if fileManager.fileExists(atPath: staged.path) {
                try? fileManager.removeItem(at: staged)
            }
            if movedCurrentApp {
                try? rollBack(installedApp: installedApp, backup: backup)
            }
            throw error
        }
    }

    private func rollBack(installedApp: URL, backup: URL) throws {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: backup.path) else { return }
        if fileManager.fileExists(atPath: installedApp.path) {
            let failed = installedApp.deletingLastPathComponent()
                .appendingPathComponent(".LazyStudio-failed-\(UUID().uuidString).app", isDirectory: true)
            try fileManager.moveItem(at: installedApp, to: failed)
        }
        try fileManager.moveItem(at: backup, to: installedApp)
    }

    private func scheduleRelaunch(of app: URL) throws {
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        // The command is constant; the path is passed as a positional argument,
        // never interpolated into shell source.
        helper.arguments = ["-c", "sleep 2; exec /usr/bin/open \"$1\"", "LazyStudio updater", app.path]
        try helper.run()
    }

    private func validateCandidate(_ app: URL, expectedVersion: String) throws {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: app.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw UpdateError.missingApplicationBundle
        }

        let infoURL = app.appendingPathComponent("Contents/Info.plist")
        let infoData = try Data(contentsOf: infoURL, options: .mappedIfSafe)
        guard let info = try PropertyListSerialization.propertyList(from: infoData, format: nil) as? [String: Any] else {
            throw UpdateError.invalidInfoPlist
        }
        let expectedBundleID = Bundle.main.bundleIdentifier ?? "com.lazystudio.app"
        guard info["CFBundleIdentifier"] as? String == expectedBundleID else {
            throw UpdateError.bundleIdentifierMismatch
        }
        guard info["CFBundleShortVersionString"] as? String == expectedVersion else {
            throw UpdateError.bundleVersionMismatch
        }
        guard info["CFBundleExecutable"] as? String == "LazyStudio" else {
            throw UpdateError.invalidExecutable
        }

        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey]
        guard let enumerator = fileManager.enumerator(
            at: app,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else { throw UpdateError.invalidApplicationBundle }

        var totalBytes: Int64 = 0
        for case let item as URL in enumerator {
            let values = try item.resourceValues(forKeys: keys)
            guard values.isSymbolicLink != true else { throw UpdateError.symbolicLinkInBundle }
            if values.isRegularFile == true {
                totalBytes += Int64(values.fileSize ?? 0)
                guard totalBytes <= maximumExpandedBytes else { throw UpdateError.applicationTooLarge }
            }
        }
    }

    private func validateArchiveSize(_ archive: URL) throws {
        let size = try archive.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, Int64(size) <= maximumArchiveBytes else { throw UpdateError.archiveTooLarge }
    }

    private func validateArchivePaths(_ archive: URL) throws {
        let listing = try runCapturing("/usr/bin/unzip", ["-Z1", archive.path])
        guard !listing.isEmpty else { throw UpdateError.invalidArchive }
        for rawLine in listing.split(whereSeparator: \.isNewline) {
            let path = String(rawLine)
            guard !path.hasPrefix("/"), !path.contains("\\") else { throw UpdateError.unsafeArchivePath }
            let components = path.split(separator: "/", omittingEmptySubsequences: true)
            guard !components.contains(".."), !components.contains(".") else {
                throw UpdateError.unsafeArchivePath
            }
            guard components.first == "LazyStudio.app" || components.first == "__MACOSX" else {
                throw UpdateError.unsafeArchivePath
            }
        }
    }

    private func trustedTeamIdentifier(for app: URL) throws -> String {
        try verifyCodeIntegrity(of: app)
        guard let team = try signatureTeamIdentifier(of: app), team != "not set" else {
            throw UpdateError.unsignedDevelopmentBuild
        }
        return team
    }

    private func verifySignature(of app: URL, expectedTeam: String) throws {
        try verifyCodeIntegrity(of: app)
        guard try signatureTeamIdentifier(of: app) == expectedTeam else {
            throw UpdateError.teamIdentifierMismatch
        }
    }

    private func verifyCodeIntegrity(of app: URL) throws {
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", "--verbose=2", app.path])
    }

    private func signatureTeamIdentifier(of app: URL) throws -> String? {
        let output = try runCapturing(
            "/usr/bin/codesign",
            ["--display", "--verbose=4", app.path],
            includeStandardError: true
        )
        return output.split(whereSeparator: \.isNewline)
            .map(String.init)
            .first(where: { $0.hasPrefix("TeamIdentifier=") })?
            .dropFirst("TeamIdentifier=".count)
            .description
    }

    private func isNewer(_ candidate: String, than installed: String) -> Bool {
        guard let candidateParts = Self.versionComponents(candidate),
              let installedParts = Self.versionComponents(installed) else { return false }
        for index in 0..<max(candidateParts.count, installedParts.count) {
            let left = index < candidateParts.count ? candidateParts[index] : 0
            let right = index < installedParts.count ? installedParts[index] : 0
            if left != right { return left > right }
        }
        return false
    }

    private static func versionComponents(_ value: String) -> [Int]? {
        let pieces = value.split(separator: ".", omittingEmptySubsequences: false)
        guard !pieces.isEmpty, pieces.count <= 4 else { return nil }
        let numbers = pieces.compactMap { piece -> Int? in
            guard !piece.isEmpty, piece.allSatisfy(\.isNumber) else { return nil }
            return Int(piece)
        }
        return numbers.count == pieces.count ? numbers : nil
    }

    private func validURL(_ string: String) throws -> URL {
        guard let url = URL(string: string), url.scheme == "https" else {
            throw UpdateError.insecureDownloadURL
        }
        return url
    }

    private func validateHTTP(_ response: URLResponse, expectedStatus: Int) throws {
        guard let http = response as? HTTPURLResponse else { throw UpdateError.invalidHTTPResponse }
        guard http.statusCode == expectedStatus else { throw UpdateError.httpStatus(http.statusCode) }
    }

    private func run(_ executable: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw UpdateError.commandFailed(URL(fileURLWithPath: executable).lastPathComponent)
        }
    }

    private func runCapturing(
        _ executable: String,
        _ arguments: [String],
        includeStandardError: Bool = false
    ) throws -> String {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = pipe
        if includeStandardError { process.standardError = pipe }
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw UpdateError.commandFailed(URL(fileURLWithPath: executable).lastPathComponent)
        }
        guard let output = String(data: data, encoding: .utf8) else { throw UpdateError.invalidCommandOutput }
        return output
    }
}

private extension Updater {
    struct Release: Decodable {
        let tagName: String
        let assets: [Asset]

        enum CodingKeys: String, CodingKey { case tagName = "tag_name"; case assets }
    }

    struct Asset: Decodable {
        let name: String
        let downloadURL: URL

        enum CodingKeys: String, CodingKey {
            case name
            case downloadURL = "browser_download_url"
        }
    }

    enum UpdateError: LocalizedError {
        case applicationTooLarge
        case archiveTooLarge
        case bundleIdentifierMismatch
        case bundleVersionMismatch
        case commandFailed(String)
        case httpStatus(Int)
        case insecureDownloadURL
        case installLocationNotWritable
        case invalidApplicationBundle
        case invalidArchive
        case invalidCommandOutput
        case invalidExecutable
        case invalidHTTPResponse
        case invalidInfoPlist
        case invalidReleaseVersion
        case missingApplicationBundle
        case missingReleaseAsset(String)
        case notRunningFromAppBundle
        case recorderBusy
        case symbolicLinkInBundle
        case teamIdentifierMismatch
        case unsafeArchivePath
        case unsignedDevelopmentBuild

        var errorDescription: String? {
            switch self {
            case .applicationTooLarge: "The application bundle is unexpectedly large."
            case .archiveTooLarge: "The downloaded archive is empty or unexpectedly large."
            case .bundleIdentifierMismatch: "The update has the wrong bundle identifier."
            case .bundleVersionMismatch: "The update version does not match the release."
            case .commandFailed(let command): "The \(command) verification step failed."
            case .httpStatus(let status): "The update server returned HTTP \(status)."
            case .insecureDownloadURL: "The update download URL is not secure."
            case .installLocationNotWritable: "Move LazyStudio to a writable Applications folder before updating."
            case .invalidApplicationBundle: "The update does not contain a valid application bundle."
            case .invalidArchive: "The update archive is invalid."
            case .invalidCommandOutput: "A verification tool returned unreadable output."
            case .invalidExecutable: "The update has an unexpected executable."
            case .invalidHTTPResponse: "The update server returned an invalid response."
            case .invalidInfoPlist: "The update has an invalid Info.plist."
            case .invalidReleaseVersion: "The release has an invalid version number."
            case .missingApplicationBundle: "LazyStudio.app is missing from the update."
            case .missingReleaseAsset(let name): "The release does not contain \(name)."
            case .notRunningFromAppBundle: "Automatic updates require the bundled LazyStudio app."
            case .recorderBusy: "Finish the recording or export before updating."
            case .symbolicLinkInBundle: "The update contains an unexpected symbolic link."
            case .teamIdentifierMismatch: "The update is signed by a different developer."
            case .unsafeArchivePath: "The update archive contains an unsafe path."
            case .unsignedDevelopmentBuild: "Automatic updates are disabled for local ad-hoc builds."
            }
        }
    }
}
