import XCTest
@testable import Expenses

final class SalaryTaxTests: XCTestCase {
    private var temporaryDirectory: URL!
    private var userDefaults: UserDefaults!

    override func setUpWithError() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ExpensesSalaryTaxTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        userDefaults = UserDefaults(suiteName: "ExpensesSalaryTaxTests-\(UUID().uuidString)")!
    }

    override func tearDownWithError() throws {
        if let temporaryDirectory {
            try? FileManager.default.removeItem(at: temporaryDirectory)
        }
    }

    func testLegacyEntryWithoutTaxFieldsDecodes() throws {
        let data = Data(
            """
            {
              "id": "00000000-0000-0000-0000-000000000001",
              "name": "Зарплата",
              "amount": 1000,
              "currency": "PLN"
            }
            """.utf8
        )

        let entry = try JSONDecoder().decode(BudgetEntry.self, from: data)

        XCTAssertEqual(entry.name, "Зарплата")
        XCTAssertEqual(entry.amount, 1000)
        XCTAssertNil(entry.grossAmount)
        XCTAssertNil(entry.taxPercent)
        XCTAssertNil(entry.taxAmount)
    }

    func testSalaryTaxCalculationUsesGrossPercentAndNet() {
        let details = SalaryTaxDetails.calculate(grossAmount: 10_000, taxPercent: 12)

        XCTAssertEqual(details.grossAmount, 10_000)
        XCTAssertEqual(details.taxPercent, 12)
        XCTAssertEqual(details.taxAmount, 1_200)
        XCTAssertEqual(details.netAmount, 8_800)

        let fractional = SalaryTaxDetails.calculate(grossAmount: 10.05, taxPercent: 10)
        XCTAssertEqual(fractional.taxAmount, 1.01)
        XCTAssertEqual(fractional.netAmount, 9.04)
        XCTAssertEqual(SalaryTaxDetails.roundedMoney(1.005), 1.01)
        XCTAssertTrue(SalaryTaxDetails.calculate(grossAmount: 100, taxPercent: -0.001).netAmount.isNaN)
    }

    @MainActor
    func testBalancePreservesSmallRemainderAcrossLargeTotalsAndExactFXHalfCent() throws {
        var budgets = SeedData.defaultBudgets
        let index = try XCTUnwrap(budgets.firstIndex { $0.id == .poland })
        budgets[index].exchangePanel?.quotes = [
            ExchangeQuote(title: "USD", sourceCurrency: .usd, targetCurrency: .pln, value: 3.5)
        ]
        budgets[index].sections[0].items = [
            BudgetEntry(name: "Income", amount: 10_000_000_000_000_000, currency: .pln),
            BudgetEntry(name: "Fractional conversion", amount: 0.29, currency: .usd)
        ]
        budgets[index].sections[1].items = [
            BudgetEntry(name: "Expense", amount: 10_000_000_000_000_000, currency: .pln)
        ]
        let persistence = BudgetPersistence(storageURL: temporaryDirectory.appendingPathComponent("budgets.json"))
        try persistence.saveBudgets(budgets)
        let store = makeStore()
        let metrics = store.metrics(for: .poland)
        XCTAssertEqual(metrics.remainder, 1.02)
        XCTAssertEqual(metrics.excludedEntryCount, 0)
    }

    @MainActor
    func testStoreRecalculatesDerivedTaxValuesBeforeSaving() {
        let store = makeStore()
        let sectionID = store.budget(for: .poland).sections.first { $0.kind == .income }!.id
        let inconsistentDetails = SalaryTaxDetails(
            grossAmount: 10_000,
            taxPercent: 12,
            taxAmount: 1,
            netAmount: 9_999
        )

        XCTAssertTrue(store.upsertEntry(
            budgetID: .poland,
            sectionID: sectionID,
            entryID: nil,
            name: "Salary",
            amount: 10_000,
            currency: .pln,
            taxDetails: inconsistentDetails
        ))

        let entry = store.budget(for: .poland).sections.first { $0.id == sectionID }!.items[0]
        XCTAssertEqual(entry.amount, 8_800)
        XCTAssertEqual(entry.taxAmount, 1_200)
    }

    @MainActor
    func testFXBalanceRoundsAfterSubtractingExactSubtotals() throws {
        var budgets = SeedData.defaultBudgets
        let index = try XCTUnwrap(budgets.firstIndex { $0.id == .business })
        budgets[index].exchangePanel?.quotes = [
            ExchangeQuote(title: "USD", sourceCurrency: .usd, targetCurrency: .pln, value: 3.5)
        ]
        budgets[index].sections[0].items = [BudgetEntry(name: "Income", amount: 100.29, currency: .usd)]
        budgets[index].sections[1].items = [BudgetEntry(name: "Expense", amount: 100.30, currency: .usd)]
        try BudgetPersistence(storageURL: temporaryDirectory.appendingPathComponent("budgets.json"))
            .saveBudgets(budgets)

        let metrics = makeStore().metrics(for: .business)
        XCTAssertEqual(metrics.totalIncome, 351.02)
        XCTAssertEqual(metrics.totalExpenses, 351.05)
        XCTAssertEqual(metrics.remainder, -0.04)
    }

    @MainActor
    func testRenamingAnImportedSalaryPreservesItsOriginalRounding() throws {
        var budgets = SeedData.defaultBudgets
        let index = try XCTUnwrap(budgets.firstIndex { $0.id == .business })
        let section = budgets[index].sections[1].id
        let entry = BudgetEntry(name: "Salary", amount: 9.05, currency: .pln, grossAmount: 10.05,
                                taxPercent: 10, taxAmount: 1, taxMode: .polishSalary)
        budgets[index].sections[1].items = [entry]
        try BudgetPersistence(storageURL: temporaryDirectory.appendingPathComponent("budgets.json"))
            .saveBudgets(budgets)
        let store = makeStore()

        XCTAssertTrue(store.upsertEntry(budgetID: .business, sectionID: section, entryID: entry.id,
                                        name: "Renamed", amount: 10.05, currency: .pln,
                                        taxDetails: SalaryTaxDetails.calculate(grossAmount: 10.05, taxPercent: 10),
                                        expectedEntry: entry))
        XCTAssertEqual(store.businessSalaries.first?.taxAmount, 1)
        XCTAssertEqual(store.metrics(for: .poland).totalIncome, 9.05)
    }

    @MainActor
    func testPolandMetricsUseNetSalaryAmount() {
        let store = makeStore()
        let sectionID = store.budget(for: .poland).sections.first { $0.kind == .income }!.id

        let didSave = store.upsertEntry(
            budgetID: .poland,
            sectionID: sectionID,
            entryID: nil,
            name: "Зарплата",
            amount: 10_000,
            currency: .pln,
            taxDetails: SalaryTaxDetails.calculate(grossAmount: 10_000, taxPercent: 12)
        )

        XCTAssertTrue(didSave)
        let metrics = store.metrics(for: store.budget(for: .poland))
        XCTAssertEqual(metrics.totalIncome, 8_800)
        XCTAssertEqual(metrics.remainder, 8_800)

        let expensesID = store.budget(for: .poland).sections.first { $0.kind == .expense }!.id
        for amount in [0.1, 0.2] {
            XCTAssertTrue(store.upsertEntry(budgetID: .poland, sectionID: sectionID, entryID: nil,
                                           name: "Small income", amount: amount, currency: .pln))
        }
        XCTAssertTrue(store.upsertEntry(budgetID: .poland, sectionID: expensesID, entryID: nil,
                                       name: "Small expense", amount: 0.3, currency: .pln))
        let fractionalMetrics = store.metrics(for: store.budget(for: .poland))
        XCTAssertEqual(fractionalMetrics.totalIncome, 8_800.3)
        XCTAssertEqual(fractionalMetrics.totalExpenses, 0.3)
        XCTAssertEqual(fractionalMetrics.remainder, 8_800)
    }

    @MainActor
    func testUkraineSalaryDoesNotApplyTaxMetadata() {
        let store = makeStore()
        let sectionID = store.budget(for: .ukraine).sections.first { $0.kind == .income }!.id

        let didSave = store.upsertEntry(
            budgetID: .ukraine,
            sectionID: sectionID,
            entryID: nil,
            name: "Зарплата",
            amount: 10_000,
            currency: .uah,
            taxDetails: SalaryTaxDetails.calculate(grossAmount: 10_000, taxPercent: 12)
        )

        XCTAssertTrue(didSave)
        let budget = store.budget(for: .ukraine)
        let entry = budget.sections.first { $0.id == sectionID }!.items[0]
        let metrics = store.metrics(for: budget)

        XCTAssertEqual(entry.amount, 10_000)
        XCTAssertNil(entry.grossAmount)
        XCTAssertNil(entry.taxPercent)
        XCTAssertNil(entry.taxAmount)
        XCTAssertEqual(metrics.totalIncome, 10_000)
    }

    @MainActor
    func testRenamingTaxedSalaryKeepsNetAmountAndTaxMode() {
        let store = makeStore()
        let sectionID = store.budget(for: .poland).sections.first { $0.kind == .income }!.id
        let details = SalaryTaxDetails.calculate(grossAmount: 10_000, taxPercent: 12)

        XCTAssertTrue(store.upsertEntry(
            budgetID: .poland,
            sectionID: sectionID,
            entryID: nil,
            name: "Зарплата",
            amount: 10_000,
            currency: .pln,
            taxDetails: details
        ))

        let entryID = store.budget(for: .poland).sections.first { $0.id == sectionID }!.items[0].id
        XCTAssertTrue(store.upsertEntry(
            budgetID: .poland,
            sectionID: sectionID,
            entryID: entryID,
            name: "Зарплата август",
            amount: 10_000,
            currency: .pln,
            taxDetails: details
        ))

        let renamed = store.budget(for: .poland).sections.first { $0.id == sectionID }!.items[0]
        XCTAssertEqual(renamed.amount, 8_800)
        XCTAssertEqual(renamed.taxMode, .polishSalary)
        XCTAssertTrue(renamed.usesSalaryTax)

        XCTAssertFalse(store.upsertEntry(
            budgetID: .poland,
            sectionID: sectionID,
            entryID: UUID(),
            name: "Зарплата август",
            amount: 10_000,
            currency: .pln,
            taxDetails: details
        ))
        XCTAssertEqual(store.budget(for: .poland).sections.first { $0.id == sectionID }?.items.count, 1)
    }

    func testLocalizedAmountEntryAndRoundTrips() {
        XCTAssertNil(DisplayFormatter.parseEditingAmount("1,005", language: .english))
        XCTAssertEqual(DisplayFormatter.parseEditingAmount("0,125", language: .english), 0.125)
        XCTAssertEqual(DisplayFormatter.parseEditingAmount("1,005.00", language: .english), 1_005)
        XCTAssertEqual(DisplayFormatter.parseAmount("1,234", language: .english), 1_234)
        XCTAssertEqual(DisplayFormatter.parseAmount("1,234", language: .russian), 1.234)
        XCTAssertEqual(DisplayFormatter.parseAmount("1,234,567.89", language: .english), 1_234_567.89)
        XCTAssertEqual(DisplayFormatter.parseAmount("1\u{a0}234,50", language: .russian), 1_234.5)
        XCTAssertEqual(DisplayFormatter.parseAmount("12,50", language: .english), 12.5)
        XCTAssertEqual(DisplayFormatter.parseAmount(".50", language: .russian), 0.5)
        for invalid in ["12 34", "1 2.50", "2\n345", "12,34.56", "1e3", "0xFF", "NaN"] {
            XCTAssertNil(DisplayFormatter.parseAmount(invalid, language: .english), invalid)
        }
        XCTAssertEqual(DisplayFormatter.editingAmount(0.25, language: .russian), "0,25")
        for language in AppLanguage.allCases {
            for value in [0.0, 0.01, 10, 1234.56, 240_000] {
                let editable = DisplayFormatter.editingAmount(value, language: language)
                XCTAssertEqual(DisplayFormatter.parseAmount(editable, language: language), value)
                XCTAssertEqual(DisplayFormatter.parseAmount(DisplayFormatter.amount(value, language: language),
                                                            language: language), value)
            }
        }
    }

    @MainActor
    func testInfiniteAmountIsRejected() {
        let store = makeStore()
        let sectionID = store.budget(for: .poland).sections.first { $0.kind == .expense }!.id

        XCTAssertFalse(store.upsertEntry(
            budgetID: .poland,
            sectionID: sectionID,
            entryID: nil,
            name: "Invalid",
            amount: .infinity,
            currency: .pln
        ))
        XCTAssertTrue(store.budget(for: .poland).sections.first { $0.id == sectionID }!.items.isEmpty)
        XCTAssertNil(DisplayFormatter.parseAmount("1e309"))
        XCTAssertEqual(DisplayFormatter.parseAmount("1\u{202F}234,50"), 1_234.5)
    }

    @MainActor
    func testCategoryCreationRejectsDuplicateDisplayTitlesInEitherLanguage() {
        let store = makeStore()
        store.setLanguage(.english)
        let originalSections = store.budget(for: .poland).sections
        XCTAssertFalse(store.addSection(title: "  INCOME  ", kind: .income, to: .poland))
        XCTAssertFalse(store.addSection(title: "Required expenses", kind: .expense, to: .poland))
        XCTAssertEqual(store.budget(for: .poland).sections, originalSections)
        XCTAssertTrue(store.addSection(title: "Freelance", kind: .income, to: .poland))
        store.setLanguage(.russian)
        XCTAssertFalse(store.addSection(title: "freelance", kind: .expense, to: .poland))
        XCTAssertEqual(store.budget(for: .poland).sections.count, originalSections.count + 1)
    }

    @MainActor
    func testDefaultExpenseCurrencyPoliciesArePreserved() {
        let store = makeStore()
        let ukraineExpense = store.budget(for: .ukraine).sections.first { $0.kind == .expense }
        let polandExpense = store.budget(for: .poland).sections.first { $0.kind == .expense }

        XCTAssertEqual(ukraineExpense?.allowedCurrencies, [.usd, .eur, .uah])
        XCTAssertEqual(polandExpense?.allowedCurrencies, [.pln])
    }

    @MainActor
    func testFailedPersistenceRollsBackEntryAndReportsFailure() throws {
        let invalidStorageURL = temporaryDirectory.appendingPathComponent("budgets-as-directory", isDirectory: true)
        try FileManager.default.createDirectory(at: invalidStorageURL, withIntermediateDirectories: true)
        let store = BudgetStore(
            persistence: BudgetPersistence(storageURL: invalidStorageURL),
            localBackupService: LocalBackupService(directoryURL: temporaryDirectory.appendingPathComponent("FailedWriteBackups")),
            userDefaults: userDefaults,
            calendar: Calendar(identifier: .gregorian)
        )
        let sectionID = store.budget(for: .poland).sections.first { $0.kind == .expense }!.id

        let didSave = store.upsertEntry(
            budgetID: .poland,
            sectionID: sectionID,
            entryID: nil,
            name: "Must roll back",
            amount: 100,
            currency: .pln
        )

        XCTAssertFalse(didSave)
        XCTAssertTrue(store.budget(for: .poland).sections.first { $0.id == sectionID }!.items.isEmpty)
        XCTAssertNotNil(store.alertState)
    }

    @MainActor
    func testCompanySalaryReservesGrossAndLinksNetThroughEditDeleteAndReload() throws {
        let store = makeStore()
        let sectionID = store.budget(for: .business).sections.first { $0.kind == .expense }!.id
        XCTAssertTrue(store.upsertEntry(
            budgetID: .business, sectionID: sectionID, entryID: nil, name: "Зарплата",
            amount: 10_000, currency: .pln,
            taxDetails: SalaryTaxDetails.calculate(grossAmount: 10_000, taxPercent: 12)
        ))
        let entry = try XCTUnwrap(store.businessSalaries.first)
        XCTAssertEqual(entry.amount, 8_800)
        XCTAssertEqual(entry.taxAmount, 1_200)
        XCTAssertEqual(store.metrics(for: store.budget(for: .business)).totalExpenses, 10_000)
        XCTAssertEqual(store.metrics(for: store.budget(for: .business)).remainder, -10_000)
        XCTAssertEqual(store.metrics(for: store.budget(for: .poland)).totalIncome, 8_800)
        XCTAssertTrue(store.budget(for: .poland).sections.flatMap(\.items).isEmpty)

        let reloaded = makeStore()
        XCTAssertEqual(reloaded.businessSalaries, [entry])
        XCTAssertEqual(reloaded.metrics(for: reloaded.budget(for: .poland)).totalIncome, 8_800)
        XCTAssertTrue(reloaded.upsertEntry(
            budgetID: .business, sectionID: sectionID, entryID: entry.id, name: "Сентябрь",
            amount: 12_000, currency: .pln,
            taxDetails: SalaryTaxDetails.calculate(grossAmount: 12_000, taxPercent: 15)
        ))
        XCTAssertEqual(reloaded.businessSalaries.count, 1)
        XCTAssertEqual(reloaded.businessSalaries.first?.name, "Сентябрь")
        XCTAssertEqual(reloaded.metrics(for: reloaded.budget(for: .poland)).totalIncome, 10_200)
        XCTAssertEqual(reloaded.metrics(for: reloaded.budget(for: .business)).totalExpenses, 12_000)
        reloaded.deleteEntry(entry.id, from: sectionID, in: .business)
        XCTAssertTrue(reloaded.businessSalaries.isEmpty)
        XCTAssertEqual(reloaded.metrics(for: reloaded.budget(for: .poland)).totalIncome, 0)
        XCTAssertEqual(reloaded.metrics(for: reloaded.budget(for: .business)).totalExpenses, 0)
    }

    @MainActor
    func testMovingLegacySalaryPreservesIncomeWithoutDoubleCounting() throws {
        let store = makeStore()
        let sectionID = store.budget(for: .poland).sections.first { $0.kind == .income }!.id
        XCTAssertTrue(store.upsertEntry(
            budgetID: .poland, sectionID: sectionID, entryID: nil, name: "Зарплата",
            amount: 10_000, currency: .pln,
            taxDetails: SalaryTaxDetails.calculate(grossAmount: 10_000, taxPercent: 12)
        ))
        let entry = try XCTUnwrap(store.budget(for: .poland).sections.flatMap(\.items).first)
        XCTAssertTrue(store.moveSalaryToBusiness(entryID: entry.id, sectionID: sectionID))
        XCTAssertFalse(store.moveSalaryToBusiness(entryID: entry.id, sectionID: sectionID))
        XCTAssertEqual(store.businessSalaries, [entry])
        XCTAssertTrue(store.budget(for: .poland).sections.flatMap(\.items).isEmpty)
        XCTAssertEqual(store.metrics(for: store.budget(for: .poland)).totalIncome, 8_800)
        XCTAssertEqual(store.metrics(for: store.budget(for: .business)).totalExpenses, 10_000)
        XCTAssertEqual(makeStore().businessSalaries, [entry])
    }

    @MainActor
    func testCompanySalaryBackupRoundTripAndInvalidTaxRejection() throws {
        let store = makeStore()
        let sectionID = store.budget(for: .business).sections.first { $0.kind == .expense }!.id
        for percent in [-1.0, 100, 120, .infinity] {
            XCTAssertFalse(store.upsertEntry(
                budgetID: .business, sectionID: sectionID, entryID: nil, name: "Зарплата",
                amount: 10_000, currency: .pln,
                taxDetails: SalaryTaxDetails.calculate(grossAmount: 10_000, taxPercent: percent)
            ))
        }
        XCTAssertTrue(store.businessSalaries.isEmpty)
        XCTAssertTrue(store.upsertEntry(
            budgetID: .business, sectionID: sectionID, entryID: nil, name: "Зарплата",
            amount: 10_000.01, currency: .pln,
            taxDetails: SalaryTaxDetails.calculate(grossAmount: 10_000.01, taxPercent: 12.34)
        ))
        let service = LocalBackupService(directoryURL: temporaryDirectory.appendingPathComponent("RoundTrip"))
        let envelope = AppBackupEnvelope(updatedAt: Date(), budgets: store.budgets,
                                        settings: store.settings, selectedBudgetID: .business)
        let restored = try service.importedEnvelope(from: service.exportData(for: envelope))
        XCTAssertEqual(restored.budgets, store.budgets)
        let entry = try XCTUnwrap(store.businessSalaries.first)
        XCTAssertEqual(entry.amount, 8_766.01)
        XCTAssertEqual(entry.taxAmount, 1_234)
    }

    @MainActor
    func testRemovingSalaryModeOrCategoryRemovesLinkedIncome() throws {
        let store = makeStore()
        let sectionID = store.budget(for: .business).sections.first { $0.kind == .expense }!.id
        for name in ["Первая", "Вторая"] {
            XCTAssertTrue(store.upsertEntry(
                budgetID: .business, sectionID: sectionID, entryID: nil, name: name,
                amount: 1_000, currency: .pln,
                taxDetails: SalaryTaxDetails.calculate(grossAmount: 1_000, taxPercent: 0)
            ))
        }
        XCTAssertEqual(store.metrics(for: store.budget(for: .poland)).totalIncome, 2_000)
        let entry = try XCTUnwrap(store.businessSalaries.first)
        XCTAssertTrue(store.upsertEntry(budgetID: .business, sectionID: sectionID, entryID: entry.id,
                                       name: "Обычный расход", amount: 100, currency: .pln))
        XCTAssertEqual(store.metrics(for: store.budget(for: .poland)).totalIncome, 1_000)
        XCTAssertEqual(store.metrics(for: store.budget(for: .business)).totalExpenses, 1_100)
        store.deleteSection(sectionID, from: .business)
        XCTAssertTrue(store.businessSalaries.isEmpty)
        XCTAssertEqual(store.metrics(for: store.budget(for: .poland)).totalIncome, 0)
    }

    @MainActor
    func testSalaryMigrationFailureRollsBackBothBudgets() throws {
        let store = makeStore()
        let sectionID = store.budget(for: .poland).sections.first { $0.kind == .income }!.id
        XCTAssertTrue(store.upsertEntry(
            budgetID: .poland, sectionID: sectionID, entryID: nil, name: "Зарплата",
            amount: 10_000, currency: .pln,
            taxDetails: SalaryTaxDetails.calculate(grossAmount: 10_000, taxPercent: 12)
        ))
        let entry = try XCTUnwrap(store.budget(for: .poland).sections.flatMap(\.items).first)
        let storageURL = temporaryDirectory.appendingPathComponent("budgets.json")
        try FileManager.default.removeItem(at: storageURL)
        try FileManager.default.createDirectory(at: storageURL, withIntermediateDirectories: false)
        XCTAssertFalse(store.moveSalaryToBusiness(entryID: entry.id, sectionID: sectionID))
        XCTAssertTrue(store.businessSalaries.isEmpty)
        XCTAssertEqual(store.metrics(for: store.budget(for: .poland)).totalIncome, 8_800)
        XCTAssertEqual(store.metrics(for: store.budget(for: .business)).totalExpenses, 0)
        XCTAssertNotNil(store.alertState)
    }

    @MainActor
    func testPaydayChangesReportPersistenceFailureWithoutLosingSavedDate() throws {
        let store = makeStore()
        let date = Calendar(identifier: .gregorian).startOfDay(for: Date())
        XCTAssertTrue(store.updatePayday(date, for: .poland))
        XCTAssertEqual(store.budget(for: .poland).payday, date)
        XCTAssertTrue(store.clearPayday(for: .poland))
        XCTAssertNil(store.budget(for: .poland).payday)
        XCTAssertTrue(store.updatePayday(date, for: .poland))
        let storageURL = temporaryDirectory.appendingPathComponent("budgets.json")
        try FileManager.default.removeItem(at: storageURL)
        try FileManager.default.createDirectory(at: storageURL, withIntermediateDirectories: false)
        XCTAssertFalse(store.clearPayday(for: .poland))
        XCTAssertEqual(store.budget(for: .poland).payday, date)
        XCTAssertFalse(store.updatePayday(date.addingTimeInterval(86_400), for: .poland))
        XCTAssertEqual(store.budget(for: .poland).payday, date)
        XCTAssertNotNil(store.alertState)
    }

    @MainActor
    func testSelectedDaysKeepTheirCalendarDateAfterReloadInAnotherTimeZone() throws {
        var warsaw = Calendar(identifier: .gregorian)
        warsaw.timeZone = try XCTUnwrap(TimeZone(identifier: "Europe/Warsaw"))
        var newYork = Calendar(identifier: .gregorian)
        newYork.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let today = warsaw.startOfDay(for: Date())
        let payday = try XCTUnwrap(warsaw.date(byAdding: .day, value: 7, to: today))
        let original = makeStore(calendar: warsaw)
        XCTAssertTrue(original.updatePayday(payday, for: .poland))
        XCTAssertFalse(original.updatePayday(today.addingTimeInterval(-1), for: .poland))
        XCTAssertEqual(original.budget(for: .poland).payday, payday)
        XCTAssertTrue(original.updateAnnualWithdrawal(AnnualWithdrawal(withdrawn: 150, updatedAt: today)))

        let restored = makeStore(calendar: newYork)
        let budget = restored.budget(for: .poland)
        let restoredPayday = try XCTUnwrap(restored.upcomingPayday(for: budget))
        let fields: Set<Calendar.Component> = [.year, .month, .day]
        XCTAssertEqual(newYork.dateComponents(fields, from: restoredPayday), warsaw.dateComponents(fields, from: payday))
        let saved = restored.settings.annualWithdrawal
        let restoredUpdate = try XCTUnwrap(saved.updateDate(in: newYork))
        XCTAssertEqual(newYork.dateComponents(fields, from: restoredUpdate), warsaw.dateComponents(fields, from: today))
        XCTAssertTrue(restored.updateAnnualWithdrawal(AnnualWithdrawal(withdrawn: 160, updatedAt: restoredUpdate)))
        XCTAssertEqual(restored.settings.annualWithdrawal.updatedAt, today)
        XCTAssertEqual(restored.settings.annualWithdrawal.updatedAtUTCOffset, saved.updatedAtUTCOffset)
        XCTAssertTrue(restored.clearPayday(for: .poland))
        XCTAssertNil(restored.budget(for: .poland).paydayUTCOffset)
    }

    @MainActor
    private func makeStore(calendar: Calendar = Calendar(identifier: .gregorian)) -> BudgetStore {
        BudgetStore(
            persistence: BudgetPersistence(storageURL: temporaryDirectory.appendingPathComponent("budgets.json")),
            localBackupService: LocalBackupService(directoryURL: temporaryDirectory.appendingPathComponent("Backups")),
            userDefaults: userDefaults,
            calendar: calendar
        )
    }
}

extension SalaryTaxTests {
    @MainActor
    func testRename() throws {
        var budgets = SeedData.defaultBudgets
        let rows = ["First", "Second"].map { BudgetEntry(name: $0, amount: 1.005, currency: .pln) }
        budgets[1].sections[0].items = rows
        let storage = BudgetPersistence(storageURL: temporaryDirectory.appendingPathComponent("budgets.json"))
        try storage.saveBudgets(budgets)
        let store = makeStore()
        XCTAssertEqual(store.metrics(for: .poland).totalIncome, 2.01)
        let backup = AppBackupEnvelope(updatedAt: Date(), budgets: budgets,
                                       settings: AppSettings(), selectedBudgetID: .poland)
        for (index, language) in AppLanguage.allCases.enumerated() {
            let ui = UIStrings(language: language)
            let summary = ui.summary(backup)
            XCTAssertTrue(summary.contains(language == .english ? "2.01 PLN" : "2,01 PLN"))
            XCTAssertTrue(summary.contains(ui.text("fractionalImport")))
            let section = store.budget(for: .poland).sections[0]
            let row = rows[index]
            let editor = EntryEditorState(section: section, entry: row, language: language)
            XCTAssertEqual(editor.inputAmount, 1.005)
            let parsed = try XCTUnwrap(DisplayFormatter.parseEditingAmount(editor.amount, language: language))
            XCTAssertEqual(parsed, 1.01)
            XCTAssertTrue(store.upsertEntry(budgetID: .poland, sectionID: section.id, entryID: row.id,
                                            name: "Renamed \(index)", amount: parsed, currency: .pln, expectedEntry: row))
            XCTAssertEqual(store.metrics(for: .poland).totalIncome, 2.01)
        }
        guard case let .loaded(saved) = storage.loadBudgets() else { return XCTFail("No ledger") }
        XCTAssertEqual(saved[1].sections[0].items.map(\.amount), [1.005, 1.005])
        XCTAssertEqual(saved[1].sections[0].items.map(\.name), ["Renamed 0", "Renamed 1"])
    }

    @MainActor
    func testPrecision() throws {
        let section = SeedData.defaultBudgets[1].sections[0]
        let old = BudgetEntry(name: "Large import", amount: 100_000_000_000_000, currency: .pln)
        for language in AppLanguage.allCases {
            let separator = language == .english ? "." : ","
            XCTAssertNil(DisplayFormatter.parseEditingAmount("100000000000000\(separator)01", language: language))
            XCTAssertEqual(DisplayFormatter.parseEditingAmount("9999999999999\(separator)99", language: language),
                           9_999_999_999_999.99)
            XCTAssertNil(DisplayFormatter.parseEditingAmount("10000000000000", language: language))
            XCTAssertNil(DisplayFormatter.parseEditingAmount("1\(separator)00000000000000001", language: language))
            var state = EntryEditorState(section: section, entry: old, language: language)
            XCTAssertEqual(state.inputAmount, old.amount)
            state.currency = .eur
            XCTAssertNil(state.inputAmount)
            let ui = UIStrings(language: language)
            XCTAssertNotEqual(ui.text("amountMaximum"), "amountMaximum")
        }
        var budgets = SeedData.defaultBudgets
        budgets[1].sections[0].items = [old]
        let storage = BudgetPersistence(storageURL: temporaryDirectory.appendingPathComponent("budgets.json"))
        try storage.saveBudgets(budgets)
        let store = makeStore()
        XCTAssertTrue(store.upsertEntry(budgetID: .poland, sectionID: budgets[1].sections[0].id, entryID: old.id,
                                        name: "Revised", amount: old.amount, currency: .pln, expectedEntry: old))
        XCTAssertEqual(store.budget(for: .poland).sections[0].items[0].amount, old.amount)
    }

    @MainActor
    func testExplicitSalaryModeValidationAndLinkedDeletionPreview() throws {
        let store = makeStore()
        let section = store.budget(for: .poland).sections[0]
        let pay = BudgetEntry(name: "Pay", amount: 90, currency: .pln,
                              grossAmount: 100, taxPercent: 10, taxAmount: 10, taxMode: .polishSalary)
        var euro = pay
        euro.id = UUID()
        euro.currency = .eur
        let bill = BudgetEntry(name: "Bill", amount: 44, currency: .pln)
        for language in AppLanguage.allCases {
            var state = EntryEditorState(section: section, language: language)
            state.name = language == .english ? "Salary" : "Зарплата"
            XCTAssertFalse(state.usesSalaryTax)
            state.usesSalaryTax = true
            state.name += " May"
            XCTAssertTrue(state.usesSalaryTax)
            let ui = UIStrings(language: language)
            let deletion = ui.linkedDeletion([pay, bill, euro], in: .business)
            XCTAssertTrue(deletion.contains("2"))
            XCTAssertTrue(deletion.contains("90 EUR"))
            XCTAssertTrue(deletion.contains("90 PLN"))
            XCTAssertTrue(ui.linkedDeletion([pay], in: .business).contains("90 PLN"))
            XCTAssertEqual(ui.linkedDeletion([pay], in: .poland), "")
            XCTAssertEqual(ui.linkedDeletion([bill], in: .business), "")
            for key in ["taxPrecision", "zeroNet", "nameRequired", "salarySuggestion"] {
                XCTAssertNotEqual(ui.text(key), key)
            }
        }
        let name = String(repeating: "A", count: 500)
        XCTAssertTrue(store.upsertEntry(budgetID: .poland, sectionID: section.id, entryID: nil,
                                       name: name, amount: 15, currency: .pln))
        XCTAssertFalse(store.upsertEntry(budgetID: .poland, sectionID: section.id, entryID: nil,
                                        name: name + "B", amount: 15, currency: .pln))
        XCTAssertFalse(store.upsertEntry(budgetID: .poland, sectionID: section.id, entryID: nil,
                                        name: "Zero", amount: 0.01, currency: .pln,
                                        taxDetails: .calculate(grossAmount: 0.01, taxPercent: 99.99)))
        XCTAssertEqual(store.metrics(for: .poland).totalIncome, 15)
    }

    func testArbitraryTaxSplitRejectedAndLegacyHalfCentDisclosed() throws {
        var backup = AppBackupEnvelope(updatedAt: Date(), budgets: SeedData.defaultBudgets,
                                       settings: AppSettings(), selectedBudgetID: .business)
        let invalid = BudgetEntry(name: "Invalid", amount: 99.99, currency: .pln, grossAmount: 100,
                                  taxPercent: 0, taxAmount: 0.01, taxMode: .polishSalary)
        backup.budgets[2].sections[1].items = [invalid]
        XCTAssertFalse(LocalBackupService.hasValidContents(backup))
        let legacy = BudgetEntry(name: "Legacy", amount: 9.05, currency: .pln, grossAmount: 10.05,
                                 taxPercent: 10, taxAmount: 1, taxMode: .polishSalary)
        backup.budgets[2].sections[1].items = [legacy]
        XCTAssertTrue(LocalBackupService.hasValidContents(backup))
        XCTAssertTrue(legacy.hasLegacyRounding)
        let ui = UIStrings(language: .english)
        XCTAssertTrue(ui.summary(backup).contains("original net amount is preserved"))
    }

    @MainActor
    func testMoveSkipsHiddenAndFullSectionsAndRetriesBothBudgets() async throws {
        var budgets = SeedData.defaultBudgets
        let row = BudgetEntry(name: "Pay", amount: 90, currency: .pln, grossAmount: 100,
                              taxPercent: 10, taxAmount: 10, taxMode: .polishSalary)
        budgets[1].sections[0].items = [row]
        let source = budgets[1].sections[0].id
        let hidden = budgets[2].sections[1].id
        budgets[2].sections[1].title = "Зарплата"
        var full = budgets[2].sections[1]
        full.id = UUID()
        full.title = "Salary 2"
        full.items = (0..<5000).map { BudgetEntry(name: "Bill \($0)", amount: 1, currency: .pln) }
        budgets[2].sections.append(full)
        let path = temporaryDirectory.appendingPathComponent("budgets.json")
        let storage = BudgetPersistence(storageURL: path)
        try storage.saveBudgets(budgets)
        let store = makeStore()
        store.setSection(hidden, hidden: true, in: .business)
        let bytes = try Data(contentsOf: path)
        try Data("other version".utf8).write(to: path, options: .atomic)
        func move() async -> Bool {
            await store.edit { store.moveSalaryToBusiness(entryID: row.id, sectionID: source) }
        }
        let failed = await move()
        XCTAssertFalse(failed)
        checkAlert(store, "saveFailedTitle", "localChanged")
        XCTAssertEqual(try Data(contentsOf: path), Data("other version".utf8))
        XCTAssertEqual(store.budgets, budgets)
        XCTAssertEqual(store.metrics(for: .poland).totalIncome, 90)
        XCTAssertEqual(store.metrics(for: .business).totalExpenses, 5000)
        try bytes.write(to: path, options: .atomic)
        let success = await move()
        XCTAssertTrue(success)
        XCTAssertTrue(store.budget(for: .poland).sections[0].items.isEmpty)
        let company = store.budget(for: .business)
        let destination = try XCTUnwrap(company.sections.last)
        XCTAssertEqual(destination.items, [row])
        XCTAssertFalse(store.isSectionHidden(destination.id, in: .business))
        XCTAssertEqual(company.sections[1].items, [])
        XCTAssertEqual(company.sections[2].items.count, 5000)
        for language in AppLanguage.allCases {
            let ui = UIStrings(language: language)
            XCTAssertEqual(ui.displayTitle(for: destination, in: .business), ui.salary + " 3")
        }
        XCTAssertEqual(store.metrics(for: .poland).totalIncome, 90)
        XCTAssertEqual(store.metrics(for: .business).totalExpenses, 5100)
        guard case let .loaded(saved) = storage.loadBudgets() else { return XCTFail("Ledger missing") }
        XCTAssertEqual(saved, store.budgets)
    }
}

extension SalaryTaxTests {
    @MainActor
    func testEditorLengthsAmountAndSalaryRoundingBoundaries() async throws {
        let store = makeStore()
        let section = store.budget(for: .poland).sections[0].id
        let ui = UIStrings(language: store.language)
        for length in [199, 200, 201] {
            let title = String(repeating: "Я", count: length)
            let accepted = await store.edit { store.addSection(title: title, kind: .income, to: .poland) }
            XCTAssertEqual(accepted, length <= 200)
            XCTAssertEqual(store.budget(for: .poland).sections.last?.title, String(repeating: "Я", count: min(length, 200)))
            if !accepted {
                XCTAssertEqual(store.alertState?.message, ui.text("categoryNameTooLongMessage", "200"))
            }
        }
        for length in [499, 500, 501] {
            let name = String(repeating: "Ю", count: length)
            let accepted = await store.edit {
                store.upsertEntry(budgetID: .poland, sectionID: section, entryID: nil, name: name, amount: 1, currency: .pln)
            }
            XCTAssertEqual(accepted, length <= 500)
            XCTAssertEqual(store.budget(for: .poland).sections[0].items.last?.name.count, min(length, 500))
            if !accepted { XCTAssertEqual(store.alertState?.message, ui.text("entryNameTooLongMessage", "500")) }
        }
        let row = try XCTUnwrap(store.budget(for: .poland).sections[0].items.last)
        for language in AppLanguage.allCases {
            let sep = language == .english ? "." : ","
            for (text, value) in [("9999999999999" + sep + "98", 9_999_999_999_999.98),
                                  ("9999999999999" + sep + "99", 9_999_999_999_999.99),
                                  ("10000000000000" + sep + "00", 10_000_000_000_000.0)] {
                let allowed = value < 10_000_000_000_000
                XCTAssertEqual(DisplayFormatter.parseEditingAmount(text, language: language), allowed ? value : nil)
                let accepted = await store.edit {
                    store.upsertEntry(budgetID: .poland, sectionID: section, entryID: row.id,
                                      name: "Limit", amount: value, currency: .pln)
                }
                XCTAssertEqual(accepted, allowed)
                if !allowed { XCTAssertEqual(store.alertState?.message, ui.text("amountMaximum")) }
                XCTAssertEqual(store.budget(for: .poland).sections[0].items.last?.amount, min(value, 9_999_999_999_999.99))
            }
            for (digits, rounded) in [("344", 12.34), ("345", 12.35), ("346", 12.35)] {
                let percent = try XCTUnwrap(DisplayFormatter.parseEditingAmount("12" + sep + digits, language: language))
                let tax = SalaryTaxDetails.calculate(grossAmount: 100, taxPercent: percent)
                XCTAssertEqual(tax.taxPercent, rounded)
                XCTAssertEqual(tax.taxAmount, rounded)
                XCTAssertEqual(tax.netAmount, rounded == 12.34 ? 87.66 : 87.65)
            }
        }
        for (gross, withheld) in [(10.04, 1.0), (10.05, 1.01), (10.06, 1.01)] {
            let details = SalaryTaxDetails.calculate(grossAmount: gross, taxPercent: 10)
            let accepted = await store.edit {
                store.upsertEntry(budgetID: .poland, sectionID: section, entryID: row.id,
                                  name: "Salary", amount: details.netAmount, currency: .pln, taxDetails: details)
            }
            XCTAssertTrue(accepted)
            XCTAssertEqual(store.budget(for: .poland).sections[0].items.last?.taxAmount, withheld)
            XCTAssertEqual(store.metrics(for: .poland).totalIncome, gross == 10.06 ? 10.05 : 10.04)
        }
        for percent in [49.99, 50.0, 50.01] {
            let details = SalaryTaxDetails.calculate(grossAmount: 0.01, taxPercent: percent)
            let accepted = await store.edit {
                store.upsertEntry(budgetID: .poland, sectionID: section, entryID: row.id,
                                  name: "Minimum", amount: details.netAmount, currency: .pln, taxDetails: details)
            }
            XCTAssertEqual(accepted, percent < 50)
            if !accepted { checkAlert(store, "invalidTaxTitle", "invalidTaxMessage") }
            XCTAssertEqual(store.metrics(for: .poland).totalIncome, 1.01)
            XCTAssertEqual(store.budget(for: .poland).sections[0].items.last?.taxPercent, 49.99)
        }
        await store.flushPendingBackup()
        let reopened = makeStore()
        XCTAssertEqual(reopened.budgets, store.budgets)
        XCTAssertEqual(reopened.metrics(for: .poland).totalIncome, 1.01)
    }

    @MainActor
    func testSectionAndEntryLimitsWithSalaryTakingLastDestinationSlot() async throws {
        var budgets = SeedData.defaultBudgets
        let salary = BudgetEntry(name: "Transfer", amount: 90, currency: .pln, grossAmount: 100,
                                 taxPercent: 10, taxAmount: 10, taxMode: .polishSalary)
        let income = budgets[1].sections[0].id
        budgets[1].sections[0].items = [salary]
        let destination = budgets[2].sections[1].id
        func bills(_ count: Int) -> [BudgetEntry] {
            (0..<count).map { BudgetEntry(name: "Cost \($0)", amount: 1, currency: .pln) }
        }
        budgets[2].sections[1].items = bills(4999)
        for index in 1...3 {
            var expense = budgets[2].sections[1]
            expense.id = UUID()
            expense.title = "Fees \(index)"
            expense.items = bills(index == 3 ? 4999 : 5000)
            budgets[2].sections.append(expense)
        }
        let original = budgets.flatMap(\.sections).count
        for index in original..<499 {
            var empty = budgets[2].sections[1]
            empty.id = UUID()
            empty.title = "Category \(index)"
            empty.items = []
            budgets[2].sections.append(empty)
        }
        let path = temporaryDirectory.appendingPathComponent("budgets.json")
        let storage = BudgetPersistence(storageURL: path)
        try storage.saveBudgets(budgets)
        let store = makeStore()
        XCTAssertEqual(store.budgets.flatMap(\.sections).count, 499)
        XCTAssertEqual(store.metrics(for: .business).totalExpenses, 19998)
        XCTAssertEqual(store.metrics(for: .poland).totalIncome, 90)
        let moved = await store.edit { store.moveSalaryToBusiness(entryID: salary.id, sectionID: income) }
        XCTAssertTrue(moved)
        let filled = store.budget(for: .business).sections[1]
        XCTAssertEqual(filled.id, destination)
        XCTAssertEqual(filled.items.count, 5000)
        XCTAssertEqual(filled.items.last, salary)
        XCTAssertEqual(store.businessSalaries, [salary])
        XCTAssertEqual(store.metrics(for: .business).totalExpenses, 20098)
        XCTAssertEqual(store.metrics(for: .poland).totalIncome, 90)
        func add(_ id: UUID) async -> Bool {
            await store.edit {
                store.upsertEntry(budgetID: .business, sectionID: id, entryID: nil,
                                  name: "Extra", amount: 2, currency: .pln)
            }
        }
        let atSectionLimit = await add(destination)
        XCTAssertFalse(atSectionLimit)
        checkAlert(store, "entryLimitReachedTitle", "entryLimitReachedMessage")
        for title in ["500", "501"] {
            let created = await store.edit { store.addSection(title: title, kind: .expense, to: .business) }
            XCTAssertEqual(created, title == "500")
            if !created { checkAlert(store, "categoryLimitReachedTitle", "categoryLimitReachedMessage") }
            XCTAssertEqual(store.budgets.flatMap(\.sections).count, 500)
            XCTAssertEqual(store.budget(for: .business).sections.last?.title, "500")
        }
        let section = try XCTUnwrap(store.budget(for: .business).sections.last)
        let last = await add(section.id)
        XCTAssertTrue(last)
        let bytes = try Data(contentsOf: path)
        let tooMany = await add(section.id)
        XCTAssertFalse(tooMany)
        checkAlert(store, "entryLimitReachedTitle", "entryLimitReachedMessage")
        XCTAssertEqual(try Data(contentsOf: path), bytes)
        await store.flushPendingBackup()
        let reopened = makeStore()
        XCTAssertEqual(reopened.budgets.flatMap(\.sections).count, 500)
        XCTAssertEqual(reopened.budgets.flatMap(\.sections).reduce(0) { $0 + $1.items.count }, 20000)
        XCTAssertEqual(reopened.metrics(for: .business).totalExpenses, 20100)
        XCTAssertEqual(reopened.metrics(for: .poland).totalIncome, 90)
        XCTAssertEqual(reopened.businessSalaries, [salary])
    }
}
