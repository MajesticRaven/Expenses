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
        XCTAssertNotNil(store.alertState)
        store.alertState = nil
        store.restoreImportedBackup(previous, expectedRevision: revision)
        XCTAssertNotNil(store.alertState)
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
