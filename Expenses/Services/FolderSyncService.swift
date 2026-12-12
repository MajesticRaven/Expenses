import CryptoKit
import Foundation

struct FolderSyncRecord {
    let envelope: AppBackupEnvelope
    let changeTag: String
}

actor FolderSyncService {
    enum SyncError: LocalizedError, Equatable {
        case noFolder
        case folderUnavailable
        case invalidBackup
        case missingBackup
        case conflict
        case conflictingFiles
        case localChanged
        case sessionChanged

        var errorDescription: String? {
            switch self {
            case .noFolder:
                return "Choose a sync folder in Files first."
            case .folderUnavailable:
                return "The selected folder is unavailable. Open Files and check your cloud provider."
            case .missingBackup:
                return "The sync file no longer exists in the selected folder."
            case .invalidBackup:
                return "The sync file is not a valid Expenses backup."
            case .conflict:
                return "The sync file changed. Try again."
            case .conflictingFiles:
                return "The cloud folder contains a conflicting sync copy. Review it in Files before syncing again."
            case .localChanged:
                return "Local data changed while syncing. Try again."
            case .sessionChanged:
                return "The sync folder changed. Try again."
            }
        }
    }

    private static let bookmarkKey = "syncFolderBookmark"
    static let folderNameKey = "syncFolderName"
    static let fingerprintKey = "folderSyncLastSyncedStateFingerprint"
    static let lastSyncDateKey = "folderSyncLastCompletedAt"
    private static let fileName = "Expenses-sync.expenses-backup.json"

    private let userDefaults: UserDefaults
    private let makeCoordinator: @Sendable () -> NSFileCoordinator
    private var selectionGeneration = 0

    init(userDefaults: UserDefaults = .standard,
         makeCoordinator: @escaping @Sendable () -> NSFileCoordinator = { NSFileCoordinator() }) {
        self.userDefaults = userDefaults
        self.makeCoordinator = makeCoordinator
    }

    func selectFolder(_ url: URL, generation: Int) throws -> String {
        guard generation > selectionGeneration else { throw SyncError.sessionChanged }
        selectionGeneration = generation
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        guard try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw SyncError.folderUnavailable
        }
        let bookmark = try url.bookmarkData(
            options: [],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        var stale = false
        let previous = userDefaults.data(forKey: Self.bookmarkKey).flatMap {
            try? URL(resolvingBookmarkData: $0, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
        }
        let sameFolder = !stale && previous?.standardizedFileURL == url.standardizedFileURL
        if !sameFolder { clearSyncHistory() }
        userDefaults.set(bookmark, forKey: Self.bookmarkKey)
        userDefaults.set(url.lastPathComponent, forKey: Self.folderNameKey)
        return url.lastPathComponent
    }

    func disconnect(generation: Int) {
        guard generation > selectionGeneration else { return }
        selectionGeneration = generation
        clearSyncHistory()
        userDefaults.removeObject(forKey: Self.bookmarkKey)
        userDefaults.removeObject(forKey: Self.folderNameKey)
    }

    private func clearSyncHistory() {
        userDefaults.removeObject(forKey: Self.fingerprintKey)
        userDefaults.removeObject(forKey: Self.lastSyncDateKey)
    }

    func fetchState(generation: Int) throws -> FolderSyncRecord? {
        guard generation == selectionGeneration else { throw SyncError.sessionChanged }
        return try withSelectedFolder { try Self.readRecord(in: $0, coordinator: makeCoordinator()) }
    }

    static func readRecord(
        in folderURL: URL,
        coordinator: NSFileCoordinator = NSFileCoordinator()
    ) throws -> FolderSyncRecord? {
        var coordinationError: NSError?
        var listing: Result<Bool, Error>?
        coordinator.coordinate(readingItemAt: folderURL, options: [.withoutChanges], error: &coordinationError) { url in
            listing = Result { try containsSyncFile(in: url) }
        }
        if let coordinationError { throw coordinationError }
        guard let listing else { throw SyncError.folderUnavailable }
        guard try listing.get() else { return nil }

        var readResult: Result<Data, Error>?
        let fileURL = folderURL.appendingPathComponent(fileName)
        coordinator.coordinate(readingItemAt: fileURL, options: [], error: &coordinationError) { url in
            readResult = Result {
                try checkForConflictVersions(at: url)
                return try LocalBackupService.readBackupData(at: url)
            }
        }
        if let coordinationError { throw coordinationError }
        guard let data = try readResult?.get() else { throw SyncError.invalidBackup }
        let envelope = try LocalBackupService.makeBackupDecoder().decode(AppBackupEnvelope.self, from: data)
        guard envelope.schemaVersion == AppBackupEnvelope.currentSchemaVersion,
              LocalBackupService.hasValidContents(envelope) else {
            throw SyncError.invalidBackup
        }
        return FolderSyncRecord(envelope: envelope, changeTag: fingerprint(data))
    }

    func saveState(_ envelope: AppBackupEnvelope, expectedChangeTag: String?, generation: Int) throws {
        guard generation == selectionGeneration else { throw SyncError.sessionChanged }
        try withSelectedFolder {
            try Self.writeRecord(envelope, in: $0, expectedChangeTag: expectedChangeTag, coordinator: makeCoordinator())
        }
    }

    static func writeRecord(
        _ envelope: AppBackupEnvelope,
        in folderURL: URL,
        expectedChangeTag: String?,
        coordinator: NSFileCoordinator = NSFileCoordinator()
    ) throws {
        let data = try JSONEncoder().encode(envelope)
        guard data.count <= LocalBackupService.maximumBackupSize else {
            throw SyncError.invalidBackup
        }

        let fileURL = folderURL.appendingPathComponent(fileName)
        var coordinationError: NSError?
        var writeResult: Result<Void, Error>?
        coordinator.coordinate(writingItemAt: fileURL, options: .forReplacing, error: &coordinationError) { url in
            writeResult = Result {
                let currentTag: String?
                if try containsSyncFile(in: url.deletingLastPathComponent()) {
                    try checkForConflictVersions(at: url)
                    currentTag = fingerprint(try LocalBackupService.readBackupData(at: url))
                } else {
                    currentTag = nil
                }
                guard currentTag == expectedChangeTag else { throw SyncError.conflict }
                try data.write(to: url, options: .atomic)
            }
        }
        if let coordinationError { throw coordinationError }
        guard let writeResult else { throw SyncError.folderUnavailable }
        try writeResult.get()
    }

    private static func containsSyncFile(in folderURL: URL) throws -> Bool {
        let names = try FileManager.default.contentsOfDirectory(atPath: folderURL.path)
        var found = false
        for rawName in names {
            // iCloud may list an evicted file as ".<name>.icloud" until the coordinated read.
            let name = rawName.hasPrefix(".") && rawName.hasSuffix(".icloud")
                ? String(rawName.dropFirst().dropLast(".icloud".count)) : rawName
            // A case-insensitive volume would resolve a write to this same item.
            // Never treat an ambiguous name or an unexpected file type as a free path.
            let matchesSyncFile = name.caseInsensitiveCompare(fileName) == .orderedSame
            guard matchesSyncFile || isConflictCopyName(name) else { continue }
            let item = folderURL.appendingPathComponent(rawName)
            let values = try item.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard name == fileName, !found, values.isRegularFile == true, values.isSymbolicLink != true else {
                throw SyncError.conflictingFiles
            }
            found = true
        }
        return found
    }

    private static func isConflictCopyName(_ name: String) -> Bool {
        let name = name.lowercased()
        return (name.hasPrefix("expenses-sync (") || name.hasPrefix("expenses-sync.expenses-backup ("))
            && (name.hasSuffix(").json") || name.hasSuffix(").expenses-backup.json"))
            && (name.contains("conflicting copy") || name.contains("conflicted copy"))
    }

    private static func checkForConflictVersions(at url: URL) throws {
        if let conflicts = NSFileVersion.unresolvedConflictVersionsOfItem(at: url), !conflicts.isEmpty {
            throw SyncError.conflictingFiles
        }
    }

    private func withSelectedFolder<T>(_ operation: (URL) throws -> T) throws -> T {
        guard let bookmark = userDefaults.data(forKey: Self.bookmarkKey) else {
            throw SyncError.noFolder
        }
        var isStale = false
        let url = try URL(
            resolvingBookmarkData: bookmark,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            throw SyncError.folderUnavailable
        }
        if isStale {
            let renewedBookmark = try url.bookmarkData(
                options: [], includingResourceValuesForKeys: nil, relativeTo: nil
            )
            userDefaults.set(renewedBookmark, forKey: Self.bookmarkKey)
        }
        return try operation(url)
    }

    private static func fingerprint(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
