import XCTest
@testable import Expenses

@MainActor
final class FileTransferTests: XCTestCase {
    private let domain = UUID().uuidString
    private lazy var defaults = UserDefaults(suiteName: domain)!
    private lazy var root = FileManager.default.temporaryDirectory.appendingPathComponent(domain)
    private lazy var ledger = root.appendingPathComponent("budgets.json")
    private lazy var file = root.appendingPathComponent("Transfer.json")
    private lazy var backups = LocalBackupService(directoryURL: root.appendingPathComponent("Backups"))

    private func open() async -> BudgetStore {
        let directory = root
        let name = domain
        addTeardownBlock {
            UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: directory)
        }
        let store = await BudgetStore.open(persistence: BudgetPersistence(storageURL: ledger),
                                           localBackupService: backups, userDefaults: defaults)
        await store.flushPendingBackup()
        return store
    }

    private func preview(_ store: BudgetStore, _ source: AppBackupEnvelope) async throws -> AppBackupEnvelope {
        try JSONEncoder().encode(source).write(to: file, options: .atomic)
        let result = await store.importedBackup(at: file)
        return try XCTUnwrap(result)
    }

    private func exported(_ store: BudgetStore) async throws -> AppBackupEnvelope {
        let data = await store.exportBackupDataAsync()
        return try backups.importedEnvelope(from: XCTUnwrap(data))
    }

    private func waitForResult(_ store: BudgetStore) async throws {
        for _ in 0..<300 {
            if store.alertState != nil { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("No result from backup operation")
    }

    private func confirm(_ store: BudgetStore, _ value: AppBackupEnvelope, revision: UInt64? = nil,
                         succeeds: Bool = true) async throws {
        store.alertState = nil
        store.restoreImportedBackup(value, expectedRevision: revision ?? store.contentRevision)
        try await waitForResult(store)
        if succeeds {
            checkAlert(store, "fileImportedTitle", "fileImportedMessage")
            await store.flushPendingBackup()
        }
    }

    func testOlderDriveFileCaptureDatesAndDefaultsAreImportOnly() async throws {
        let store = await open()
        let original = try StoreObservation(store, defaults, ledger)
        // Historical exports used Unix seconds at the root and ISO dates in nested fields.
        let data = Data("""
        {
          "schemaVersion":1,"updatedAt":1728123456.789123,"backedUpAt":1728123400.123456,
          "selectedBudgetID":"poland","settings":{"theme":"light","annualWithdrawal":{
            "limit":45000,"withdrawn":325.78,"updatedAt":"2024-01-01T00:00:00Z"}},
          "budgets":[{"id":"poland","title":"Home","subtitle":"","flag":"","summaryMode":"balance",
            "baseCurrency":"PLN","payday":"2024-01-01T00:00:00Z","sections":[]}]
        }
        """.utf8)
        let full = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for absent in [[], ["schemaVersion"], ["backedUpAt"], ["schemaVersion", "backedUpAt"]] {
            let object = full.filter { !absent.contains($0.key) }
            let bytes = try JSONSerialization.data(withJSONObject: object)
            try bytes.write(to: file)
            let read = await store.importedBackup(at: file)
            let imported = try XCTUnwrap(read)
            XCTAssertEqual(imported.schemaVersion, 1)
            XCTAssertEqual(imported.updatedAt, Date(timeIntervalSince1970: 1_728_123_456.789_123))
            let capture = Date(timeIntervalSince1970: 1_728_123_400.123_456)
            XCTAssertEqual(imported.createdAt, absent.contains("backedUpAt") ? imported.updatedAt : capture)
            let date = Date(timeIntervalSince1970: 1_704_067_200)
            XCTAssertEqual(imported.budgets.first?.payday, date)
            XCTAssertEqual(imported.settings.annualWithdrawal.updatedAt, date)
            XCTAssertEqual(imported.settings.annualWithdrawal.withdrawn, 325.78)
            XCTAssertEqual(imported.selectedBudgetID, .poland)
            XCTAssertEqual(try backups.importedEnvelope(from: bytes), imported)
            XCTAssertEqual(try Data(contentsOf: file), bytes)
            XCTAssertEqual(try StoreObservation(store, defaults, ledger), original)
            let url = try backups.createSnapshot(imported, label: "manual")
            try bytes.write(to: url, options: .atomic)
            do {
                _ = try backups.loadSnapshot(id: url.lastPathComponent)
                XCTFail("Local history must require a current envelope")
            } catch LocalBackupService.BackupError.invalidContents {}
        }
    }

    func testPartialThenFullImportRequiresFreshConfirmationAndPreservesOmittedBusiness() async throws {
        let store = await open()
        let section = try XCTUnwrap(store.budget(for: .business).sections.first { $0.kind == .expense })
        XCTAssertTrue(store.upsertEntry(budgetID: .business, sectionID: section.id, entryID: nil,
                                       name: "Income tax", amount: 25.75, currency: .pln))
        store.setSection(section.id, hidden: true, in: .business)
        store.setSystemBlock(.exchangeRates, hidden: true, in: .business)
        let withdrawal = AnnualWithdrawal(limit: 500, withdrawn: 300, updatedAt: Date(timeIntervalSince1970: 1_704_067_200))
        XCTAssertTrue(store.updateAnnualWithdrawal(withdrawal))
        let local = store.budget(for: .business)
        let tracker = store.settings.annualWithdrawal
        await store.flushPendingBackup()

        var value = AppBackupEnvelope(updatedAt: Date(), budgets: Array(store.budgets.prefix(2)),
                                      settings: AppSettings(theme: .light), selectedBudgetID: .poland)
        value.budgets[1].sections[0].items = [BudgetEntry(name: "New", amount: 67.23, currency: .pln)]
        value.settings.hiddenSectionIDsByBudget["poland"] = [section.id, value.budgets[1].sections[0].id]
        let partial = try await preview(store, value)
        let bytes = try Data(contentsOf: file)
        try await confirm(store, partial)
        XCTAssertEqual(try Data(contentsOf: file), bytes)

        let reopened = await open()
        for current in [store, reopened] {
            XCTAssertEqual(current.settings.theme, .light)
            XCTAssertEqual(current.selectedBudgetID, .poland)
            XCTAssertEqual(current.settings.annualWithdrawal, tracker)
            XCTAssertEqual(current.budget(for: .business), local)
            XCTAssertTrue(current.isSectionHidden(section.id, in: .business))
            XCTAssertTrue(current.isSystemBlockHidden(.exchangeRates, in: .business))
            XCTAssertEqual(current.settings.hiddenSectionIDsByBudget["poland"], [value.budgets[1].sections[0].id])
            XCTAssertEqual(current.metrics(for: .business).totalExpenses, 25.75)
            XCTAssertEqual(current.metrics(for: .poland).totalIncome, 67.23)
            let copy = try await exported(current)
            XCTAssertEqual(copy.budgets, current.budgets)
            XCTAssertEqual(copy.settings, current.settings)
            XCTAssertEqual(copy.selectedBudgetID, .poland)
        }

        var company = local
        let expense = try XCTUnwrap(company.sections.firstIndex { $0.id == section.id })
        company.sections[expense].items[0].amount = 32.45
        value.budgets.append(company)
        let revision = reopened.contentRevision
        let full = try await preview(reopened, value)
        XCTAssertEqual(reopened.budget(for: .business), local)
        XCTAssertTrue(reopened.updateAnnualWithdrawal(.init(withdrawn: 400)))
        await reopened.flushPendingBackup()
        let newer = try StoreObservation(reopened, defaults, ledger)
        try await confirm(reopened, full, revision: revision, succeeds: false)
        checkAlert(reopened, "localRestoreChangedTitle", "localRestoreChangedMessage")
        XCTAssertEqual(try StoreObservation(reopened, defaults, ledger), newer)
        let retry = try await preview(reopened, value)
        try await confirm(reopened, retry)
        let complete = await open()
        XCTAssertEqual(complete.metrics(for: .business).totalExpenses, 32.45)
        XCTAssertEqual(complete.settings.annualWithdrawal, value.settings.annualWithdrawal)
        XCTAssertFalse(complete.isSectionHidden(section.id, in: .business))
        XCTAssertFalse(complete.isSystemBlockHidden(.exchangeRates, in: .business))
        let safety = try backups.availableSnapshots().filter { $0.label == "before-file-import" }
        XCTAssertEqual(safety.count, 2)
        XCTAssertTrue(try safety.map { try backups.loadSnapshot(id: $0.id) }.contains {
            $0.settings == newer.settings && $0.budgets == newer.budgets
        })
    }
}

extension FileTransferTests {
    func testPreviouslySelectedFolderStaysUntouchedThroughLocalOperationsAndRestart() async throws {
        let initial = await open()
        let folder = root.appendingPathComponent("Cloud", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let remote = folder.appendingPathComponent("Expenses-sync.expenses-backup.json")
        var value = try await exported(initial)
        value.settings.annualWithdrawal.withdrawn = 700
        let bytes = try JSONEncoder().encode(value)
        try bytes.write(to: remote)
        let bookmark = try folder.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        let keys: [String: Any] = [
            "syncFolderName": "Cloud", "syncFolderBookmark": bookmark,
            "folderSyncLastSyncedStateFingerprint": "previous", "pendingFolderSync": true,
            "folderSyncOmittedBudgets": ["business"], "folderSyncLastCompletedAt": Date(timeIntervalSince1970: 1234),
            "googleDriveAccount": "previous"
        ]
        for (key, previous) in keys { defaults.set(previous, forKey: key) }
        let attributes = try FileManager.default.attributesOfItem(atPath: remote.path)
        func unchanged() throws {
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [remote.lastPathComponent])
            XCTAssertEqual(try Data(contentsOf: remote), bytes)
            let current = try FileManager.default.attributesOfItem(atPath: remote.path)
            for key in [FileAttributeKey.modificationDate, .systemFileNumber] {
                XCTAssertEqual(current[key] as? NSObject, attributes[key] as? NSObject)
            }
            for (key, previous) in keys {
                XCTAssertEqual(defaults.object(forKey: key) as? NSObject, previous as? NSObject, key)
            }
            XCTAssertNil(defaults.object(forKey: "googleDriveLastBackupAt"))
            XCTAssertNil(defaults.object(forKey: "googleDriveLastSyncedStateFingerprint"))
        }
        let store = await open()
        await store.handleAppActivation()
        XCTAssertNil(store.alertState)
        XCTAssertEqual(store.settings.annualWithdrawal.withdrawn, 0)
        try unchanged()
        XCTAssertTrue(store.updateAnnualWithdrawal(.init(withdrawn: 222)))
        await store.flushPendingBackup()
        store.createLocalBackup()
        try await waitForResult(store)
        checkAlert(store, "backupCreatedTitle", "backupCreatedMessage")
        let manual = try XCTUnwrap(backups.availableSnapshots().first { $0.label == "manual" })
        try unchanged()
        value.settings.annualWithdrawal.withdrawn = 333
        let imported = try await preview(store, value)
        try await confirm(store, imported)
        XCTAssertEqual(store.settings.annualWithdrawal.withdrawn, 333)
        try unchanged()
        store.alertState = nil
        let source = await store.previewLocalBackup(snapshotID: manual.id)
        store.restoreLocalBackup(snapshotID: manual.id, expectedRevision: store.contentRevision,
                                 confirmed: try XCTUnwrap(source))
        try await waitForResult(store)
        checkAlert(store, "localDataRestoredTitle", "localDataRestoredMessage")
        await store.flushPendingBackup()
        let reopened = await open()
        await reopened.handleAppActivation()
        XCTAssertEqual(reopened.settings.annualWithdrawal.withdrawn, 222)
        XCTAssertNil(reopened.alertState)
        try unchanged()
    }

    func testJSONTransferAcrossStoresKeepsPreciseQuotesAndOnlyFillsMissingPanels() async throws {
        let target = await open()
        let name = UUID().uuidString
        let other = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { other.removePersistentDomain(forName: name) }
        let sourceDB = BudgetPersistence(storageURL: root.appendingPathComponent("other.json"))
        var incoming = target.budgets
        let date = Date(timeIntervalSince1970: 1_704_067_200)
        let precise = Date(timeIntervalSinceReferenceDate: 750_000_000.0.nextUp)
        incoming[0].payday = date
        incoming[0].sections[0].items = [BudgetEntry(name: "Fee", amount: 1234.56, currency: .uah)]
        incoming[0].exchangePanel?.quotes = [
            ExchangeQuote(title: "USD", sourceCurrency: .usd, targetCurrency: .uah, value: 40.1234, fetchedAt: precise)
        ]
        incoming[0].exchangePanel?.updatedAt = precise
        try sourceDB.saveBudgets(incoming)
        let copies = LocalBackupService(directoryURL: root.appendingPathComponent("Other"))
        let source = await BudgetStore.open(persistence: sourceDB, localBackupService: copies, userDefaults: other)
        source.selectBudget(.business)
        source.setTheme(.light)
        source.moveTabs(fromOffsets: [2], toOffset: 0)
        XCTAssertTrue(source.updateAnnualWithdrawal(.init(limit: 9876.54, withdrawn: 314.15, updatedAt: date)))
        await source.flushPendingBackup()
        let sourceData = await source.exportBackupDataAsync()
        let bytes = try XCTUnwrap(sourceData)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(json["schemaVersion"] as? Int, 1)
        XCTAssertNotNil(json["createdAt"])
        XCTAssertNil(json["backedUpAt"])
        try bytes.write(to: file)
        let before = try StoreObservation(target, defaults, ledger)
        let read = await target.importedBackup(at: file)
        let value = try XCTUnwrap(read)
        XCTAssertEqual(try StoreObservation(target, defaults, ledger), before)
        XCTAssertEqual(value.budgets, source.budgets)
        XCTAssertEqual(value.budgets[0].exchangePanel?.quotes.first?.fetchedAt, precise)
        XCTAssertEqual(value.budgets[0].payday, date)
        XCTAssertEqual(value.settings, source.settings)
        XCTAssertEqual(value.selectedBudgetID, .business)
        try await confirm(target, value)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        let reopened = await open()
        XCTAssertEqual(reopened.metrics(for: .ukraine).totalIncome, 1234.56)
        XCTAssertEqual(reopened.settings.annualWithdrawal.withdrawn, 314.15)
        let copy = try await exported(reopened)
        XCTAssertEqual(copy.budgets, source.budgets)
        XCTAssertEqual(copy.settings, source.settings)
        XCTAssertEqual(copy.selectedBudgetID, .business)

        var older = value
        older.budgets[0].exchangePanel = nil
        let missing = try await preview(reopened, older)
        try await confirm(reopened, missing)
        XCTAssertEqual(reopened.budget(for: .ukraine).exchangePanel, value.budgets[0].exchangePanel)
        older.budgets[0].exchangePanel = value.budgets[0].exchangePanel
        older.budgets[0].exchangePanel?.quotes[0].value = 42.12
        let changed = try await preview(reopened, older)
        try await confirm(reopened, changed)
        let again = await open()
        XCTAssertEqual(again.budget(for: .ukraine).exchangePanel?.quotes.first?.value, 42.12)
    }
}

extension FileTransferTests {
    func testInvalidFilesLeaveStateAndSourceUnchangedAndAllowValidRetry() async throws {
        let store = await open()
        let valid = try await exported(store)
        let bytes = try JSONEncoder().encode(valid)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        func changed(_ edits: [String: Any]) throws -> Data {
            try JSONSerialization.data(withJSONObject: json.merging(edits) { _, value in value })
        }
        let ui = UIStrings(language: store.language)
        let invalid = ui.text("backupInvalidContents")
        var duplicate = valid
        duplicate.budgets[1].id = .ukraine
        var inconsistent = valid
        inconsistent.budgets[2].sections[0].items = [
            BudgetEntry(name: "Pay", amount: 91, currency: .pln, grossAmount: 100, taxPercent: 10,
                        taxAmount: 10, taxMode: .polishSalary)
        ]
        let files: [(Data?, String)] = [
            (nil, ui.text("fileMissing")),
            (Data("{".utf8), invalid),
            (try changed(["schemaVersion": 0]), ui.text("backupUnsupportedVersion", "0")),
            (try changed(["schemaVersion": 2]), ui.text("backupUnsupportedVersion", "2")),
            (try changed(["createdAt": NSNull(), "backedUpAt": 1_715_432_100]), invalid),
            (try changed(["createdAtSeconds": "broken", "backedUpAt": 1_715_432_100]), invalid),
            (try changed(["schemaVersion": NSNull(), "backedUpAt": 1_715_432_100]), invalid),
            (try JSONEncoder().encode(duplicate), invalid),
            (try JSONEncoder().encode(inconsistent), invalid),
            (Data(repeating: 32, count: LocalBackupService.maximumBackupSize + 1), ui.text("backupFileTooLarge"))
        ]
        let before = try StoreObservation(store, defaults, ledger)
        let history = try backups.availableSnapshots()
        for (index, item) in files.enumerated() {
            let (data, error) = item
            try data?.write(to: file)
            store.alertState = nil
            let rejected = await store.importedBackup(at: file)
            XCTAssertNil(rejected, "Case \(index)")
            XCTAssertEqual(store.alertState?.title, ui.text("readBackupFileFailed"))
            XCTAssertEqual(store.alertState?.message, error, "Case \(index)")
            if let data { XCTAssertEqual(try Data(contentsOf: file), data) }
            XCTAssertEqual(try StoreObservation(store, defaults, ledger), before)
            XCTAssertEqual(try backups.availableSnapshots(), history)
            store.alertState = nil
            try bytes.write(to: file)
            let retry = await store.importedBackup(at: file)
            XCTAssertEqual(retry, valid)
            XCTAssertNil(store.alertState)
        }
    }

    func testPartialImportRequiresReadableSourcesAndCompleteFileRepairsRecovery() async throws {
        let initial = await open()
        XCTAssertTrue(initial.updateAnnualWithdrawal(.init(withdrawn: 222)))
        await initial.flushPendingBackup()
        var complete = try await exported(initial)
        complete.selectedBudgetID = .poland
        complete.budgets[1].sections[0].items = [BudgetEntry(name: "Salary", amount: 345, currency: .pln)]
        var partial = complete
        partial.budgets.removeAll { $0.id == .business }
        let damaged = Data("damaged".utf8)
        for missingLedger in [true, false] {
            if missingLedger { try FileManager.default.removeItem(at: ledger) }
            else { defaults.set(damaged, forKey: "appSettings") }
            let store = await open()
            XCTAssertFalse(store.canEdit)
            let saved = defaults.data(forKey: "appSettings")
            let previous = missingLedger ? nil : try Data(contentsOf: ledger)
            let visible = store.budgets
            let settings = store.settings
            let history = try backups.availableSnapshots()
            let latest = try await backups.loadLatestAvailableBackupAsync()
            store.alertState = nil
            let export = await store.exportBackupDataAsync()
            XCTAssertNil(export)
            let prefix = missingLedger ? "data" : "settings"
            checkAlert(store, prefix + "RecoveryRequiredTitle", prefix + "RecoveryRequiredMessage")
            let incomplete = try await preview(store, partial)
            try await confirm(store, incomplete, succeeds: false)
            checkAlert(store, "importBackupFailed", "backupInvalidContents")
            XCTAssertFalse(store.canEdit)
            XCTAssertEqual(store.budgets, visible)
            XCTAssertEqual(store.settings, settings)
            XCTAssertEqual(defaults.data(forKey: "appSettings"), saved)
            if let previous { XCTAssertEqual(try Data(contentsOf: ledger), previous) }
            else { XCTAssertFalse(FileManager.default.fileExists(atPath: ledger.path)) }
            XCTAssertEqual(try backups.availableSnapshots(), history)
            let untouched = try await backups.loadLatestAvailableBackupAsync()
            XCTAssertEqual(untouched, latest)
            let retry = try await preview(store, complete)
            try await confirm(store, retry)
            let reopened = await open()
            XCTAssertTrue(reopened.canEdit)
            XCTAssertEqual(reopened.metrics(for: .poland).totalIncome, 345)
            XCTAssertEqual(reopened.settings.annualWithdrawal.withdrawn, 222)
            XCTAssertEqual(reopened.selectedBudgetID, .poland)
            if missingLedger {
                XCTAssertFalse(try backups.availableSnapshots().contains { $0.label == "before-file-import" })
            } else {
                XCTAssertEqual(defaults.data(forKey: "appSettingsBeforeRecovery"), damaged)
            }
        }
    }

    func testFailedPartialImportRetainsBothSourcesAndRetriesAfterRestart() async throws {
        let initial = await open()
        XCTAssertTrue(initial.updateAnnualWithdrawal(.init(withdrawn: 88.75)))
        let section = try XCTUnwrap(initial.budget(for: .business).sections.first { $0.kind == .expense })
        XCTAssertTrue(initial.upsertEntry(budgetID: .business, sectionID: section.id, entryID: nil,
                                         name: "VAT", amount: 23, currency: .pln))
        await initial.flushPendingBackup()
        for (index, step) in [BudgetPersistence.RestoreStep.journal, .replacement].enumerated() {
            let storage = BudgetPersistence(storageURL: ledger) { current in
                if current == step { throw BudgetPersistence.StorageError.storageUnavailable }
            }
            let store = await BudgetStore.open(persistence: storage, localBackupService: backups, userDefaults: defaults)
            await store.flushPendingBackup()
            let amount = Double(60 + index)
            var value = try await exported(store)
            value.budgets.removeAll { $0.id == .business }
            value.budgets[1].sections[0].items = [BudgetEntry(name: "Fee", amount: amount, currency: .pln)]
            value.settings.annualWithdrawal = AnnualWithdrawal()
            value.selectedBudgetID = .poland
            let partial = try await preview(store, value)
            let source = try Data(contentsOf: file)
            let before = try StoreObservation(store, defaults, ledger)
            let latest = try await backups.loadLatestAvailableBackupAsync()
            try await confirm(store, partial, succeeds: false)
            checkAlert(store, "saveFailedTitle", "storageUnavailable")
            XCTAssertEqual(try StoreObservation(store, defaults, ledger), before)
            XCTAssertEqual(try Data(contentsOf: file), source)
            XCTAssertFalse(FileManager.default.fileExists(atPath: ledger.appendingPathExtension("restore").path))
            let unchanged = try await backups.loadLatestAvailableBackupAsync()
            XCTAssertEqual(unchanged, latest)
            let safety = try backups.availableSnapshots().filter { $0.label == "before-file-import" }
            XCTAssertTrue(try safety.map { try backups.loadSnapshot(id: $0.id) }.contains {
                $0.budgets == before.budgets && $0.settings == before.settings
            })

            let retry = await open()
            let read = await retry.importedBackup(at: file)
            try await confirm(retry, XCTUnwrap(read))
            let reopened = await open()
            XCTAssertEqual(reopened.metrics(for: .poland).totalIncome, amount)
            XCTAssertEqual(reopened.metrics(for: .business).totalExpenses, 23)
            XCTAssertEqual(reopened.settings.annualWithdrawal.withdrawn, 88.75)
            XCTAssertEqual(reopened.selectedBudgetID, .poland)
            XCTAssertEqual(try Data(contentsOf: file), source)
        }
    }

    private func categories(_ count: Int, in store: BudgetStore) -> AppBackupEnvelope {
        var budget = store.budget(for: .ukraine)
        let template = budget.sections[0]
        budget.sections = (0..<count).map { index in
            var category = template
            category.id = UUID()
            category.title = "Category \(index)"
            return category
        }
        return AppBackupEnvelope(updatedAt: Date(), budgets: [budget], settings: AppSettings(), selectedBudgetID: .ukraine)
    }

    func testGrowingPartialImportTrimsOnlyUnusedDefaultCategories() async throws {
        let store = await open()
        let limit = BudgetContentLimits.maximumSectionCount
        for slots in [1, 0] {
            let value = categories(limit - slots, in: store)
            let read = try await preview(store, value)
            try await confirm(store, read)
            XCTAssertEqual(store.budget(for: .ukraine), value.budgets[0])
            XCTAssertEqual(store.budget(for: .poland).sections.count, slots)
            XCTAssertTrue(store.budget(for: .business).sections.isEmpty)
        }
        let reopened = await open()
        XCTAssertEqual(reopened.budget(for: .ukraine).sections.count, limit)
        XCTAssertTrue(reopened.budget(for: .poland).sections.isEmpty)
        XCTAssertTrue(reopened.budget(for: .business).sections.isEmpty)
    }

    func testPartialMergeRejectsCrossTabCollisionOrExcessCategoriesWithoutTrimmingUserData() async throws {
        let store = await open()
        let business = store.budget(for: .business)
        let expense = try XCTUnwrap(business.sections.first { $0.kind == .expense })
        XCTAssertTrue(store.upsertEntry(budgetID: .business, sectionID: expense.id, entryID: nil,
                                       name: "Taxes", amount: 67.34, currency: .pln))
        await store.flushPendingBackup()
        let retained = store.budget(for: .business)
        let limit = BudgetContentLimits.maximumSectionCount
        for additional in [-1, 0, 1] {
            var value = categories(limit + additional - retained.sections.count, in: store)
            var poland = store.budget(for: .poland)
            poland.sections = []
            value.budgets.append(poland)
            func reject(_ invalid: AppBackupEnvelope) async throws {
                let read = try await preview(store, invalid)
                let before = try StoreObservation(store, defaults, ledger)
                let history = try backups.availableSnapshots()
                try await confirm(store, read, succeeds: false)
                checkAlert(store, "importBackupFailed", "backupInvalidContents")
                XCTAssertEqual(try StoreObservation(store, defaults, ledger), before)
                XCTAssertEqual(try backups.availableSnapshots(), history)
                XCTAssertFalse(FileManager.default.fileExists(atPath: ledger.appendingPathExtension("restore").path))
            }
            if additional == 0 {
                var collision = value
                collision.budgets[0].sections[0].id = expense.id
                try await reject(collision)
            }
            if additional == 1 {
                try await reject(value)
                value.budgets[0].sections.removeLast()
            }
            let valid = try await preview(store, value)
            try await confirm(store, valid)
            let reopened = await open()
            XCTAssertEqual(reopened.metrics(for: .business).totalExpenses, 67.34)
            XCTAssertEqual(reopened.budget(for: .business), retained)
            let copy = try await exported(reopened)
            XCTAssertEqual(copy.budgets, value.budgets + [retained])
            XCTAssertEqual(copy.budgets.flatMap(\.sections).count, min(limit, limit + additional))
        }
    }
}
