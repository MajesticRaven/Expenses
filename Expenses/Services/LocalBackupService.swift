import Foundation

struct AppBackupEnvelope: Codable, Equatable, Sendable {
  static let currentSchemaVersion = 1

  var schemaVersion: Int
  var createdAt: Date
  var updatedAt: Date
  var budgets: [BudgetModel]
  var settings: AppSettings
  var selectedBudgetID: BudgetID

  private enum CodingKeys: String, CodingKey {
    case schemaVersion
    case createdAt
    case updatedAt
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
    createdAt = try Self.decodeDate(from: container, forKey: .createdAt)
    updatedAt = try Self.decodeDate(from: container, forKey: .updatedAt)
    budgets = try container.decode([BudgetModel].self, forKey: .budgets)
    settings = try container.decode(AppSettings.self, forKey: .settings)
    selectedBudgetID = try container.decode(BudgetID.self, forKey: .selectedBudgetID)
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(schemaVersion, forKey: .schemaVersion)
    try container.encode(createdAt.timeIntervalSince1970, forKey: .createdAt)
    try container.encode(updatedAt.timeIntervalSince1970, forKey: .updatedAt)
    try container.encode(budgets, forKey: .budgets)
    try container.encode(settings, forKey: .settings)
    try container.encode(selectedBudgetID, forKey: .selectedBudgetID)
  }

  private static func decodeDate(
    from container: KeyedDecodingContainer<CodingKeys>,
    forKey key: CodingKeys
  ) throws -> Date {
    if let timestamp = try? container.decode(TimeInterval.self, forKey: key) {
      return Date(timeIntervalSince1970: timestamp)
    }

    return try container.decode(Date.self, forKey: key)
  }
}

struct LocalBackupSnapshot: Identifiable, Equatable, Sendable {
  let id: String
  let createdAt: Date
  let label: String
}

struct LocalBackupMetadata: Equatable, Sendable {
  let latestBackupDate: Date?
  let snapshots: [LocalBackupSnapshot]
}

struct LocalBackupSnapshotWriteResult: Sendable {
  let url: URL
  let metadata: LocalBackupMetadata
}

// All mutable state, including the non-Sendable JSON coders, is confined to
// workerQueue. Public synchronous APIs enter that queue and async APIs submit
// @Sendable work to it, so the service can safely cross actor boundaries.
final class LocalBackupService: @unchecked Sendable {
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
  }

  private struct LatestBackup {
    let stamp: FileStamp
    let envelope: AppBackupEnvelope?
  }

  private struct RestoreSource {
    let envelope: AppBackupEnvelope
    let snapshotID: String?
  }

  private struct CaptureDate: Decodable {
    let createdAt: TimeInterval

    var validDate: Date? {
      let date = Date(timeIntervalSince1970: createdAt)
      return BudgetCalendarDay.isValid(date, utcOffset: nil) ? date : nil
    }
  }

  private var historyCache: (stamp: FileStamp, entries: [HistoryEntry])?
  private var historyCaptureDates: [URL: (stamp: FileStamp, date: Date?)] = [:]
  private var restorePins: [UUID: String] = [:]
  private var cachedRestoreSnapshot: (url: URL, backup: LatestBackup)?
  private var cachedLatest: LatestBackup?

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
      return try !historyEntriesOnWorker().isEmpty
    }
  }

  func metadata() throws -> LocalBackupMetadata {
    try performSync { try metadataOnWorker() }
  }

  func metadataAsync() async throws -> LocalBackupMetadata {
    try await performAsync { [self] in try metadataOnWorker() }
  }

  func latestRestoreDateAsync() async throws -> Date {
    try await performAsync { [self] in try latestRestoreSourceOnWorker().envelope.createdAt }
  }

  @discardableResult
  func saveAutomaticBackup(_ envelope: AppBackupEnvelope) throws -> Date {
    try performSync { try saveAutomaticBackupOnWorker(envelope) }
  }

  func saveAutomaticBackupAsync(_ envelope: AppBackupEnvelope) async throws -> Date {
    try await performAsync { [self] in try saveAutomaticBackupOnWorker(envelope) }
  }

  @discardableResult
  func createSnapshot(_ envelope: AppBackupEnvelope, label: String) throws -> URL {
    try performSync { try createSnapshotOnWorker(envelope, label: label).url }
  }

  func createSnapshotAsync(
    _ envelope: AppBackupEnvelope,
    label: String
  ) async throws -> LocalBackupSnapshotWriteResult {
    try await performAsync { [self] in try createSnapshotOnWorker(envelope, label: label) }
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

  func importedEnvelope(from data: Data) throws -> AppBackupEnvelope {
    try performSync { try validatedEnvelope(from: data) }
  }

  func importedEnvelope(at url: URL) async throws -> AppBackupEnvelope {
    try await performAsync { [self] in
      // Files can also hand us a local copy already inside the app's container.
      guard url.startAccessingSecurityScopedResource() else {
        return try validatedEnvelope(from: Self.readBackupData(at: url))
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
      return try validatedEnvelope(from: readResult.get())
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
      return FileStamp(number: number.uint64Value, size: size.uint64Value, modified: modified)
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
      return nil
    }
  }

  private func latestBackupDateOnWorker() throws -> Date? {
    guard let latestBackupURL else { throw BackupError.storageUnavailable }
    return try stamp(at: latestBackupURL, type: .typeRegular)?.modified
  }

  private func latestEnvelopeOnWorker() throws -> LatestBackup? {
    guard let latestBackupURL else { throw BackupError.storageUnavailable }
    guard let identity = try stamp(at: latestBackupURL, type: .typeRegular) else {
      cachedLatest = nil
      return nil
    }
    if let cachedLatest, cachedLatest.stamp == identity { return cachedLatest }

    let envelope: AppBackupEnvelope?
    do {
      guard identity.size <= UInt64(Self.maximumBackupSize) else { throw BackupError.fileTooLarge }
      envelope = try validatedEnvelope(from: Self.readBackupData(at: latestBackupURL))
    } catch is BackupError {
      // Keep unreadable or newer-format bytes separately when installing the next valid copy.
      envelope = nil
    }
    let latest = LatestBackup(stamp: identity, envelope: envelope)
    cachedLatest = latest
    return latest
  }

  private func metadataOnWorker() throws -> LocalBackupMetadata {
    let historyEntries: [HistoryEntry]
    do {
      historyEntries = try historyEntriesOnWorker()
    } catch {
      guard let backup = try? latestEnvelopeOnWorker()?.envelope else { throw error }
      return LocalBackupMetadata(latestBackupDate: backup.createdAt, snapshots: [])
    }
    return LocalBackupMetadata(
      latestBackupDate: latestRestoreSourceOnWorker(in: historyEntries)?.envelope.createdAt,
      snapshots: displayedSnapshots(historyEntries)
    )
  }

  private func saveAutomaticBackupOnWorker(_ envelope: AppBackupEnvelope) throws -> Date {
    guard let latestBackupURL else {
      throw BackupError.storageUnavailable
    }
    try prepareBackupDirectoriesOnWorker()

    let previous = try latestEnvelopeOnWorker()
    if let previous, let stored = previous.envelope,
      stored.schemaVersion == envelope.schemaVersion, stored.selectedBudgetID == envelope.selectedBudgetID,
      stored.updatedAt.timeIntervalSince1970 == envelope.updatedAt.timeIntervalSince1970,
      stored.settings == envelope.settings, stored.budgets == envelope.budgets {
      return previous.stamp.modified
    }

    try validateContents(envelope)
    let encodedEnvelope = try compactData(for: envelope)
    var archiveURL: URL?
    if let previous {
      if let previousEnvelope = previous.envelope {
        if !Self.hasSameHistoryState(previousEnvelope, envelope) {
          archiveURL = try archivePreviousLatestOnWorker(at: latestBackupURL, capturedAt: previousEnvelope.createdAt)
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
      try writeProtected(encodedEnvelope, to: latestBackupURL)
    } catch {
      if let archiveURL {
        try? fileManager.removeItem(at: archiveURL)
        historyCaptureDates[archiveURL] = nil
      }
      throw error
    }
    cachedLatest = nil
    guard let savedStamp = try stamp(at: latestBackupURL, type: .typeRegular) else {
      throw BackupError.storageUnavailable
    }
    cachedLatest = LatestBackup(stamp: savedStamp, envelope: envelope)
    try pruneHistoryOnWorker(preserving: archiveURL)
    return savedStamp.modified
  }

  private func createSnapshotOnWorker(
    _ envelope: AppBackupEnvelope,
    label: String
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
    if let identity = try? stamp(at: snapshotURL, type: .typeRegular) {
      historyCaptureDates[snapshotURL] = (identity, envelope.createdAt)
    }

    try pruneHistoryOnWorker(preserving: snapshotURL)
    return LocalBackupSnapshotWriteResult(
      url: snapshotURL,
      metadata: try metadataOnWorker()
    )
  }

  private func archivePreviousLatestOnWorker(at latestURL: URL, capturedAt: Date) throws -> URL {
    guard let historyDirectoryURL else {
      throw BackupError.storageUnavailable
    }

    let creationDate = Date()
    let archiveURL = historyDirectoryURL.appendingPathComponent(
      "automatic-\(Self.timestamp(creationDate))-\(UUID().uuidString.prefix(8)).\(Self.backupFileExtension)"
    )
    try writeProtected(Self.readBackupData(at: latestURL), to: archiveURL)
    if let identity = try? stamp(at: archiveURL, type: .typeRegular) {
      historyCaptureDates[archiveURL] = (identity, capturedAt)
    }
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
    guard let source = latestRestoreSourceOnWorker(in: entries) else { throw BackupError.noBackupFound }
    return source
  }

  private func latestRestoreSourceOnWorker(in entries: [HistoryEntry]) -> RestoreSource? {
    if let latestDate = try? latestBackupDateOnWorker() {
      // Conflict and pre-restore snapshots can contain a superseded or remote budget.
      let newerManual = entries.prefix { $0.snapshot.createdAt > latestDate }
        .filter { $0.snapshot.label == "manual" }
      if let manual = firstReadableSnapshot(in: newerManual) { return manual }
    }
    if let latest = try? latestEnvelopeOnWorker()?.envelope {
      return RestoreSource(envelope: latest, snapshotID: nil)
    }
    // A downloaded conflict snapshot can be the newest file while an older local copy is intact.
    if let local = firstReadableSnapshot(in: entries.filter { !$0.isRemote }) { return local }
    return firstReadableSnapshot(in: entries.filter(\.isRemote))
  }

  private func firstReadableSnapshot(in entries: [HistoryEntry]) -> RestoreSource? {
    for entry in entries {
      guard let identity = try? stamp(at: entry.url, type: .typeRegular) else { continue }
      let envelope: AppBackupEnvelope?
      if let cached = cachedRestoreSnapshot, cached.url == entry.url, cached.backup.stamp == identity {
        envelope = cached.backup.envelope
      } else {
        envelope = try? validatedEnvelope(from: Self.readBackupData(at: entry.url))
        cachedRestoreSnapshot = (entry.url, LatestBackup(stamp: identity, envelope: envelope))
        historyCaptureDates[entry.url] = (identity, envelope?.createdAt)
      }
      if let envelope {
        return RestoreSource(envelope: envelope, snapshotID: entry.snapshot.id)
      }
    }
    return nil
  }

  private func displayedSnapshots(_ entries: [HistoryEntry]) -> [LocalBackupSnapshot] {
    let activeURLs = Set(entries.map(\.url))
    historyCaptureDates = historyCaptureDates.filter { activeURLs.contains($0.key) }
    return entries.map { entry in
      let snapshot = entry.snapshot
      guard let identity = try? stamp(at: entry.url, type: .typeRegular) else { return snapshot }
      let captureDate: Date?
      if let cached = historyCaptureDates[entry.url], cached.stamp == identity {
        captureDate = cached.date
      } else {
        captureDate = try? JSONDecoder().decode(CaptureDate.self, from: Self.readBackupData(at: entry.url)).validDate
        historyCaptureDates[entry.url] = (identity, captureDate)
      }
      guard let captureDate else { return snapshot }
      return LocalBackupSnapshot(id: snapshot.id, createdAt: captureDate, label: snapshot.label)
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
    guard let identity = try stamp(at: historyDirectoryURL, type: .typeDirectory) else {
      historyCache = nil
      return []
    }
    if let historyCache, historyCache.stamp == identity { return historyCache.entries }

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
    let sorted = Self.sortedHistoryEntries(entries)
    historyCache = (identity, sorted)
    return sorted
  }

  private func pruneHistoryOnWorker(preserving newSnapshot: URL?) throws {
    let entries = try historyEntriesOnWorker()
    guard entries.count > maximumHistoryCount else { return }
    // Keep active restore sources and the copy just created, even if the device clock moved backwards.
    let activeSnapshotIDs = Set(restorePins.values)
    let oldest = entries.reversed().filter {
      $0.snapshot.id != newSnapshot?.lastPathComponent && !activeSnapshotIDs.contains($0.snapshot.id)
    }
    for entry in oldest.prefix(entries.count - maximumHistoryCount) {
      try fileManager.removeItem(at: entry.url)
      historyCaptureDates[entry.url] = nil
      if cachedRestoreSnapshot?.url == entry.url { cachedRestoreSnapshot = nil }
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

  private func validatedEnvelope(from data: Data) throws -> AppBackupEnvelope {
    guard data.count <= Self.maximumBackupSize else { throw BackupError.fileTooLarge }
    let envelope: AppBackupEnvelope

    do {
      envelope = try decoder.decode(AppBackupEnvelope.self, from: data)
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
    let net = SalaryTaxDetails.roundedMoney(entry.amount)
    let tax = SalaryTaxDetails.roundedMoney(taxAmount)
    if net == calculated.netAmount, tax == calculated.taxAmount { return true }
    // Older calculations could round a half-cent in the other direction.
    return abs(calculated.netAmount - net) < 0.011
      && abs(calculated.taxAmount - tax) < 0.011
      && SalaryTaxDetails.roundedMoney(net + tax) == calculated.grossAmount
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
