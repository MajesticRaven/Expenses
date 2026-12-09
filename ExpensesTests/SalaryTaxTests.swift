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
