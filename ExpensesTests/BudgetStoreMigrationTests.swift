import os
import XCTest
import Combine
@testable import Expenses

@MainActor
final class BudgetStoreMigrationTests: XCTestCase {
    func testPartialLegacyNameMatchesNeverDeleteUserEntries() throws {
        var budgets = SeedData.defaultBudgets
        let sectionID = budgets[0].sections[0].id
        budgets[0].sections[0].items = [
            BudgetEntry(name: "Славик", amount: 1, currency: .uah),
            BudgetEntry(name: "Кредит Диана", amount: 2, currency: .uah),
            BudgetEntry(name: "Лида", amount: 3, currency: .uah),
            BudgetEntry(name: "Real salary", amount: 4, currency: .uah)
        ]

        let migrated = try loadedAfterUpgrade(budgets)
        let migratedSection = migrated[0].sections.first { $0.id == sectionID }

        XCTAssertEqual(migratedSection?.items.map(\.name), ["Славик", "Кредит Диана", "Лида", "Real salary"])
        XCTAssertEqual(migrated[1], budgets[1])
        XCTAssertEqual(migrated[2], budgets[2])
    }

    func testMissingRatesPanelsAreRestoredForLegacyBudgets() throws {
        var budgets = SeedData.defaultBudgets
        for index in budgets.indices { budgets[index].exchangePanel = nil }

        let migrated = try loadedAfterUpgrade(budgets)

        XCTAssertEqual(migrated.map { $0.exchangePanel?.provider }, [.nbu, .nbp, .businessDesk])
    }

    func testRateRefreshUpdatesLatestBackupWithoutAddingHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
        }
        let backups = LocalBackupService(directoryURL: root.appendingPathComponent("Backups"))
        let rates = ExchangeRateService(bestChangeURL: nil) { _ in
            Data(#"[{"rates":[{"code":"USD","mid":4},{"code":"EUR","mid":4.3}]}]"#.utf8)
        }
        let store = BudgetStore(persistence: BudgetPersistence(storageURL: root.appendingPathComponent("budgets.json")),
                                exchangeRateService: rates, localBackupService: backups, userDefaults: defaults)
        for _ in 0..<100 where store.lastLocalBackupAt == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNotNil(store.lastLocalBackupAt)
        let lastLocalChange = defaults.double(forKey: "cloudSyncLastLocalChangeAt")

        await store.refreshRates(for: .poland)

        var latest = try await backups.loadLatestAvailableBackupAsync()
        for _ in 0..<100 where latest.budgets.first(where: { $0.id == .poland })?.exchangePanel?.quotes.count != 2 {
            try await Task.sleep(for: .milliseconds(20))
            latest = try await backups.loadLatestAvailableBackupAsync()
        }
        XCTAssertEqual(latest.budgets.first { $0.id == .poland }?.exchangePanel?.quotes.map(\.value), [4, 4.3])
        XCTAssertTrue(try backups.availableSnapshots().isEmpty)
        XCTAssertEqual(defaults.double(forKey: "cloudSyncLastLocalChangeAt"), lastLocalChange)
    }

    func testLegacyBudgetAtSectionLimitCanBeSavedAfterAddingMissingTabs() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
        }
        let storage = BudgetPersistence(storageURL: root.appendingPathComponent("budgets.json"))
        var ukraine = try XCTUnwrap(SeedData.defaultBudgets.first { $0.id == .ukraine })
        let template = ukraine.sections[0]
        ukraine.sections = (0..<BudgetContentLimits.maximumSectionCount).map { index in
            var section = template
            section.id = UUID()
            section.title = "Category \(index)"
            return section
        }
        try storage.saveBudgets([ukraine])
        let store = BudgetStore(persistence: storage, localBackupService: LocalBackupService(directoryURL: root.appendingPathComponent("Backups")), userDefaults: defaults)
        XCTAssertNil(store.alertState)
        XCTAssertEqual(store.budgets.map(\.id), BudgetID.allCases)
        XCTAssertEqual(store.budget(for: .ukraine), ukraine)
        XCTAssertEqual(store.budgets.flatMap(\.sections).count, BudgetContentLimits.maximumSectionCount)
        XCTAssertTrue(store.upsertEntry(budgetID: .ukraine, sectionID: ukraine.sections[0].id,
                                        entryID: nil, name: "First income", amount: 1, currency: .uah))
        guard case let .loaded(loaded) = storage.loadBudgets() else { return XCTFail("Migrated budgets must be readable") }
        XCTAssertEqual(loaded, store.budgets)
    }

    func testLegacyNamesNeverAuthorizeDeletingUserAmounts() throws {
        var budgets = SeedData.defaultBudgets
        budgets[0].sections[0].items = [
            "Славик",
            "Кредит Диана",
            "Кредит я",
            "Лида",
            "Львов",
            "Аренда машины",
            "Бухгалтер",
            "Зарплата президента"
        ].map { BudgetEntry(name: $0, amount: 1, currency: .uah) }

        let migrated = try loadedAfterUpgrade(budgets)

        XCTAssertEqual(migrated, budgets)
    }

    func testExactLegacyNamesPlusUserEntryAreAllPreserved() throws {
        var budgets = SeedData.defaultBudgets
        budgets[0].sections[0].items = [
            "Славик",
            "Кредит Диана",
            "Кредит я",
            "Лида",
            "Львов",
            "Аренда машины",
            "Бухгалтер",
            "Зарплата президента",
            "Моя запись"
        ].map { BudgetEntry(name: $0, amount: 1, currency: .uah) }

        let migrated = try loadedAfterUpgrade(budgets)

        XCTAssertEqual(
            migrated.flatMap(\.sections).flatMap(\.items).map(\.name),
            budgets.flatMap(\.sections).flatMap(\.items).map(\.name)
        )
    }

    func testLegacyNamesArePreservedWhenThresholdIsNotMet() throws {
        var budgets = SeedData.defaultBudgets
        budgets[0].sections[0].items = [
            BudgetEntry(name: "Славик", amount: 1, currency: .uah),
            BudgetEntry(name: "Real salary", amount: 4, currency: .uah)
        ]

        let migrated = try loadedAfterUpgrade(budgets)

        XCTAssertEqual(migrated[0].sections[0].items.map(\.name), ["Славик", "Real salary"])
    }

    @MainActor
    func testLegacyUpgradePreservesEntriesWithoutRequiringBackupStorage() throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ExpensesMigrationBackupFailure-\(UUID().uuidString)", isDirectory: true)
        let defaultsName = "ExpensesMigrationBackupFailure-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer {
            defaults.removePersistentDomain(forName: defaultsName)
            try? FileManager.default.removeItem(at: rootURL)
        }

        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        var budgets = SeedData.defaultBudgets
        budgets[0].sections[0].items = [
            "Славик",
            "Кредит Диана",
            "Кредит я",
            "Лида",
            "Львов",
            "Аренда машины",
            "Бухгалтер",
            "Зарплата президента"
        ].map { BudgetEntry(name: $0, amount: 1, currency: .uah) }

        let storageURL = rootURL.appendingPathComponent("budgets.json")
        try BudgetPersistence(storageURL: storageURL).saveBudgets(budgets)
        let invalidBackupURL = rootURL.appendingPathComponent("backup-file")
        try Data("not a directory".utf8).write(to: invalidBackupURL)

        let store = BudgetStore(
            persistence: BudgetPersistence(storageURL: storageURL),
            localBackupService: LocalBackupService(directoryURL: invalidBackupURL),
            userDefaults: defaults
        )

        XCTAssertEqual(store.budgets.flatMap(\.sections).flatMap(\.items).count, 8)
        XCTAssertNil(store.alertState)
        XCTAssertEqual(defaults.integer(forKey: "storageVersion"), 4)
    }

    @MainActor
    func testRapidLocalChangesCoalesceBackupAndDoNotRepublishOnCompletion() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ExpensesBackupCoalescingTests-\(UUID().uuidString)", isDirectory: true)
        let defaultsName = "ExpensesBackupCoalescingTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer {
            defaults.removePersistentDomain(forName: defaultsName)
            try? FileManager.default.removeItem(at: rootURL)
        }

        let backupService = LocalBackupService(
            directoryURL: rootURL.appendingPathComponent("Backups", isDirectory: true)
        )
        let store = BudgetStore(
            persistence: BudgetPersistence(
                storageURL: rootURL.appendingPathComponent("budgets.json")
            ),
            localBackupService: backupService,
            userDefaults: defaults
        )

        for _ in 0 ..< 100 where store.lastLocalBackupAt == nil {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertNotNil(store.lastLocalBackupAt)

        var publicationCount = 0
        let observation = store.objectWillChange.sink { publicationCount += 1 }
        defer { observation.cancel() }

        store.setTheme(.light)
        store.setTheme(.system)
        store.setTheme(.light)
        let originalBudgets = store.budgets
        let updateDate = Date(timeIntervalSince1970: 1_792_022_400)
        XCTAssertTrue(store.updateAnnualWithdrawal(AnnualWithdrawal(
            limit: 260_000, withdrawn: 260_123.45, updatedAt: updateDate
        )))
        XCTAssertEqual(store.settings.annualWithdrawal.updatedAt, updateDate)
        var dateOnlyChange = store.settings.annualWithdrawal
        dateOnlyChange.updatedAt = nil
        XCTAssertTrue(store.updateAnnualWithdrawal(dateOnlyChange))
        XCTAssertNil(store.settings.annualWithdrawal.updatedAt)
        dateOnlyChange.updatedAt = updateDate.addingTimeInterval(-86_400)
        XCTAssertTrue(store.updateAnnualWithdrawal(dateOnlyChange))
        XCTAssertEqual(store.settings.annualWithdrawal, dateOnlyChange)
        XCTAssertEqual(store.budgets, originalBudgets)
        XCTAssertEqual(store.settings.annualWithdrawal.remaining, 0)
        XCTAssertEqual(store.settings.annualWithdrawal.excess, 123.45)
        XCTAssertEqual(store.settings.annualWithdrawal.progress, 1)
        XCTAssertFalse(store.updateAnnualWithdrawal(AnnualWithdrawal(limit: 0, withdrawn: 10)))
        XCTAssertFalse(store.updateAnnualWithdrawal(AnnualWithdrawal(limit: 240_000, withdrawn: -1)))
        XCTAssertFalse(store.updateAnnualWithdrawal(AnnualWithdrawal(limit: .infinity, withdrawn: 0)))
        XCTAssertFalse(store.updateAnnualWithdrawal(AnnualWithdrawal(updatedAt: Date(timeIntervalSince1970: .infinity))))
        XCTAssertEqual(store.settings.annualWithdrawal, dateOnlyChange)
        let publicationsFromMutations = publicationCount

        try await Task.sleep(nanoseconds: 700_000_000)

        XCTAssertEqual(publicationCount, publicationsFromMutations)
        let savedSettings = try JSONDecoder().decode(AppSettings.self, from: XCTUnwrap(defaults.data(forKey: "appSettings")))
        XCTAssertEqual(savedSettings.annualWithdrawal, store.settings.annualWithdrawal)
        let latestBackup = try await backupService.loadLatestAvailableBackupAsync()
        XCTAssertEqual(latestBackup.settings.annualWithdrawal, store.settings.annualWithdrawal)
        XCTAssertEqual(try backupService.loadMostRecentSnapshot().settings.theme, .dark)
        XCTAssertEqual(
            try backupService.availableSnapshots().filter { $0.label == "automatic" }.count,
            1
        )

        let latestDate = backupService.latestBackupDate
        let lastChange = defaults.object(forKey: "cloudSyncLastLocalChangeAt") as? TimeInterval
        store.setTheme(.light)
        XCTAssertTrue(store.updateAnnualWithdrawal(store.settings.annualWithdrawal))
        store.selectBudget(store.selectedBudgetID)
        store.selectBudget(.poland)
        store.selectBudget(.business)
        store.selectBudget(.ukraine)
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(backupService.latestBackupDate, latestDate)
        XCTAssertEqual(defaults.object(forKey: "cloudSyncLastLocalChangeAt") as? TimeInterval, lastChange)
        XCTAssertEqual(defaults.string(forKey: "selectedBudgetID"), BudgetID.ukraine.rawValue)
    }

    func testActivationReloadsAReadablePrimaryWithoutRestoringAnOlderBackup() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: directory)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("budgets.json")
        try Data("unreadable".utf8).write(to: file)
        let persistence = BudgetPersistence(storageURL: file)
        let store = BudgetStore(persistence: persistence,
                                localBackupService: LocalBackupService(directoryURL: directory.appendingPathComponent("Backups")),
                                userDefaults: defaults)
        XCTAssertTrue(store.needsStorageRecovery)
        var saved = SeedData.defaultBudgets
        saved[0].sections[0].items = [BudgetEntry(name: "Current balance", amount: 123, currency: .uah)]
        for index in saved.indices {
            saved[index].exchangePanel?.quotes = [
                ExchangeQuote(title: "USD", sourceCurrency: .usd, targetCurrency: .uah, value: 40)
            ]
            saved[index].exchangePanel?.updatedAt = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
        }
        try persistence.saveBudgets(saved)
        await store.handleAppActivation()
        XCTAssertFalse(store.needsStorageRecovery)
        XCTAssertEqual(store.budgets, saved)
        XCTAssertNil(store.alertState)
    }

    func testMissingPrimaryPreservesLatestBackupUntilExplicitRestore() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: directory)
        }
        let file = directory.appendingPathComponent("budgets.json")
        let backups = LocalBackupService(directoryURL: directory.appendingPathComponent("Backups"))
        var budgets = SeedData.defaultBudgets
        budgets[0].sections[0].items = [BudgetEntry(name: "Deposit", amount: 42, currency: .uah)]
        let saved = AppBackupEnvelope(updatedAt: Date(), budgets: budgets,
                                      settings: AppSettings(), selectedBudgetID: .ukraine)
        try backups.saveAutomaticBackup(saved)
        let store = BudgetStore(persistence: BudgetPersistence(storageURL: file),
                                localBackupService: backups, userDefaults: defaults)
        XCTAssertTrue(store.needsStorageRecovery)
        store.setTheme(.light)
        XCTAssertEqual(store.settings.theme, .dark)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let latest = try await backups.loadLatestAvailableBackupAsync()
        XCTAssertEqual(latest, saved)
        store.restoreLatestLocalBackup()
        for _ in 0..<100 where store.needsStorageRecovery {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertFalse(store.needsStorageRecovery)
        XCTAssertEqual(store.budgets, budgets)
    }

    func testCorruptPreferencesKeepLastBackupAndRecoverOnlySettings() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
        }
        let file = root.appendingPathComponent("budgets.json")
        let backups = LocalBackupService(directoryURL: root.appendingPathComponent("Backups"))
        let persistence = BudgetPersistence(storageURL: file)
        let older = SeedData.defaultBudgets
        let savedSettings = AppSettings(language: .english, annualWithdrawal: AnnualWithdrawal(withdrawn: 12_345))
        let saved = AppBackupEnvelope(updatedAt: Date(), budgets: older, settings: savedSettings, selectedBudgetID: .ukraine)
        try backups.saveAutomaticBackup(saved)
        var current = older
        current[0].sections[0].items = [BudgetEntry(name: "Newer deposit", amount: 500, currency: .uah)]
        try persistence.saveBudgets(current)
        let primaryBefore = try Data(contentsOf: file)
        let corrupt = Data("damaged settings".utf8)
        defaults.set(corrupt, forKey: "appSettings")
        let store = BudgetStore(persistence: persistence, localBackupService: backups, userDefaults: defaults)
        XCTAssertTrue(store.needsStorageRecovery)
        XCTAssertTrue(store.needsSettingsRecovery)
        XCTAssertEqual(store.budgets, current)
        await store.handleAppActivation()
        XCTAssertEqual(defaults.data(forKey: "appSettings"), corrupt)
        let backupBeforeRecovery = try await backups.loadLatestAvailableBackupAsync()
        XCTAssertEqual(backupBeforeRecovery, saved)

        store.restoreSettingsFromLatestBackup()
        for _ in 0..<100 where store.needsStorageRecovery {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertFalse(store.needsStorageRecovery)
        XCTAssertFalse(store.needsSettingsRecovery)
        XCTAssertEqual(store.settings, savedSettings)
        XCTAssertEqual(store.budgets, current)
        XCTAssertEqual(try Data(contentsOf: file), primaryBefore)
        XCTAssertEqual(defaults.data(forKey: "appSettingsBeforeRecovery"), corrupt)
        let stored = try JSONDecoder().decode(AppSettings.self, from: XCTUnwrap(defaults.data(forKey: "appSettings")))
        XCTAssertEqual(stored, savedSettings)
    }

    func testMissingPreferencesOnExistingInstallationCanBeResetWithoutLosingEntries() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
        }
        let persistence = BudgetPersistence(storageURL: root.appendingPathComponent("budgets.json"))
        let backups = LocalBackupService(directoryURL: root.appendingPathComponent("Backups"))
        var current = SeedData.defaultBudgets
        current[0].sections[0].items = [BudgetEntry(name: "Deposit", amount: 300, currency: .uah)]
        try persistence.saveBudgets(current)
        try backups.saveAutomaticBackup(AppBackupEnvelope(updatedAt: Date(), budgets: current,
                                                         settings: AppSettings(theme: .light), selectedBudgetID: .ukraine))
        let store = BudgetStore(persistence: persistence, localBackupService: backups, userDefaults: defaults)
        XCTAssertTrue(store.needsSettingsRecovery)
        XCTAssertNil(defaults.object(forKey: "appSettings"))
        store.resetUnreadableSettings()
        XCTAssertFalse(store.needsStorageRecovery)
        XCTAssertFalse(store.needsSettingsRecovery)
        XCTAssertEqual(store.settings, AppSettings())
        XCTAssertEqual(store.budgets, current)
        XCTAssertNotNil(defaults.data(forKey: "appSettings"))
    }

    func testConfirmationOpenedBeforeAnEditCannotRestoreOrImportOverIt() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
        }
        let service = LocalBackupService(directoryURL: root.appendingPathComponent("Backups"))
        let store = BudgetStore(persistence: BudgetPersistence(storageURL: root.appendingPathComponent("budgets.json")),
                                localBackupService: service, userDefaults: defaults)
        let previous = AppBackupEnvelope(updatedAt: Date(), budgets: store.budgets,
                                         settings: store.settings, selectedBudgetID: .ukraine)
        let snapshot = try service.createSnapshot(previous, label: "manual")
        let revision = store.contentRevision
        store.selectBudget(.poland)
        XCTAssertEqual(store.contentRevision, revision)
        XCTAssertTrue(store.updateAnnualWithdrawal(AnnualWithdrawal(withdrawn: 500)))
        store.restoreLocalBackup(snapshotID: snapshot.lastPathComponent, expectedRevision: revision)
        checkAlert(store, "localRestoreChangedTitle", "localRestoreChangedMessage")
        store.alertState = nil
        store.restoreImportedBackup(previous, expectedRevision: revision)
        checkAlert(store, "localRestoreChangedTitle", "localRestoreChangedMessage")
        XCTAssertEqual(store.settings.annualWithdrawal.withdrawn, 500)
        XCTAssertEqual(try service.availableSnapshots().count, 1)
    }

    func testStaleEditorAndDeleteConfirmationPreserveUpdatedSalaryAndBothBalances() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: directory)
        }
        let store = BudgetStore(persistence: BudgetPersistence(storageURL: directory.appendingPathComponent("budgets.json")),
                                localBackupService: LocalBackupService(directoryURL: directory.appendingPathComponent("Backups")),
                                userDefaults: defaults)
        let section = try XCTUnwrap(store.budget(for: .business).sections.first { $0.kind == .expense })
        func save(_ gross: Double, id: UUID? = nil, expected: BudgetEntry? = nil) -> Bool {
            store.upsertEntry(budgetID: .business, sectionID: section.id, entryID: id,
                              name: "Salary", amount: gross, currency: .pln,
                              taxDetails: .calculate(grossAmount: gross, taxPercent: 10), expectedEntry: expected)
        }
        XCTAssertTrue(save(100))
        let original = try XCTUnwrap(store.businessSalaries.first)
        XCTAssertEqual(store.metrics(for: .poland).totalIncome, 90)
        XCTAssertEqual(store.metrics(for: .business).totalExpenses, 100)
        XCTAssertTrue(save(200, id: original.id, expected: original))
        XCTAssertFalse(save(300, id: original.id, expected: original))
        store.alertState = nil
        store.deleteEntry(original.id, from: section.id, in: .business, expectedEntry: original)
        XCTAssertNotNil(store.alertState)
        XCTAssertEqual(store.metrics(for: .poland).totalIncome, 180)
        XCTAssertEqual(store.metrics(for: .business).totalExpenses, 200)
        let latest = try XCTUnwrap(store.businessSalaries.first)
        store.deleteEntry(latest.id, from: section.id, in: .business, expectedEntry: latest)
        XCTAssertEqual(store.metrics(for: .poland).totalIncome, 0)
        XCTAssertEqual(store.metrics(for: .business).totalExpenses, 0)
    }

    private func loadedAfterUpgrade(_ budgets: [BudgetModel]) throws -> [BudgetModel] {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ExpensesUpgrade-\(UUID().uuidString)", isDirectory: true)
        let defaultsName = "ExpensesUpgrade-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer {
            defaults.removePersistentDomain(forName: defaultsName)
            try? FileManager.default.removeItem(at: root)
        }
        let persistence = BudgetPersistence(storageURL: root.appendingPathComponent("budgets.json"))
        try persistence.saveBudgets(budgets)
        let store = BudgetStore(persistence: persistence,
                                localBackupService: LocalBackupService(directoryURL: root.appendingPathComponent("Backups")),
                                userDefaults: defaults)
        XCTAssertFalse(store.needsStorageRecovery)
        return store.budgets
    }

}

extension BudgetStoreMigrationTests {
    func testPolandSearchMatchesCategoryCurrencyAndLinkedSalarySource() async throws {
        let budgets = SeedData.defaultBudgets
        var poland = try XCTUnwrap(budgets.first { $0.id == .poland })
        var company = try XCTUnwrap(budgets.first { $0.id == .business })
        let expenseIndex = try XCTUnwrap(company.sections.firstIndex { $0.kind == .expense })
        let payment = BudgetEntry(name: "Deposit", amount: 75, currency: .pln)
        let salary = BudgetEntry(name: "Monthly pay", amount: 90, currency: .usd,
                                 grossAmount: 100, taxPercent: 10, taxAmount: 10, taxMode: .polishSalary)
        poland.sections[0].items = [payment]
        company.sections[expenseIndex].items = [salary, BudgetEntry(name: "Desk", amount: 5, currency: .usd)]

        func search(_ query: String) async -> [BudgetSearchRequest.Match] {
            await BudgetSearchRequest(query: query, language: .english, budget: poland, company: company).matches()
        }
        for query in ["income", "PLN", "zł", "deposit"] {
            let results = await search(query)
            XCTAssertEqual(results.map(\.id), [payment.id], query)
        }
        for query in ["salary from company", "$", "usd", "monthly"] {
            let results = await search(query)
            XCTAssertEqual(results.map(\.id), [salary.id], query)
            XCTAssertEqual(results.first?.budgetID, .business)
            XCTAssertEqual(results.first?.section.id, company.sections[expenseIndex].id)
        }
        let empty = await search("")
        XCTAssertTrue(empty.isEmpty)
    }
}

@MainActor
final class RecoveryAndWriteTests: XCTestCase {
    private let domainName = UUID().uuidString
    private lazy var root = FileManager.default.temporaryDirectory.appendingPathComponent(domainName)
    private lazy var path = root.appendingPathComponent("budgets.json")
    private lazy var storage = BudgetPersistence(storageURL: path)
    private lazy var defaults = UserDefaults(suiteName: domainName)!
    private lazy var directory = root.appendingPathComponent("Backups")
    private lazy var backups = LocalBackupService(directoryURL: directory)

    private func open() async -> BudgetStore {
        let domain = domainName
        let folder = root
        addTeardownBlock {
            UserDefaults(suiteName: domain)?.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: folder)
        }
        let offline = ExchangeRateService(bestChangeURL: nil, isInjected: false) { _ in
            XCTFail("Recovery must not request live rates")
            throw URLError(.notConnectedToInternet)
        }
        return await BudgetStore.open(persistence: storage, exchangeRateService: offline,
                                      localBackupService: backups, userDefaults: defaults)
    }

    private func waitUntil(_ condition: () -> Bool, line: UInt = #line) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Store did not finish", line: line)
    }

    func testAnySingleInstallationPreferencePreventsSeedingAMissingLedger() async throws {
        let markers: [(String, Any)] = [
            ("storageVersion", 4),
            ("appSettings", try JSONEncoder().encode(AppSettings())),
            ("appSettingsBeforeRecovery", Data([1])),
            ("preferredLanguage", "english"),
            ("selectedBudgetID", "poland"),
            ("cloudSyncLastLocalChangeAt", 0.0),
            ("cloudSyncLastLocalChangeSeconds", 800_000_000.0.nextUp),
            ("pendingAutomaticBackup", false),
            ("pendingHistoryCleanup", "saved-snapshot"),
            ("googleDriveAccount", "previous"),
            ("googleDriveLastBackupAt", Date()),
            ("googleDriveLastSyncedStateFingerprint", "previous"),
            ("syncFolderName", "Synced"),
            ("syncFolderBookmark", Data([1, 2, 3])),
            ("folderSyncOmittedBudgets", [String]()),
            ("folderSyncLastSyncedStateFingerprint", "previous"),
            ("folderSyncLastCompletedAt", Date()),
            ("pendingFolderSync", false)
        ]
        for (key, value) in markers {
            let domain = UUID().uuidString
            let preferences = try XCTUnwrap(UserDefaults(suiteName: domain))
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(domain)
            defer {
                preferences.removePersistentDomain(forName: domain)
                try? FileManager.default.removeItem(at: folder)
            }
            preferences.set(value, forKey: key)
            let original = try XCTUnwrap(preferences.persistentDomain(forName: domain)) as NSDictionary
            let ledger = folder.appendingPathComponent("budgets.json")
            let copies = LocalBackupService(directoryURL: folder.appendingPathComponent("Backups"))
            let store = await BudgetStore.open(persistence: BudgetPersistence(storageURL: ledger),
                                               localBackupService: copies, userDefaults: preferences)
            await store.flushPendingBackup()
            XCTAssertTrue(store.needsStorageRecovery, key)
            XCTAssertFalse(store.canEdit, key)
            XCTAssertFalse(FileManager.default.fileExists(atPath: ledger.path), key)
            XCTAssertFalse(try copies.hasStoredBackups(), key)
            XCTAssertEqual(try XCTUnwrap(preferences.persistentDomain(forName: domain)) as NSDictionary, original, key)
        }
    }

    func testSoleHistorySnapshotSurvivesMissingLedgerAndPreferences() async throws {
        var budgets = SeedData.defaultBudgets
        budgets[0].sections[0].items = [BudgetEntry(name: "Saved", amount: 72, currency: .uah)]
        let saved = AppBackupEnvelope(createdAt: Date(timeIntervalSince1970: 1_715_432_100.75),
                                      updatedAt: Date(timeIntervalSince1970: 1_715_432_100.25),
                                      budgets: budgets, settings: AppSettings(), selectedBudgetID: .ukraine)
        let snapshot = try backups.createSnapshot(saved, label: "Only copy")
        let original = try Data(contentsOf: snapshot)
        let store = await open()
        await store.flushPendingBackup()
        XCTAssertTrue(store.needsStorageRecovery)
        XCTAssertFalse(store.canEdit)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
        XCTAssertNil(backups.latestBackupDate)
        XCTAssertEqual(try Data(contentsOf: snapshot), original)
        XCTAssertEqual(try backups.loadMostRecentSnapshot(), saved)
    }

    func testSolePrimaryRecoveryCopyPreventsSeeding() async throws {
        try await checkSoleRecoveryCopy(root.appendingPathComponent("budgets-load-failed-123.json.bak"))
    }

    func testSoleLatestRecoveryCopyPreventsSeeding() async throws {
        try await checkSoleRecoveryCopy(directory.appendingPathComponent("unreadable-latest-123.json.bak"))
    }

    private func checkSoleRecoveryCopy(_ copy: URL) async throws {
        try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
        let original = Data("damaged backup".utf8)
        try original.write(to: copy)
        let store = await open()
        await store.flushPendingBackup()
        XCTAssertTrue(store.needsStorageRecovery)
        XCTAssertFalse(store.canEdit)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
        XCTAssertNil(backups.latestBackupDate)
        XCTAssertNil(defaults.object(forKey: "appSettings"))
        XCTAssertEqual(try Data(contentsOf: copy), original)
    }

    func testCleanInstallSeedsEditableLedgerAndReadsLegacySettingsOnRestart() async throws {
        let store = await open()
        XCTAssertTrue(store.canEdit)
        await store.flushPendingBackup()
        guard case let .loaded(initial) = storage.loadBudgets() else { return XCTFail("Missing initial ledger") }
        XCTAssertEqual(initial.map(\.id), [.ukraine, .poland, .business])
        XCTAssertTrue(initial.flatMap(\.sections).allSatisfy { $0.items.isEmpty })
        XCTAssertEqual(initial, store.budgets)
        XCTAssertNotNil(backups.latestBackupDate)
        defaults.set(Data(#"{"language":"russian","theme":"light"}"#.utf8), forKey: "appSettings")
        defaults.removeObject(forKey: "preferredLanguage")
        let restarted = await open()
        XCTAssertTrue(restarted.canEdit)
        XCTAssertEqual(restarted.language, .russian)
        XCTAssertEqual(restarted.settings.theme, .light)
        XCTAssertEqual(restarted.settings.annualWithdrawal.withdrawn, 0)
        XCTAssertEqual(restarted.budgets, initial)
        await restarted.flushPendingBackup()
    }

    func testOversizedPrimaryIsPreservedBeforeRestoringAndReopening() async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let bytes = Data(repeating: 32, count: BudgetPersistence.maximumStorageSize + 1)
        try bytes.write(to: path)
        guard case .failed(let failure) = storage.loadBudgets(),
              case LocalBackupService.BackupError.fileTooLarge = failure.underlyingError else {
            return XCTFail("Oversized primary should fail before decoding")
        }
        let copy = try XCTUnwrap(failure.backupURL)
        let store = await open()
        XCTAssertFalse(store.canEdit)
        XCTAssertEqual(try Data(contentsOf: path), bytes)
        var budgets = SeedData.defaultBudgets
        budgets[1].sections[0].items = [BudgetEntry(name: "Restored", amount: 25, currency: .pln)]
        let source = AppBackupEnvelope(updatedAt: Date(), budgets: budgets,
                                       settings: AppSettings(annualWithdrawal: .init(withdrawn: 300)),
                                       selectedBudgetID: .business)
        store.alertState = nil
        store.restoreImportedBackup(source)
        try await waitUntil { store.alertState != nil }
        XCTAssertEqual(store.alertState?.title, UIStrings(language: store.language).text("fileImportedTitle"))
        XCTAssertTrue(store.canEdit)
        XCTAssertEqual(store.metrics(for: .poland).totalIncome, 25)
        await store.flushPendingBackup()
        let reopened = await open()
        XCTAssertTrue(reopened.canEdit)
        XCTAssertEqual(reopened.metrics(for: .poland).totalIncome, 25)
        XCTAssertEqual(reopened.settings.annualWithdrawal.withdrawn, 300)
        XCTAssertEqual(reopened.selectedBudgetID, .business)
        XCTAssertEqual(try Data(contentsOf: copy), bytes)
        XCTAssertNil(try storage.pendingRestore())
    }

    func testPrimaryAvailableAgain() async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("unreadable".utf8).write(to: path)
        let store = await open()
        XCTAssertTrue(store.needsStorageRecovery)
        var newer = SeedData.defaultBudgets
        newer[0].sections[0].items = [BudgetEntry(name: "Newer", amount: 42, currency: .uah)]
        try storage.saveBudgets(newer)
        store.alertState = nil
        let older = AppBackupEnvelope(updatedAt: Date(), budgets: SeedData.defaultBudgets,
                                      settings: AppSettings(), selectedBudgetID: .ukraine)
        store.restoreImportedBackup(older, expectedRevision: store.contentRevision)
        try await waitUntil { store.alertState != nil }
        guard case let .loaded(current) = storage.loadBudgets() else { return XCTFail("Ledger lost") }
        XCTAssertEqual(current, newer)
        XCTAssertEqual(store.metrics(for: .ukraine).totalIncome, 42)
        checkAlert(store, "dataRecoveryRequiredTitle", "primaryChanged")
        XCTAssertTrue(store.canEdit)
        store.alertState = nil
        store.restoreImportedBackup(older, expectedRevision: store.contentRevision)
        try await waitUntil { store.alertState != nil }
        checkAlert(store, "fileImportedTitle", "fileImportedMessage")
        XCTAssertEqual(store.metrics(for: .ukraine).totalIncome, 0)
        let safety = try XCTUnwrap(backups.availableSnapshots().first { $0.label == "before-file-import" })
        XCTAssertEqual(try backups.loadSnapshot(id: safety.id).budgets, newer)
    }

    private func legacyJournal(at url: URL) throws -> Data {
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
        var journal = try XCTUnwrap(json as? [String: Any])
        var restore = try XCTUnwrap(journal["restore"] as? [String: Any])
        restore["folderAnchor"] = "confirmed"
        restore["omitted"] = ["poland"]
        journal["restore"] = restore
        return try JSONSerialization.data(withJSONObject: journal)
    }

    func testJournalBeforeAndAfterAtomicReplacementAndUnrelatedPrimary() async throws {
        let original = await open()
        await original.flushPendingBackup()
        let oldBytes = try Data(contentsOf: path)
        let journal = path.appendingPathExtension("restore")
        let updated = Date(timeIntervalSince1970: 1_715_432_100.25)
        let state = BudgetPersistence.Restore(settings: AppSettings(annualWithdrawal: .init(withdrawn: 375)),
                                              selection: .business, updatedAt: updated)
        var replacement = original.budgets
        replacement[1].sections[0].items = [BudgetEntry(name: "New", amount: 311, currency: .pln)]
        try storage.saveBudgets(replacement, expected: storage.identity(), restore: state)
        let newBytes = try Data(contentsOf: path)
        let pending = try legacyJournal(at: journal)
        try pending.write(to: journal, options: .atomic)

        // Recreate a stop after journaling, before the atomic replacement.
        try oldBytes.write(to: path, options: .atomic)
        let old = await open()
        XCTAssertTrue(old.canEdit)
        XCTAssertEqual(old.budgets, original.budgets)
        XCTAssertEqual(old.settings.annualWithdrawal.withdrawn, 0)
        XCTAssertEqual(old.selectedBudgetID, .ukraine)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
        await old.flushPendingBackup()

        try pending.write(to: journal)
        try storage.saveBudgets(SeedData.defaultBudgets)
        let unrelated = try Data(contentsOf: path)
        let blocked = await open()
        XCTAssertFalse(blocked.canEdit)
        XCTAssertEqual(try Data(contentsOf: path), unrelated)
        XCTAssertEqual(try Data(contentsOf: journal), pending)

        // Stop after replacement, with defaults still on the previous revision.
        try newBytes.write(to: path, options: .atomic)
        let recovered = await open()
        XCTAssertTrue(recovered.canEdit)
        XCTAssertEqual(recovered.budgets, replacement)
        XCTAssertEqual(recovered.settings.annualWithdrawal.withdrawn, 375)
        XCTAssertEqual(recovered.selectedBudgetID, .business)
        XCTAssertEqual(defaults.double(forKey: "cloudSyncLastLocalChangeAt"), updated.timeIntervalSince1970)
        XCTAssertNil(defaults.object(forKey: "folderSyncLastSyncedStateFingerprint"))
        XCTAssertNil(defaults.object(forKey: "folderSyncOmittedBudgets"))
        XCTAssertNil(defaults.object(forKey: "pendingFolderSync"))
        XCTAssertNil(try storage.pendingRestore())
        await recovered.flushPendingBackup()
        let next = await open()
        XCTAssertEqual(next.settings, state.settings)
        XCTAssertEqual(next.budgets, replacement)
    }

    func testReplayedUpdateTimeSurvivesReopeningUntilLegacyPreferenceChanges() async throws {
        let initial = await open()
        await initial.flushPendingBackup()
        let updated = Date(timeIntervalSinceReferenceDate: 800_000_000.0.nextUp)
        let state = BudgetPersistence.Restore(settings: AppSettings(annualWithdrawal: .init(withdrawn: 52)),
                                              selection: .business, updatedAt: updated)
        var replacement = initial.budgets
        replacement[0].sections[0].items = [BudgetEntry(name: "Restored", amount: 610, currency: .uah)]
        try storage.saveBudgets(replacement, expected: storage.identity(), restore: state)
        let primary = try Data(contentsOf: path)
        let legacyKey = "cloudSyncLastLocalChangeAt"
        let later = Date(timeIntervalSinceReferenceDate: 800_000_060)
        for expected in [updated, later] {
            if expected == later { defaults.set(later.timeIntervalSince1970, forKey: legacyKey) }
            for _ in 0..<2 {
                let store = await open()
                await store.flushPendingBackup()
                XCTAssertTrue(store.canEdit)
                XCTAssertNil(try storage.pendingRestore())
                XCTAssertEqual(try Data(contentsOf: path), primary)
                XCTAssertEqual(defaults.double(forKey: legacyKey), expected.timeIntervalSince1970)
                let export = await store.exportBackupDataAsync()
                XCTAssertEqual(try backups.importedEnvelope(from: XCTUnwrap(export)).updatedAt, expected)
                let stored = try await LocalBackupService(directoryURL: directory).loadLatestAvailableBackupAsync()
                XCTAssertEqual(stored.updatedAt, expected)
                XCTAssertEqual(stored.budgets, replacement)
                XCTAssertEqual(stored.settings, state.settings)
                XCTAssertEqual(stored.selectedBudgetID, state.selection)
                XCTAssertEqual(try backups.availableSnapshots().count, 1)
            }
        }
    }

    func testLatestAndHistoryReplacementRequireAnotherConfirmation() async throws {
        let store = await open()
        await store.flushPendingBackup()
        for history in [false, true] {
            var value = AppBackupEnvelope(updatedAt: Date(), budgets: store.budgets, settings: AppSettings(),
                                          selectedBudgetID: .business)
            let url: URL
            if history {
                url = try backups.createSnapshot(value, label: "manual")
            } else {
                try backups.saveAutomaticBackup(value)
                url = directory.appendingPathComponent("latest.expenses-backup.json")
            }
            let id = history ? url.lastPathComponent : nil
            let preview = try await backups.previewAsync(snapshotID: id)
            XCTAssertEqual(preview.envelope.selectedBudgetID, .business)
            value.settings.annualWithdrawal.withdrawn = 76
            try backups.exportData(for: value).write(to: url, options: .atomic)
            store.alertState = nil
            let before = try Data(contentsOf: path)
            store.restoreLocalBackup(snapshotID: id, expectedRevision: store.contentRevision, confirmed: preview)
            try await waitUntil { store.alertState != nil }
            XCTAssertEqual(try Data(contentsOf: path), before)
            XCTAssertEqual(store.selectedBudgetID, .ukraine)
            XCTAssertEqual(store.settings.annualWithdrawal.withdrawn, 0)
            checkAlert(store, "localRestoreChangedTitle", "localRestoreChangedMessage")
            let refreshed = await store.previewLocalBackup(snapshotID: id)
            let changed = try XCTUnwrap(refreshed)
            XCTAssertEqual(changed.envelope.settings.annualWithdrawal.withdrawn, 76)
            store.alertState = nil
            store.restoreLocalBackup(snapshotID: id, expectedRevision: store.contentRevision, confirmed: changed)
            try await waitUntil { store.alertState != nil }
            checkAlert(store, "localDataRestoredTitle", "localDataRestoredMessage")
            XCTAssertEqual(store.settings.annualWithdrawal.withdrawn, 76)
            XCTAssertEqual(store.selectedBudgetID, .business)
            store.selectBudget(.ukraine)
            XCTAssertTrue(store.updateAnnualWithdrawal(.init(withdrawn: 0)))
            await store.flushPendingBackup()
        }
    }

    func testInPlaceReplacementRefusesWarmConfirmationAndRestoresFreshPreview() async throws {
        let timestamp = Date(timeIntervalSince1970: 1_720_100_000)
        for manual in [true, false] {
            let store = await open()
            await store.flushPendingBackup()
            var fresh = source(store, amount: manual ? 23 : 17)
            fresh.createdAt = timestamp.addingTimeInterval(1)
            fresh.updatedAt = fresh.createdAt
            var old = fresh
            old.settings.annualWithdrawal.withdrawn = 11
            if manual {
                old.createdAt = timestamp
                old.budgets[1].sections[0].items = []
            }
            let url = manual ? try backups.createSnapshot(old, label: "manual") : latest
            let id = manual ? url.lastPathComponent : nil
            let replacement = try backups.exportData(for: fresh)
            var original = try backups.exportData(for: old)
            // JSON whitespace keeps the file length constant even when a row is added.
            original.append(Data(repeating: 32, count: replacement.count - original.count))
            try original.write(to: url, options: .atomic)
            let latestDate = manual ? timestamp : timestamp.addingTimeInterval(120)
            try FileManager.default.setAttributes([.modificationDate: latestDate], ofItemAtPath: latest.path)
            let archived = timestamp.addingTimeInterval(60)
            if manual { try FileManager.default.setAttributes([.modificationDate: archived], ofItemAtPath: url.path) }
            store.setBackupMetadataVisible(true)
            try await waitUntil { store.historyStatus == .ready }
            XCTAssertEqual(store.lastLocalBackupAt, old.createdAt)
            if manual { XCTAssertEqual(store.localBackupSnapshots.first?.entryCount, 0) }
            let warm = await store.previewLocalBackup(snapshotID: nil)
            let confirmed = try XCTUnwrap(warm)
            XCTAssertEqual(confirmed.snapshotID, id)
            XCTAssertEqual(confirmed.envelope, old)
            let before = try StoreObservation(store, defaults, path)
            try overwriteBackupInPlace(url, with: replacement)
            let latestBytes = try Data(contentsOf: latest)
            let historyIDs = store.localBackupSnapshots.map(\.id)
            store.restoreLocalBackup(snapshotID: id, expectedRevision: before.revision, confirmed: confirmed)
            try await waitUntil { store.alertState != nil }
            checkAlert(store, "localRestoreChangedTitle", "localRestoreChangedMessage")
            XCTAssertEqual(try StoreObservation(store, defaults, path), before)
            XCTAssertNil(try storage.pendingRestore())
            XCTAssertEqual(try Data(contentsOf: latest), latestBytes)
            XCTAssertEqual(try Data(contentsOf: url), replacement)
            XCTAssertEqual(try backups.availableSnapshots().map(\.id), historyIDs)

            store.alertState = nil
            let refreshed = await store.previewLocalBackup(snapshotID: nil)
            XCTAssertEqual(refreshed?.snapshotID, id)
            XCTAssertEqual(refreshed?.envelope.settings.annualWithdrawal.withdrawn, fresh.settings.annualWithdrawal.withdrawn)
            let preview = await store.previewLocalBackup(snapshotID: id)
            let retry = try XCTUnwrap(preview)
            XCTAssertEqual(retry.envelope, fresh)
            store.refreshLocalBackupMetadata()
            try await waitUntil { store.historyStatus == .ready }
            XCTAssertEqual(store.lastLocalBackupAt, fresh.createdAt)
            if manual {
                let row = try XCTUnwrap(store.localBackupSnapshots.first)
                XCTAssertEqual(row.id, id)
                XCTAssertEqual(row.createdAt, fresh.createdAt)
                XCTAssertEqual(row.archivedAt, archived)
                XCTAssertEqual(row.entryCount, 1)
            }
            store.restoreLocalBackup(snapshotID: id, expectedRevision: before.revision, confirmed: retry)
            try await waitUntil { store.alertState != nil }
            checkAlert(store, "localDataRestoredTitle", "localDataRestoredMessage")
            checkRestored(store, fresh)
            XCTAssertEqual(store.contentRevision, before.revision + 1)
            await store.flushPendingBackup()
            backups = LocalBackupService(directoryURL: directory)
            let reopened = await open()
            checkRestored(reopened, fresh)
            let saved = try backups.importedEnvelope(from: Data(contentsOf: latest))
            XCTAssertEqual(saved.settings, fresh.settings)
            XCTAssertEqual(saved.budgets, fresh.budgets)
            if manual { XCTAssertEqual(try Data(contentsOf: url), replacement) }
        }
    }

    func testHistoryFailureKeepsReadableLatestAndRetryDistinguishesEmpty() async throws {
        defaults.set(4, forKey: "storageVersion")
        let store = await open()
        store.setBackupMetadataVisible(true)
        XCTAssertEqual(store.historyStatus, .loading)
        try await waitUntil { store.historyStatus == .empty }
        let history = directory.appendingPathComponent("History")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("blocked".utf8).write(to: history)
        store.refreshLocalBackupMetadata()
        try await waitUntil { store.historyStatus == .unavailable }
        let timestamp = Date(timeIntervalSince1970: 1_715_432_100.25)
        let latest = AppBackupEnvelope(createdAt: timestamp, updatedAt: timestamp, budgets: SeedData.defaultBudgets,
                                       settings: AppSettings(), selectedBudgetID: .poland)
        try backups.exportData(for: latest).write(to: directory.appendingPathComponent("latest.expenses-backup.json"))
        store.refreshLocalBackupMetadata()
        try await waitUntil { store.historyStatus == .partial }
        let preview = await store.previewLocalBackup(snapshotID: nil)
        XCTAssertEqual(preview?.envelope, latest)
        try FileManager.default.removeItem(at: history)
        store.refreshLocalBackupMetadata()
        try await waitUntil { store.historyStatus == .ready }
        XCTAssertEqual(store.lastLocalBackupAt, latest.createdAt)
    }

    func testFailedBackgroundFlushRemainsPendingAndRetriesLatestEditAfterRestart() async throws {
        let store = await open()
        await store.flushPendingBackup()
        let previous = root.appendingPathComponent("Previous")
        try FileManager.default.moveItem(at: directory, to: previous)
        try Data("blocked".utf8).write(to: directory)
        XCTAssertTrue(store.updateAnnualWithdrawal(.init(withdrawn: 2)))
        XCTAssertTrue(store.updateAnnualWithdrawal(.init(withdrawn: 3)))
        await store.flushPendingBackup()
        XCTAssertTrue(store.hasPendingBackup)
        let ui = UIStrings(language: store.language)
        XCTAssertEqual(store.alertState?.title, ui.text("automaticBackupFailed"))
        XCTAssertEqual(store.alertState?.message, ui.text("unexpectedError", String(CocoaError.fileWriteUnknown.rawValue)))
        try FileManager.default.removeItem(at: directory)
        try FileManager.default.moveItem(at: previous, to: directory)
        let reopened = await open()
        await reopened.handleAppActivation()
        XCTAssertFalse(reopened.hasPendingBackup)
        let latest = try await backups.loadLatestAvailableBackupAsync()
        XCTAssertEqual(latest.settings.annualWithdrawal.withdrawn, 3)
    }

    func testInaccessibleLatestInvalidatesWarmPreviewAndKeepsReadableHistory() async throws {
        let store = await open()
        await store.flushPendingBackup()
        let timestamp = Date(timeIntervalSince1970: 1_715_432_200.25)
        let saved = AppBackupEnvelope(createdAt: timestamp, updatedAt: timestamp, budgets: store.budgets,
                                      settings: store.settings, selectedBudgetID: store.selectedBudgetID)
        try backups.saveAutomaticBackup(saved)
        let original = try Data(contentsOf: latest)
        XCTAssertEqual(try backups.importedEnvelope(from: original), saved)
        let before = try StoreObservation(store, defaults, path)
        let files = FileManager.default
        store.setBackupMetadataVisible(true)
        try await waitUntil { store.historyStatus != .loading }
        XCTAssertEqual(store.historyStatus, .ready)
        let warm = await store.previewLocalBackup(snapshotID: nil)
        XCTAssertEqual(warm?.envelope, saved)

        try files.setAttributes([.posixPermissions: 0], ofItemAtPath: latest.path)
        XCTAssertEqual(try files.attributesOfItem(atPath: latest.path)[.size] as? Int, original.count)
        store.refreshLocalBackupMetadata()
        try await waitUntil { store.historyStatus != .loading }
        XCTAssertEqual(store.historyStatus, .unavailable)
        XCTAssertNil(store.lastLocalBackupAt)
        XCTAssertTrue(store.localBackupSnapshots.isEmpty)
        let denied = await store.previewLocalBackup(snapshotID: nil)
        XCTAssertNil(denied)
        checkAlert(store, "restoreLocalBackupFailed", "fileNoPermission")
        store.alertState = nil

        var fallback = source(store, amount: 19)
        fallback.createdAt = Date(timeIntervalSince1970: 1_715_432_100.25)
        fallback.updatedAt = fallback.createdAt
        let archive = try backups.createSnapshot(fallback, label: "automatic")
        let archived = try Data(contentsOf: archive)
        let savedURL = root.appendingPathComponent("saved-latest")
        for directoryInstead in [false, true] {
            if directoryInstead {
                try files.moveItem(at: latest, to: savedURL)
                try files.createDirectory(at: latest, withIntermediateDirectories: false)
            }
            store.refreshLocalBackupMetadata()
            try await waitUntil { store.historyStatus != .loading }
            XCTAssertEqual(store.historyStatus, .partial)
            XCTAssertEqual(store.lastLocalBackupAt, fallback.createdAt)
            XCTAssertEqual(store.localBackupSnapshots.map(\.id), [archive.lastPathComponent])
            let preview = await store.previewLocalBackup(snapshotID: nil)
            XCTAssertEqual(preview?.snapshotID, archive.lastPathComponent)
            XCTAssertEqual(preview?.envelope, fallback)
            XCTAssertNil(store.alertState)
        }
        try files.removeItem(at: latest)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: savedURL.path)
        try files.moveItem(at: savedURL, to: latest)
        store.refreshLocalBackupMetadata()
        try await waitUntil { store.historyStatus != .loading }
        XCTAssertEqual(store.historyStatus, .ready)
        XCTAssertEqual(store.lastLocalBackupAt, saved.createdAt)
        let repaired = await store.previewLocalBackup(snapshotID: nil)
        XCTAssertEqual(repaired?.envelope, saved)
        XCTAssertNil(repaired?.snapshotID)
        XCTAssertEqual(try StoreObservation(store, defaults, path), before)
        XCTAssertEqual(try Data(contentsOf: latest), original)
        XCTAssertEqual(try Data(contentsOf: archive), archived)
    }

    func testRepeatedFlushFailuresRetainPreviouslySavedBackupAndRetryLatestEditAfterRestart() async throws {
        let store = await open()
        await store.flushPendingBackup()
        let oldBytes = try Data(contentsOf: latest)
        let oldIDs = try backups.availableSnapshots().map(\.id)
        try setWritable(history, false)
        for value in [2.0, 3.0] {
            store.alertState = nil
            XCTAssertTrue(store.updateAnnualWithdrawal(.init(withdrawn: value)))
            await store.flushPendingBackup()
            XCTAssertTrue(store.hasPendingBackup)
            checkAlert(store, "automaticBackupFailed", "fileNoPermission")
            XCTAssertEqual(store.settings.annualWithdrawal.withdrawn, value)
            XCTAssertEqual(try Data(contentsOf: latest), oldBytes)
            XCTAssertEqual(try backups.availableSnapshots().map(\.id), oldIDs)
        }
        try setWritable(history, true)
        let reopened = await open()
        await reopened.handleAppActivation()
        XCTAssertFalse(reopened.hasPendingBackup)
        let latest = try await backups.loadLatestAvailableBackupAsync()
        XCTAssertEqual(latest.settings.annualWithdrawal.withdrawn, 3)
    }

    func testSerialEditsStayUnpublishedUntilWriteAndRejectStaleEditor() async throws {
        let store = await open()
        let section = store.budget(for: .poland).sections[0].id
        let started = expectation(description: "Worker occupied")
        let gate = DispatchSemaphore(value: 0)
        let db = storage
        let barrier = Task {
            try await db.perform { _ in
                XCTAssertFalse(Thread.isMainThread)
                started.fulfill()
                XCTAssertEqual(gate.wait(timeout: .now() + 4), .success)
            }
        }
        await fulfillment(of: [started], timeout: 2)
        let first = Task {
            await store.edit {
                store.upsertEntry(budgetID: .poland, sectionID: section, entryID: nil, name: "One",
                                  amount: 1, currency: .pln)
            }
        }
        try await waitUntil { store.isSaving }
        XCTAssertFalse(store.canEdit)
        XCTAssertEqual(store.metrics(for: .poland).totalIncome, 0)
        let next = Task {
            await store.edit {
                store.upsertEntry(budgetID: .poland, sectionID: section, entryID: nil, name: "Two",
                                  amount: 2, currency: .pln)
            }
        }
        await Task.yield()
        gate.signal()
        try await barrier.value
        let accepted = await [first.value, next.value]
        XCTAssertEqual(accepted, [true, true])
        let rows = store.budget(for: .poland).sections[0].items
        XCTAssertEqual(rows.map(\.name), ["One", "Two"])
        let row = try XCTUnwrap(rows.first)
        let originalBytes = try Data(contentsOf: path)
        try Data("external".utf8).write(to: path, options: .atomic)
        func rename() async -> Bool {
            await store.edit {
                store.upsertEntry(budgetID: .poland, sectionID: section, entryID: row.id,
                                  name: "Updated", amount: 4, currency: .pln, expectedEntry: row)
            }
        }
        let failed = await rename()
        XCTAssertFalse(failed)
        checkAlert(store, "saveFailedTitle", "localChanged")
        XCTAssertEqual(try Data(contentsOf: path), Data("external".utf8))
        XCTAssertEqual(store.budget(for: .poland).sections[0].items, rows)
        try originalBytes.write(to: path, options: .atomic)
        let retried = await rename()
        XCTAssertTrue(retried)
        let stale = await rename()
        XCTAssertFalse(stale)
        guard case let .loaded(current) = storage.loadBudgets() else { return XCTFail("Ledger lost") }
        XCTAssertEqual(current, store.budgets)
        XCTAssertEqual(store.metrics(for: .poland).totalIncome, 6)
    }
}

// Public state and durable values that must survive a rejected operation.
@MainActor
struct StoreObservation: Equatable {
    let ledger: Data
    let budgets: [BudgetModel]
    let totals: [[Double]]
    let links: [BudgetEntry]
    let settings: AppSettings
    let selection: BudgetID
    let revision: UInt64
    let savedSettings: Data?
    let savedSelection: String?
    let changedAt: Double
    let folder: String?
    let anchor: String?
    let bookmark: Data?
    let savedSyncDate: Date?
    let pendingSync: Bool?
    let pendingBackup: Bool

    init(_ store: BudgetStore, _ defaults: UserDefaults, _ path: URL) throws {
        ledger = try Data(contentsOf: path)
        budgets = BudgetID.allCases.map { store.budget(for: $0) }
        totals = BudgetID.allCases.map {
            let metrics = store.metrics(for: $0)
            return [metrics.totalIncome, metrics.totalExpenses, metrics.remainder, metrics.primaryValue]
        }
        links = store.businessSalaries
        settings = store.settings
        selection = store.selectedBudgetID
        revision = store.contentRevision
        savedSettings = defaults.data(forKey: "appSettings")
        savedSelection = defaults.string(forKey: "selectedBudgetID")
        changedAt = defaults.double(forKey: "cloudSyncLastLocalChangeAt")
        folder = defaults.string(forKey: "syncFolderName")
        anchor = defaults.string(forKey: "folderSyncLastSyncedStateFingerprint")
        bookmark = defaults.data(forKey: "syncFolderBookmark")
        savedSyncDate = defaults.object(forKey: "folderSyncLastCompletedAt") as? Date
        pendingSync = defaults.object(forKey: "pendingFolderSync") as? Bool
        pendingBackup = store.hasPendingBackup
    }
}

@MainActor
func checkAlert(_ store: BudgetStore, _ title: String, _ message: String, line: UInt = #line) {
    let ui = UIStrings(language: store.language)
    XCTAssertEqual(store.alertState?.title, ui.text(title), line: line)
    XCTAssertEqual(store.alertState?.message, ui.text(message), line: line)
}

func setWritable(_ url: URL, _ writable: Bool) throws {
    try FileManager.default.setAttributes([.posixPermissions: writable ? 0o700 : 0o500], ofItemAtPath: url.path)
}

private final class HistoryRemovalManager: FileManager, @unchecked Sendable {
    let blocked = OSAllocatedUnfairLock(initialState: true)

    override func removeItem(at url: URL) throws {
        if url.deletingLastPathComponent().lastPathComponent == "History", blocked.withLock({ $0 }) {
            throw CocoaError(.fileWriteNoPermission)
        }
        try super.removeItem(at: url)
    }
}

private final class ConcurrentBackupManager: FileManager, @unchecked Sendable {
    let replacement = OSAllocatedUnfairLock<Data?>(initialState: nil)

    override func attributesOfItem(atPath path: String) throws -> [FileAttributeKey: Any] {
        let url = URL(fileURLWithPath: path)
        let archive = url.lastPathComponent.hasPrefix("automatic-")
        if archive || url.lastPathComponent == "latest.expenses-backup.json" {
            let history = archive ? url.deletingLastPathComponent() : url.deletingLastPathComponent().appendingPathComponent("History")
            let latest = history.deletingLastPathComponent().appendingPathComponent("latest.expenses-backup.json")
            try replacement.withLock { bytes in
                guard let pending = bytes,
                      try contentsOfDirectory(atPath: history.path).contains(where: { $0.hasPrefix("automatic-") })
                else { return }
                // Another writer wins after the previous bytes have been archived.
                try overwriteBackupInPlace(latest, with: pending)
                bytes = nil
            }
        }
        return try super.attributesOfItem(atPath: path)
    }
}

extension RecoveryAndWriteTests {
    func testConcurrentLatestReplacementRollsBackArchiveAndRetriesPendingBackup() async throws {
        let files = ConcurrentBackupManager()
        backups = LocalBackupService(directoryURL: directory, fileManager: files)
        let store = await open()
        await store.flushPendingBackup()
        var saved = source(store, amount: 12)
        saved.createdAt = Date(timeIntervalSince1970: 1_720_100_000)
        saved.updatedAt = saved.createdAt
        saved.settings.annualWithdrawal.withdrawn = 11
        try backups.exportData(for: saved).write(to: latest, options: .atomic)
        try files.setAttributes([.modificationDate: saved.createdAt], ofItemAtPath: latest.path)
        saved.settings.annualWithdrawal.withdrawn = 22
        let external = try backups.exportData(for: saved)
        files.replacement.withLock { $0 = external }
        XCTAssertTrue(store.updateAnnualWithdrawal(.init(withdrawn: 31)))
        let before = try StoreObservation(store, defaults, path)
        await store.flushPendingBackup()
        checkAlert(store, "automaticBackupFailed", "backupStorageUnavailable")
        XCTAssertTrue(store.hasPendingBackup)
        XCTAssertEqual(try StoreObservation(store, defaults, path), before)
        XCTAssertEqual(try Data(contentsOf: latest), external)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: history.path), [])

        store.alertState = nil
        XCTAssertTrue(store.updateAnnualWithdrawal(.init(withdrawn: 32)))
        await store.flushPendingBackup()
        XCTAssertNil(store.alertState)
        XCTAssertFalse(store.hasPendingBackup)
        let committed = try Data(contentsOf: latest)
        XCTAssertEqual(try backups.importedEnvelope(from: committed).settings.annualWithdrawal.withdrawn, 32)
        let rows = try backups.availableSnapshots()
        XCTAssertEqual(rows.map(\.label), ["automatic"])
        let id = try XCTUnwrap(rows.first?.id)
        XCTAssertEqual(try Data(contentsOf: history.appendingPathComponent(id)), external)
        backups = LocalBackupService(directoryURL: directory)
        let reopened = await open()
        await reopened.flushPendingBackup()
        XCTAssertEqual(reopened.settings.annualWithdrawal.withdrawn, 32)
        XCTAssertFalse(reopened.hasPendingBackup)
        XCTAssertEqual(try backups.availableSnapshots().map(\.id), [id])
        XCTAssertEqual(try backups.loadSnapshot(id: id), saved)
        XCTAssertEqual(try Data(contentsOf: latest), committed)
    }

    func testManualCleanupRetriesWithoutRepeatingTheCommittedSnapshot() async throws {
        try await checkHistoryCleanup(manual: true)
    }

    func testAutomaticCleanupRetriesWithoutRepeatingTheCommittedArchive() async throws {
        try await checkHistoryCleanup(manual: false)
    }

    private func checkHistoryCleanup(manual: Bool) async throws {
        let files = HistoryRemovalManager()
        backups = LocalBackupService(directoryURL: directory, fileManager: files)
        let store = await open()
        await store.flushPendingBackup()
        let previous = try Data(contentsOf: latest)
        let ledger = try Data(contentsOf: path)
        var oldest: [String] = []
        for index in 1...30 {
            let url = try backups.createSnapshot(source(store, amount: Double(index)), label: "manual")
            oldest.append(url.lastPathComponent)
            try files.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(index))],
                                    ofItemAtPath: url.path)
        }
        func historyBytes() throws -> [String: Data] {
            let urls = try files.contentsOfDirectory(at: history, includingPropertiesForKeys: nil)
            return try Dictionary(uniqueKeysWithValues: urls.map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
        }
        func checkPending(_ current: BudgetStore, line: UInt = #line) {
            checkAlert(current, "backupCleanupFailed", "fileNoPermission", line: line)
            XCTAssertTrue(current.hasPendingBackup, line: line)
            XCTAssertTrue(current.hasPendingHistoryCleanup, line: line)
            XCTAssertFalse(defaults.bool(forKey: "pendingAutomaticBackup"), line: line)
            XCTAssertTrue(current.canEdit, line: line)
        }
        let initial = try historyBytes()
        XCTAssertEqual(initial.count, 30)
        if manual {
            store.createLocalBackup()
            try await waitUntil { store.alertState != nil }
        } else {
            XCTAssertTrue(store.updateAnnualWithdrawal(.init(withdrawn: 37)))
            await store.flushPendingBackup()
        }
        checkPending(store)
        var expected = try historyBytes()
        XCTAssertEqual(expected.count, 31)
        XCTAssertEqual(expected.filter { initial[$0.key] != nil }, initial)
        let committedID = try XCTUnwrap(expected.keys.first { initial[$0] == nil })
        XCTAssertEqual(try backups.availableSnapshots().first { $0.id == committedID }?.label,
                       manual ? "manual" : "automatic")
        let committed = try Data(contentsOf: latest)
        if manual {
            XCTAssertEqual(committed, previous)
            let copy = try backups.loadSnapshot(id: committedID)
            XCTAssertEqual(copy.settings, store.settings)
            XCTAssertEqual(copy.budgets, store.budgets)
            XCTAssertEqual(copy.selectedBudgetID, store.selectedBudgetID)
        } else {
            XCTAssertEqual(expected[committedID], previous)
            XCTAssertEqual(try backups.importedEnvelope(from: committed).settings.annualWithdrawal.withdrawn, 37)
        }
        let pending = try StoreObservation(store, defaults, path)
        store.alertState = nil
        await store.flushPendingBackup()
        checkPending(store)
        XCTAssertEqual(try StoreObservation(store, defaults, path), pending)
        XCTAssertEqual(try historyBytes(), expected)
        XCTAssertEqual(try Data(contentsOf: latest), committed)

        files.blocked.withLock { $0 = false }
        store.alertState = nil
        await store.flushPendingBackup()
        expected[oldest[0]] = nil
        XCTAssertFalse(store.hasPendingBackup)
        XCTAssertNil(store.alertState)
        XCTAssertEqual(try historyBytes(), expected)
        XCTAssertEqual(try Data(contentsOf: latest), committed)
        try await waitUntil { store.historyStatus != .loading }
        XCTAssertEqual(Set(store.localBackupSnapshots.map(\.id)), Set(expected.keys))
        store.createLocalBackup()
        try await waitUntil { store.alertState != nil }
        checkAlert(store, "backupCreatedTitle", "backupCreatedMessage")
        let afterManual = try historyBytes()
        let distinct = try XCTUnwrap(afterManual.keys.first { expected[$0] == nil })
        expected[oldest[1]] = nil
        expected[distinct] = afterManual[distinct]
        XCTAssertEqual(afterManual, expected)
        XCTAssertEqual(try backups.loadSnapshot(id: distinct).settings, store.settings)

        // A later edit must still be backed up while the history cannot be pruned.
        files.blocked.withLock { $0 = true }
        var newest = committed
        for value in [41.0, 42.0] {
            store.alertState = nil
            XCTAssertTrue(store.updateAnnualWithdrawal(.init(withdrawn: value)))
            await store.flushPendingBackup()
            checkPending(store)
            let later = try historyBytes()
            let laterID = try XCTUnwrap(later.keys.first { expected[$0] == nil })
            expected[laterID] = newest
            XCTAssertEqual(later, expected)
            newest = try Data(contentsOf: latest)
            XCTAssertEqual(try backups.importedEnvelope(from: newest).settings.annualWithdrawal.withdrawn, value)
            // Even after a clock rollback the last committed archive stays protected on reopen.
            if value == 42 {
                try files.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)],
                                        ofItemAtPath: history.appendingPathComponent(laterID).path)
            }
        }
        backups = LocalBackupService(directoryURL: directory, fileManager: files)
        let reopened = await open()
        await reopened.flushPendingBackup()
        checkPending(reopened)
        XCTAssertEqual(try historyBytes(), expected)
        XCTAssertEqual(try Data(contentsOf: latest), newest)
        files.blocked.withLock { $0 = false }
        reopened.alertState = nil
        await reopened.flushPendingBackup()
        await reopened.handleAppActivation()
        expected[oldest[2]] = nil
        expected[oldest[3]] = nil
        XCTAssertNil(reopened.alertState)
        XCTAssertFalse(reopened.hasPendingBackup)
        XCTAssertEqual(reopened.settings.annualWithdrawal.withdrawn, 42)
        XCTAssertEqual(try Data(contentsOf: path), ledger)
        XCTAssertEqual(try Data(contentsOf: latest), newest)
        XCTAssertEqual(try historyBytes(), expected)
        XCTAssertEqual(Set(try backups.availableSnapshots().map(\.id)), Set(expected.keys))
    }
}

extension RecoveryAndWriteTests {
    private var latest: URL { directory.appendingPathComponent("latest.expenses-backup.json") }
    private var history: URL { directory.appendingPathComponent("History") }

    func testEveryLedgerEditRollsBackOnWriteFailureAndRetriesExactlyOnce() async throws {
        let store = await open()
        let income = store.budget(for: .poland).sections[0].id
        let date = Calendar.current.startOfDay(for: Date().addingTimeInterval(86400))
        let pay = SalaryTaxDetails.calculate(grossAmount: 100, taxPercent: 10)
        func company() -> BudgetSection { store.budget(for: .business).sections.last! }
        let cases: [(String, () -> Bool, Double, Double)] = [
            ("add section", { store.addSection(title: "Payroll", kind: .expense, to: .business) }, 0, 0),
            ("create", {
                store.upsertEntry(budgetID: .business, sectionID: company().id, entryID: nil,
                                  name: "Pay", amount: 90, currency: .pln, taxDetails: pay)
            }, 100, 90),
            ("edit", {
                let row = company().items[0]
                return store.upsertEntry(budgetID: .business, sectionID: company().id, entryID: row.id,
                    name: "Raise", amount: 160, currency: .pln,
                    taxDetails: .calculate(grossAmount: 200, taxPercent: 20), expectedEntry: row)
            }, 200, 160),
            ("delete", {
                let row = company().items[0]
                return store.deleteEntry(row.id, from: company().id, in: .business, expectedEntry: row)
            }, 0, 0),
            ("payday", { store.updatePayday(date, for: .poland) }, 0, 0),
            ("clear", { store.clearPayday(for: .poland) }, 0, 0),
            ("legacy", {
                store.upsertEntry(budgetID: .poland, sectionID: income, entryID: nil,
                                  name: "Transfer", amount: 90, currency: .pln, taxDetails: pay)
            }, 0, 90),
            ("move", {
                let row = store.budget(for: .poland).sections[0].items[0]
                return store.moveSalaryToBusiness(entryID: row.id, sectionID: income)
            }, 100, 90),
            ("delete section", {
                let section = store.budget(for: .business).sections.first { !$0.items.isEmpty }!
                return store.deleteSection(section.id, from: .business)
            }, 0, 0)
        ]
        for (name, operation, expense, income) in cases {
            await store.flushPendingBackup()
            let before = try StoreObservation(store, defaults, path)
            let previous = try Data(contentsOf: latest)
            let ids = try backups.availableSnapshots().map(\.id)
            store.alertState = nil
            try setWritable(root, false)
            let failed = await store.edit(operation)
            try setWritable(root, true)
            XCTAssertFalse(failed, name)
            checkAlert(store, "saveFailedTitle", "fileNoPermission")
            XCTAssertEqual(try StoreObservation(store, defaults, path), before, name)
            XCTAssertEqual(try Data(contentsOf: latest), previous, name)
            XCTAssertEqual(try backups.availableSnapshots().map(\.id), ids, name)
            store.alertState = nil
            let success = await store.edit(operation)
            guard success else { return XCTFail("Retry failed for " + name) }
            XCTAssertNil(store.alertState, name)
            XCTAssertEqual(store.contentRevision, before.revision + 1, name)
            XCTAssertTrue(store.hasPendingBackup)
            XCTAssertEqual(store.metrics(for: .business).totalExpenses, expense, name)
            XCTAssertEqual(store.metrics(for: .poland).totalIncome, income, name)
            XCTAssertEqual(store.businessSalaries.map(\.amount), expense == 0 ? [] : [income], name)
            XCTAssertEqual(store.budget(for: .poland).payday, name == "payday" ? date : nil, name)
            if name == "add section" { XCTAssertEqual(company().title, "Payroll") }
            if name == "move" { XCTAssertTrue(store.budget(for: .poland).sections[0].items.isEmpty) }
            if name == "delete section" {
                XCTAssertEqual(store.budget(for: .business).sections.count, before.budgets[2].sections.count - 1)
            }
            guard case .loaded(let saved) = storage.loadBudgets() else { return XCTFail(name) }
            XCTAssertEqual(saved, store.budgets, name)
        }
        await store.flushPendingBackup()
        let reopened = await open()
        XCTAssertEqual(reopened.budgets, store.budgets)
        XCTAssertEqual(reopened.businessSalaries, [])
    }
}

extension RecoveryAndWriteTests {
    private func source(_ store: BudgetStore, amount: Double) -> AppBackupEnvelope {
        var budgets = store.budgets
        budgets[1].sections[0].items = [BudgetEntry(name: "New", amount: amount, currency: .pln)]
        return AppBackupEnvelope(updatedAt: Date(), budgets: budgets,
                                 settings: AppSettings(annualWithdrawal: .init(withdrawn: amount * 2)),
                                 selectedBudgetID: .business)
    }

    private func checkRestored(_ store: BudgetStore, _ source: AppBackupEnvelope) {
        XCTAssertTrue(store.canEdit)
        XCTAssertEqual(store.budgets, source.budgets)
        XCTAssertEqual(store.metrics(for: .poland).totalIncome, source.budgets[1].sections[0].items[0].amount)
        XCTAssertEqual(store.selectedBudgetID, source.selectedBudgetID)
        XCTAssertEqual(store.settings, source.settings)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.appendingPathExtension("restore").path))
    }

    func testJournalAndReplacementFailuresPreserveSourcesAndRetry() async throws {
        for (index, step) in [BudgetPersistence.RestoreStep.journal, .replacement].enumerated() {
            let blocked = OSAllocatedUnfairLock(initialState: true)
            storage = BudgetPersistence(storageURL: path) { current in
                if current == step && blocked.withLock({ $0 }) { throw BudgetPersistence.StorageError.storageUnavailable }
            }
            let store = await open()
            await store.flushPendingBackup()
            let backup = source(store, amount: Double(index + 11))
            let id = try backups.createSnapshot(backup, label: "manual").lastPathComponent
            let snapshot = history.appendingPathComponent(id)
            let bytes = try Data(contentsOf: snapshot)
            let previous = try Data(contentsOf: latest)
            let before = try StoreObservation(store, defaults, path)
            func restore() async throws {
                store.alertState = nil
                if step == .journal { store.restoreImportedBackup(backup) }
                else { store.restoreLocalBackup(snapshotID: id) }
                try await waitUntil { store.alertState != nil }
            }
            try await restore()
            checkAlert(store, "saveFailedTitle", "storageUnavailable")
            XCTAssertEqual(try StoreObservation(store, defaults, path), before)
            XCTAssertEqual(try Data(contentsOf: latest), previous)
            XCTAssertEqual(try Data(contentsOf: snapshot), bytes)
            XCTAssertFalse(FileManager.default.fileExists(atPath: path.appendingPathExtension("restore").path))
            let label = step == .journal ? "before-file-import" : "before-local-restore"
            let safety = try XCTUnwrap(backups.availableSnapshots().first { $0.label == label })
            let archived = try backups.loadSnapshot(id: safety.id)
            XCTAssertEqual(archived.budgets, before.budgets)
            XCTAssertEqual(archived.settings, before.settings)
            blocked.withLock { $0 = false }
            try await restore()
            checkRestored(store, backup)
            XCTAssertEqual(store.contentRevision, before.revision + 1)
            await store.flushPendingBackup()
            let reopened = await open()
            checkRestored(reopened, backup)
            await reopened.flushPendingBackup()
        }
    }

    func testCleanupFailureBlocksWritesAndCompletedReplayNeverRevertsLaterChanges() async throws {
        let blocked = OSAllocatedUnfairLock(initialState: true)
        storage = BudgetPersistence(storageURL: path) { step in
            if step == .cleanup && blocked.withLock({ $0 }) { throw BudgetPersistence.StorageError.storageUnavailable }
        }
        let store = await open()
        await store.flushPendingBackup()
        XCTAssertTrue(store.updateAnnualWithdrawal(.init(withdrawn: 13)))
        let backup = source(store, amount: 27)
        let journal = path.appendingPathExtension("restore")
        let previous = try Data(contentsOf: latest)
        store.restoreImportedBackup(backup)
        try await waitUntil { store.alertState != nil }
        checkAlert(store, "saveFailedTitle", "storageUnavailable")
        XCTAssertFalse(store.canEdit)
        XCTAssertFalse(store.updateAnnualWithdrawal(.init(withdrawn: 88)))
        // The pre-restore debounced backup must not publish the old settings.
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(store.hasPendingBackup)
        await store.flushPendingBackup()
        XCTAssertEqual(try Data(contentsOf: latest), previous)
        let committed = try Data(contentsOf: path)
        let pending = try legacyJournal(at: journal)
        try pending.write(to: journal, options: .atomic)
        let interrupted = await open()
        XCTAssertFalse(interrupted.canEdit)
        checkAlert(interrupted, "loadFailedTitle", "storageUnavailable")
        XCTAssertEqual(try Data(contentsOf: journal), pending)
        XCTAssertEqual(try Data(contentsOf: path), committed)
        blocked.withLock { $0 = false }
        await store.handleAppActivation()
        checkRestored(store, backup)
        XCTAssertTrue(store.updateAnnualWithdrawal(.init(withdrawn: 89)))
        store.selectBudget(.poland)
        await store.flushPendingBackup()
        let later = try StoreObservation(store, defaults, path)
        try pending.write(to: journal)
        await store.handleAppActivation()
        XCTAssertEqual(try StoreObservation(store, defaults, path), later)
        // Rechecking a restore also processes pending work without a restart.
        blocked.withLock { $0 = true }
        store.alertState = nil
        store.restoreImportedBackup(backup)
        try await waitUntil { store.alertState != nil }
        checkAlert(store, "saveFailedTitle", "storageUnavailable")
        XCTAssertEqual(try StoreObservation(store, defaults, path), later)
        XCTAssertEqual(try Data(contentsOf: journal), pending)
        blocked.withLock { $0 = false }
        let reopened = await open()
        XCTAssertTrue(reopened.canEdit)
        XCTAssertEqual(reopened.settings.annualWithdrawal.withdrawn, 89)
        XCTAssertEqual(reopened.selectedBudgetID, .poland)
        XCTAssertEqual(defaults.double(forKey: "cloudSyncLastLocalChangeAt"), later.changedAt)
        XCTAssertEqual(try Data(contentsOf: path), committed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
        let accepted = await reopened.edit { reopened.addSection(title: "After recovery", kind: .income, to: .poland) }
        XCTAssertTrue(accepted)
        await reopened.flushPendingBackup()
        let newest = try Data(contentsOf: path)
        let ids = try backups.availableSnapshots().map(\.id)
        try pending.write(to: journal)
        let again = await open()
        await again.flushPendingBackup()
        XCTAssertTrue(again.canEdit)
        XCTAssertEqual(again.budget(for: .poland).sections.last?.title, "After recovery")
        XCTAssertEqual(again.settings.annualWithdrawal.withdrawn, 89)
        XCTAssertEqual(try Data(contentsOf: path), newest)
        XCTAssertEqual(try backups.availableSnapshots().map(\.id), ids)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
    }

    func testManualAutomaticAndSafetyCopiesRetryWithoutLosingLatestOrHistory() async throws {
        let store = await open()
        await store.flushPendingBackup()
        for kind in ["manual", "automatic", "import", "latest", "history"] {
            let target = source(store, amount: store.metrics(for: .poland).totalIncome + 8)
            var id: String?
            if kind == "latest" { try backups.saveAutomaticBackup(target) }
            if kind == "history" { id = try backups.createSnapshot(target, label: "manual").lastPathComponent }
            if kind == "automatic" { XCTAssertTrue(store.updateAnnualWithdrawal(.init(withdrawn: 31))) }
            let before = try StoreObservation(store, defaults, path)
            let previous = try Data(contentsOf: latest)
            let ids = try backups.availableSnapshots().map(\.id)
            func perform() async throws {
                store.alertState = nil
                switch kind {
                case "manual": store.createLocalBackup()
                case "automatic": await store.flushPendingBackup()
                case "import": store.restoreImportedBackup(target)
                case "latest": store.restoreLatestLocalBackup()
                default: store.restoreLocalBackup(snapshotID: id)
                }
                if kind != "automatic" { try await waitUntil { store.alertState != nil } }
            }
            try setWritable(history, false)
            try await perform()
            try setWritable(history, true)
            let titles = ["manual": "createBackupFailed", "automatic": "automaticBackupFailed", "import": "importBackupFailed"]
            checkAlert(store, titles[kind] ?? "restoreLocalBackupFailed", "fileNoPermission")
            XCTAssertEqual(try StoreObservation(store, defaults, path), before, kind)
            XCTAssertEqual(try Data(contentsOf: latest), previous)
            XCTAssertEqual(try backups.availableSnapshots().map(\.id), ids)
            if kind == "automatic" { XCTAssertTrue(store.updateAnnualWithdrawal(.init(withdrawn: 32))) }
            try await perform()
            await store.flushPendingBackup()
            switch kind {
            case "manual":
                checkAlert(store, "backupCreatedTitle", "backupCreatedMessage")
                let copies = try backups.availableSnapshots().filter { $0.label == "manual" }
                XCTAssertEqual(copies.count, 1)
                XCTAssertEqual(try backups.loadSnapshot(id: XCTUnwrap(copies.first).id).budgets, before.budgets)
            case "automatic":
                XCTAssertNil(store.alertState)
                XCTAssertFalse(store.hasPendingBackup)
                let latest = try await backups.loadLatestAvailableBackupAsync()
                XCTAssertEqual(latest.settings.annualWithdrawal.withdrawn, 32)
                let count = try backups.availableSnapshots().count
                await store.flushPendingBackup()
                XCTAssertEqual(try backups.availableSnapshots().count, count)
            default:
                checkRestored(store, target)
                let label = kind == "import" ? "before-file-import" : "before-local-restore"
                let safety = try XCTUnwrap(backups.availableSnapshots().first { $0.label == label })
                XCTAssertEqual(try backups.loadSnapshot(id: safety.id).budgets, before.budgets)
            }
        }
    }
}

extension RecoveryAndWriteTests {
    func testMissingPreviewsAndLatestSettingsRecoverAfterSourceReturns() async throws {
        let initial = await open()
        await initial.flushPendingBackup()
        XCTAssertTrue(initial.updateAnnualWithdrawal(.init(withdrawn: 91)))
        await initial.flushPendingBackup()
        let damaged = Data("broken".utf8)
        defaults.set(damaged, forKey: "appSettings")
        let store = await open()
        let before = try StoreObservation(store, defaults, path)
        let moved = root.appendingPathComponent("Moved")
        try FileManager.default.moveItem(at: directory, to: moved)
        let id = try XCTUnwrap(LocalBackupService(directoryURL: moved).availableSnapshots().first?.id)
        for snapshot in [nil, id] {
            store.alertState = nil
            let missing = await store.previewLocalBackup(snapshotID: snapshot)
            XCTAssertNil(missing)
            checkAlert(store, "restoreLocalBackupFailed", "backupNotFound")
            store.alertState = nil
            store.restoreLocalBackup(snapshotID: snapshot)
            try await waitUntil { store.alertState != nil }
            checkAlert(store, "restoreLocalBackupFailed", "backupNotFound")
            XCTAssertEqual(try StoreObservation(store, defaults, path), before)
        }
        store.alertState = nil
        store.restoreSettingsFromLatestBackup()
        try await waitUntil { store.alertState != nil }
        checkAlert(store, "restoreSettingsFailed", "backupNotFound")
        XCTAssertEqual(try StoreObservation(store, defaults, path), before)
        try FileManager.default.moveItem(at: moved, to: directory)
        let latestPreview = await store.previewLocalBackup(snapshotID: nil)
        let previous = await store.previewLocalBackup(snapshotID: id)
        XCTAssertEqual(latestPreview?.envelope.settings.annualWithdrawal.withdrawn, 91)
        XCTAssertEqual(previous?.envelope.settings.annualWithdrawal.withdrawn, 0)
        store.alertState = nil
        store.restoreSettingsFromLatestBackup()
        try await waitUntil { store.alertState != nil }
        checkAlert(store, "settingsRestoredTitle", "settingsRestoredMessage")
        XCTAssertTrue(store.canEdit)
        XCTAssertEqual(try Data(contentsOf: path), before.ledger)
        XCTAssertEqual(defaults.data(forKey: "appSettingsBeforeRecovery"), damaged)
        await store.flushPendingBackup()
        let reopened = await open()
        XCTAssertEqual(reopened.settings.annualWithdrawal.withdrawn, 91)
    }

    func testSettingsRecoveryRechecksPrimaryBeforeRestoreOrReset() async throws {
        let current = await open()
        XCTAssertTrue(current.updateAnnualWithdrawal(.init(withdrawn: 57)))
        await current.flushPendingBackup()
        for reset in [false, true] {
            let damaged = Data("bad".utf8)
            defaults.set(damaged, forKey: "appSettings")
            let store = await open()
            let moved = root.appendingPathComponent("Previous")
            try FileManager.default.moveItem(at: path, to: moved)
            try Data("different".utf8).write(to: path)
            let before = try StoreObservation(store, defaults, path)
            func recover() async {
                store.alertState = nil
                if reset { store.resetUnreadableSettings() }
                else { await store.restoreSettings(current.settings, revision: store.contentRevision) }
            }
            await recover()
            if reset { XCTAssertNil(store.alertState) }
            else { checkAlert(store, "localRestoreChangedTitle", "localRestoreChangedMessage") }
            XCTAssertTrue(store.needsSettingsRecovery)
            XCTAssertEqual(try StoreObservation(store, defaults, path), before)
            try FileManager.default.removeItem(at: path)
            try FileManager.default.moveItem(at: moved, to: path)
            let bytes = try Data(contentsOf: path)
            await recover()
            checkAlert(store, "settingsRestoredTitle", "settingsRestoredMessage")
            XCTAssertEqual(try Data(contentsOf: path), bytes)
            XCTAssertEqual(defaults.data(forKey: "appSettingsBeforeRecovery"), damaged)
            XCTAssertTrue(store.canEdit)
            await store.flushPendingBackup()
            let reopened = await open()
            XCTAssertEqual(reopened.settings.annualWithdrawal.withdrawn, reset ? 0 : 57)
            await reopened.flushPendingBackup()
        }
    }

    func testPreferencesAreGuardedDuringSavingAndRecoveryAndPersistAfterRepair() async throws {
        let initial = await open()
        await initial.flushPendingBackup()
        let section = initial.budget(for: .poland).sections[0].id
        let operations: [(BudgetStore) -> Void] = [
            { $0.setTheme(.light) },
            { $0.moveTabs(fromOffsets: [0], toOffset: 3) },
            { $0.setSystemBlock(.exchangeRates, hidden: true, in: .poland) },
            { $0.setSection(section, hidden: true, in: .poland) }
        ]
        func checkGuard(_ store: BudgetStore, _ prefix: String) throws {
            let before = try StoreObservation(store, defaults, path)
            for operation in operations {
                store.alertState = nil
                operation(store)
                checkAlert(store, prefix + "RecoveryRequiredTitle", prefix + "RecoveryRequiredMessage")
                XCTAssertEqual(try StoreObservation(store, defaults, path), before)
            }
            store.alertState = nil
            XCTAssertFalse(store.updateAnnualWithdrawal(.init(withdrawn: 75)))
            XCTAssertNil(store.alertState)
            XCTAssertEqual(try StoreObservation(store, defaults, path), before)
        }
        let db = storage
        let gate = DispatchSemaphore(value: 0)
        let ready = expectation(description: "save queue paused")
        let hold = Task {
            try await db.perform { _ in
                ready.fulfill()
                XCTAssertEqual(gate.wait(timeout: .now() + 5), .success)
            }
        }
        await fulfillment(of: [ready], timeout: 2)
        let saving = Task { await initial.edit { initial.addSection(title: "New", kind: .income, to: .poland) } }
        try await waitUntil { initial.isSaving }
        try checkGuard(initial, "data")
        initial.selectBudget(.business)
        XCTAssertNil(initial.alertState)
        XCTAssertEqual(initial.selectedBudgetID, .ukraine)
        initial.setLanguage(.russian)
        XCTAssertEqual(initial.language, .russian)
        gate.signal()
        try await hold.value
        let saved = await saving.value
        XCTAssertTrue(saved)
        await initial.flushPendingBackup()
        defaults.set(Data("broken".utf8), forKey: "appSettings")
        let store = await open()
        XCTAssertEqual(store.language, .russian)
        try checkGuard(store, "settings")
        let before = try StoreObservation(store, defaults, path)
        let rejected = await store.edit { store.deleteSection(section, from: .poland) }
        XCTAssertFalse(rejected)
        checkAlert(store, "changedDataTitle", "changedDataMessage")
        store.alertState = nil
        await store.refreshRates(for: .poland)
        await store.refreshAllRates()
        await store.refreshStaleRates()
        XCTAssertTrue(store.feedProgress.isEmpty)
        XCTAssertNil(store.alertState)
        XCTAssertEqual(try StoreObservation(store, defaults, path), before)
        store.createLocalBackup()
        checkAlert(store, "settingsRecoveryRequiredTitle", "settingsRecoveryRequiredMessage")
        store.selectBudget(.poland)
        XCTAssertEqual(store.selectedBudgetID, .poland)
        XCTAssertEqual(defaults.string(forKey: "selectedBudgetID"), "ukraine")
        store.setLanguage(.english)
        store.resetUnreadableSettings()
        XCTAssertTrue(store.canEdit)
        store.selectBudget(.business)
        for operation in operations { operation(store) }
        XCTAssertFalse(store.updateAnnualWithdrawal(.init(withdrawn: -.infinity)))
        XCTAssertTrue(store.updateAnnualWithdrawal(.init(withdrawn: 75)))
        await store.flushPendingBackup()
        let reopened = await open()
        XCTAssertEqual(reopened.language, .english)
        XCTAssertEqual(reopened.selectedBudgetID, .business)
        XCTAssertEqual(reopened.settings.theme, .light)
        XCTAssertEqual(reopened.settings.annualWithdrawal.withdrawn, 75)
        XCTAssertEqual(reopened.orderedBudgetIDs, [.poland, .business, .ukraine])
        XCTAssertTrue(reopened.isSystemBlockHidden(.exchangeRates, in: .poland))
        XCTAssertTrue(reopened.isSectionHidden(section, in: .poland))
        XCTAssertEqual(reopened.budget(for: .poland).sections.last?.title, "New")
    }
}

@MainActor
func seedLedgerIncome(_ store: BudgetStore, at url: URL) async throws {
    let section = store.budget(for: .poland).sections[0].id
    let saved = await store.edit {
        store.upsertEntry(budgetID: .poland, sectionID: section, entryID: nil,
                          name: "Income", amount: 111, currency: .pln)
    }
    XCTAssertTrue(saved)
    await store.flushPendingBackup()
    XCTAssertEqual(store.metrics(for: .poland).totalIncome, 111)
    // Use an exact second before opening the session so restoring the file date loses no precision.
    let timestamp = Date(timeIntervalSince1970: 1_720_100_000)
    try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: url.path)
}

func changedLedgerIncome(_ url: URL) throws -> Data {
    var bytes = try Data(contentsOf: url)
    let amount = try XCTUnwrap(bytes.range(of: Data(#""amount":111"#.utf8)))
    bytes.replaceSubrange(amount, with: Data(#""amount":222"#.utf8))
    return bytes
}

extension RecoveryAndWriteTests {
    func testInPlaceIncomeChangeAfterJournalPreservedUntilConfirmedImport() async throws {
        let ledger = path
        try await seedLedgerIncome(open(), at: ledger)
        storage = BudgetPersistence(storageURL: ledger) { step in
            if step == .replacement { try overwriteBackupInPlace(ledger, with: changedLedgerIncome(ledger)) }
        }
        let store = await open()
        await store.flushPendingBackup()
        let backup = source(store, amount: 333)
        let original = root.appendingPathComponent("Original")
        try FileManager.default.copyItem(at: path, to: original)
        let before = try StoreObservation(store, defaults, path)
        let previous = try Data(contentsOf: latest)
        store.restoreImportedBackup(backup)
        try await waitUntil { store.alertState != nil }
        checkAlert(store, "localRestoreChangedTitle", "localRestoreChangedMessage")
        XCTAssertEqual(try Data(contentsOf: path), try changedLedgerIncome(original))
        XCTAssertEqual(try StoreObservation(store, defaults, original), before)
        XCTAssertEqual(try Data(contentsOf: latest), previous)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.appendingPathExtension("restore").path))

        storage = BudgetPersistence(storageURL: path)
        let recovered = await open()
        XCTAssertEqual(recovered.metrics(for: .poland).totalIncome, 222)
        XCTAssertEqual(recovered.settings, before.settings)
        await recovered.flushPendingBackup()
        recovered.restoreImportedBackup(backup)
        try await waitUntil { recovered.alertState != nil }
        checkAlert(recovered, "fileImportedTitle", "fileImportedMessage")
        checkRestored(recovered, backup)
        let safety = try backups.availableSnapshots().filter { $0.label == "before-file-import" }
        let amounts = try safety.map { try backups.loadSnapshot(id: $0.id).budgets[1].sections[0].items.first?.amount }
        XCTAssertTrue(amounts.contains(222))
        await recovered.flushPendingBackup()
        let reopened = await open()
        checkRestored(reopened, backup)
    }

    func testInPlaceIncomeChangeBlocksUnrelatedEditAndRatesUntilReload() async throws {
        let rates = ExchangeRateService(bestChangeURL: nil) { _ in
            Data(#"[{"rates":[{"code":"USD","mid":4},{"code":"EUR","mid":4.3}]}]"#.utf8)
        }
        func session() async -> BudgetStore {
            await BudgetStore.open(persistence: storage, exchangeRateService: rates,
                                   localBackupService: backups, userDefaults: defaults)
        }
        try await seedLedgerIncome(open(), at: path)
        let store = await session()
        await store.flushPendingBackup()
        let previous = try Data(contentsOf: latest)
        let historyIDs = try backups.availableSnapshots().map(\.id)
        try overwriteBackupInPlace(path, with: changedLedgerIncome(path))
        let before = try StoreObservation(store, defaults, path)
        for refresh in [false, true] {
            store.alertState = nil
            if refresh {
                await store.refreshRates(for: .poland)
                XCTAssertEqual(store.feedProgress, [.nbp: true])
            } else {
                let accepted = await store.edit { store.addSection(title: "Payroll", kind: .expense, to: .business) }
                XCTAssertFalse(accepted)
            }
            checkAlert(store, "saveFailedTitle", "localChanged")
            XCTAssertEqual(try StoreObservation(store, defaults, path), before)
            XCTAssertEqual(try Data(contentsOf: latest), previous)
            XCTAssertEqual(try backups.availableSnapshots().map(\.id), historyIDs)
        }
        let recovered = await session()
        XCTAssertEqual(recovered.metrics(for: .poland).totalIncome, 222)
        let accepted = await recovered.edit { recovered.addSection(title: "Payroll", kind: .expense, to: .business) }
        XCTAssertTrue(accepted)
        await recovered.refreshRates(for: .poland)
        XCTAssertNil(recovered.alertState)
        XCTAssertEqual(recovered.budget(for: .poland).exchangePanel?.quotes.map(\.value), [4, 4.3])
        XCTAssertEqual(recovered.budget(for: .business).sections.filter { $0.title == "Payroll" }.count, 1)
        await recovered.flushPendingBackup()
        let reopened = await open()
        XCTAssertEqual(reopened.metrics(for: .poland).totalIncome, 222)
        XCTAssertEqual(reopened.budgets, recovered.budgets)
    }

    func testPrimaryChangesAfterJournalBeforeReplacement() async throws {
        let ledger = path
        let saved = root.appendingPathComponent("Saved")
        let external = Data("another writer".utf8)
        let blocked = OSAllocatedUnfairLock(initialState: true)
        storage = BudgetPersistence(storageURL: path) { step in
            if step == .replacement && blocked.withLock({ $0 }) {
                try FileManager.default.moveItem(at: ledger, to: saved)
                try external.write(to: ledger)
            }
        }
        let store = await open()
        await store.flushPendingBackup()
        let backup = source(store, amount: 23)
        let before = try StoreObservation(store, defaults, path)
        let previous = try Data(contentsOf: latest)
        store.restoreImportedBackup(backup)
        try await waitUntil { store.alertState != nil }
        checkAlert(store, "localRestoreChangedTitle", "localRestoreChangedMessage")
        XCTAssertEqual(try Data(contentsOf: path), external)
        XCTAssertEqual(try StoreObservation(store, defaults, saved), before)
        XCTAssertEqual(try Data(contentsOf: latest), previous)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.appendingPathExtension("restore").path))
        try FileManager.default.removeItem(at: path)
        try FileManager.default.moveItem(at: saved, to: path)
        blocked.withLock { $0 = false }
        store.alertState = nil
        store.restoreImportedBackup(backup)
        try await waitUntil { store.alertState != nil }
        checkAlert(store, "fileImportedTitle", "fileImportedMessage")
        checkRestored(store, backup)
        await store.flushPendingBackup()
        let reopened = await open()
        checkRestored(reopened, backup)
    }
}
