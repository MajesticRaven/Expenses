import XCTest
@testable import Expenses

final class LocalBackupServiceTests: XCTestCase {
    private var temporaryDirectory: URL!
    private var service: LocalBackupService!

    override func setUpWithError() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ExpensesLocalBackupTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        service = LocalBackupService(directoryURL: temporaryDirectory, maximumHistoryCount: 3)
    }

    override func tearDownWithError() throws {
        if let temporaryDirectory {
            try? FileManager.default.removeItem(at: temporaryDirectory)
        }
    }

    func testExportImportRoundTripPreservesCompleteStateAndFractionalDates() throws {
        var settings = AppSettings()
        settings.language = .english
        settings.theme = .light
        settings.tabOrder = [.business, .poland, .ukraine]
        let withdrawalUpdateDate = Date(timeIntervalSince1970: 1_792_022_400)
        settings.annualWithdrawal = AnnualWithdrawal(
            limit: 260_000, withdrawn: 183_456.78, updatedAt: withdrawalUpdateDate
        )
        let updatedAt = Date(timeIntervalSince1970: 1_728_123_456.789_123)
        let envelope = AppBackupEnvelope(
            createdAt: Date(timeIntervalSince1970: 1_728_123_400.123_456),
            updatedAt: updatedAt,
            budgets: SeedData.defaultBudgets,
            settings: settings,
            selectedBudgetID: .business
        )

        let restored = try service.importedEnvelope(from: service.exportData(for: envelope))

        XCTAssertEqual(restored, envelope)
        XCTAssertEqual(restored.settings.annualWithdrawal.remaining, 76_543.22)
        XCTAssertEqual(restored.settings.annualWithdrawal.progress, 183_456.78 / 260_000)
        XCTAssertEqual(restored.settings.annualWithdrawal.updatedAt, withdrawalUpdateDate)
        XCTAssertEqual(restored.updatedAt.timeIntervalSince1970, updatedAt.timeIntervalSince1970, accuracy: 0.000_001)
    }

    func testAutomaticBackupArchivesPreviousRestorableState() throws {
        var first = envelope()
        let capturedAt = first.createdAt
        _ = try service.saveAutomaticBackup(first)

        first.settings.theme = .light
        first.createdAt = capturedAt.addingTimeInterval(60)
        _ = try service.saveAutomaticBackup(first)

        let previous = try service.loadMostRecentSnapshot()
        XCTAssertEqual(previous.settings.theme, .dark)
        let reopened = LocalBackupService(directoryURL: temporaryDirectory)
        XCTAssertEqual(try reopened.availableSnapshots().first?.createdAt, capturedAt)
    }

    @MainActor
    func testStartupDefersHistoryUntilSettingsAreOpened() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let value = envelope()
        let storage = BudgetPersistence(storageURL: temporaryDirectory.appendingPathComponent("budgets.json"))
        try storage.saveBudgets(value.budgets)
        defaults.set(try JSONEncoder().encode(value.settings), forKey: "appSettings")
        defaults.set(value.updatedAt.timeIntervalSince1970, forKey: "cloudSyncLastLocalChangeAt")
        let snapshot = try service.createSnapshot(value, label: "manual")
        try service.saveAutomaticBackup(value)
        let store = BudgetStore(persistence: storage,
                                localBackupService: LocalBackupService(directoryURL: temporaryDirectory),
                                userDefaults: defaults)
        for _ in 0..<100 where store.lastLocalBackupAt == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(store.lastLocalBackupAt, value.createdAt)
        XCTAssertTrue(store.localBackupSnapshots.isEmpty)
        store.setBackupMetadataVisible(true)
        for _ in 0..<100 where store.localBackupSnapshots.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(store.localBackupSnapshots.map(\.id), [snapshot.lastPathComponent])
        XCTAssertEqual(store.localBackupSnapshots.first?.createdAt, value.createdAt)
    }

    func testUnrepresentableRateDoesNotPassBackupValidation() throws {
        var value = envelope()
        for rate in [1e200, 1e-200] {
            value.budgets[0].exchangePanel?.quotes = [
                ExchangeQuote(title: "USD", sourceCurrency: .usd, targetCurrency: .uah, value: rate)
            ]
            XCTAssertThrowsError(try service.importedEnvelope(from: JSONEncoder().encode(value)))
        }
    }

    func testRateRefreshUpdatesLatestWithoutEvictingBudgetHistory() async throws {
        let service = LocalBackupService(directoryURL: temporaryDirectory, maximumHistoryCount: 1)
        var value = envelope()
        try service.saveAutomaticBackup(value)
        value.settings.theme = .light
        try service.saveAutomaticBackup(value)
        let history = try service.availableSnapshots()

        value.budgets[0].exchangePanel?.quotes = [
            ExchangeQuote(title: "USD", sourceCurrency: .usd, targetCurrency: .uah, value: 40)
        ]
        value.budgets[0].exchangePanel?.updatedAt = Date(timeIntervalSince1970: 1_790_000_000)
        try service.saveAutomaticBackup(value)

        let reopened = LocalBackupService(directoryURL: temporaryDirectory)
        let restored = try await reopened.loadLatestAvailableBackupAsync()
        XCTAssertEqual(restored.budgets, value.budgets)
        XCTAssertEqual(try reopened.availableSnapshots().map(\.id), history.map(\.id))
        XCTAssertEqual(try reopened.loadMostRecentSnapshot().settings.theme, .dark)
    }

    func testLatestAvailableBackupPrefersCurrentAutomaticState() async throws {
        var value = envelope()
        _ = try await service.saveAutomaticBackupAsync(value)

        value.settings.theme = .light
        _ = try await service.saveAutomaticBackupAsync(value)

        let latest = try await service.loadLatestAvailableBackupAsync()
        XCTAssertEqual(latest.settings.theme, .light)
    }

    func testLatestRestoreUsesNewerManualSnapshotAndSkipsCorruption() async throws {
        var value = envelope()
        try service.saveAutomaticBackup(value)
        value.settings.theme = .light
        let manual = try service.createSnapshot(value, label: "manual")
        let newest = try await service.loadLatestAvailableBackupAsync()
        XCTAssertEqual(newest.settings.theme, .light)

        try Data("damaged".utf8).write(to: manual)
        let fallback = try await service.loadLatestAvailableBackupAsync()
        XCTAssertEqual(fallback.settings.theme, .dark)
    }

    func testRemoteConflictSnapshotDoesNotSupersedeHealthyAutomaticBackup() async throws {
        let local = envelope()
        try service.saveAutomaticBackup(local)
        var remote = local
        remote.settings.theme = .light
        let conflict = try service.createSnapshot(remote, label: "before-folder-replace")

        let restored = try await service.loadLatestAvailableBackupAsync()
        XCTAssertEqual(restored.settings.theme, local.settings.theme)
        XCTAssertEqual(try service.metadata().latestBackupDate, local.createdAt)
        XCTAssertEqual(try service.loadSnapshot(id: conflict.lastPathComponent), remote)
    }

    func testUnchangedAutomaticBackupKeepsOriginalFileAndTimestampAfterRestart() throws {
        var value = envelope()
        try service.saveAutomaticBackup(value)
        let latest = temporaryDirectory.appendingPathComponent("latest.expenses-backup.json")
        let original = try Data(contentsOf: latest)
        let reopened = LocalBackupService(directoryURL: temporaryDirectory)
        let originalDate = try XCTUnwrap(reopened.latestBackupDate)
        value.createdAt = value.createdAt.addingTimeInterval(60)
        XCTAssertEqual(try reopened.saveAutomaticBackup(value), originalDate)
        XCTAssertEqual(try Data(contentsOf: latest), original)
        XCTAssertTrue(try reopened.availableSnapshots().isEmpty)
    }

    func testBackupPresenceDistinguishesEmptyDirectoryHistoryAndAccessFailure() throws {
        XCTAssertFalse(try service.hasStoredBackups())
        try service.createSnapshot(envelope(), label: "manual")
        XCTAssertTrue(try LocalBackupService(directoryURL: temporaryDirectory).hasStoredBackups())
        let fileURL = temporaryDirectory.appendingPathComponent("blocked")
        try Data().write(to: fileURL)
        XCTAssertThrowsError(try LocalBackupService(directoryURL: fileURL).hasStoredBackups())
    }

    func testFileImportReadsFolderSyncDatesAndAsyncExport() async throws {
        var value = envelope()
        let date = Date(timeIntervalSince1970: 1_792_022_400)
        value.budgets[1].payday = date
        value.settings.annualWithdrawal.updatedAt = date
        let url = temporaryDirectory.appendingPathComponent("Expenses-sync.expenses-backup.json")
        try JSONEncoder().encode(value).write(to: url)

        let imported = try await service.importedEnvelope(at: url)
        XCTAssertEqual(imported, value)
        let exported = try await service.exportDataAsync(for: imported)
        XCTAssertEqual(try service.importedEnvelope(from: exported), value)
    }

    func testFutureSchemaAndDuplicateBudgetIDsAreRejected() throws {
        var invalidWithdrawal = envelope()
        invalidWithdrawal.settings.annualWithdrawal.limit = 0
        XCTAssertThrowsError(try service.importedEnvelope(from: JSONEncoder().encode(invalidWithdrawal)))
        let future = AppBackupEnvelope(
            schemaVersion: AppBackupEnvelope.currentSchemaVersion + 1,
            updatedAt: Date(),
            budgets: SeedData.defaultBudgets,
            settings: AppSettings(),
            selectedBudgetID: .ukraine
        )
        XCTAssertThrowsError(try service.importedEnvelope(from: JSONEncoder().encode(future)))

        let duplicate = AppBackupEnvelope(
            updatedAt: Date(),
            budgets: [SeedData.defaultBudgets[0], SeedData.defaultBudgets[0]],
            settings: AppSettings(),
            selectedBudgetID: .ukraine
        )
        XCTAssertThrowsError(try service.importedEnvelope(from: JSONEncoder().encode(duplicate)))
    }

    func testDuplicateNestedIDsAndInconsistentTaxMetadataAreRejected() throws {
        var duplicateSections = SeedData.defaultBudgets
        duplicateSections[0].sections[1].id = duplicateSections[0].sections[0].id
        let duplicateEnvelope = AppBackupEnvelope(
            updatedAt: Date(),
            budgets: duplicateSections,
            settings: AppSettings(),
            selectedBudgetID: .ukraine
        )
        XCTAssertThrowsError(try service.importedEnvelope(from: JSONEncoder().encode(duplicateEnvelope)))

        var invalidTax = SeedData.defaultBudgets
        invalidTax[1].sections[0].items = [
            BudgetEntry(
                name: "Salary",
                amount: 900,
                currency: .pln,
                grossAmount: 1_000,
                taxPercent: 10,
                taxAmount: 999,
                taxMode: .polishSalary
            )
        ]
        let invalidTaxEnvelope = AppBackupEnvelope(
            updatedAt: Date(),
            budgets: invalidTax,
            settings: AppSettings(),
            selectedBudgetID: .poland
        )
        XCTAssertThrowsError(try service.importedEnvelope(from: JSONEncoder().encode(invalidTaxEnvelope)))

        var invalidRates = envelope()
        invalidRates.budgets[0].exchangePanel?.quotes = [
            ExchangeQuote(title: "Invalid", sourceCurrency: .usd, targetCurrency: .uah, value: -1)
        ]
        XCTAssertThrowsError(try service.importedEnvelope(from: JSONEncoder().encode(invalidRates)))
        invalidRates.budgets[0].exchangePanel?.quotes = []
        invalidRates.budgets[0].sections[0].items = [
            BudgetEntry(name: "Too large", amount: 1e200, currency: .uah)
        ]
        XCTAssertThrowsError(try service.importedEnvelope(from: JSONEncoder().encode(invalidRates)))
    }

    func testRejectedAutomaticBackupPreservesLatestAndHistory() async throws {
        let valid = envelope()
        try service.saveAutomaticBackup(valid)
        var inconsistent = valid
        inconsistent.budgets[1].sections[0].items = [
            BudgetEntry(name: "Salary", amount: 90, currency: .pln, grossAmount: 100,
                        taxPercent: 10, taxAmount: 10.01, taxMode: .polishSalary)
        ]
        XCTAssertThrowsError(try service.saveAutomaticBackup(inconsistent))
        XCTAssertThrowsError(try service.createSnapshot(inconsistent, label: "manual"))
        let restored = try await service.loadLatestAvailableBackupAsync()
        XCTAssertEqual(restored, valid)
        XCTAssertTrue(try service.availableSnapshots().isEmpty)
    }

    func testOversizedImportIsRejectedBeforeDecoding() throws {
        let oversizedData = Data(repeating: 0, count: LocalBackupService.maximumBackupSize + 1)
        XCTAssertThrowsError(try service.importedEnvelope(from: oversizedData))
        let url = temporaryDirectory.appendingPathComponent("oversized.json")
        try oversizedData.write(to: url)
        XCTAssertThrowsError(try LocalBackupService.readBackupData(at: url))
        let validData = try service.exportData(for: envelope())
        try validData.write(to: url)
        XCTAssertEqual(try LocalBackupService.readBackupData(at: url), validData)
    }

    func testRemovedLatestIsRecreatedAndReplacedLatestIsReadFromDisk() async throws {
        let latest = temporaryDirectory.appendingPathComponent("latest.expenses-backup.json")
        let original = envelope()
        try service.saveAutomaticBackup(original)
        try FileManager.default.removeItem(at: latest)
        XCTAssertFalse(try service.hasStoredBackups())
        try service.saveAutomaticBackup(original)
        XCTAssertEqual(try service.importedEnvelope(from: Data(contentsOf: latest)), original)

        var replacement = original
        replacement.settings.theme = .light
        try service.exportData(for: replacement).write(to: latest, options: .atomic)
        let restored = try await service.loadLatestAvailableBackupAsync()
        XCTAssertEqual(restored, replacement)
    }

    func testDamagedLatestIsPreservedOutsideHistoryAndAutomaticBackupsResume() async throws {
        let service = LocalBackupService(directoryURL: temporaryDirectory, maximumHistoryCount: 1)
        let latest = temporaryDirectory.appendingPathComponent("latest.expenses-backup.json")
        let value = envelope()
        let manual = try service.createSnapshot(value, label: "manual")
        for bytes in [Data("invalid json".utf8), Data(repeating: 65, count: LocalBackupService.maximumBackupSize + 1)] {
            try bytes.write(to: latest, options: .atomic)
            try service.saveAutomaticBackup(value)
            XCTAssertEqual(try service.importedEnvelope(from: Data(contentsOf: latest)), value)
            let restored = try await service.loadLatestAvailableBackupAsync()
            XCTAssertEqual(restored, value)
            XCTAssertEqual(try service.availableSnapshots().map(\.id), [manual.lastPathComponent])
            let files = try FileManager.default.contentsOfDirectory(at: temporaryDirectory,
                                                                    includingPropertiesForKeys: nil)
            XCTAssertTrue(files.contains { $0.pathExtension == "bak" && (try? Data(contentsOf: $0)) == bytes })
        }
    }

    func testHistoryAndDirectoriesRecoverAfterExternalRemoval() throws {
        let value = envelope()
        let manual = try service.createSnapshot(value, label: "manual")
        XCTAssertEqual(try service.availableSnapshots().map(\.id), [manual.lastPathComponent])
        try FileManager.default.removeItem(at: manual.deletingLastPathComponent())
        XCTAssertTrue(try service.availableSnapshots().isEmpty)
        let replacement = try service.createSnapshot(value, label: "manual")
        XCTAssertEqual(try service.availableSnapshots().map(\.id), [replacement.lastPathComponent])
        let otherService = LocalBackupService(directoryURL: temporaryDirectory)
        let external = try otherService.createSnapshot(value, label: "manual")
        XCTAssertEqual(Set(try service.availableSnapshots().map(\.id)), [replacement.lastPathComponent, external.lastPathComponent])
    }

    func testLatestRestorePrefersReadableLocalHistoryOverNewerRemoteConflict() async throws {
        let local = envelope()
        _ = try service.createSnapshot(local, label: "manual")
        var remote = local
        remote.settings.theme = .light
        let remoteFile = try service.createSnapshot(remote, label: "before-folder-replace")
        let restored = try await service.loadLatestAvailableBackupAsync()
        XCTAssertEqual(restored, local)
        XCTAssertEqual(try service.loadSnapshot(id: remoteFile.lastPathComponent), remote)
    }

    func testLatestRestoreMetadataReportsTheReadableFallbackCaptureDate() async throws {
        let manual = envelope()
        let snapshot = try service.createSnapshot(manual, label: "manual")
        var current = manual
        current.createdAt = manual.createdAt.addingTimeInterval(1_000)
        current.settings.theme = .light
        try service.saveAutomaticBackup(current)
        let latestURL = temporaryDirectory.appendingPathComponent("latest.expenses-backup.json")
        try Data("damaged".utf8).write(to: latestURL, options: .atomic)

        let reopened = LocalBackupService(directoryURL: temporaryDirectory)
        let source = try await reopened.beginRestoreAsync(snapshotID: nil)
        defer { reopened.endRestore(source.token) }
        XCTAssertEqual(source.envelope, manual)
        XCTAssertNotNil(source.token)
        XCTAssertEqual(try reopened.loadSnapshot(id: snapshot.lastPathComponent), manual)
        XCTAssertEqual(try reopened.metadata().latestBackupDate, manual.createdAt)
    }

    func testRecoverySnapshotKeepsSelectedHistoryWhenCreatingSafetyCopyAtCapacity() async throws {
        let limited = LocalBackupService(directoryURL: temporaryDirectory, maximumHistoryCount: 2)
        let original = envelope()
        try limited.saveAutomaticBackup(original)
        let selected = try limited.createSnapshot(original, label: "manual")
        var newer = original
        newer.settings.theme = .light
        let other = try limited.createSnapshot(newer, label: "manual")

        let source = try await limited.beginRestoreAsync(snapshotID: selected.lastPathComponent)
        XCTAssertEqual(source.envelope, original)
        let concurrentSource = try await limited.beginRestoreAsync(snapshotID: selected.lastPathComponent)
        limited.endRestore(source.token)
        try limited.saveAutomaticBackup(newer)
        let safety = try await limited.createSnapshotAsync(newer, label: "before-local-restore")

        XCTAssertEqual(try limited.loadSnapshot(id: selected.lastPathComponent), original)
        XCTAssertEqual(try limited.loadSnapshot(id: safety.url.lastPathComponent), newer)
        XCTAssertThrowsError(try limited.loadSnapshot(id: other.lastPathComponent))

        limited.endRestore(concurrentSource.token)
        try limited.createSnapshot(newer, label: "manual")
        XCTAssertThrowsError(try limited.loadSnapshot(id: selected.lastPathComponent))
    }

    func testRetentionKeepsNewRecoverySnapshotWhenClockMovesBackwards() throws {
        let limited = LocalBackupService(directoryURL: temporaryDirectory, maximumHistoryCount: 1)
        let value = envelope()
        let original = try limited.createSnapshot(value, label: "manual")
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(86_400)],
                                              ofItemAtPath: original.path)
        let reopened = LocalBackupService(directoryURL: temporaryDirectory, maximumHistoryCount: 1)
        var replacement = value
        replacement.settings.theme = .light
        let recovery = try reopened.createSnapshot(replacement, label: "before-local-restore")

        XCTAssertEqual(try reopened.availableSnapshots().map(\.id), [recovery.lastPathComponent])
        XCTAssertEqual(try reopened.loadSnapshot(id: recovery.lastPathComponent), replacement)
    }

    func testFailedReplacementDoesNotPruneOlderSnapshots() throws {
        let service = LocalBackupService(directoryURL: temporaryDirectory, maximumHistoryCount: 1)
        var value = envelope()
        try service.saveAutomaticBackup(value)
        try service.createSnapshot(value, label: "manual")
        let originalHistory = try service.availableSnapshots()
        let latestURL = temporaryDirectory.appendingPathComponent("latest.expenses-backup.json")
        try FileManager.default.removeItem(at: latestURL)
        try FileManager.default.createDirectory(at: latestURL, withIntermediateDirectories: false)
        try Data().write(to: latestURL.appendingPathComponent("keep"))

        value.settings.theme = .light
        XCTAssertThrowsError(try service.saveAutomaticBackup(value))
        XCTAssertEqual(try service.availableSnapshots().map(\.id), originalHistory.map(\.id))
    }

    func testSnapshotHistoryIsPrunedToConfiguredLimit() throws {
        for index in 0 ..< 6 {
            var value = envelope()
            value.settings.theme = index.isMultiple(of: 2) ? .light : .dark
            _ = try service.createSnapshot(value, label: "manual")
        }

        let historyURL = temporaryDirectory.appendingPathComponent("History", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(at: historyURL, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 3)
    }

    func testAsyncSnapshotUpdatesCachedMetadataWithoutAnotherDirectoryRead() async throws {
        let initialSnapshots = try await service.availableSnapshotsAsync()
        XCTAssertTrue(initialSnapshots.isEmpty)

        let result = try await service.createSnapshotAsync(envelope(), label: "manual")
        let metadata = try await service.metadataAsync()

        XCTAssertEqual(result.metadata, metadata)
        XCTAssertEqual(metadata.snapshots.map(\.id), [result.url.lastPathComponent])
        XCTAssertEqual(metadata.snapshots.first?.label, "manual")
        XCTAssertNotNil(metadata.latestBackupDate)
    }

    func testAutomaticStorageIsCompactWhileExportRemainsReadable() async throws {
        var value = envelope()
        value.createdAt = Date(timeIntervalSince1970: 1_000)
        _ = try await service.saveAutomaticBackupAsync(value)

        let storedData = try Data(
            contentsOf: temporaryDirectory.appendingPathComponent("latest.expenses-backup.json")
        )
        let exportData = try service.exportData(for: value)

        XCTAssertFalse(storedData.contains(0x0A))
        XCTAssertTrue(exportData.contains(0x0A))
        XCTAssertLessThan(storedData.count, exportData.count)
        XCTAssertEqual(try service.importedEnvelope(from: storedData), value)
    }

    private func envelope() -> AppBackupEnvelope {
        AppBackupEnvelope(
            createdAt: Date(timeIntervalSince1970: 900),
            updatedAt: Date(timeIntervalSince1970: 1_000),
            budgets: SeedData.defaultBudgets,
            settings: AppSettings(),
            selectedBudgetID: .ukraine
        )
    }
}
