import XCTest
@testable import Expenses

final class BudgetPersistenceTests: XCTestCase {
    private var temporaryDirectory: URL!

    override func setUpWithError() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ExpensesTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let temporaryDirectory {
            try? FileManager.default.removeItem(at: temporaryDirectory)
        }
    }

    func testMissingFileIsDistinctFromFailure() {
        let persistence = BudgetPersistence(storageURL: temporaryDirectory.appendingPathComponent("budgets.json"))

        if case .missing = persistence.loadBudgets() {
            return
        }

        XCTFail("Expected missing load result")
    }

    func testInaccessibleStoragePathIsNotTreatedAsFirstLaunch() throws {
        let blocked = temporaryDirectory.appendingPathComponent("blocked")
        try Data().write(to: blocked)
        let persistence = BudgetPersistence(storageURL: blocked.appendingPathComponent("budgets.json"))
        guard case .failed = persistence.loadBudgets() else {
            return XCTFail("An unusable storage location must enter recovery")
        }
    }

    func testInvalidWritePreservesPreviouslySavedFile() throws {
        let url = temporaryDirectory.appendingPathComponent("budgets.json")
        let persistence = BudgetPersistence(storageURL: url)
        let budgets = SeedData.defaultBudgets
        try persistence.saveBudgets(budgets)
        let savedData = try Data(contentsOf: url)

        var duplicate = budgets
        duplicate[0].sections[0].id = duplicate[1].sections[0].id
        XCTAssertThrowsError(try persistence.saveBudgets(duplicate))
        XCTAssertEqual(try Data(contentsOf: url), savedData)
    }

    func testIncrementalValidationRechecksIDsAmountsAndSectionPolicy() throws {
        let url = temporaryDirectory.appendingPathComponent("budgets.json")
        let storage = BudgetPersistence(storageURL: url)
        var budgets = SeedData.defaultBudgets
        let salary = BudgetEntry(name: "Salary", amount: 90, currency: .pln,
                                 grossAmount: 100, taxPercent: 10, taxAmount: 10)
        budgets[1].sections[0].items = [salary]
        budgets[2].sections[1].items = [BudgetEntry(name: "Rent", amount: 25, currency: .pln)]
        try storage.saveBudgets(budgets)
        let original = try Data(contentsOf: url)
        var invalid = budgets
        invalid[2].sections[1].items[0].id = salary.id
        XCTAssertThrowsError(try storage.saveBudgets(invalid))
        invalid = budgets
        invalid[1].sections[0].allowedCurrencies = [.eur]
        XCTAssertThrowsError(try storage.saveBudgets(invalid))
        invalid = budgets
        invalid[1].sections[0].kind = .expense
        XCTAssertThrowsError(try storage.saveBudgets(invalid))
        invalid = budgets
        invalid[1].sections[0].items[0].taxAmount = 20
        XCTAssertThrowsError(try storage.saveBudgets(invalid))
        XCTAssertEqual(try Data(contentsOf: url), original)

        budgets[2].sections[1].items[0].amount = 32
        try storage.saveBudgets(budgets)
        guard case let .loaded(saved) = storage.loadBudgets() else { return XCTFail("Expected valid retry") }
        XCTAssertEqual(saved, budgets)
    }

    @MainActor
    func testMissingSettingsDoNotResetExistingInstallationWhenBackupStorageIsUnavailable() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let storage = BudgetPersistence(storageURL: temporaryDirectory.appendingPathComponent("budgets.json"))
        try storage.saveBudgets(SeedData.defaultBudgets)
        defaults.set(4, forKey: "storageVersion")
        let blocked = temporaryDirectory.appendingPathComponent("Backups")
        try Data().write(to: blocked)
        let store = BudgetStore(persistence: storage, localBackupService: LocalBackupService(directoryURL: blocked),
                                userDefaults: defaults)
        XCTAssertTrue(store.needsSettingsRecovery)
        XCTAssertNil(defaults.object(forKey: "appSettings"))
        store.resetUnreadableSettings()
        XCTAssertFalse(store.needsStorageRecovery)
        XCTAssertNotNil(defaults.data(forKey: "appSettings"))
    }

    func testValidBudgetsRoundTrip() throws {
        let url = temporaryDirectory.appendingPathComponent("budgets.json")
        let persistence = BudgetPersistence(storageURL: url)
        let budgets = SeedData.defaultBudgets

        try persistence.saveBudgets(budgets)

        if case let .loaded(loadedBudgets) = persistence.loadBudgets() {
            XCTAssertEqual(loadedBudgets, budgets)
        } else {
            XCTFail("Expected loaded budgets")
        }

        var oversized = budgets
        oversized[0].title = String(repeating: "a", count: BudgetPersistence.maximumStorageSize)
        XCTAssertThrowsError(try persistence.saveBudgets(oversized))
        if case let .loaded(unchanged) = persistence.loadBudgets() {
            XCTAssertEqual(unchanged, budgets)
        } else {
            XCTFail("A rejected oversized write must preserve the saved budgets")
        }
    }

    func testOlderUnusableQuoteDoesNotLockTheBudgetOrRemoveValidRates() throws {
        let url = temporaryDirectory.appendingPathComponent("budgets.json")
        var budgets = SeedData.defaultBudgets
        let valid = ExchangeQuote(title: "USD", sourceCurrency: .usd, targetCurrency: .uah, value: 42)
        let unusable = ExchangeQuote(title: "EUR", sourceCurrency: .eur, targetCurrency: .uah, value: 1e200)
        budgets[0].exchangePanel?.quotes = [valid, unusable]
        budgets[0].sections[0].items = [BudgetEntry(name: "Deposit", amount: 25, currency: .usd)]
        try JSONEncoder().encode(budgets).write(to: url)
        let storage = BudgetPersistence(storageURL: url)
        guard case let .loaded(saved) = storage.loadBudgets() else { return XCTFail("Budget must remain accessible") }
        budgets[0].exchangePanel?.quotes = [valid]
        XCTAssertEqual(saved, budgets)
        try storage.saveBudgets(saved)
        XCTAssertEqual(try JSONDecoder().decode([BudgetModel].self, from: Data(contentsOf: url)), budgets)
    }

    func testIncrementalSaveKeepsFileOrderAndRollsBackAnOversizedCombinedWrite() throws {
        let url = temporaryDirectory.appendingPathComponent("budgets.json")
        let persistence = BudgetPersistence(storageURL: url)
        var budgets = SeedData.defaultBudgets
        try persistence.saveBudgets(budgets)
        budgets.reverse()
        budgets[0].subtitle = "Quotes \" and commas, brackets []"
        try persistence.saveBudgets(budgets)
        let saved = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        XCTAssertEqual(try decoder.decode([BudgetModel].self, from: saved), budgets)

        var oversized = budgets
        let largeTitle = String(repeating: "x", count: BudgetPersistence.maximumStorageSize / 2)
        oversized[0].title = largeTitle
        oversized[1].title = largeTitle
        XCTAssertThrowsError(try persistence.saveBudgets(oversized))
        XCTAssertEqual(try Data(contentsOf: url), saved)

        budgets.remove(at: 1)
        budgets[0].sections[0].items = [BudgetEntry(name: "After retry", amount: 12, currency: .usd)]
        try persistence.saveBudgets(budgets)
        XCTAssertEqual(try decoder.decode([BudgetModel].self, from: Data(contentsOf: url)), budgets)
    }

    func testIncrementalJSONMatchesFullDecodeAcrossChunkBoundariesAndReordering() throws {
        let url = temporaryDirectory.appendingPathComponent("budgets.json")
        let storage = BudgetPersistence(storageURL: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let tricky = #"{"items":[],"title":"Привет"}"#
        var budgets = SeedData.defaultBudgets
        budgets[0].title = tricky
        budgets[0].sections[0].title = tricky
        budgets[0].sections[0].items = (0..<513).map {
            BudgetEntry(name: "\(tricky) \($0)", amount: Double($0 + 1), currency: .uah)
        }
        budgets[1].sections[1].items = [BudgetEntry(name: tricky, amount: 10, currency: .pln)]
        func check() throws {
            try storage.saveBudgets(budgets)
            XCTAssertEqual(try decoder.decode([BudgetModel].self, from: Data(contentsOf: url)), budgets)
        }
        try check()
        budgets[0].sections[0].items[255].amount = 999
        budgets[0].sections[0].items[256].name = "Edited"
        budgets[0].sections[0].items.removeLast()
        try check()
        budgets[0].sections[0].items.removeLast()
        try check()
        budgets[0].sections[0].items.insert(BudgetEntry(name: "New", amount: 17, currency: .uah), at: 1)
        budgets[0].sections.reverse()
        budgets.reverse()
        try check()
        budgets[1].sections[1].items.removeAll()
        budgets[2].sections[1].items.removeFirst()
        try check()
    }

    func testPrimaryAtStorageLimitCanBeBackedUpExportedAndReadBack() throws {
        let url = temporaryDirectory.appendingPathComponent("budgets.json")
        let persistence = BudgetPersistence(storageURL: url)
        var budgets = SeedData.defaultBudgets
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let originalSize = try encoder.encode(budgets).count
        budgets[0].title += String(repeating: "x", count: BudgetPersistence.maximumStorageSize - originalSize - 1)
        for size in [BudgetPersistence.maximumStorageSize - 1, BudgetPersistence.maximumStorageSize] {
            if size == BudgetPersistence.maximumStorageSize { budgets[0].title += "x" }
            try persistence.saveBudgets(budgets)
            XCTAssertEqual(try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.fileSizeKey]).fileSize, size)
            guard case .loaded(let saved) = BudgetPersistence(storageURL: url).loadBudgets() else {
                return XCTFail("Cannot reload primary at \(size) bytes")
            }
            XCTAssertTrue(saved == budgets)
        }
        let bytes = try Data(contentsOf: url)
        var oversized = budgets
        oversized[0].title += "x"
        XCTAssertThrowsError(try persistence.saveBudgets(oversized)) { error in
            guard case LocalBackupService.BackupError.fileTooLarge = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        try persistence.saveBudgets(budgets)
        XCTAssertEqual(try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.fileSizeKey]).fileSize, BudgetPersistence.maximumStorageSize)

        let backups = LocalBackupService(directoryURL: temporaryDirectory.appendingPathComponent("Backups"))
        var settings = AppSettings()
        settings.hiddenSectionIDsByBudget = [
            BudgetID.ukraine.rawValue: Set(budgets[0].sections.map(\.id))
        ]
        let capturedAt = Date(timeIntervalSince1970: 1_728_123_400)
        let backup = AppBackupEnvelope(createdAt: capturedAt, updatedAt: capturedAt, budgets: budgets,
                                       settings: settings, selectedBudgetID: .ukraine)
        try backups.saveAutomaticBackup(backup)
        let recovery = try backups.createSnapshot(backup, label: "before-file-import")
        XCTAssertTrue(try backups.loadSnapshot(id: recovery.lastPathComponent) == backup)
        let exported = try backups.exportData(for: backup)
        XCTAssertGreaterThan(exported.count, BudgetPersistence.maximumStorageSize)
        XCTAssertTrue(try backups.importedEnvelope(from: exported) == backup)
    }

    @MainActor
    func testFailedRestoreAtHistoryLimitKeepsTheSelectedBackup() async throws {
        let url = temporaryDirectory.appendingPathComponent("budgets.json")
        let persistence = BudgetPersistence(storageURL: url)
        let backups = LocalBackupService(directoryURL: temporaryDirectory.appendingPathComponent("Backups"),
                                         maximumHistoryCount: 2)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = BudgetStore(persistence: persistence, localBackupService: backups, userDefaults: defaults)
        let original = store.budgets
        var savedBudgets = original
        savedBudgets[0].sections[0].items = [BudgetEntry(name: "Recover me", amount: 25, currency: .uah)]
        let capturedAt = Date(timeIntervalSince1970: 1_728_123_400)
        var saved = AppBackupEnvelope(createdAt: capturedAt, updatedAt: capturedAt, budgets: savedBudgets,
                                      settings: AppSettings(), selectedBudgetID: .ukraine)
        let selected = try backups.createSnapshot(saved, label: "manual")
        saved.settings.theme = .light
        try backups.createSnapshot(saved, label: "manual")

        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        store.restoreLocalBackup(snapshotID: selected.lastPathComponent)
        for _ in 0..<100 where store.alertState == nil {
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        XCTAssertEqual(store.alertState?.title, "Couldn't save data")
        XCTAssertEqual(store.budgets, original)
        XCTAssertEqual(try backups.loadSnapshot(id: selected.lastPathComponent).budgets, savedBudgets)
    }

    @MainActor
    func testRemovingLastLegacyCurrencyUpdatesEditorOptionsAndStorageImmediately() throws {
        let url = temporaryDirectory.appendingPathComponent("budgets.json")
        let persistence = BudgetPersistence(storageURL: url)
        var budgets = SeedData.defaultBudgets
        let poland = try XCTUnwrap(budgets.firstIndex { $0.id == .poland })
        let expense = try XCTUnwrap(budgets[poland].sections.firstIndex { $0.kind == .expense })
        let first = BudgetEntry(name: "One", amount: 12, currency: .eur)
        let second = BudgetEntry(name: "Two", amount: 14, currency: .eur)
        budgets[poland].sections[expense].allowedCurrencies.append(.eur)
        budgets[poland].sections[expense].items = [first, second]
        let category = budgets[poland].sections[expense].id
        try persistence.saveBudgets(budgets)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = BudgetStore(persistence: persistence,
                                localBackupService: LocalBackupService(directoryURL: temporaryDirectory.appendingPathComponent("Backups")),
                                userDefaults: defaults)

        store.deleteEntry(first.id, from: category, in: .poland)
        XCTAssertTrue(store.budget(for: .poland).sections[expense].allowedCurrencies.contains(.eur))
        XCTAssertTrue(store.upsertEntry(budgetID: .poland, sectionID: category, entryID: second.id,
                                        name: second.name, amount: second.amount, currency: .pln))
        XCTAssertEqual(store.budget(for: .poland).sections[expense].allowedCurrencies, [.pln])
        XCTAssertFalse(store.upsertEntry(budgetID: .poland, sectionID: category, entryID: nil,
                                         name: "New payment", amount: 11, currency: .eur))
        guard case let .loaded(saved) = persistence.loadBudgets() else { return XCTFail("Expected saved budgets") }
        XCTAssertEqual(saved[poland].sections[expense].allowedCurrencies, [.pln])
    }

    @MainActor
    func testCorruptedBudgetFileCreatesBackup() async throws {
        let url = temporaryDirectory.appendingPathComponent("budgets.json")
        try Data("not-json".utf8).write(to: url)
        let persistence = BudgetPersistence(storageURL: url)

        if case let .failed(failure) = persistence.loadBudgets() {
            let originalCopy = try XCTUnwrap(failure.backupURL)
            XCTAssertEqual(try Data(contentsOf: originalCopy), Data("not-json".utf8))
            guard case let .failed(repeated) = persistence.loadBudgets() else {
                return XCTFail("The same corruption must still enter recovery")
            }
            XCTAssertEqual(repeated.backupURL, originalCopy)
        } else {
            XCTFail("Expected failed load result")
        }

        let defaultsName = "ExpensesRecovery-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let backups = LocalBackupService(directoryURL: temporaryDirectory.appendingPathComponent("Backups"))
        var savedBudgets = SeedData.defaultBudgets
        savedBudgets[0].sections[0].items = [BudgetEntry(name: "Savings", amount: 500, currency: .uah)]
        let saved = AppBackupEnvelope(updatedAt: Date(), budgets: savedBudgets,
                                      settings: AppSettings(), selectedBudgetID: .ukraine)
        try backups.saveAutomaticBackup(saved)
        let store = BudgetStore(persistence: persistence, localBackupService: backups, userDefaults: defaults)
        XCTAssertTrue(store.needsStorageRecovery)
        XCTAssertFalse(store.addSection(title: "Do not overwrite", kind: .expense, to: .ukraine))
        store.setTheme(.light)
        store.createLocalBackup()
        await store.handleAppActivation()
        XCTAssertEqual(try Data(contentsOf: url), Data("not-json".utf8))
        let latest = try await backups.loadLatestAvailableBackupAsync()
        XCTAssertEqual(latest, saved)

        store.restoreLatestLocalBackup()
        for _ in 0..<100 where store.needsStorageRecovery {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertFalse(store.needsStorageRecovery)
        XCTAssertEqual(store.budgets, savedBudgets)
        if case let .loaded(restored) = persistence.loadBudgets() {
            XCTAssertEqual(restored, savedBudgets)
        } else {
            XCTFail("Recovery must replace the corrupt file with the selected valid backup")
        }
    }
}
