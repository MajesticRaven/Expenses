import XCTest
@testable import Expenses

extension SettingsNormalizationTests {
    func testEditingAndDisplayingImportedHalfCentsUsesTheBudgetRoundingRule() throws {
        for language in AppLanguage.allCases {
            for value in [1.005, 1.125, -1.005, -1.125, 2.675] {
                let expected = SalaryTaxDetails.roundedMoney(value)
                let input = DisplayFormatter.editingAmount(value, language: language)
                XCTAssertEqual(try XCTUnwrap(DisplayFormatter.parseAmount(input, language: language)), expected)
                XCTAssertEqual(DisplayFormatter.amount(value, language: language),
                               DisplayFormatter.amount(expected, language: language))
                XCTAssertEqual(DisplayFormatter.amountWithCurrency(value, currency: .pln, language: language),
                               DisplayFormatter.amountWithCurrency(expected, currency: .pln, language: language))
            }
        }
    }

    func testSearchAfterLanguageChangeFindsTheSavedAndDisplayedCategoryNames() async throws {
        var poland = try XCTUnwrap(SeedData.defaultBudgets.first { $0.id == .poland })
        let index = try XCTUnwrap(poland.sections.firstIndex { $0.kind == .income })
        let entry = BudgetEntry(name: "Transfer", amount: 75, currency: .pln)
        poland.sections[index].items = [entry]

        for query in [poland.sections[index].title, "Income"] {
            let results = await BudgetSearchRequest(query: query, language: .english, budget: poland, company: nil).matches()
            XCTAssertEqual(results.map(\.id), [entry.id])
        }
    }
}

final class SettingsNormalizationTests: XCTestCase {
    func testCatalogUsesSelectedLanguageForLabelsAndArguments() {
        let english = UIStrings(language: .english)
        let russian = UIStrings(language: .russian)
        XCTAssertEqual(english.settings, "Settings")
        XCTAssertEqual(russian.settings, "Настройки")
        XCTAssertEqual(english.budgetTabTitle(for: .business), "Company")
        XCTAssertEqual(russian.budgetTabTitle(for: .business), "Компания")
        XCTAssertEqual(english.deleteCategoryConfirmationMessage(title: "Travel", entryCount: 2),
                       "The “Travel” category and all entries inside it (2) will be deleted.")
        XCTAssertEqual(russian.deleteCategoryConfirmationMessage(title: "Travel", entryCount: 2),
                       "Категория «Travel» и все записи внутри неё (2) будут удалены.")
        XCTAssertEqual(russian.errorDescription(CocoaError(.fileReadNoPermission)),
                       "У приложения нет доступа к этому файлу.")
        let section = BudgetSection(title: "Travel", kind: .expense, icon: "wallet.bifold",
                                    allowedCurrencies: [.pln], showsCurrencySubtitle: false, items: [])
        XCTAssertEqual(russian.displayTitle(for: section, in: .poland), "Travel")
    }

    @MainActor
    func testEnglishDefaultAndLastChoicePersistAcrossStoreRecreationAndImport() async throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
        }
        let persistence = BudgetPersistence(storageURL: root.appendingPathComponent("budgets.json"))
        let backups = LocalBackupService(directoryURL: root.appendingPathComponent("Backups"))
        func makeStore() -> BudgetStore {
            BudgetStore(persistence: persistence, localBackupService: backups, userDefaults: defaults)
        }

        XCTAssertEqual(makeStore().language, .english)
        defaults.removeObject(forKey: "preferredLanguage")
        defaults.set(try JSONEncoder().encode(AppSettings(language: .russian)), forKey: "appSettings")
        XCTAssertEqual(makeStore().language, .russian)

        var store = makeStore()
        store.setLanguage(.english)
        store = makeStore()
        XCTAssertEqual(store.language, .english)
        store.setLanguage(.russian)
        store = makeStore()
        XCTAssertEqual(store.language, .russian)

        let restore = AppBackupEnvelope(updatedAt: Date(), budgets: store.budgets,
                                        settings: AppSettings(language: .english, theme: .light),
                                        selectedBudgetID: .ukraine)
        store.restoreImportedBackup(restore)
        for _ in 0..<100 where store.settings.theme != .light { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(store.settings.theme, .light)
        XCTAssertEqual(store.language, .russian)
        XCTAssertEqual(makeStore().language, .russian)
    }

    func testLegacySettingsMissingNewFieldsUseDefaults() throws {
        let data = Data(
            """
            {
              "language": "english",
              "theme": "light",
              "tabOrder": ["poland", "ukraine", "business"]
            }
            """.utf8
        )

        let settings = try JSONDecoder().decode(AppSettings.self, from: data)

        XCTAssertEqual(settings.language, .english)
        XCTAssertEqual(settings.theme, .light)
        XCTAssertEqual(settings.tabOrder, [.poland, .ukraine, .business])
        XCTAssertTrue(settings.hiddenSystemBlocksByBudget.isEmpty)
        XCTAssertTrue(settings.hiddenSectionIDsByBudget.isEmpty)
        XCTAssertEqual(settings.annualWithdrawal.limit, 240_000)
        XCTAssertEqual(settings.annualWithdrawal.withdrawn, 0)
        XCTAssertEqual(settings.annualWithdrawal.remaining, 240_000)
        XCTAssertNil(settings.annualWithdrawal.updatedAt)
    }

    func testLegacyWithdrawalWithoutUpdateDatePreservesAmounts() throws {
        let data = Data(
            """
            {"annualWithdrawal": {"limit": 260000, "withdrawn": 183456.78}}
            """.utf8
        )

        let settings = try JSONDecoder().decode(AppSettings.self, from: data)

        XCTAssertEqual(settings.annualWithdrawal.limit, 260_000)
        XCTAssertEqual(settings.annualWithdrawal.withdrawn, 183_456.78)
        XCTAssertNil(settings.annualWithdrawal.updatedAt)
    }

    func testUnknownDisplayPreferencesPreserveWithdrawalAndRecognizedChoices() throws {
        let data = Data("""
            {
              "language": "french", "theme": "light",
              "tabOrder": ["poland", "unused"],
              "hiddenSystemBlocksByBudget": {"poland": ["payday", "unused"]},
              "annualWithdrawal": {"limit": 100, "withdrawn": 42.50}
            }
            """.utf8)
        let settings = try JSONDecoder().decode(AppSettings.self, from: data)
        XCTAssertEqual(settings.language, .english)
        XCTAssertEqual(settings.theme, .light)
        XCTAssertEqual(settings.tabOrder, [.poland])
        XCTAssertEqual(settings.hiddenSystemBlocksByBudget, ["poland": [.payday]])
        XCTAssertEqual(settings.annualWithdrawal.remaining, 57.5)
    }

    func testLegacyPaydayAndWithdrawalWithoutOffsetsKeepOriginalInstant() throws {
        var budget = SeedData.defaultBudgets[0]
        let date = Date(timeIntervalSince1970: 1_792_022_400)
        budget.payday = date
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        XCTAssertEqual(budget.paydayDate(in: calendar), date)
        XCTAssertEqual(AnnualWithdrawal(updatedAt: date).updateDate(in: calendar), date)
        XCTAssertFalse(AnnualWithdrawal(limit: 0.001).isValid)
        XCTAssertFalse(AnnualWithdrawal(updatedAt: date, updatedAtUTCOffset: .max).isValid)
        XCTAssertFalse(AnnualWithdrawal(updatedAt: Date(timeIntervalSince1970: 1e20)).isValid)
    }

    func testWithdrawalSubtractsDecimalCentsBeforeConvertingTotalsToDouble() {
        let withdrawal = AnnualWithdrawal(limit: 100_000_000_000_000.03, withdrawn: 100_000_000_000_000.02)
        XCTAssertEqual(withdrawal.remaining, 0.01)
        XCTAssertEqual(withdrawal.excess, 0)
    }

    func testWithdrawalRejectsNonFiniteUpdateDate() {
        let withdrawal = AnnualWithdrawal(updatedAt: Date(timeIntervalSince1970: .infinity))

        XCTAssertFalse(withdrawal.isValid)
        var settings = AppSettings(annualWithdrawal: withdrawal)
        settings = BudgetStore.normalizedSettings(settings, budgets: SeedData.defaultBudgets)
        XCTAssertEqual(settings.annualWithdrawal, AnnualWithdrawal())
    }

    func testInvalidTabAndHiddenSectionStateIsRemoved() {
        let budgets = SeedData.defaultBudgets
        let validBudgetID = budgets[0].id.rawValue
        let validSectionID = budgets[0].sections[0].id
        var settings = AppSettings()
        settings.tabOrder = [.poland, .poland]
        settings.annualWithdrawal = AnnualWithdrawal(limit: 0, withdrawn: -1)
        settings.hiddenSystemBlocksByBudget = [
            validBudgetID: [.exchangeRates],
            "deleted-budget": [.payday]
        ]
        settings.hiddenSectionIDsByBudget = [
            validBudgetID: [validSectionID, UUID()],
            "deleted-budget": [UUID()]
        ]

        let normalized = BudgetStore.normalizedSettings(settings, budgets: budgets)

        XCTAssertEqual(normalized.tabOrder, [.poland, .ukraine, .business])
        XCTAssertEqual(normalized.annualWithdrawal, AnnualWithdrawal())
        XCTAssertEqual(normalized.hiddenSystemBlocksByBudget, [validBudgetID: [.exchangeRates]])
        XCTAssertEqual(normalized.hiddenSectionIDsByBudget, [validBudgetID: [validSectionID]])
    }
}
