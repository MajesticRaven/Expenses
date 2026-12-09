import Foundation

final class BudgetPersistence {
    static let maximumStorageSize = 20 * 1_024 * 1_024

    enum StorageError: LocalizedError {
        case storageUnavailable

        var errorDescription: String? {
            "Application Support storage is unavailable."
        }
    }

    enum LoadResult {
        case missing
        case loaded([BudgetModel])
        case failed(PersistenceFailure)
    }

    struct PersistenceFailure: LocalizedError {
        let url: URL?
        let underlyingError: Error
        let backupURL: URL?

        var errorDescription: String? {
            guard let url else { return underlyingError.localizedDescription }
            if let backupURL {
                return "Couldn't load budgets from \(url.lastPathComponent). A backup was saved as \(backupURL.lastPathComponent)."
            }

            return "Couldn't load budgets from \(url.lastPathComponent). \(underlyingError.localizedDescription)"
        }
    }

    private let explicitStorageURL: URL?
    private let fileManager: FileManager
    private let saveLock = NSLock()

    private struct EncodedBudget {
        let model: BudgetModel
        let json: Data
    }

    // A single version of at most three budgets. Models share their section and entry arrays
    // with the store until those arrays are edited.
    private var lastSaved: [EncodedBudget] = []

    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    init(storageURL: URL? = nil, fileManager: FileManager = .default) {
        explicitStorageURL = storageURL
        self.fileManager = fileManager
    }

    func loadBudgets() -> LoadResult {
        guard let url = storageURL() else {
            return .failed(PersistenceFailure(url: nil, underlyingError: StorageError.storageUnavailable, backupURL: nil))
        }

        do {
            let data = try LocalBackupService.readBackupData(at: url, maximumSize: Self.maximumStorageSize)
            let budgets = try decoder.decode([BudgetModel].self, from: data)
            guard LocalBackupService.hasValidBudgets(budgets) else {
                throw LocalBackupService.BackupError.invalidContents
            }
            return .loaded(budgets)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return .missing
        } catch {
            let backupURL = try? backupFile(at: url, reason: "load-failed")
            return .failed(PersistenceFailure(url: url, underlyingError: error, backupURL: backupURL))
        }
    }

    func saveBudgets(_ budgets: [BudgetModel]) throws {
        guard let url = storageURL() else { throw StorageError.storageUnavailable }
        saveLock.lock()
        defer { saveLock.unlock() }
        guard LocalBackupService.hasValidBudgets(budgets) else {
            throw LocalBackupService.BackupError.invalidContents
        }

        try fileManager.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: nil
        )

        // The on-disk format is still an ordinary JSON array. Encode only the objects
        // that changed and count every delimiter toward the limit before joining them.
        var byteCount = budgets.count + 1
        let fragments = try budgets.map { budget in
            let fragment: EncodedBudget
            if let cached = lastSaved.first(where: { $0.model == budget }) {
                fragment = cached
            } else {
                fragment = EncodedBudget(model: budget, json: try encoder.encode(budget))
            }
            byteCount += fragment.json.count
            guard byteCount <= Self.maximumStorageSize else {
                throw LocalBackupService.BackupError.fileTooLarge
            }
            return fragment
        }
        var data = Data(capacity: byteCount)
        data.append(UInt8(ascii: "["))
        for (index, fragment) in fragments.enumerated() {
            if index > 0 { data.append(UInt8(ascii: ",")) }
            data.append(fragment.json)
        }
        data.append(UInt8(ascii: "]"))
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        lastSaved = fragments
    }

    func saveSnapshot(_ data: Data, prefix: String) throws -> URL? {
        guard let url = storageURL() else { throw StorageError.storageUnavailable }
        let snapshotURL = url
            .deletingLastPathComponent()
            .appendingPathComponent("\(prefix)-\(Self.timestamp()).json")

        try fileManager.createDirectory(
            at: snapshotURL.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: nil
        )
        try data.write(to: snapshotURL, options: [.atomic, .completeFileProtection])
        return snapshotURL
    }

    func storageModificationDate() -> Date? {
        guard let url = storageURL(),
              let attributes = try? fileManager.attributesOfItem(atPath: url.path) else {
            return nil
        }

        return attributes[.modificationDate] as? Date
    }

    private func storageURL() -> URL? {
        explicitStorageURL ?? fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("Expenses", isDirectory: true)
            .appendingPathComponent("budgets.json")
    }

    private func backupFile(at url: URL, reason: String) throws -> URL? {
        let attributes = try fileManager.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular else { return nil }

        let date = attributes[.modificationDate] as? Date ?? Date()
        let prefix = "budgets-\(reason)-\(Self.timestamp(date))"
        let directory = url.deletingLastPathComponent()
        var backupURL = directory.appendingPathComponent("\(prefix).json.bak")
        if fileManager.fileExists(atPath: backupURL.path) {
            if fileManager.contentsEqual(atPath: url.path, andPath: backupURL.path) { return backupURL }
            backupURL = directory.appendingPathComponent("\(prefix)-\(UUID().uuidString).json.bak")
        }
        try fileManager.copyItem(at: url, to: backupURL)
        return backupURL
    }

    private static func timestamp(_ date: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
            .replacingOccurrences(of: ":", with: "-")
    }
}
