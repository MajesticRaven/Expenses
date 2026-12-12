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
    private let storageLock = NSLock()

    // A single version of at most three budgets. Models share their section and entry arrays
    // with the store until those arrays are edited.
    private var lastValidated: LocalBackupService.ValidatedBudgets?
    private static let chunkSize = 256
    private struct EncodedItems {
        let entries: [BudgetEntry]
        let blocks: [Data]
    }
    private var encodedItems: [UUID: EncodedItems] = [:]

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
        storageLock.lock()
        defer { storageLock.unlock() }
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
            lastValidated = validated
            encodedItems.removeAll()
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
        storageLock.lock()
        defer { storageLock.unlock() }
        guard let validated = LocalBackupService.ValidatedBudgets(budgets, previous: lastValidated) else {
            throw LocalBackupService.BackupError.invalidContents
        }

        try fileManager.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: nil
        )

        var chunks: [UUID: EncodedItems] = [:]
        let data = try encodeBudgets(budgets, chunks: &chunks)
        guard data.count <= Self.maximumStorageSize else { throw LocalBackupService.BackupError.fileTooLarge }
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        lastValidated = validated
        encodedItems = chunks
    }

    private func encodeBudgets(_ budgets: [BudgetModel], chunks: inout [UUID: EncodedItems]) throws -> Data {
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
                chunks[section.id] = try appendItems(of: section, to: &data)
            }
        }
        data.append(header[position...])
        return data
    }

    private func appendItems(of section: BudgetSection, to data: inout Data) throws -> EncodedItems {
        let items = section.items
        let previous = encodedItems[section.id]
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
