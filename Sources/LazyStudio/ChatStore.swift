import CryptoKit
import Foundation

/// Operational diagnostics. Callers handling prompts, replies, or transcripts
/// must log only non-sensitive metadata.
func lslog(_ msg: String) {
    let dir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Logs", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent("LazyStudio.log")
    let stamp = ISO8601DateFormatter().string(from: Date())
    let line = "\(stamp) \(msg)\n"
    if let h = try? FileHandle(forWritingTo: url) {
        defer { try? h.close() }
        _ = try? h.seekToEnd()
        try? h.write(contentsOf: Data(line.utf8))
    } else {
        try? line.write(to: url, atomically: true, encoding: .utf8)
    }
}

/// Chat threads per video. Data is keyed by a deterministic identity for the
/// complete file URL, not by a filename, so two recordings named "Screen
/// Recording.mov" can never share a conversation.
@MainActor
final class ChatStore: ObservableObject {
    static let shared = ChatStore()

    struct Msg: Codable, Identifiable {
        var id = UUID()
        let fromUser: Bool
        let text: String
        var activity: String?
    }

    @Published private(set) var threads: [String: [Msg]] = [:]
    @Published private(set) var persistenceError: String?
    @Published private(set) var lastVideoIdentity: String?

    private struct PersistedState: Codable {
        let version: Int
        var threads: [String: [Msg]]
        /// Entries awaiting safe migration from the filename-keyed v0 format.
        /// Keeping these avoids discarding untouched legacy conversations when
        /// another thread is saved first.
        var legacyThreads: [String: [Msg]]?
        var lastVideoIdentity: String?
    }

    private enum StorageError: Error {
        case unsupportedVersion
        case invalidData
        case cannotCreateTemporaryFile
    }

    private static let schemaVersion = 1
    private static let maximumMessagesPerThread = 250
    private static let maximumMessageCharacters = 20_000
    private static let maximumActivityCharacters = 1_000

    private let fileManager = FileManager.default
    /// Legacy data was keyed by filename. It remains separate until a user
    /// opens that video, at which point it is migrated to its URL identity.
    private var legacyThreads: [String: [Msg]] = [:]
    private var legacyLastVideoName: String?
    private var writesAllowed = true

    private var storageDirectory: URL {
        fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LazyStudio", isDirectory: true)
    }

    private var fileURL: URL { storageDirectory.appendingPathComponent("chats.json") }
    private var backupURL: URL { storageDirectory.appendingPathComponent("chats.backup.json") }

    private init() {
        // This value used to contain only a filename. Keep it only as a
        // one-time fallback; new selections are recorded by full URL identity.
        lastVideoIdentity = UserDefaults.standard.string(forKey: "chatLastVideoIdentity")
        legacyLastVideoName = UserDefaults.standard.string(forKey: "chatLastVideo")
        load()
    }

    func identity(for url: URL) -> String {
        // File URLs can differ in superficial spelling. Resolving symlinks and
        // standardizing gives a stable identity without exposing file paths in
        // the persisted JSON keys.
        let canonicalURL = url.standardizedFileURL.resolvingSymlinksInPath()
        let digest = SHA256.hash(data: Data(canonicalURL.absoluteString.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    func thread(for url: URL) -> [Msg] {
        let key = identity(for: url)
        return threads[key] ?? legacyThreads[url.lastPathComponent] ?? []
    }

    func append(_ msg: Msg, for url: URL) {
        let key = identity(for: url)
        migrateLegacyThreadIfNeeded(for: url, key: key)
        var history = threads[key, default: []]
        history.append(normalized(msg))
        if history.count > Self.maximumMessagesPerThread {
            history.removeFirst(history.count - Self.maximumMessagesPerThread)
        }
        threads[key] = history
        save()
    }

    func clear(for url: URL) {
        threads[identity(for: url)] = nil
        legacyThreads[url.lastPathComponent] = nil
        save()
    }

    func rememberVideo(_ url: URL) {
        lastVideoIdentity = identity(for: url)
        legacyLastVideoName = nil
        UserDefaults.standard.set(lastVideoIdentity, forKey: "chatLastVideoIdentity")
        UserDefaults.standard.removeObject(forKey: "chatLastVideo")
    }

    func isLastVideo(_ url: URL) -> Bool {
        lastVideoIdentity == identity(for: url) || legacyLastVideoName == url.lastPathComponent
    }

    func retryPersistence() {
        save()
    }

    private func migrateLegacyThreadIfNeeded(for url: URL, key: String) {
        guard threads[key] == nil, let legacy = legacyThreads.removeValue(forKey: url.lastPathComponent) else {
            return
        }
        threads[key] = normalized(legacy)
    }

    private func load() {
        do {
            try ensureStorageDirectory()
            if fileManager.fileExists(atPath: fileURL.path) {
                try hardenPermissions(at: fileURL)
                try apply(data: Data(contentsOf: fileURL))
            }
        } catch {
            // A torn/corrupted primary should not make every conversation
            // disappear. The most recent complete save is kept as a backup.
            do {
                try ensureStorageDirectory()
                try hardenPermissions(at: backupURL)
                try apply(data: Data(contentsOf: backupURL))
                persistenceError = "Chat history was recovered from its last backup."
                lslog("chat storage: recovered from backup")
            } catch {
                persistenceError = "Chat history could not be loaded. New messages will stay available while this app is open."
                lslog("chat storage: load failed")
            }
        }
    }

    private func apply(data: Data) throws {
        if let state = try? JSONDecoder().decode(PersistedState.self, from: data) {
            guard state.version <= Self.schemaVersion else {
                writesAllowed = false
                throw StorageError.unsupportedVersion
            }
            guard state.version == Self.schemaVersion else {
                throw StorageError.invalidData
            }
            threads = state.threads.mapValues(normalized)
            legacyThreads = (state.legacyThreads ?? [:]).mapValues(normalized)
            if lastVideoIdentity == nil { lastVideoIdentity = state.lastVideoIdentity }
            return
        }

        // Version 0 had the raw dictionary shape. Preserve it until the
        // matching video is opened; filenames alone cannot safely disambiguate
        // recordings that share a name.
        if let oldThreads = try? JSONDecoder().decode([String: [Msg]].self, from: data) {
            legacyThreads = oldThreads.mapValues(normalized)
            return
        }
        throw StorageError.invalidData
    }

    private func save() {
        guard writesAllowed else {
            persistenceError = "This chat history was created by a newer version of LazyStudio and is read-only here."
            return
        }

        do {
            try ensureStorageDirectory()
            let state = PersistedState(version: Self.schemaVersion,
                                       threads: threads.mapValues(normalized),
                                       legacyThreads: legacyThreads.mapValues(normalized),
                                       lastVideoIdentity: lastVideoIdentity)
            let data = try JSONEncoder().encode(state)

            // Save the last known-valid primary before replacement. Do not
            // overwrite a good backup with a corrupted primary file.
            if fileManager.fileExists(atPath: fileURL.path),
               let currentData = try? Data(contentsOf: fileURL),
               (try? validated(currentData)) != nil {
                try replaceAtomically(currentData, at: backupURL)
            }
            try replaceAtomically(data, at: fileURL)
            persistenceError = nil
        } catch {
            persistenceError = "Chat history could not be saved. Keep this window open and try again."
            lslog("chat storage: save failed")
        }
    }

    private func validated(_ data: Data) throws {
        if let state = try? JSONDecoder().decode(PersistedState.self, from: data),
           state.version <= Self.schemaVersion {
            return
        }
        if (try? JSONDecoder().decode([String: [Msg]].self, from: data)) != nil {
            return
        }
        throw StorageError.invalidData
    }

    private func normalized(_ messages: [Msg]) -> [Msg] {
        Array(messages.suffix(Self.maximumMessagesPerThread)).map(normalized)
    }

    private func normalized(_ message: Msg) -> Msg {
        Msg(id: message.id,
            fromUser: message.fromUser,
            text: String(message.text.prefix(Self.maximumMessageCharacters)),
            activity: message.activity.map { String($0.prefix(Self.maximumActivityCharacters)) })
    }

    private func ensureStorageDirectory() throws {
        try fileManager.createDirectory(at: storageDirectory,
                                        withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: storageDirectory.path)
    }

    private func hardenPermissions(at url: URL) throws {
        guard fileManager.fileExists(atPath: url.path) else { return }
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func replaceAtomically(_ data: Data, at destination: URL) throws {
        let temporary = storageDirectory.appendingPathComponent(".chat-write-\(UUID().uuidString)")
        guard fileManager.createFile(atPath: temporary.path,
                                     contents: nil,
                                     attributes: [.posixPermissions: 0o600]) else {
            throw StorageError.cannotCreateTemporaryFile
        }

        do {
            let handle = try FileHandle(forWritingTo: temporary)
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
            try hardenPermissions(at: temporary)
            if fileManager.fileExists(atPath: destination.path) {
                _ = try fileManager.replaceItemAt(destination, withItemAt: temporary,
                                                   backupItemName: nil,
                                                   options: .usingNewMetadataOnly)
            } else {
                try fileManager.moveItem(at: temporary, to: destination)
            }
            try hardenPermissions(at: destination)
        } catch {
            try? fileManager.removeItem(at: temporary)
            throw error
        }
    }
}
