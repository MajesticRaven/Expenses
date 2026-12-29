import CryptoKit
import Foundation

// Adding the Unix epoch offset can round away the last bit of a Date.
// Keep the legacy number authoritative if another writer edits it.
enum BackupTimestamp {
  static func referenceSecondsIfNeeded(_ date: Date) -> TimeInterval? {
    Date(timeIntervalSince1970: date.timeIntervalSince1970) == date ? nil : date.timeIntervalSinceReferenceDate
  }

  static func date(unixSeconds: TimeInterval, referenceSeconds: TimeInterval?) -> Date {
    if let referenceSeconds {
      let precise = Date(timeIntervalSinceReferenceDate: referenceSeconds)
      if precise.timeIntervalSince1970 == unixSeconds { return precise }
    }
    return Date(timeIntervalSince1970: unixSeconds)
  }
}

struct AppBackupEnvelope: Codable, Equatable, Sendable {
  static let currentSchemaVersion = 1

  var schemaVersion: Int
  var createdAt: Date
  var updatedAt: Date
  var budgets: [BudgetModel]
  var settings: AppSettings
  var selectedBudgetID: BudgetID

  var entryCount: Int { budgets.flatMap(\.sections).reduce(0) { $0 + $1.items.count } }

  var omittedBudgetIDs: [BudgetID] {
    BudgetID.allCases.filter { id in !budgets.contains { $0.id == id } }
  }

  fileprivate enum CodingKeys: String, CodingKey {
    case schemaVersion
    case createdAt
    case createdAtSeconds
    case updatedAt
    case updatedAtSeconds
    case budgets
    case settings
    case selectedBudgetID
  }

  init(
    schemaVersion: Int = AppBackupEnvelope.currentSchemaVersion,
    createdAt: Date = Date(),
    updatedAt: Date,
    budgets: [BudgetModel],
    settings: AppSettings,
    selectedBudgetID: BudgetID
  ) {
    self.schemaVersion = schemaVersion
    self.createdAt = createdAt
    self.updatedAt = updatedAt
    self.budgets = budgets
    self.settings = settings
    self.selectedBudgetID = selectedBudgetID
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
    createdAt = try Self.decodeDate(from: container, forKey: .createdAt, precision: .createdAtSeconds)
    updatedAt = try Self.decodeDate(from: container, forKey: .updatedAt, precision: .updatedAtSeconds)
    budgets = try container.decode([BudgetModel].self, forKey: .budgets)
    settings = try container.decode(AppSettings.self, forKey: .settings)
    selectedBudgetID = try container.decode(BudgetID.self, forKey: .selectedBudgetID)
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(schemaVersion, forKey: .schemaVersion)
    try container.encode(createdAt.timeIntervalSince1970, forKey: .createdAt)
    try container.encode(updatedAt.timeIntervalSince1970, forKey: .updatedAt)
    try container.encodeIfPresent(BackupTimestamp.referenceSecondsIfNeeded(createdAt), forKey: .createdAtSeconds)
    try container.encodeIfPresent(BackupTimestamp.referenceSecondsIfNeeded(updatedAt), forKey: .updatedAtSeconds)
    try container.encode(budgets, forKey: .budgets)
    try container.encode(settings, forKey: .settings)
    try container.encode(selectedBudgetID, forKey: .selectedBudgetID)
  }

  fileprivate static func decodeDate(
    from container: KeyedDecodingContainer<CodingKeys>,
    forKey key: CodingKeys,
    precision: CodingKeys
  ) throws -> Date {
    if let timestamp = try? container.decode(TimeInterval.self, forKey: key) {
      let seconds = try container.decodeIfPresent(TimeInterval.self, forKey: precision)
      return BackupTimestamp.date(unixSeconds: timestamp, referenceSeconds: seconds)
    }

    return try container.decode(Date.self, forKey: key)
  }
}

struct LocalBackupSnapshot: Identifiable, Equatable, Sendable {
  let id: String
  let createdAt: Date
  let label: String
  var archivedAt: Date?
  var entryCount: Int?
}

struct LocalBackupMetadata: Equatable, Sendable {
  let latestBackupDate: Date?
  let snapshots: [LocalBackupSnapshot]
  var historyUnavailable = false
  var hasUnreadableFiles = false
}

struct LocalBackupSnapshotWriteResult: Sendable {
  let url: URL
  let metadata: LocalBackupMetadata
}

// All mutable state, including the non-Sendable JSON coders, is confined to
// workerQueue. Public synchronous APIs enter that queue and async APIs submit
// @Sendable work to it, so the service can safely cross actor boundaries.
final class LocalBackupService: @unchecked Sendable {
  struct HistoryCleanupError: Error {
    let protectedSnapshotID: String?
    let underlyingError: Error
  }

  enum BackupError: LocalizedError {
    case storageUnavailable
    case noBackupFound
    case fileTooLarge
    case unsupportedSchemaVersion(Int)
    case invalidContents

    var errorDescription: String? {
      switch self {
      case .storageUnavailable:
        return "Local backup storage is unavailable."
      case .noBackupFound:
        return "No local backup was found."
      case .fileTooLarge:
        return "The selected backup file is too large."
      case .unsupportedSchemaVersion(let version):
        return "This backup uses unsupported schema version \(version)."
      case .invalidContents:
        return "The selected file is not a valid Expenses backup."
      }
    }
  }

  static let backupFileExtension = "expenses-backup.json"

  private static let latestFileName = "latest.\(backupFileExtension)"
  // The primary file holds only budgets. Reserve room for the backup envelope and
  // app settings, including the hidden section IDs for a full 500-category budget.
  static let maximumBackupSize = BudgetPersistence.maximumStorageSize + 128 * 1_024

  private let explicitDirectoryURL: URL?
  private let fileManager: FileManager
  private let maximumHistoryCount: Int
  private let workerQueue = DispatchQueue(
    label: "expenses.local-backup",
    qos: .utility
  )
  private let workerQueueKey = DispatchSpecificKey<UInt8>()

  private struct HistoryEntry {
    let url: URL
    let snapshot: LocalBackupSnapshot

    var isRemote: Bool {
      snapshot.label == "before-folder-replace" || snapshot.label == "google-drive-conflict-remote"
    }
  }

  private struct FileStamp: Equatable {
    let number: UInt64
    let size: UInt64
    let modified: Date
    let permissions: Int?
    let generation: Data?
  }

  private struct LatestBackup {
    let stamp: FileStamp
    let data: Data?
    let envelope: AppBackupEnvelope?
  }

  private struct DecodedBackup {
    let digest: SHA256.Digest
    let envelope: AppBackupEnvelope
  }

  struct RestoreSource: Sendable {
    let envelope: AppBackupEnvelope
    let snapshotID: String?
  }

  private struct CaptureDate: Decodable {
    let createdAt: Date
    struct Budget: Decodable {
      struct Section: Decodable {
        enum CodingKeys: String, CodingKey { case items }
        let count: Int

        init(from decoder: Decoder) throws {
          let container = try decoder.container(keyedBy: CodingKeys.self)
          let items = try container.nestedUnkeyedContainer(forKey: .items)
          guard let total = items.count else { throw BackupError.invalidContents }
          count = total
        }
      }
      let sections: [Section]
    }
    let budgets: [Budget]
    var count: Int { budgets.flatMap(\.sections).reduce(0) { $0 + $1.count } }

    init(from decoder: Decoder) throws {
      let container = try decoder.container(keyedBy: AppBackupEnvelope.CodingKeys.self)
      createdAt = try AppBackupEnvelope.decodeDate(from: container, forKey: .createdAt, precision: .createdAtSeconds)
      budgets = try container.decode([Budget].self, forKey: .budgets)
    }

    var validDate: Date? {
      BudgetCalendarDay.isValid(createdAt, utcOffset: nil) ? createdAt : nil
    }
  }

  private var historyCaptureDates: [URL: (stamp: FileStamp, date: Date, count: Int)] = [:]
  private var restorePins: [UUID: String] = [:]
  private var cachedRestoreSnapshot: DecodedBackup?
  private var cachedLatest: DecodedBackup?

  private let storageEncoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    return encoder
  }()

  private let exportEncoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    return encoder
  }()

  private let decoder = LocalBackupService.makeBackupDecoder()

  static func makeBackupDecoder() -> JSONDecoder {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .custom { decoder in
      let container = try decoder.singleValueContainer()
      // Folder sync historically used Foundation's default nested Date encoding.
      if let seconds = try? container.decode(Double.self) {
        return Date(timeIntervalSinceReferenceDate: seconds)
      }
      let text = try container.decode(String.self)
      if let date = try? Date.ISO8601FormatStyle().parse(text) { return date }
      return try Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text)
    }
    return decoder
  }

  init(
    directoryURL: URL? = nil,
    fileManager: FileManager = .default,
    maximumHistoryCount: Int = 30
  ) {
    explicitDirectoryURL = directoryURL
    self.fileManager = fileManager
    self.maximumHistoryCount = max(maximumHistoryCount, 1)
    workerQueue.setSpecific(key: workerQueueKey, value: 1)
  }

  var latestBackupDate: Date? {
    try? performSync { try latestBackupDateOnWorker() }
  }

  func hasStoredBackups() throws -> Bool {
    try performSync {
      if try latestBackupDateOnWorker() != nil { return true }
      if try !historyEntriesOnWorker().isEmpty { return true }
      guard let backupDirectoryURL else { throw BackupError.storageUnavailable }
      return try BudgetPersistence.hasRecoveryCopy(in: backupDirectoryURL, prefix: "unreadable-latest-")
    }
  }

  func metadata() throws -> LocalBackupMetadata {
    try performSync { try metadataOnWorker() }
  }

  func metadataAsync(includeDetails: Bool = true) async throws -> LocalBackupMetadata {
    try await performAsync { [self] in try metadataOnWorker(includeDetails: includeDetails) }
  }

  func latestRestoreDateAsync() async throws -> Date {
    try await performAsync { [self] in try latestRestoreSourceOnWorker().envelope.createdAt }
  }

  @discardableResult
  func saveAutomaticBackup(_ envelope: AppBackupEnvelope) throws -> Date {
    try performSync { try saveAutomaticBackupOnWorker(envelope) }
  }

  func saveAutomaticBackupAsync(_ envelope: AppBackupEnvelope, preservingHistoryID: String? = nil) async throws -> Date {
    try await performAsync { [self] in
      try saveAutomaticBackupOnWorker(envelope, preservingHistoryID: preservingHistoryID)
    }
  }

  func retryHistoryCleanupAsync(preserving snapshotID: String?) async throws {
    try await performAsync { [self] in try pruneHistoryOnWorker(preserving: snapshotID) }
  }

  @discardableResult
  func createSnapshot(_ envelope: AppBackupEnvelope, label: String) throws -> URL {
    try performSync { try createSnapshotOnWorker(envelope, label: label).url }
  }

  func createSnapshotAsync(
    _ envelope: AppBackupEnvelope,
    label: String,
    includeDetails: Bool = true
  ) async throws -> LocalBackupSnapshotWriteResult {
    try await performAsync { [self] in
      try createSnapshotOnWorker(envelope, label: label, includeDetails: includeDetails)
    }
  }

  func loadMostRecentSnapshot() throws -> AppBackupEnvelope {
    try performSync { try loadMostRecentSnapshotOnWorker() }
  }

  func loadMostRecentSnapshotAsync() async throws -> AppBackupEnvelope {
    try await performAsync { [self] in try loadMostRecentSnapshotOnWorker() }
  }

  func loadLatestAvailableBackupAsync() async throws -> AppBackupEnvelope {
    try await performAsync { [self] in try latestRestoreSourceOnWorker().envelope }
  }

  func previewAsync(snapshotID: String?) async throws -> RestoreSource {
    try await performAsync { [self] in
      if let snapshotID {
        return RestoreSource(envelope: try loadSnapshotOnWorker(id: snapshotID), snapshotID: snapshotID)
      }
      return try latestRestoreSourceOnWorker()
    }
  }

  func beginRestoreAsync(snapshotID: String?) async throws -> (envelope: AppBackupEnvelope, token: UUID?) {
    try await performAsync { [self] in
      let source: RestoreSource
      if let snapshotID {
        source = RestoreSource(envelope: try loadSnapshotOnWorker(id: snapshotID), snapshotID: snapshotID)
      } else {
        source = try latestRestoreSourceOnWorker()
      }
      guard let snapshotID = source.snapshotID else { return (source.envelope, nil) }
      let token = UUID()
      restorePins[token] = snapshotID
      return (source.envelope, token)
    }
  }

  func endRestore(_ token: UUID?) {
    guard let token else { return }
    workerQueue.async { [self] in restorePins[token] = nil }
  }

  func availableSnapshots() throws -> [LocalBackupSnapshot] {
    try performSync { displayedSnapshots(try historyEntriesOnWorker()) }
  }

  func availableSnapshotsAsync() async throws -> [LocalBackupSnapshot] {
    try await performAsync { [self] in displayedSnapshots(try historyEntriesOnWorker()) }
  }

  func loadSnapshot(id: String) throws -> AppBackupEnvelope {
    try performSync { try loadSnapshotOnWorker(id: id) }
  }

  func loadSnapshotAsync(id: String) async throws -> AppBackupEnvelope {
    try await performAsync { [self] in try loadSnapshotOnWorker(id: id) }
  }

  func exportData(for envelope: AppBackupEnvelope) throws -> Data {
    try performSync { try exportDataOnWorker(for: envelope) }
  }

  func exportDataAsync(for envelope: AppBackupEnvelope) async throws -> Data {
    try await performAsync { [self] in try exportDataOnWorker(for: envelope) }
  }

  private func exportDataOnWorker(for envelope: AppBackupEnvelope) throws -> Data {
    try validateContents(envelope)
    let data = try exportEncoder.encode(envelope)
    if data.count <= Self.maximumBackupSize { return data }
    return try compactData(for: envelope)
  }

  private func compactData(for envelope: AppBackupEnvelope) throws -> Data {
    let data = try storageEncoder.encode(envelope)
    guard data.count <= Self.maximumBackupSize else { throw BackupError.fileTooLarge }
    return data
  }

  // Only files selected for import may use the older backedUpAt format.
  // A malformed current envelope must never fall back to legacy defaults.
  private struct ImportedFile: Decodable {
    let envelope: AppBackupEnvelope
    private enum LegacyKey: CodingKey { case backedUpAt }

    init(from decoder: Decoder) throws {
      let fields = try decoder.container(keyedBy: AppBackupEnvelope.CodingKeys.self)
      if fields.contains(.createdAt) || fields.contains(.createdAtSeconds) || fields.contains(.updatedAtSeconds) {
        envelope = try AppBackupEnvelope(from: decoder)
        return
      }

      let legacy = try decoder.container(keyedBy: LegacyKey.self)
      let updated = try AppBackupEnvelope.decodeDate(from: fields, forKey: .updatedAt, precision: .updatedAtSeconds)
      let captured: Date
      if let seconds = try? legacy.decode(TimeInterval.self, forKey: .backedUpAt) {
        captured = Date(timeIntervalSince1970: seconds)
      } else {
        captured = try legacy.decodeIfPresent(Date.self, forKey: .backedUpAt) ?? updated
      }
      envelope = AppBackupEnvelope(
        schemaVersion: try fields.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1,
        createdAt: captured,
        updatedAt: updated,
        budgets: try fields.decode([BudgetModel].self, forKey: .budgets),
        settings: try fields.decode(AppSettings.self, forKey: .settings),
        selectedBudgetID: try fields.decode(BudgetID.self, forKey: .selectedBudgetID)
      )
    }
  }

  func importedEnvelope(from data: Data) throws -> AppBackupEnvelope {
    try performSync { try validatedEnvelope(from: data, importing: true) }
  }

  func importedEnvelope(at url: URL) async throws -> AppBackupEnvelope {
    try await performAsync { [self] in
      // Files can also hand us a local copy already inside the app's container.
      guard url.startAccessingSecurityScopedResource() else {
        return try validatedEnvelope(from: Self.readBackupData(at: url), importing: true)
      }
      defer { url.stopAccessingSecurityScopedResource() }

      var readResult: Result<Data, Error>?
      var coordinationError: NSError?
      NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) {
        coordinatedURL in
        readResult = Result { try Self.readBackupData(at: coordinatedURL) }
      }
      if let coordinationError { throw coordinationError }
      guard let readResult else { throw BackupError.storageUnavailable }
      return try validatedEnvelope(from: readResult.get(), importing: true)
    }
  }

  static func readBackupData(at url: URL, maximumSize: Int = maximumBackupSize) throws -> Data {
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    var data = Data()
    while true {
      let length = min(256 * 1_024, maximumSize + 1 - data.count)
      // FileHandle may autorelease each temporary buffer. Drain it on each read
      // so listing a full history doesn't retain the bytes of all 30 snapshots.
      let chunk = try autoreleasepool { try file.read(upToCount: length) }
      guard let chunk, !chunk.isEmpty else { return data }
      data.append(chunk)
      guard data.count <= maximumSize else { throw BackupError.fileTooLarge }
    }
  }

  private var backupDirectoryURL: URL? {
    explicitDirectoryURL
      ?? fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)
      .first?
      .appendingPathComponent("Expenses", isDirectory: true)
      .appendingPathComponent("Backups", isDirectory: true)
  }

  private var historyDirectoryURL: URL? {
    backupDirectoryURL?.appendingPathComponent("History", isDirectory: true)
  }

  private var latestBackupURL: URL? {
    backupDirectoryURL?.appendingPathComponent(Self.latestFileName)
  }

  private func performSync<T: Sendable>(
    _ operation: @Sendable () throws -> T
  ) rethrows -> T {
    if DispatchQueue.getSpecific(key: workerQueueKey) != nil {
      return try operation()
    }

    return try workerQueue.sync(execute: operation)
  }

  private func performAsync<T: Sendable>(
    _ operation: @escaping @Sendable () throws -> T
  ) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
      workerQueue.async {
        do {
          continuation.resume(returning: try operation())
        } catch {
          continuation.resume(throwing: error)
        }
      }
    }
  }

  private func prepareBackupDirectoriesOnWorker() throws {
    guard let historyDirectoryURL else { throw BackupError.storageUnavailable }
    try fileManager.createDirectory(at: historyDirectoryURL, withIntermediateDirectories: true)
  }

  private func stamp(at url: URL, type: FileAttributeType) throws -> FileStamp? {
    do {
      let attributes = try fileManager.attributesOfItem(atPath: url.path)
      guard attributes[.type] as? FileAttributeType == type,
        let number = attributes[.systemFileNumber] as? NSNumber,
        let size = attributes[.size] as? NSNumber,
        let modified = attributes[.modificationDate] as? Date else {
        throw BackupError.storageUnavailable
      }
      // URLs from a directory listing can retain old resource values.
      let resource = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.generationIdentifierKey])
      return FileStamp(number: number.uint64Value, size: size.uint64Value, modified: modified,
                       permissions: (attributes[.posixPermissions] as? NSNumber)?.intValue,
                       generation: resource?.generationIdentifier as? Data)
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
      return nil
    }
  }

  private func latestBackupDateOnWorker() throws -> Date? {
    guard let latestBackupURL else { throw BackupError.storageUnavailable }
    return try stamp(at: latestBackupURL, type: .typeRegular)?.modified
  }

  // Preview, confirmation and archiving must observe the actual bytes, even
  // when a file is edited in place and its modification date is restored.
  private func decodeOnWorker(_ data: Data, cache: inout DecodedBackup?) throws -> AppBackupEnvelope {
    let digest = SHA256.hash(data: data)
    if let cache, cache.digest == digest { return cache.envelope }
    let envelope = try validatedEnvelope(from: data)
    cache = DecodedBackup(digest: digest, envelope: envelope)
    return envelope
  }

  private func latestEnvelopeOnWorker() throws -> LatestBackup? {
    guard let latestBackupURL else { throw BackupError.storageUnavailable }
    guard let identity = try stamp(at: latestBackupURL, type: .typeRegular) else {
      cachedLatest = nil
      return nil
    }
    var data: Data?
    let envelope: AppBackupEnvelope?
    do {
      guard identity.size <= UInt64(Self.maximumBackupSize) else { throw BackupError.fileTooLarge }
      let bytes = try Self.readBackupData(at: latestBackupURL)
      data = bytes
      envelope = try decodeOnWorker(bytes, cache: &cachedLatest)
    } catch is BackupError {
      // Keep unreadable or newer-format bytes separately when installing the next valid copy.
      envelope = nil
    }
    return LatestBackup(stamp: identity, data: data, envelope: envelope)
  }

  private func metadataOnWorker(includeDetails: Bool = true) throws -> LocalBackupMetadata {
    let historyEntries: [HistoryEntry]
    do {
      historyEntries = try historyEntriesOnWorker()
    } catch {
      guard let backup = try? latestEnvelopeOnWorker()?.envelope else { throw error }
      return LocalBackupMetadata(latestBackupDate: backup.createdAt, snapshots: [], historyUnavailable: true)
    }
    let snapshots = includeDetails ? displayedSnapshots(historyEntries) : historyEntries.map(\.snapshot)
    let latest: LatestBackup?
    var unreadable = includeDetails && snapshots.contains { $0.entryCount == nil }
    do {
      latest = try latestEnvelopeOnWorker()
      if let latest, latest.envelope == nil { unreadable = true }
    } catch {
      latest = nil
      unreadable = true
    }
    let date = includeDetails ? latestRestoreSourceOnWorker(in: historyEntries, latest: latest)?.envelope.createdAt
      : latest?.envelope?.createdAt
    return LocalBackupMetadata(latestBackupDate: date, snapshots: snapshots,
                               hasUnreadableFiles: unreadable)
  }

  private func saveAutomaticBackupOnWorker(_ envelope: AppBackupEnvelope, preservingHistoryID: String? = nil) throws -> Date {
    guard let latestBackupURL else {
      throw BackupError.storageUnavailable
    }
    try prepareBackupDirectoriesOnWorker()

    let previous = try latestEnvelopeOnWorker()
    if let previous, let stored = previous.envelope,
      stored.schemaVersion == envelope.schemaVersion, stored.selectedBudgetID == envelope.selectedBudgetID,
      stored.updatedAt == envelope.updatedAt,
      stored.settings == envelope.settings, stored.budgets == envelope.budgets {
      try pruneHistoryOnWorker(preserving: preservingHistoryID)
      return previous.stamp.modified
    }

    try validateContents(envelope)
    let encodedEnvelope = try compactData(for: envelope)
    var archiveURL: URL?
    if let previous {
      if let previousEnvelope = previous.envelope, let data = previous.data {
        if !Self.hasSameHistoryState(previousEnvelope, envelope) {
          archiveURL = try archivePreviousLatestOnWorker(data)
        }
      } else {
        let recovery = latestBackupURL.deletingLastPathComponent()
          .appendingPathComponent("unreadable-latest-\(UUID().uuidString).json.bak")
        // Copy directly from disk even when the file is larger than the supported import limit.
        try fileManager.copyItem(at: latestBackupURL, to: recovery)
        archiveURL = recovery
      }
    }

    do {
      guard try stamp(at: latestBackupURL, type: .typeRegular) == previous?.stamp else {
        throw BackupError.storageUnavailable
      }
      if let previous, previous.stamp.generation == nil, let data = previous.data,
         try Self.readBackupData(at: latestBackupURL) != data {
        throw BackupError.storageUnavailable
      }
      try writeProtected(encodedEnvelope, to: latestBackupURL)
    } catch {
      if let archiveURL {
        try? fileManager.removeItem(at: archiveURL)
        historyCaptureDates[archiveURL] = nil
      }
      throw error
    }
    guard let savedStamp = try stamp(at: latestBackupURL, type: .typeRegular) else {
      throw BackupError.storageUnavailable
    }
    try pruneHistoryOnWorker(preserving: archiveURL?.lastPathComponent ?? preservingHistoryID)
    return savedStamp.modified
  }

  private func createSnapshotOnWorker(
    _ envelope: AppBackupEnvelope,
    label: String,
    includeDetails: Bool = true
  ) throws -> LocalBackupSnapshotWriteResult {
    guard let historyDirectoryURL else {
      throw BackupError.storageUnavailable
    }
    try prepareBackupDirectoriesOnWorker()

    let creationDate = Date()
    let fileName =
      "\(sanitized(label))-\(Self.timestamp(creationDate))-"
      + "\(UUID().uuidString.prefix(8)).\(Self.backupFileExtension)"
    let snapshotURL = historyDirectoryURL.appendingPathComponent(fileName)
    try validateContents(envelope)
    let encodedEnvelope = try compactData(for: envelope)
    try writeProtected(encodedEnvelope, to: snapshotURL)

    try pruneHistoryOnWorker(preserving: snapshotURL.lastPathComponent)
    return LocalBackupSnapshotWriteResult(
      url: snapshotURL,
      metadata: try metadataOnWorker(includeDetails: includeDetails)
    )
  }

  private func archivePreviousLatestOnWorker(_ data: Data) throws -> URL {
    guard let historyDirectoryURL else {
      throw BackupError.storageUnavailable
    }

    let creationDate = Date()
    let archiveURL = historyDirectoryURL.appendingPathComponent(
      "automatic-\(Self.timestamp(creationDate))-\(UUID().uuidString.prefix(8)).\(Self.backupFileExtension)"
    )
    try writeProtected(data, to: archiveURL)
    return archiveURL
  }

  private func loadMostRecentSnapshotOnWorker() throws -> AppBackupEnvelope {
    let entries = try historyEntriesOnWorker()
    if let snapshot = firstReadableSnapshot(in: entries) { return snapshot.envelope }
    guard let latest = try latestEnvelopeOnWorker()?.envelope else { throw BackupError.noBackupFound }
    return latest
  }

  private func latestRestoreSourceOnWorker() throws -> RestoreSource {
    let entries: [HistoryEntry]
    do {
      entries = try historyEntriesOnWorker()
    } catch {
      if let latest = try latestEnvelopeOnWorker()?.envelope {
        return RestoreSource(envelope: latest, snapshotID: nil)
      }
      throw error
    }
    let latest: LatestBackup?
    do {
      latest = try latestEnvelopeOnWorker()
    } catch {
      if let fallback = latestRestoreSourceOnWorker(in: entries, latest: nil) { return fallback }
      throw error
    }
    guard let source = latestRestoreSourceOnWorker(in: entries, latest: latest) else { throw BackupError.noBackupFound }
    return source
  }

  private func latestRestoreSourceOnWorker(in entries: [HistoryEntry], latest: LatestBackup?) -> RestoreSource? {
    if let latestDate = latest?.stamp.modified {
      // Conflict and pre-restore snapshots can contain a superseded or remote budget.
      let newerManual = entries.prefix { $0.snapshot.createdAt > latestDate }
        .filter { $0.snapshot.label == "manual" }
      if let manual = firstReadableSnapshot(in: newerManual) { return manual }
    }
    if let latest = latest?.envelope {
      return RestoreSource(envelope: latest, snapshotID: nil)
    }
    // A downloaded conflict snapshot can be the newest file while an older local copy is intact.
    if let local = firstReadableSnapshot(in: entries.filter { !$0.isRemote }) { return local }
    return firstReadableSnapshot(in: entries.filter(\.isRemote))
  }

  private func firstReadableSnapshot(in entries: [HistoryEntry]) -> RestoreSource? {
    for entry in entries {
      guard (try? stamp(at: entry.url, type: .typeRegular)) != nil,
            let data = try? Self.readBackupData(at: entry.url),
            let envelope = try? decodeOnWorker(data, cache: &cachedRestoreSnapshot) else { continue }
      return RestoreSource(envelope: envelope, snapshotID: entry.snapshot.id)
    }
    return nil
  }

  private func displayedSnapshots(_ entries: [HistoryEntry]) -> [LocalBackupSnapshot] {
    let activeURLs = Set(entries.map(\.url))
    historyCaptureDates = historyCaptureDates.filter { activeURLs.contains($0.key) }
    return entries.map { entry in
      let snapshot = entry.snapshot
      guard let identity = try? stamp(at: entry.url, type: .typeRegular) else { return snapshot }
      // Reuse only successful reads on filesystems with change detection.
      if identity.generation == nil || historyCaptureDates[entry.url]?.stamp != identity {
        guard let header = try? decoder.decode(CaptureDate.self, from: Self.readBackupData(at: entry.url)),
              let date = header.validDate else {
          historyCaptureDates[entry.url] = nil
          return snapshot
        }
        historyCaptureDates[entry.url] = (identity, date, header.count)
      }
      guard let cached = historyCaptureDates[entry.url] else { return snapshot }
      return LocalBackupSnapshot(id: snapshot.id, createdAt: cached.date, label: snapshot.label,
                                 archivedAt: identity.modified, entryCount: cached.count)
    }
  }

  private func loadSnapshotOnWorker(id: String) throws -> AppBackupEnvelope {
    guard let entry = try historyEntriesOnWorker().first(where: { $0.snapshot.id == id }) else {
      throw BackupError.noBackupFound
    }

    return try validatedEnvelope(from: Self.readBackupData(at: entry.url))
  }

  private func historyEntriesOnWorker() throws -> [HistoryEntry] {
    guard let historyDirectoryURL else { throw BackupError.storageUnavailable }
    guard try stamp(at: historyDirectoryURL, type: .typeDirectory) != nil else { return [] }

    // Editing a child can change its order without touching the directory date.
    let urls = try fileManager.contentsOfDirectory(
      at: historyDirectoryURL,
      includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
      options: [.skipsHiddenFiles]
    )
    let entries = try urls.compactMap { url -> HistoryEntry? in
      guard url.lastPathComponent.hasSuffix(".\(Self.backupFileExtension)") else { return nil }
      let values = try url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
      guard values.isRegularFile == true else { return nil }
      let createdAt = values.contentModificationDate ?? .distantPast
      return HistoryEntry(
        url: url,
        snapshot: LocalBackupSnapshot(
          id: url.lastPathComponent,
          createdAt: createdAt,
          label: Self.snapshotLabel(for: url.lastPathComponent)
        )
      )
    }
    return Self.sortedHistoryEntries(entries)
  }

  // The backup is already durable. A retry trims the current history without
  // re-creating a snapshot or replacing the automatic backup.
  private func pruneHistoryOnWorker(preserving snapshotID: String?) throws {
    do {
      try removeExcessHistoryOnWorker(preserving: snapshotID)
    } catch {
      throw HistoryCleanupError(protectedSnapshotID: snapshotID, underlyingError: error)
    }
  }

  private func removeExcessHistoryOnWorker(preserving snapshotID: String?) throws {
    let entries = try historyEntriesOnWorker()
    guard entries.count > maximumHistoryCount else { return }
    // Keep active restore sources and the copy just created, even if the device clock moved backwards.
    let activeSnapshotIDs = Set(restorePins.values)
    let oldest = entries.reversed().filter {
      $0.snapshot.id != snapshotID && !activeSnapshotIDs.contains($0.snapshot.id)
    }
    for entry in oldest.prefix(entries.count - maximumHistoryCount) {
      try fileManager.removeItem(at: entry.url)
      historyCaptureDates[entry.url] = nil
    }
  }

  private static func sortedHistoryEntries(_ entries: [HistoryEntry]) -> [HistoryEntry] {
    entries.sorted { lhs, rhs in
      if lhs.snapshot.createdAt == rhs.snapshot.createdAt {
        return lhs.snapshot.id > rhs.snapshot.id
      }
      return lhs.snapshot.createdAt > rhs.snapshot.createdAt
    }
  }

  private func validatedEnvelope(from data: Data, importing: Bool = false) throws -> AppBackupEnvelope {
    guard data.count <= Self.maximumBackupSize else { throw BackupError.fileTooLarge }
    let envelope: AppBackupEnvelope

    do {
      envelope = importing
        ? try decoder.decode(ImportedFile.self, from: data).envelope
        : try decoder.decode(AppBackupEnvelope.self, from: data)
    } catch {
      throw BackupError.invalidContents
    }

    try validateContents(envelope)
    return envelope
  }

  private func validateContents(_ envelope: AppBackupEnvelope) throws {
    guard envelope.schemaVersion > 0,
      envelope.schemaVersion <= AppBackupEnvelope.currentSchemaVersion
    else {
      throw BackupError.unsupportedSchemaVersion(envelope.schemaVersion)
    }

    guard Self.hasValidContents(envelope) else {
      throw BackupError.invalidContents
    }
  }

  private func writeProtected(_ data: Data, to url: URL) throws {
    try data.write(to: url, options: [.atomic, .completeFileProtection])
  }

  private func sanitized(_ label: String) -> String {
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
    let value = label.unicodeScalars.map { allowed.contains($0) ? Character(String($0)) : "-" }
    return String(value).isEmpty ? "manual" : String(value)
  }

  private static func hasSameHistoryState(_ lhs: AppBackupEnvelope, _ rhs: AppBackupEnvelope) -> Bool {
    guard lhs.settings == rhs.settings, lhs.budgets.count == rhs.budgets.count else { return false }
    return zip(lhs.budgets, rhs.budgets).allSatisfy { previous, current in
      // Only fresh quotes and their fetch timestamp are runtime cache.
      var budget = previous
      budget.exchangePanel?.quotes = current.exchangePanel?.quotes ?? []
      budget.exchangePanel?.updatedAt = current.exchangePanel?.updatedAt
      return budget == current
    }
  }

  static func hasValidContents(_ envelope: AppBackupEnvelope) -> Bool {
    (envelope.updatedAt == .distantPast || BudgetCalendarDay.isValid(envelope.updatedAt, utcOffset: nil))
      && BudgetCalendarDay.isValid(envelope.createdAt, utcOffset: nil)
      && envelope.settings.annualWithdrawal.isValid
      && envelope.budgets.contains(where: { $0.id == envelope.selectedBudgetID })
      && hasValidBudgets(envelope.budgets)
  }

  // Only fully checked models can supply reusable entry validations. Imports and
  // disk reads always start without a prior version.
  struct ValidatedBudgets {
    let models: [BudgetModel]

    init?(_ models: [BudgetModel], previous: ValidatedBudgets? = nil) {
      guard LocalBackupService.hasValidBudgets(models, previous: previous) else { return nil }
      self.models = models
    }
  }

  private static func hasValidBudgets(_ budgets: [BudgetModel], previous: ValidatedBudgets? = nil) -> Bool {
    guard !budgets.isEmpty, budgets.count <= BudgetID.allCases.count,
      Set(budgets.map(\.id)).count == budgets.count else { return false }
    let count = budgets.reduce(0) { count, budget in
      budget.sections.reduce(count) { $0 + $1.items.count }
    }
    guard count <= BudgetContentLimits.maximumEntryCount else { return false }
    var sectionIDs = Set<UUID>()
    var entryIDs = Set<UUID>(minimumCapacity: count)
    return budgets.allSatisfy { budget in
      guard budget.hasValidPayday else { return false }
      if let panel = budget.exchangePanel {
        guard BudgetCalendarDay.isValid(panel.updatedAt, utcOffset: nil),
          Set(panel.quotes.map(\.id)).count == panel.quotes.count,
          panel.quotes.allSatisfy({
            BudgetCalendarDay.isValid($0.fetchedAt, utcOffset: nil)
              && $0.sourceCurrency != $0.targetCurrency && ExchangeQuote.isUsableRate($0.value)
          }) else { return false }
      }
      let prior = previous?.models.first { $0.id == budget.id }
      return budget.sections.enumerated().allSatisfy { index, section in
        let trimmedTitle = section.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard sectionIDs.count < BudgetContentLimits.maximumSectionCount,
          sectionIDs.insert(section.id).inserted,
          !trimmedTitle.isEmpty,
          trimmedTitle.count <= BudgetContentLimits.maximumSectionTitleLength,
          !section.allowedCurrencies.isEmpty,
          Set(section.allowedCurrencies.map(\.rawValue)).count == section.allowedCurrencies.count,
          section.items.count <= BudgetContentLimits.maximumEntriesPerSection
        else {
          return false
        }

        let oldSection = prior.flatMap { $0.sections.indices.contains(index) ? $0.sections[index] : nil }
        let samePolicy = oldSection?.kind == section.kind && oldSection?.allowedCurrencies == section.allowedCurrencies
        let checked = samePolicy ? oldSection?.items ?? [] : []
        return section.items.enumerated().allSatisfy { offset, entry in
          // Uniqueness spans all sections, including those that haven't changed.
          guard entryIDs.insert(entry.id).inserted else { return false }
          if checked.indices.contains(offset), checked[offset] == entry { return true }
          return hasValidEntry(entry, budgetID: budget.id, section: section)
        }
      }
    }
  }

  private static func hasValidEntry(
    _ entry: BudgetEntry,
    budgetID: BudgetID,
    section: BudgetSection
  ) -> Bool {
    let trimmedName = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedName.isEmpty,
      trimmedName.count <= BudgetContentLimits.maximumEntryNameLength,
      entry.amount.isFinite,
      entry.amount >= 0.005,
      SalaryTaxDetails.decimal(entry.amount)?.isNaN == false,
      section.allowedCurrencies.contains(entry.currency)
    else {
      return false
    }

    if entry.taxMode == nil, entry.grossAmount == nil, entry.taxPercent == nil, entry.taxAmount == nil {
      return true
    }

    guard SalaryTaxPolicy.isAvailable(budgetID: budgetID, sectionKind: section.kind),
      let grossAmount = entry.grossAmount,
      let taxPercent = entry.taxPercent,
      let taxAmount = entry.taxAmount,
      grossAmount.isFinite,
      taxPercent.isFinite,
      taxAmount.isFinite,
      taxAmount >= 0,
      grossAmount > 0,
      taxPercent >= 0
    else {
      return false
    }

    let calculated = SalaryTaxDetails.calculate(
      grossAmount: grossAmount,
      taxPercent: taxPercent
    )
    guard calculated.netAmount.isFinite, calculated.netAmount > 0 else { return false }
    return (entry.amount == calculated.netAmount && taxAmount == calculated.taxAmount
      && grossAmount == calculated.grossAmount && taxPercent == calculated.taxPercent)
      || entry.hasLegacyRounding
  }

  private static func timestamp(_ date: Date = Date()) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.string(from: date)
      .replacingOccurrences(of: ":", with: "-")
  }

  private static func snapshotLabel(for fileName: String) -> String {
    switch fileName {
    case let value where value.hasPrefix("manual-"):
      return "manual"
    case let value where value.hasPrefix("automatic-"):
      return "automatic"
    case let value where value.hasPrefix("before-file-import-"):
      return "before-file-import"
    case let value where value.hasPrefix("before-local-restore-"):
      return "before-local-restore"
    case let value where value.hasPrefix("before-google-drive-restore-"):
      return "before-google-drive-restore"
    case let value where value.hasPrefix("before-folder-restore-"):
      return "before-folder-restore"
    case let value where value.hasPrefix("before-folder-replace-"):
      return "before-folder-replace"
    case let value where value.hasPrefix("before-storage-migration-"):
      return "before-storage-migration"
    case let value where value.hasPrefix("google-drive-conflict-local-"):
      return "google-drive-conflict-local"
    case let value where value.hasPrefix("google-drive-conflict-remote-"):
      return "google-drive-conflict-remote"
    default:
      return "recovery"
    }
  }
}
