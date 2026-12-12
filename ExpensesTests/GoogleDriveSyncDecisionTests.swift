import XCTest
@testable import Expenses

final class GoogleDriveSyncDecisionTests: XCTestCase {
    func testMissingRemoteUploadsOnlyWhenRequestedOrMeaningful() {
        XCTAssertEqual(BudgetStore.folderSyncDecision(localFingerprint: "empty", remoteFingerprint: nil,
                       lastSyncedFingerprint: nil, hasMeaningfulLocalContent: false), .noop)
        XCTAssertEqual(BudgetStore.folderSyncDecision(localFingerprint: "empty", remoteFingerprint: nil,
                       lastSyncedFingerprint: "previous", hasMeaningfulLocalContent: false), .upload)
        let local = envelope(updatedAt: Date(timeIntervalSince1970: 10), backedUpAt: .distantPast)

        XCTAssertEqual(
            BudgetStore.googleDriveSyncDecision(
                remoteBackup: nil,
                localBackup: local,
                lastSuccessfulBackupAt: nil,
                forceUploadIfRemoteMissing: false,
                hasMeaningfulLocalContent: false
            ),
            .noop
        )

        XCTAssertEqual(
            BudgetStore.googleDriveSyncDecision(
                remoteBackup: nil,
                localBackup: local,
                lastSuccessfulBackupAt: nil,
                forceUploadIfRemoteMissing: true,
                hasMeaningfulLocalContent: false
            ),
            .upload
        )
    }

    func testRemoteNewerDownloadsWhenLocalDidNotChangeAfterAnchor() {
        XCTAssertEqual(BudgetStore.folderSyncDecision(localFingerprint: "anchor", remoteFingerprint: "updated",
                       lastSyncedFingerprint: "anchor", hasMeaningfulLocalContent: true), .download)
        XCTAssertEqual(BudgetStore.folderSyncDecision(localFingerprint: "empty", remoteFingerprint: "updated",
                       lastSyncedFingerprint: nil, hasMeaningfulLocalContent: false), .download)
        let anchor = Date(timeIntervalSince1970: 10)
        let local = envelope(updatedAt: anchor, backedUpAt: anchor)
        var remote = envelope(updatedAt: Date(timeIntervalSince1970: 20), backedUpAt: anchor)
        remote.settings.theme = .light

        XCTAssertEqual(
            BudgetStore.googleDriveSyncDecision(
                remoteBackup: remote,
                localBackup: local,
                lastSuccessfulBackupAt: anchor,
                forceUploadIfRemoteMissing: false,
                hasMeaningfulLocalContent: true
            ),
            .download
        )
    }

    func testLocalNewerUploadsWhenRemoteDidNotChangeAfterAnchor() {
        // Deleting the last entry must upload the empty state, not resurrect the remote entry.
        XCTAssertEqual(BudgetStore.folderSyncDecision(localFingerprint: "empty", remoteFingerprint: "anchor",
                       lastSyncedFingerprint: "anchor", hasMeaningfulLocalContent: false), .upload)
        let anchor = Date(timeIntervalSince1970: 10)
        var local = envelope(updatedAt: Date(timeIntervalSince1970: 20), backedUpAt: anchor)
        local.settings.theme = .light
        let remote = envelope(updatedAt: anchor, backedUpAt: anchor)

        XCTAssertEqual(
            BudgetStore.googleDriveSyncDecision(
                remoteBackup: remote,
                localBackup: local,
                lastSuccessfulBackupAt: anchor,
                forceUploadIfRemoteMissing: false,
                hasMeaningfulLocalContent: true
            ),
            .upload
        )
    }

    func testDivergentChangesBecomeConflict() {
        XCTAssertEqual(BudgetStore.folderSyncDecision(localFingerprint: "empty", remoteFingerprint: "updated",
                       lastSyncedFingerprint: "anchor", hasMeaningfulLocalContent: false), .conflict)
        XCTAssertEqual(BudgetStore.folderSyncDecision(localFingerprint: "local", remoteFingerprint: "remote",
                       lastSyncedFingerprint: nil, hasMeaningfulLocalContent: true), .conflict)
        let anchor = Date(timeIntervalSince1970: 10)
        var local = envelope(updatedAt: Date(timeIntervalSince1970: 30), backedUpAt: anchor)
        local.settings.theme = .light
        var remote = envelope(updatedAt: Date(timeIntervalSince1970: 20), backedUpAt: anchor)
        remote.settings.language = .russian

        XCTAssertEqual(
            BudgetStore.googleDriveSyncDecision(
                remoteBackup: remote,
                localBackup: local,
                lastSuccessfulBackupAt: anchor,
                forceUploadIfRemoteMissing: false,
                hasMeaningfulLocalContent: true
            ),
            .conflict
        )
    }

    func testEqualTimestampWithDifferentContentIsConflict() {
        let timestamp = Date(timeIntervalSince1970: 10.25)
        let local = envelope(updatedAt: timestamp, backedUpAt: timestamp)
        var remote = local
        remote.settings.theme = .light

        XCTAssertEqual(
            BudgetStore.googleDriveSyncDecision(
                remoteBackup: remote,
                localBackup: local,
                lastSuccessfulBackupAt: timestamp,
                forceUploadIfRemoteMissing: false,
                hasMeaningfulLocalContent: true
            ),
            .conflict
        )
    }

    func testEnvelopeRoundTripPreservesFractionalTimestamp() throws {
        let expected = envelope(
            updatedAt: Date(timeIntervalSince1970: 1_234.567_891),
            backedUpAt: Date(timeIntervalSince1970: 1_230.123_456)
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let decoded = try decoder.decode(
            GoogleDriveBackupEnvelope.self,
            from: encoder.encode(expected)
        )

        XCTAssertEqual(decoded.updatedAt.timeIntervalSince1970, expected.updatedAt.timeIntervalSince1970, accuracy: 0.000_001)
        XCTAssertEqual(decoded.backedUpAt.timeIntervalSince1970, expected.backedUpAt.timeIntervalSince1970, accuracy: 0.000_001)
    }

    func testFingerprintAnchorChoosesRemoteChangeDespiteClockSkew() throws {
        let anchor = envelope(
            updatedAt: Date(timeIntervalSince1970: 100),
            backedUpAt: Date(timeIntervalSince1970: 100)
        )
        var localWithFastClock = anchor
        localWithFastClock.updatedAt = Date(timeIntervalSince1970: 10_000)
        var remoteChangeWithSlowClock = anchor
        remoteChangeWithSlowClock.updatedAt = Date(timeIntervalSince1970: 5)
        remoteChangeWithSlowClock.settings.annualWithdrawal = AnnualWithdrawal(limit: 260_000, withdrawn: 100_000)
        let fingerprint = try XCTUnwrap(BudgetStore.googleDriveStateFingerprint(anchor))

        XCTAssertEqual(
            BudgetStore.googleDriveSyncDecision(
                remoteBackup: remoteChangeWithSlowClock,
                localBackup: localWithFastClock,
                lastSuccessfulBackupAt: anchor.backedUpAt,
                forceUploadIfRemoteMissing: false,
                hasMeaningfulLocalContent: true,
                lastSyncedStateFingerprint: fingerprint
            ),
            .download
        )
    }

    func testSameStateWithDifferentTimestampsIsNoop() {
        XCTAssertEqual(BudgetStore.folderSyncDecision(localFingerprint: "same", remoteFingerprint: "same",
                       lastSyncedFingerprint: "previous", hasMeaningfulLocalContent: true), .noop)
        let local = envelope(
            updatedAt: Date(timeIntervalSince1970: 100),
            backedUpAt: Date(timeIntervalSince1970: 100)
        )
        var remote = local
        remote.updatedAt = Date(timeIntervalSince1970: 200)
        remote.backedUpAt = Date(timeIntervalSince1970: 201)

        XCTAssertEqual(
            BudgetStore.googleDriveSyncDecision(
                remoteBackup: remote,
                localBackup: local,
                lastSuccessfulBackupAt: local.backedUpAt,
                forceUploadIfRemoteMissing: false,
                hasMeaningfulLocalContent: true
            ),
            .noop
        )
    }

    func testMigrationOfPartialRemoteDoesNotCauseWriteBackOrMaskTheNextRemoteEdit() throws {
        let date = Date(timeIntervalSince1970: 100)
        var local = envelope(updatedAt: date, backedUpAt: date)
        var remote = local
        remote.budgets.removeAll { $0.id == .business }
        let remoteHash = try XCTUnwrap(BudgetStore.googleDriveStateFingerprint(remote))
        let localHash = try XCTUnwrap(BudgetStore.googleDriveStateFingerprint(local))
        let anchor = BudgetStore.syncAnchor(local: localHash, remote: remoteHash)

        func check(_ expected: BudgetStore.SyncDecision) throws {
            let l = try XCTUnwrap(BudgetStore.googleDriveStateFingerprint(local))
            let r = try XCTUnwrap(BudgetStore.googleDriveStateFingerprint(remote))
            XCTAssertEqual(BudgetStore.folderSyncDecision(localFingerprint: l, remoteFingerprint: r,
                           lastSyncedFingerprint: anchor, hasMeaningfulLocalContent: true), expected)
            XCTAssertEqual(BudgetStore.googleDriveSyncDecision(remoteBackup: remote, localBackup: local,
                           lastSuccessfulBackupAt: date, forceUploadIfRemoteMissing: false,
                           hasMeaningfulLocalContent: true, lastSyncedStateFingerprint: anchor), expected)
        }

        try check(.noop)
        remote.settings.theme = .light
        try check(.download)
        local.settings.language = .russian
        try check(.conflict)
        remote.settings.theme = .dark
        try check(.upload)
    }

    func testCachedRatesInExportedRemoteFileDoNotChangeSyncDecisions() throws {
        let baseline = envelope(updatedAt: Date(), backedUpAt: Date())
        var remote = baseline
        remote.budgets[0].exchangePanel?.quotes = [
            ExchangeQuote(title: "USD", sourceCurrency: .usd, targetCurrency: .uah, value: 41)
        ]
        remote.budgets[0].exchangePanel?.updatedAt = Date()
        var edited = baseline
        edited.settings.theme = .light
        let anchor = try XCTUnwrap(BudgetStore.googleDriveStateFingerprint(baseline))
        XCTAssertEqual(BudgetStore.googleDriveStateFingerprint(remote), anchor)
        XCTAssertEqual(BudgetStore.googleDriveSyncDecision(remoteBackup: remote, localBackup: edited,
                       lastSuccessfulBackupAt: baseline.backedUpAt, forceUploadIfRemoteMissing: false,
                       hasMeaningfulLocalContent: true, lastSyncedStateFingerprint: anchor), .upload)
    }

    func testFirstSyncKeepsImportedBudgetMetadataAndIgnoresClockSkew() {
        let empty = SeedData.defaultBudgets
        var imported = empty
        imported[0].baseCurrency = .eur
        XCTAssertFalse(BudgetStore.hasMeaningfulLocalContent(budgets: empty, settings: AppSettings()))
        XCTAssertTrue(BudgetStore.hasMeaningfulLocalContent(budgets: imported, settings: AppSettings()))
        let local = GoogleDriveBackupEnvelope(updatedAt: Date(), backedUpAt: .distantPast,
                                              budgets: imported, settings: AppSettings(), selectedBudgetID: .ukraine)
        var remote = local
        remote.updatedAt = .distantPast
        remote.settings.theme = .light
        XCTAssertEqual(BudgetStore.googleDriveSyncDecision(remoteBackup: remote, localBackup: local,
                       lastSuccessfulBackupAt: nil, forceUploadIfRemoteMissing: false,
                       hasMeaningfulLocalContent: true), .conflict)
        let fresh = GoogleDriveBackupEnvelope(updatedAt: .distantPast, backedUpAt: .distantPast,
                                              budgets: empty, settings: AppSettings(), selectedBudgetID: .ukraine)
        XCTAssertEqual(BudgetStore.googleDriveSyncDecision(remoteBackup: remote, localBackup: fresh,
                       lastSuccessfulBackupAt: nil, forceUploadIfRemoteMissing: false,
                       hasMeaningfulLocalContent: false), .download)
    }

    func testWithdrawalDateOnlyChangeIsSynchronized() throws {
        let anchor = envelope(
            updatedAt: Date(timeIntervalSince1970: 100),
            backedUpAt: Date(timeIntervalSince1970: 100)
        )
        var remote = anchor
        remote.settings.annualWithdrawal.updatedAt = Date(timeIntervalSince1970: 1_792_022_400)
        let localFingerprint = try XCTUnwrap(BudgetStore.googleDriveStateFingerprint(anchor))
        let remoteFingerprint = try XCTUnwrap(BudgetStore.googleDriveStateFingerprint(remote))

        XCTAssertNotEqual(localFingerprint, remoteFingerprint)
        XCTAssertEqual(BudgetStore.folderSyncDecision(
            localFingerprint: localFingerprint,
            remoteFingerprint: remoteFingerprint,
            lastSyncedFingerprint: localFingerprint,
            hasMeaningfulLocalContent: true
        ), .download)
    }

    func testSwitchingTabsDoesNotConflictWithRemoteBudgetEditIncludingLegacyAnchor() {
        var local = envelope(updatedAt: .distantPast, backedUpAt: .distantPast)
        local.settings.language = .russian
        for index in local.budgets.indices { local.budgets[index].sections = [] }
        local.selectedBudgetID = .poland
        var remote = local
        remote.selectedBudgetID = .ukraine
        XCTAssertEqual(BudgetStore.googleDriveStateFingerprint(local), BudgetStore.googleDriveStateFingerprint(remote))

        remote.settings.theme = .light
        // Previous release's hash for these budgets and settings when Business was selected.
        let legacyAnchor = "a8671518b949d3a41bf0de2e6f07ef98ac759cd755e8c348d1e333c2851ddb6c"
        XCTAssertEqual(BudgetStore.googleDriveSyncDecision(
            remoteBackup: remote, localBackup: local, lastSuccessfulBackupAt: nil,
            forceUploadIfRemoteMissing: false, hasMeaningfulLocalContent: true,
            lastSyncedStateFingerprint: legacyAnchor
        ), .download)
    }

    func testFolderFileChecksActualContentsAgainBeforeReplacing() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let date = Date(timeIntervalSince1970: 1_795_737_600)
        let original = AppBackupEnvelope(createdAt: date, updatedAt: date, budgets: SeedData.defaultBudgets,
                                         settings: AppSettings(), selectedBudgetID: .poland)
        try FolderSyncService.writeRecord(original, in: directory, expectedChangeTag: nil)
        let initial = try XCTUnwrap(FolderSyncService.readRecord(in: directory))
        var newer = original
        newer.settings.theme = .light
        try FolderSyncService.writeRecord(newer, in: directory, expectedChangeTag: initial.changeTag)
        XCTAssertThrowsError(try FolderSyncService.writeRecord(original, in: directory, expectedChangeTag: initial.changeTag)) {
            XCTAssertEqual($0 as? FolderSyncService.SyncError, .conflict)
        }
        let current = try XCTUnwrap(FolderSyncService.readRecord(in: directory))
        XCTAssertEqual(current.envelope, newer)

        let sibling = directory.appendingPathComponent("Expenses-sync (conflicting copy).json")
        try Data().write(to: sibling)
        XCTAssertThrowsError(try FolderSyncService.writeRecord(original, in: directory, expectedChangeTag: current.changeTag)) {
            XCTAssertEqual($0 as? FolderSyncService.SyncError, .conflictingFiles)
        }
        try FileManager.default.removeItem(at: sibling)
        XCTAssertEqual(try FolderSyncService.readRecord(in: directory)?.envelope, newer)
    }

    @MainActor
    func testSyncNeverReplacesAnExistingFileWithDifferentCapitalization() async throws {
        let fixture = try FolderSyncFixture()
        defer { fixture.cleanUp() }
        let alternate = fixture.folder.appendingPathComponent("expenses-sync.expenses-backup.json")
        let original = Data("other device".utf8)
        try original.write(to: alternate)
        fixture.store.setTheme(.light)
        await fixture.store.selectSyncFolder(fixture.folder)
        XCTAssertNotNil(fixture.store.folderSyncProblem)
        XCTAssertEqual(try Data(contentsOf: alternate), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.folder.path).count, 1)
        await fixture.store.disconnectSyncFolder()
    }

    func testReselectingSameFolderRetainsAnchorButChangingOrDisconnectingClearsIt() async throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        let first = base.appendingPathComponent("First", isDirectory: true)
        let second = base.appendingPathComponent("Second", isDirectory: true)
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: base)
        }
        let service = FolderSyncService(userDefaults: defaults)
        let chosen = try await service.selectFolder(first, generation: 1)
        XCTAssertEqual(chosen, "First")
        defaults.set("first-anchor", forKey: FolderSyncService.fingerprintKey)
        defaults.set(Date(), forKey: FolderSyncService.lastSyncDateKey)

        let same = try await service.selectFolder(first, generation: 2)
        XCTAssertEqual(same, "First")
        XCTAssertEqual(defaults.string(forKey: FolderSyncService.fingerprintKey), "first-anchor")
        XCTAssertNotNil(defaults.object(forKey: FolderSyncService.lastSyncDateKey))

        let switched = try await service.selectFolder(second, generation: 3)
        XCTAssertEqual(switched, "Second")
        XCTAssertNil(defaults.string(forKey: FolderSyncService.fingerprintKey))
        XCTAssertNil(defaults.object(forKey: FolderSyncService.lastSyncDateKey))
        defaults.set("second-anchor", forKey: FolderSyncService.fingerprintKey)
        await service.disconnect(generation: 4)
        XCTAssertNil(defaults.string(forKey: FolderSyncService.fingerprintKey))
        XCTAssertNil(defaults.string(forKey: FolderSyncService.folderNameKey))
    }

    @MainActor
    func testExplicitFolderRestorePreservesEditMadeWhileProviderReads() async throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        let folder = base.appendingPathComponent("Synced", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: base)
        }
        let selection = FolderSyncService(userDefaults: defaults)
        _ = try await selection.selectFolder(folder, generation: 1)
        let remote = AppBackupEnvelope(updatedAt: Date(), budgets: SeedData.defaultBudgets,
                                       settings: AppSettings(language: .english), selectedBudgetID: .poland)
        try JSONEncoder().encode(remote).write(to: folder.appendingPathComponent("Expenses-sync.expenses-backup.json"))
        let started = expectation(description: "Reading the folder")
        let resume = DispatchSemaphore(value: 0)
        let service = FolderSyncService(userDefaults: defaults) {
            PausedReadCoordinator {
                started.fulfill()
                _ = resume.wait(timeout: .now() + 5)
            }
        }
        let store = BudgetStore(persistence: BudgetPersistence(storageURL: base.appendingPathComponent("budgets.json")),
                                folderSyncService: service, localBackupService: LocalBackupService(
                                    directoryURL: base.appendingPathComponent("Backups")
                                ), userDefaults: defaults)
        let restore = Task { await store.useFolderBackup() }
        await fulfillment(of: [started], timeout: 3)
        store.setTheme(.light)
        resume.signal()
        await restore.value
        XCTAssertEqual(store.settings.theme, .light)
        XCTAssertEqual(store.language, .english)
        XCTAssertNotNil(store.alertState)
        await store.disconnectSyncFolder()
    }

    func testExportedBackupWithNestedDatesCanBeUsedAsFolderSyncFile() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let payday = Date(timeIntervalSince1970: 1_795_737_600)
        var budgets = SeedData.defaultBudgets
        budgets[0].payday = payday
        var settings = AppSettings()
        settings.annualWithdrawal.updatedAt = payday
        let original = AppBackupEnvelope(createdAt: payday, updatedAt: payday, budgets: budgets, settings: settings, selectedBudgetID: .ukraine)
        let data = try LocalBackupService(directoryURL: directory).exportData(for: original)
        try data.write(to: directory.appendingPathComponent("Expenses-sync.expenses-backup.json"))
        XCTAssertEqual(try FolderSyncService.readRecord(in: directory)?.envelope, original)
    }

    @MainActor
    func testPartialFolderRestoreKeepsMissingCompanyAndItsSettings() async throws {
        let fixture = try FolderSyncFixture()
        defer { fixture.cleanUp() }
        let store = fixture.store
        let section = try XCTUnwrap(store.budget(for: .business).sections.first { $0.kind == .expense })
        XCTAssertTrue(store.upsertEntry(budgetID: .business, sectionID: section.id, entryID: nil,
                                       name: "Income tax", amount: 25, currency: .pln))
        store.setSection(section.id, hidden: true, in: .business)
        XCTAssertTrue(store.updateAnnualWithdrawal(AnnualWithdrawal(withdrawn: 300)))
        await store.selectSyncFolder(fixture.folder)

        var partial = try fixture.read()
        partial.budgets.removeAll { $0.id == .business }
        partial.settings = AppSettings(theme: .light)
        try fixture.write(partial)
        await store.retryFolderSync()

        XCTAssertEqual(store.settings.theme, .light)
        XCTAssertEqual(store.settings.annualWithdrawal.withdrawn, 300)
        XCTAssertTrue(store.isSectionHidden(section.id, in: .business))
        XCTAssertEqual(store.metrics(for: .business).totalExpenses, 25)
        await store.retryFolderSync()
        XCTAssertFalse(store.hasFolderSyncConflict)
        XCTAssertEqual(try fixture.read(), partial)
        await store.disconnectSyncFolder()
    }

    @MainActor
    func testGrowingPartialFolderRestoreTrimsUnusedLocalDefaultsToCategoryLimit() async throws {
        let fixture = try FolderSyncFixture()
        defer { fixture.cleanUp() }
        let store = fixture.store
        var ukraine = try XCTUnwrap(SeedData.defaultBudgets.first { $0.id == .ukraine })
        let template = try XCTUnwrap(ukraine.sections.first)
        ukraine.sections = (0..<BudgetContentLimits.maximumSectionCount).map { index in
            var section = template
            section.id = UUID()
            section.title = "Category \(index)"
            return section
        }
        var partialUkraine = ukraine
        partialUkraine.sections.removeLast()
        var backup = AppBackupEnvelope(updatedAt: Date(), budgets: [partialUkraine], settings: AppSettings(),
                                       selectedBudgetID: .ukraine)
        try fixture.write(backup)

        await store.selectSyncFolder(fixture.folder)
        XCTAssertEqual(store.budget(for: .ukraine).sections, partialUkraine.sections)
        XCTAssertEqual(store.budget(for: .poland).sections.count, 1)

        backup.budgets = [ukraine]
        try fixture.write(backup)
        await store.retryFolderSync()

        XCTAssertEqual(store.budget(for: .ukraine).sections, ukraine.sections)
        XCTAssertTrue(store.budget(for: .poland).sections.isEmpty)
        XCTAssertTrue(store.budget(for: .business).sections.isEmpty)
        XCTAssertNil(store.folderSyncProblem)
        XCTAssertNotNil(store.lastFolderSyncAt)
        await store.disconnectSyncFolder()
    }

    @MainActor
    func testStaleFolderConfirmationDoesNotReplaceNewerFile() async throws {
        let fixture = try FolderSyncFixture()
        defer { fixture.cleanUp() }
        let store = fixture.store
        store.setTheme(.light)
        await store.selectSyncFolder(fixture.folder)
        store.setTheme(.system)
        var remote = try fixture.read()
        remote.settings.annualWithdrawal.withdrawn = 100
        try fixture.write(remote)
        await store.retryFolderSync()
        let displayedConflict = try XCTUnwrap(store.folderConflict)

        remote.settings.annualWithdrawal.withdrawn = 200
        try fixture.write(remote)
        await store.keepLocalDataInFolder(confirmedConflict: displayedConflict)

        XCTAssertEqual(try fixture.read(), remote)
        XCTAssertEqual(store.settings.annualWithdrawal.withdrawn, 0)
        XCTAssertNotNil(store.folderSyncProblem)
        await store.retryFolderSync()
        XCTAssertNotNil(store.folderConflict)
        await store.disconnectSyncFolder()
    }

    private func envelope(updatedAt: Date, backedUpAt: Date) -> GoogleDriveBackupEnvelope {
        GoogleDriveBackupEnvelope(
            updatedAt: updatedAt,
            backedUpAt: backedUpAt,
            budgets: SeedData.defaultBudgets,
            settings: AppSettings(),
            selectedBudgetID: .ukraine
        )
    }
}

private struct FolderSyncFixture {
    let base: URL
    let folder: URL
    let name: String
    let defaults: UserDefaults
    let store: BudgetStore
    var file: URL { folder.appendingPathComponent("Expenses-sync.expenses-backup.json") }

    @MainActor
    init() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        self.name = name
        self.defaults = defaults
        base = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        folder = base.appendingPathComponent("Cloud", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        store = BudgetStore(
            persistence: BudgetPersistence(storageURL: base.appendingPathComponent("budgets.json")),
            folderSyncService: FolderSyncService(userDefaults: defaults) { DirectFolderCoordinator() },
            localBackupService: LocalBackupService(directoryURL: base.appendingPathComponent("Backups")),
            userDefaults: defaults
        )
    }

    func cleanUp() {
        defaults.removePersistentDomain(forName: name)
        try? FileManager.default.removeItem(at: base)
    }

    func read() throws -> AppBackupEnvelope {
        try LocalBackupService.makeBackupDecoder().decode(AppBackupEnvelope.self, from: Data(contentsOf: file))
    }

    func write(_ envelope: AppBackupEnvelope) throws {
        try JSONEncoder().encode(envelope).write(to: file, options: .atomic)
    }
}

private final class DirectFolderCoordinator: NSFileCoordinator {
    override func coordinate(readingItemAt url: URL, options: NSFileCoordinator.ReadingOptions,
                             error outError: NSErrorPointer, byAccessor reader: (URL) -> Void) {
        reader(url)
    }

    override func coordinate(writingItemAt url: URL, options: NSFileCoordinator.WritingOptions,
                             error outError: NSErrorPointer, byAccessor writer: (URL) -> Void) {
        writer(url)
    }
}

private final class PausedReadCoordinator: NSFileCoordinator {
    private var beforeFirstRead: (() -> Void)?

    init(beforeFirstRead: @escaping () -> Void) {
        self.beforeFirstRead = beforeFirstRead
        super.init(filePresenter: nil)
    }

    override func coordinate(readingItemAt url: URL, options: NSFileCoordinator.ReadingOptions,
                             error outError: NSErrorPointer, byAccessor reader: (URL) -> Void) {
        beforeFirstRead?()
        beforeFirstRead = nil
        reader(url)
    }
}
