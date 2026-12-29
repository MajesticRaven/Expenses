import Foundation
import CryptoKit
import os

final class BudgetPersistence: Sendable {
    static let maximumStorageSize = 20 * 1_024 * 1_024

    enum StorageError: LocalizedError {
        case storageUnavailable
        case localChanged

        var errorDescription: String? {
            switch self {
            case .storageUnavailable: return "Application Support storage is unavailable."
            case .localChanged: return "Local data changed. Try again."
            }
        }
    }

    enum LoadResult: Sendable {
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
    private var fileManager: FileManager { .default }
    private let worker = DispatchQueue(label: "expenses.primary", qos: .userInitiated)

    func perform<T: Sendable>(_ operation: @escaping @Sendable (BudgetPersistence) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            worker.async { continuation.resume(with: Result { try operation(self) }) }
        }
    }

    // A single version of at most three budgets. Models share their section and entry arrays
    // with the store until those arrays are edited.
    private static let chunkSize = 256
    private struct EncodedItems {
        let entries: [BudgetEntry]
        let blocks: [Data]
    }
    private struct Cache {
        var lastValidated: LocalBackupService.ValidatedBudgets?
        var encodedItems: [UUID: EncodedItems] = [:]
    }
    private let storage = OSAllocatedUnfairLock(initialState: Cache())

    struct FileStamp: Equatable, Sendable {
        let number: UInt64
        let modified: Date
        let size: UInt64
        let generation: Data?
    }

    enum Identity: Equatable, Sendable {
        case missing, unavailable
        case file(FileStamp, digest: Data)

        var digest: Data? {
            guard case .file(_, let digest) = self else { return nil }
            return digest
        }

        // Repair can put the same bytes back under a different inode or date.
        func matches(_ expected: Identity) -> Bool {
            self != .unavailable && expected != .unavailable && digest == expected.digest
        }
    }

    private func stamp(at url: URL) throws -> FileStamp {
        let attributes = try fileManager.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let number = attributes[.systemFileNumber] as? NSNumber,
              let modified = attributes[.modificationDate] as? Date,
              let size = attributes[.size] as? NSNumber else { throw StorageError.storageUnavailable }
        let resource = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.generationIdentifierKey])
        return FileStamp(number: number.uint64Value, modified: modified, size: size.uint64Value,
                         generation: resource?.generationIdentifier as? Data)
    }

    func identity() -> Identity {
        guard let url = storageURL() else { return .unavailable }
        let origin: FileStamp
        do {
            origin = try stamp(at: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return .missing
        } catch {
            return .unavailable
        }
        guard let digest = try? digestOnDisk(at: url, size: origin.size),
              (try? stamp(at: url)) == origin else { return .unavailable }
        return .file(origin, digest: digest)
    }

    struct Restore: Codable, Sendable {
        var id: UUID? = UUID()
        let settings: AppSettings
        let selection: BudgetID
        let updatedAt: Date
    }

    enum RestoreStep: Sendable { case journal, replacement, cleanup }
    private let beforeRestoreStep: (@Sendable (RestoreStep) throws -> Void)?

    struct RestoreJournal: Codable, Sendable {
        let before: Data?
        let after: Data
        let restore: Restore
    }

    private func digestOnDisk(at url: URL, size: UInt64) throws -> Data {
        // Damaged files can exceed the decode limit. Keep the comparison bounded.
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var digest = SHA256()
        var remaining = size
        while remaining > 0 {
            let count = Int(min(remaining, 256 * 1_024))
            let chunk = try autoreleasepool { try file.read(upToCount: count) }
            guard let chunk, !chunk.isEmpty else { throw StorageError.storageUnavailable }
            digest.update(data: chunk)
            remaining -= UInt64(chunk.count)
        }
        return Data(digest.finalize())
    }

    func pendingRestore(completedID: String? = nil) throws -> Restore? {
        guard let url = storageURL() else { throw StorageError.storageUnavailable }
        let journalURL = url.appendingPathExtension("restore")
        let data: Data
        do {
            data = try LocalBackupService.readBackupData(at: journalURL)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
        let journal = try JSONDecoder().decode(RestoreJournal.self, from: data)
        // Settings and selection can change without rewriting the ledger. A
        // previously committed journal must never roll those changes back.
        if let completedID, journal.restore.id?.uuidString == completedID {
            try finishRestore()
            return nil
        }
        let primary = identity()
        guard primary != .unavailable else { throw StorageError.storageUnavailable }
        let current = primary.digest
        if current == journal.after, journal.restore.settings.annualWithdrawal.isValid,
           BudgetCalendarDay.isValid(journal.restore.updatedAt, utcOffset: nil) { return journal.restore }
        guard current == journal.before else { throw StorageError.storageUnavailable }
        try fileManager.removeItem(at: journalURL)
        return nil
    }

    func finishRestore() throws {
        guard let url = storageURL() else { throw StorageError.storageUnavailable }
        try beforeRestoreStep?(.cleanup)
        try fileManager.removeItem(at: url.appendingPathExtension("restore"))
    }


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

    init(storageURL: URL? = nil, beforeRestoreStep: (@Sendable (RestoreStep) throws -> Void)? = nil) {
        explicitStorageURL = storageURL
        self.beforeRestoreStep = beforeRestoreStep
    }

    func loadBudgets() -> LoadResult {
        storage.withLock { cache in loadBudgets(cache: &cache) }
    }

    private func loadBudgets(cache: inout Cache) -> LoadResult {
        guard let url = storageURL() else {
            return .failed(PersistenceFailure(url: nil, underlyingError: StorageError.storageUnavailable, backupURL: nil))
        }

        do {
            let data = try LocalBackupService.readBackupData(at: url, maximumSize: Self.maximumStorageSize)
            var budgets = try decoder.decode([BudgetModel].self, from: data)
            // Older versions accepted positive finite quotes outside Decimal's range.
            // These are replaceable cache entries, not a reason to block access to the ledger.
            for index in budgets.indices {
                budgets[index].exchangePanel?.quotes.removeAll { quote in
                    quote.value.isFinite && quote.value > 0 && (1 / quote.value).isFinite
                        && !ExchangeQuote.isUsableRate(quote.value)
                }
            }
            guard let validated = LocalBackupService.ValidatedBudgets(budgets) else {
                throw LocalBackupService.BackupError.invalidContents
            }
            cache.lastValidated = validated
            cache.encodedItems.removeAll()
            return .loaded(budgets)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return .missing
        } catch {
            let backupURL = try? backupFile(at: url, reason: "load-failed")
            return .failed(PersistenceFailure(url: url, underlyingError: error, backupURL: backupURL))
        }
    }

    @discardableResult
    func saveBudgets(_ budgets: [BudgetModel], expected: Identity? = nil, restore: Restore? = nil) throws -> Identity {
        try storage.withLock { cache in
            try save(budgets, cache: &cache, expected: expected, restore: restore)
        }
    }

    private func save(_ budgets: [BudgetModel], cache: inout Cache, expected: Identity?, restore: Restore?) throws -> Identity {
        guard let url = storageURL() else { throw StorageError.storageUnavailable }
        guard let validated = LocalBackupService.ValidatedBudgets(budgets, previous: cache.lastValidated) else {
            throw LocalBackupService.BackupError.invalidContents
        }

        try fileManager.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: nil
        )

        var chunks: [UUID: EncodedItems] = [:]
        let data = try encodeBudgets(budgets, previous: cache.encodedItems, chunks: &chunks)
        guard data.count <= Self.maximumStorageSize else { throw LocalBackupService.BackupError.fileTooLarge }
        let journalURL = url.appendingPathExtension("restore")
        let digest = Data(SHA256.hash(data: data))
        var baseline = expected
        if let restore {
            let current = identity()
            guard current != .unavailable else { throw StorageError.storageUnavailable }
            if let expected, !current.matches(expected) { throw StorageError.localChanged }
            baseline = current
            let journal = RestoreJournal(before: current.digest, after: digest, restore: restore)
            try beforeRestoreStep?(.journal)
            try JSONEncoder().encode(journal).write(to: journalURL, options: [.atomic, .completeFileProtection])
        }
        do {
            if restore != nil { try beforeRestoreStep?(.replacement) }
            if let baseline, !identity().matches(baseline) { throw StorageError.localChanged }
            try data.write(to: url, options: [.atomic, .completeFileProtection])
        } catch {
            if restore != nil { try? fileManager.removeItem(at: journalURL) }
            throw error
        }
        cache.lastValidated = validated
        cache.encodedItems = chunks
        // Bind subsequent writes to the bytes just committed, never to the
        // contents of an unrelated file that might already have replaced it.
        guard let written = try? stamp(at: url) else { return .unavailable }
        return .file(written, digest: digest)
    }

    private func encodeBudgets(_ budgets: [BudgetModel], previous: [UUID: EncodedItems], chunks: inout [UUID: EncodedItems]) throws -> Data {
        let sections = budgets.flatMap(\.sections)
        if sections.reduce(0, { $0 + $1.items.count }) < Self.chunkSize {
            return try encoder.encode(budgets)
        }

        // Let Codable own the schema and escaping. Each section has exactly one empty
        // items array in the template. Quoted user text cannot match this unescaped key.
        var template = budgets
        for i in template.indices {
            for j in template[i].sections.indices { template[i].sections[j].items = [] }
        }
        let header = try encoder.encode(template)
        guard header.count <= Self.maximumStorageSize else { throw LocalBackupService.BackupError.fileTooLarge }
        let marker = Data(#""items":[]"#.utf8)
        let slots = header.ranges(of: marker)
        guard slots.count == sections.count else {
            // A change in the encoder's whitespace or layout must never lose records.
            return try encoder.encode(budgets)
        }
        var data = Data()
        var position = header.startIndex
        for (section, slot) in zip(sections, slots) {
            let end = slot.upperBound - 1
            data.append(header[position..<end])
            position = end
            if !section.items.isEmpty {
                chunks[section.id] = try appendItems(of: section, previous: previous[section.id], to: &data)
            }
        }
        data.append(header[position...])
        return data
    }

    private func appendItems(of section: BudgetSection, previous: EncodedItems?, to data: inout Data) throws -> EncodedItems {
        let items = section.items
        var blocks: [Data] = []
        for start in stride(from: 0, to: items.count, by: Self.chunkSize) {
            let range = start..<min(start + Self.chunkSize, items.count)
            let index = start / Self.chunkSize
            let block: Data
            if let previous, index < previous.blocks.count,
               range.upperBound == min(start + Self.chunkSize, previous.entries.count),
               previous.entries[range] == items[range] {
                block = previous.blocks[index]
            } else {
                block = try encoder.encode(Array(items[range]))
            }
            if start > 0 { data.append(UInt8(ascii: ",")) }
            guard data.count + block.count - 2 <= Self.maximumStorageSize else {
                throw LocalBackupService.BackupError.fileTooLarge
            }
            // The template supplies the enclosing brackets for each section.
            data.append(block.dropFirst().dropLast())
            blocks.append(block)
        }
        return EncodedItems(entries: items, blocks: blocks)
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

    func hasRecoveryCopy() throws -> Bool {
        guard let directory = storageURL()?.deletingLastPathComponent() else { throw StorageError.storageUnavailable }
        return try Self.hasRecoveryCopy(in: directory, prefix: "budgets-load-failed-")
    }

    static func hasRecoveryCopy(in directory: URL, prefix: String) throws -> Bool {
        do {
            return try FileManager.default.contentsOfDirectory(atPath: directory.path).contains {
                $0.hasPrefix(prefix) && $0.hasSuffix(".json.bak")
            }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return false
        }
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
