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

    func testPrimaryAtStorageLimitCanBeBackedUpExportedAndReadBack() throws {
        let url = temporaryDirectory.appendingPathComponent("budgets.json")
        let persistence = BudgetPersistence(storageURL: url)
        var budgets = SeedData.defaultBudgets
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let originalSize = try encoder.encode(budgets).count
        budgets[0].title += String(repeating: "x", count: BudgetPersistence.maximumStorageSize - originalSize)
        try persistence.saveBudgets(budgets)
        XCTAssertEqual(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, BudgetPersistence.maximumStorageSize)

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
