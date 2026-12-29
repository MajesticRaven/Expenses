import XCTest
import os
@testable import Expenses

final class ExchangeRateBookTests: XCTestCase {
    func testDirectAndReverseConversion() {
        let book = ExchangeRateBook(budgets: [budget(quotes: [
            ExchangeQuote(title: "USD", sourceCurrency: .usd, targetCurrency: .uah, value: 40)
        ])])

        XCTAssertEqual(book.conversionResult(for: 2, from: .usd, to: .uah), .converted(80))
        XCTAssertEqual(book.conversionResult(for: 80, from: .uah, to: .usd), .converted(2))

        var newer = budget(quotes: [
            ExchangeQuote(title: "USD", sourceCurrency: .usd, targetCurrency: .pln, value: 4)
        ])
        newer.exchangePanel?.updatedAt = Date(timeIntervalSince1970: 200)
        var older = newer
        older.exchangePanel?.updatedAt = Date(timeIntervalSince1970: 100)
        older.exchangePanel?.quotes[0].value = 3
        let freshBook = ExchangeRateBook(budgets: [newer, older])
        XCTAssertEqual(freshBook.conversionResult(for: 10, from: .usd, to: .pln), .converted(40))
        XCTAssertEqual(freshBook.conversionResult(for: 40, from: .pln, to: .usd), .converted(10))
    }

    func testBridgeConversionThroughPLN() {
        let book = ExchangeRateBook(budgets: [budget(quotes: [
            ExchangeQuote(title: "USD", sourceCurrency: .usd, targetCurrency: .pln, value: 4),
            ExchangeQuote(title: "EUR", sourceCurrency: .eur, targetCurrency: .pln, value: 5)
        ])])

        XCTAssertEqual(book.conversionResult(for: 10, from: .usd, to: .eur), .converted(8))

        let multipleBridges = ExchangeRateBook(budgets: [budget(quotes: [
            ExchangeQuote(title: "USDC", sourceCurrency: .usdc, targetCurrency: .uah, value: 40),
            ExchangeQuote(title: "USD/UAH", sourceCurrency: .usd, targetCurrency: .uah, value: 40),
            ExchangeQuote(title: "USD/PLN", sourceCurrency: .usd, targetCurrency: .pln, value: 4)
        ])])
        XCTAssertEqual(multipleBridges.conversionResult(for: 10, from: .usdc, to: .pln), .converted(40))
        XCTAssertEqual(multipleBridges.conversionResult(for: 40, from: .pln, to: .usdc), .converted(10))
    }

    func testMissingRateIsExplicitAndInvalidQuotesAreIgnored() {
        let book = ExchangeRateBook(budgets: [budget(quotes: [
            ExchangeQuote(title: "Bad", sourceCurrency: .usd, targetCurrency: .uah, value: 0)
        ])])

        XCTAssertEqual(book.conversionResult(for: 10, from: .usd, to: .uah), .missingRate(source: .usd, target: .uah))
        let overflow = ExchangeRateBook(budgets: [budget(quotes: [
            ExchangeQuote(title: "USD", sourceCurrency: .usd, targetCurrency: .uah, value: 40)
        ])])
        XCTAssertEqual(overflow.conversionResult(for: .greatestFiniteMagnitude, from: .usd, to: .uah),
                       .missingRate(source: .usd, target: .uah))
    }

    private func budget(quotes: [ExchangeQuote]) -> BudgetModel {
        var budget = SeedData.defaultBudgets[0]
        budget.exchangePanel = ExchangePanel(title: "Rates", provider: .nbu, quotes: quotes)
        return budget
    }
}

extension ExchangeRateBookTests {
    func testRateHTTPClientBoundsUnknownLengthAndCanReadNextResponse() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TestRateProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let service = ExchangeRateService(session: session)
        do {
            _ = try await service.fetchUpdate(for: .nbu)
            XCTFail("An oversized response must be stopped before decoding")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .dataLengthExceedsMaximum)
        }
        let valid = try await service.fetchUpdate(for: .nbp)
        XCTAssertEqual(valid.quotes.map(\.value), [4, 4.3])
    }

    func testFreshPanelRequiresEveryFeedAndSupportsLegacyTimestamps() {
        let now = Date(timeIntervalSince1970: 10_000)
        var panel = ExchangePanel(title: "Company", provider: .businessDesk, quotes: [
            ExchangeQuote(title: "USD", sourceCurrency: .usd, targetCurrency: .pln, value: 4),
            ExchangeQuote(title: "EUR", sourceCurrency: .eur, targetCurrency: .pln, value: 4.3)
        ], updatedAt: now)
        XCTAssertTrue(panel.needsRefresh(at: now))
        panel.quotes.append(ExchangeQuote(title: "USDC", sourceCurrency: .usdc, targetCurrency: .uah, value: 40))
        XCTAssertFalse(panel.needsRefresh(at: now))
        panel.quotes[0].fetchedAt = now
        panel.quotes[1].fetchedAt = now
        XCTAssertTrue(panel.needsRefresh(at: now))
        panel.quotes[2].fetchedAt = now.addingTimeInterval(-901)
        XCTAssertTrue(panel.needsRefresh(at: now))
        panel.quotes[2].fetchedAt = now.addingTimeInterval(30)
        XCTAssertTrue(panel.needsRefresh(at: now))
        panel.quotes[2].fetchedAt = now
        XCTAssertFalse(panel.needsRefresh(at: now))
    }

    @MainActor
    func testRateRefreshMergesWithEditsMadeDuringTheRequest() async throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
        }
        let (responses, continuation) = AsyncStream<Data>.makeStream()
        let started = expectation(description: "Waiting for NBP")
        let service = ExchangeRateService(bestChangeURL: nil) { url in
            guard url.host == "api.nbp.pl" else { throw URLError(.notConnectedToInternet) }
            started.fulfill()
            for await data in responses { return data }
            throw URLError(.cancelled)
        }
        let storage = BudgetPersistence(storageURL: root.appendingPathComponent("budgets.json"))
        let store = BudgetStore(persistence: storage, exchangeRateService: service,
                                localBackupService: LocalBackupService(directoryURL: root.appendingPathComponent("Backups")),
                                userDefaults: defaults)
        let income = try XCTUnwrap(store.budget(for: .poland).sections.first)
        let refresh = Task { await store.refreshStaleRates() }
        await fulfillment(of: [started], timeout: 3)
        XCTAssertTrue(store.upsertEntry(budgetID: .poland, sectionID: income.id, entryID: nil,
                                        name: "Freelance", amount: 150, currency: .usd))
        XCTAssertTrue(store.metrics(for: .poland).hasMissingExchangeRates)
        continuation.yield(Data(#"[{"rates":[{"code":"EUR","mid":4.3},{"code":"USD","mid":4}]}]"#.utf8))
        continuation.finish()
        await refresh.value
        XCTAssertEqual(store.metrics(for: .poland).totalIncome, 600)
        guard case let .loaded(saved) = storage.loadBudgets() else { return XCTFail("Missing budget") }
        XCTAssertEqual(saved.first { $0.id == .poland }?.sections.first?.items.first?.amount, 150)
    }

    @MainActor
    func testAutomaticRefreshRetriesMissingFeedAndInvalidatesCrossBudgetTotals() async throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
        }
        let feed = RateFeed(nbp: #"[{"rates":[{"code":"EUR","mid":4.3},{"code":"USD","mid":4}]}]"#,
                            nbu: #"[{"cc":"USD","rate":42},{"cc":"EUR","rate":45},{"cc":"PLN","rate":10}]"#)
        let service = ExchangeRateService(bestChangeURL: nil) { try await feed.load($0) }
        let storage = BudgetPersistence(storageURL: root.appendingPathComponent("budgets.json"))
        let store = BudgetStore(persistence: storage, exchangeRateService: service,
                                localBackupService: LocalBackupService(directoryURL: root.appendingPathComponent("Backups")),
                                userDefaults: defaults)
        let expense = try XCTUnwrap(store.budget(for: .business).sections.last)
        XCTAssertTrue(store.upsertEntry(budgetID: .business, sectionID: expense.id, entryID: nil, name: "Salary",
                                        amount: 100, currency: .usdc,
                                        taxDetails: .calculate(grossAmount: 100, taxPercent: 10)))
        let changed = defaults.double(forKey: "cloudSyncLastLocalChangeAt")
        await store.refreshStaleRates()
        XCTAssertTrue(store.metrics(for: .poland).hasMissingExchangeRates)
        XCTAssertEqual(store.budget(for: .business).exchangePanel?.quotes.count, 2)
        let bank = store.budget(for: .poland).exchangePanel
        await feed.setUSDC(#"{"error":[],"result":{"USDCUSD":{"c":["1","123"]}}}"#)
        await store.refreshStaleRates()
        XCTAssertEqual(store.metrics(for: .poland).totalIncome, 360)
        XCTAssertEqual(store.metrics(for: .business).totalExpenses, 400)
        XCTAssertEqual(store.budget(for: .poland).exchangePanel, bank)
        XCTAssertTrue(store.refreshingBudgets.isEmpty)
        XCTAssertNil(store.alertState)
        await store.refreshStaleRates()
        let bankRequests = await feed.nbpRequests
        let cryptoRequests = await feed.usdcRequests
        XCTAssertEqual(bankRequests, 1)
        XCTAssertEqual(cryptoRequests, 2)
        XCTAssertEqual(defaults.double(forKey: "cloudSyncLastLocalChangeAt"), changed)
        guard case let .loaded(saved) = storage.loadBudgets() else { return XCTFail("Missing rates") }
        XCTAssertEqual(saved.map { $0.exchangePanel?.quotes.count }, [3, 2, 3])
    }

    func testConversionPreservesHalfCentAndAvoidsIntermediateReciprocalRounding() {
        let book = ExchangeRateBook(budgets: [budget(quotes: [
            ExchangeQuote(title: "USD", sourceCurrency: .usd, targetCurrency: .pln, value: 3.5),
            ExchangeQuote(title: "EUR", sourceCurrency: .eur, targetCurrency: .pln, value: 3)
        ])])

        XCTAssertEqual(book.decimalConversion(for: 0.29, from: .usd, to: .pln), Decimal(string: "1.015"))
        XCTAssertEqual(book.decimalConversion(for: 0.21, from: .eur, to: .usd), Decimal(string: "0.18"))
        XCTAssertEqual(book.decimalConversion(for: 0.3, from: .pln, to: .eur), Decimal(string: "0.1"))
        XCTAssertNil(book.decimalConversion(for: .nan, from: .usd, to: .usd))
    }

    func testNBPRefreshSharesCompleteTableAndManualRefreshRetries() async throws {
        let feed = RateFeed(nbp: #"[{"rates":[{"code":"EUR","mid":4.3},{"code":"USD","mid":4.0}]}]"#)
        let service = ExchangeRateService(bestChangeURL: nil) { try await feed.load($0) }
        let poland = try await service.fetchUpdate(for: .nbp, allowingCachedNBP: true)
        let business = try await service.fetchUpdate(for: .businessDesk, allowingCachedNBP: true)
        XCTAssertEqual(poland.quotes.map(\.value), [4, 4.3])
        XCTAssertEqual(business.quotes, poland.quotes)
        let initialCount = await feed.nbpRequests
        XCTAssertEqual(initialCount, 1)

        await feed.setNBP(#"[{"rates":[{"code":"USD","mid":4.1}]}]"#)
        do {
            _ = try await service.fetchUpdate(for: .nbp)
            XCTFail("An incomplete response must leave the last complete panel intact")
        } catch { XCTAssertEqual((error as? URLError)?.code, .cannotParseResponse) }
        let cached = try await service.fetchUpdate(for: .nbp, allowingCachedNBP: true)
        XCTAssertEqual(cached.quotes, poland.quotes)
        let finalCount = await feed.nbpRequests
        XCTAssertEqual(finalCount, 2)
    }

    func testNBURequiresAllThreeRates() async throws {
        let feed = RateFeed(nbu: #"[{"cc":"USD","rate":42},{"cc":"EUR","rate":45}]"#)
        let service = ExchangeRateService(bestChangeURL: nil) { try await feed.load($0) }
        do {
            _ = try await service.fetchUpdate(for: .nbu)
            XCTFail("A partial response must leave the last complete panel intact")
        } catch { XCTAssertEqual((error as? URLError)?.code, .cannotParseResponse) }
    }

    func testBusinessRefreshUpdatesEachAvailableSourceAndPreservesDatesOfCachedRates() async throws {
        let feed = RateFeed(nbp: #"[{"rates":[{"code":"EUR","mid":4.3},{"code":"USD","mid":4.0}]}]"#,
                            usdc: #"{"result":true,"data":{"price":" 42,80567 "}}"#)
        let service = ExchangeRateService(bestChangeURL: URL(string: "https://rates.invalid/usdc")) {
            try await feed.load($0)
        }
        let empty = ExchangePanel(title: "Rates", provider: .businessDesk, quotes: [])
        let complete = try await service.fetchUpdate(for: .businessDesk)
        var original = complete.applying(to: empty)
        XCTAssertNil(complete.unavailableSource)
        XCTAssertEqual(original.quotes.last?.value, 42.80567)
        let oldDate = Date(timeIntervalSince1970: 1_000)
        // A legacy panel has a single update date.
        original.updatedAt = oldDate
        for index in original.quotes.indices { original.quotes[index].fetchedAt = nil }

        await feed.setUSDC(#"{"result":true}"#)
        await feed.setNBP(#"[{"rates":[{"code":"EUR","mid":4.4},{"code":"USD","mid":4.1}]}]"#)
        let bank = try await service.fetchUpdate(for: .businessDesk)
        XCTAssertEqual(bank.unavailableSource, "USDC/UAH")
        XCTAssertEqual(bank.applying(to: empty).quotes.map(\.sourceCurrency), [.usd, .eur])
        let bankPanel = bank.applying(to: original)
        XCTAssertEqual(bankPanel.quotes.map(\.value), [4.1, 4.4, 42.80567])
        XCTAssertEqual(bankPanel.quotes.last?.fetchedAt, oldDate)
        XCTAssertTrue(bankPanel.hasMixedQuoteDates)

        await feed.setNBP("[]")
        await feed.setUSDC("43")
        let crypto = try await service.fetchUpdate(for: .businessDesk)
        XCTAssertEqual(crypto.unavailableSource, "NBP")
        let cryptoPanel = crypto.applying(to: original)
        XCTAssertEqual(cryptoPanel.quotes.first { $0.sourceCurrency == .usdc }?.value, 43)
        let retainedBank = cryptoPanel.quotes.filter { $0.targetCurrency == .pln }
        XCTAssertEqual(retainedBank.map(\.value), [4, 4.3])
        XCTAssertEqual(retainedBank.map(\.fetchedAt), [oldDate, oldDate])
        XCTAssertTrue(cryptoPanel.hasMixedQuoteDates)

        await feed.setUSDC("not a quote")
        do {
            _ = try await service.fetchUpdate(for: .businessDesk)
            XCTFail("When all configured sources fail, the stored panel must stay intact")
        } catch { XCTAssertNotNil(error as? URLError) }
    }

    func testImportedUndatedUSDCQuoteSurvivesRefreshWithoutConfiguredProvider() async throws {
        let feed = RateFeed(nbp: #"[{"rates":[{"code":"EUR","mid":4.4},{"code":"USD","mid":4.1}]}]"#)
        let service = ExchangeRateService(bestChangeURL: nil) { try await feed.load($0) }
        let cached = ExchangeQuote(title: "USDC", sourceCurrency: .usdc, targetCurrency: .uah, value: 40)
        let imported = ExchangePanel(title: "Company", provider: .businessDesk, quotes: [cached])
        let update = try await service.fetchUpdate(for: .businessDesk)
        let first = update.applying(to: imported)
        let second = update.applying(to: first)
        XCTAssertEqual(second.quotes.last, cached)
        XCTAssertTrue(second.hasMixedQuoteDates)
        XCTAssertNil(second.legacyQuoteDate)
        XCTAssertEqual(update.unavailableSource, "USDC/USD")
    }

    func testDefaultUSDCQuoteConvertsIntoPLNAndReplacesTheLegacyPair() async throws {
        let feed = RateFeed(nbp: #"[{"rates":[{"code":"EUR","mid":4.3},{"code":"USD","mid":4.0}]}]"#,
                            usdc: #"{"error":[],"result":{"USDCUSD":{"c":["0.995","1"]}}}"#)
        let service = ExchangeRateService(bestChangeURL: nil) { try await feed.load($0) }
        let legacy = ExchangeQuote(title: "USDC", sourceCurrency: .usdc, targetCurrency: .uah, value: 40)
        var company = try XCTUnwrap(SeedData.defaultBudgets.first { $0.id == .business })
        let previous = try XCTUnwrap(company.exchangePanel)
        company.exchangePanel = ExchangePanel(title: previous.title, provider: .businessDesk, quotes: [legacy])

        let update = try await service.fetchUpdate(for: .businessDesk)
        company.exchangePanel = update.applying(to: try XCTUnwrap(company.exchangePanel))

        XCTAssertNil(update.unavailableSource)
        XCTAssertEqual(company.exchangePanel?.quotes.filter { $0.sourceCurrency == .usdc }.map(\.targetCurrency), [.usd])
        XCTAssertEqual(ExchangeRateBook(budgets: [company]).conversionResult(for: 100, from: .usdc, to: .pln),
                       .converted(398))
    }

    func testConversionChoosesFreshestQuoteWhenPanelContainsMixedDates() {
        let old = Date(timeIntervalSince1970: 100)
        var imported = budget(quotes: [
            ExchangeQuote(title: "USD", sourceCurrency: .usd, targetCurrency: .pln, value: 3, fetchedAt: old),
            ExchangeQuote(title: "USDC", sourceCurrency: .usdc, targetCurrency: .uah, value: 40,
                          fetchedAt: Date(timeIntervalSince1970: 300))
        ])
        imported.exchangePanel?.updatedAt = Date(timeIntervalSince1970: 300)
        var bank = budget(quotes: [ExchangeQuote(title: "USD", sourceCurrency: .usd, targetCurrency: .pln, value: 4)])
        bank.exchangePanel?.updatedAt = Date(timeIntervalSince1970: 200)
        for budgets in [[bank, imported], [imported, bank]] {
            let book = ExchangeRateBook(budgets: budgets)
            XCTAssertEqual(book.conversionResult(for: 10, from: .usd, to: .pln), .converted(40))
            let displayed = book.appliedPanel(imported.exchangePanel!)
            XCTAssertEqual(displayed.quotes.first { $0.sourceCurrency == .usd }?.value, 4)
        }
    }
}

private actor RateFeed {
    private var nbp: String
    private let nbu: String
    private var usdc: String
    private(set) var nbpRequests = 0
    private(set) var usdcRequests = 0

    init(nbp: String = "", nbu: String = "", usdc: String = "") {
        self.nbp = nbp
        self.nbu = nbu
        self.usdc = usdc
    }

    func setNBP(_ json: String) { nbp = json }
    func setUSDC(_ json: String) { usdc = json }

    func load(_ url: URL) throws -> Data {
        switch (url.host, url.path) {
        case ("api.nbp.pl", "/api/exchangerates/tables/a"):
            nbpRequests += 1
            return Data(nbp.utf8)
        case ("bank.gov.ua", "/NBUStatService/v1/statdirectory/exchange"):
            return Data(nbu.utf8)
        case ("rates.invalid", "/usdc"), ("api.kraken.com", "/0/public/Ticker"):
            usdcRequests += 1
            return Data(usdc.utf8)
        default:
            throw URLError(.unsupportedURL)
        }
    }
}

private final class TestRateProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: 200,
                                                                   httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if url.host == "bank.gov.ua" {
            client?.urlProtocol(self, didLoad: Data(repeating: 32, count: 1_024 * 1_024 + 1))
        } else {
            let table = #"[{"rates":[{"code":"EUR","mid":4.3},{"code":"USD","mid":4}]}]"#
            client?.urlProtocol(self, didLoad: Data(table.utf8))
        }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class RateRegressionTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func usd(_ value: Double, offset: TimeInterval) -> ExchangeQuote {
        ExchangeQuote(title: "USD", sourceCurrency: .usd, targetCurrency: .pln,
                      value: value, fetchedAt: now.addingTimeInterval(offset))
    }

    func testFutureQuote() throws {
        var budgets = SeedData.defaultBudgets
        budgets[1].exchangePanel?.quotes = [usd(4, offset: 0)]
        budgets[2].exchangePanel?.quotes = [usd(9, offset: 86_400)]
        budgets[1].sections[0].items = [BudgetEntry(name: "Keep me", amount: 100, currency: .usd)]
        let envelope = AppBackupEnvelope(updatedAt: now, budgets: budgets,
                                          settings: AppSettings(), selectedBudgetID: .poland)
        XCTAssertTrue(LocalBackupService.hasValidContents(envelope))
        let book = ExchangeRateBook(budgets: budgets, now: now)
        XCTAssertEqual(book.conversionResult(for: 100, from: .usd, to: .pln), .converted(400))
        var panel = try XCTUnwrap(budgets[2].exchangePanel)
        XCTAssertTrue(panel.needsRefresh(at: now))
        panel.discardFutureQuotes(at: now)
        XCTAssertTrue(panel.quotes.isEmpty)
    }

    func testSameSecondAfterRestart() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var budgets = SeedData.defaultBudgets
        let db = BudgetPersistence(storageURL: root.appendingPathComponent("primary"))
        let service = LocalBackupService(directoryURL: root)
        for offset in [0.1, 0.899, 0.9, 0.901] {
            budgets[1].exchangePanel?.quotes = [usd(4, offset: 0.9)]
            budgets[2].exchangePanel?.quotes = [usd(3, offset: offset)]
            try db.saveBudgets(budgets)
            guard case let .loaded(saved) = db.loadBudgets() else { return XCTFail("No primary") }
            let backup = AppBackupEnvelope(updatedAt: now, budgets: budgets,
                                           settings: AppSettings(), selectedBudgetID: .poland)
            let imported = try service.importedEnvelope(from: service.exportData(for: backup))
            for order in [budgets, Array(budgets.reversed()), saved, imported.budgets] {
                let book = ExchangeRateBook(budgets: order)
                XCTAssertEqual(book.conversionResult(for: 100, from: .usd, to: .pln),
                               .converted(offset >= 0.9 ? 300 : 400))
                XCTAssertEqual(book.oldestRateDate(from: .usd, to: .pln), now.addingTimeInterval(max(offset, 0.9)))
            }
        }
    }

    func testRateAgeBoundaryAndPartialSummaryUseOnlyActualRoute() throws {
        var budget = SeedData.defaultBudgets[1]
        var panel = try XCTUnwrap(budget.exchangePanel)
        panel.provider = .businessDesk
        panel.quotes = [
            usd(4, offset: -900),
            ExchangeQuote(title: "EUR", sourceCurrency: .eur, targetCurrency: .pln,
                          value: 5, fetchedAt: now.addingTimeInterval(-850)),
            ExchangeQuote(title: "USDC", sourceCurrency: .usdc, targetCurrency: .usd,
                          value: 1, fetchedAt: now.addingTimeInterval(-300))
        ]
        XCTAssertFalse(panel.needsRefresh(at: now))
        XCTAssertTrue(panel.needsRefresh(at: now.addingTimeInterval(1)))
        panel.quotes[0].fetchedAt = now
        XCTAssertTrue(panel.needsRefresh(at: now.addingTimeInterval(1)))
        budget.sections[0].items = [BudgetEntry(name: "Pay", amount: 10, currency: .usdc),
                                    BudgetEntry(name: "Excluded", amount: 15, currency: .uah)]
        budget.sections[1].items = [BudgetEntry(name: "Debt", amount: 9, currency: .uah)]
        func metrics() -> BudgetMetrics {
            budget.exchangePanel = panel
            return BudgetMetrics(budget: budget, linkedSalaries: [],
                                 rates: ExchangeRateBook(budgets: [budget], now: now),
                                 hasPayday: true, daysUntilPayday: 2)
        }
        let result = metrics()
        XCTAssertEqual(result.remainder, 40)
        XCTAssertEqual(result.excludedEntryCount, 2)
        XCTAssertEqual(result.excluded, [.income: [.uah: 15], .expense: [.uah: 9]])
        XCTAssertEqual(result.primaryValue, 0)
        XCTAssertEqual(result.oldestRateDate, now.addingTimeInterval(-300))
        panel.quotes[2].fetchedAt = nil
        XCTAssertNil(metrics().oldestRateDate)
        panel.quotes.append(ExchangeQuote(title: "Direct", sourceCurrency: .usdc, targetCurrency: .pln,
                                          value: 3, fetchedAt: now.addingTimeInterval(-2_000)))
        XCTAssertEqual(metrics().remainder, 30)
        XCTAssertEqual(metrics().oldestRateDate, now.addingTimeInterval(-2_000))
    }

    func testCustomQuote() async throws {
        let endpoint = try XCTUnwrap(URL(string: "https://rates.invalid/usdc"))
        let feed = RateFeed()
        let service = ExchangeRateService(bestChangeURL: endpoint) { try await feed.load($0) }
        for payload in [
            #"{"data":[1700000000,41.5]}"#, #"{"data":{"price":true}}"#,
            #"{"data":{"price":41,"pair":"USD/UAH"}}"#, #"{"data":{"price":0}}"#,
            #"{"data":{"price":41,"timestamp":1700000000}}"#
        ] {
            await feed.setUSDC(payload)
            do {
                _ = try await service.fetch(.configured, allowingCachedNBP: false)
                XCTFail("Accepted \(payload)")
            } catch let error as URLError {
                XCTAssertEqual(error.code, .cannotParseResponse)
            }
        }
        for payload in [#"{"data":{"price":"41.5"}}"#, #"{"data":{"pair":"USDC/UAH","price":41.5}}"#] {
            await feed.setUSDC(payload)
            let quotes = try await service.fetch(.configured, allowingCachedNBP: false)
            XCTAssertEqual(quotes.map(\.value), [41.5])
            XCTAssertEqual(quotes.first?.targetCurrency, .uah)
        }
    }

    @MainActor
    func testQuoteFreeImportPreservesCacheShowsProgressAndMergesConcurrentEdit() async throws {
        let domain = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(domain)
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: root)
        }
        let storage = BudgetPersistence(storageURL: root.appendingPathComponent("ledger"))
        var budgets = SeedData.defaultBudgets
        let cached = ExchangeQuote(title: "USDC", sourceCurrency: .usdc, targetCurrency: .uah,
                                   value: 41.5, fetchedAt: now)
        budgets[2].exchangePanel?.quotes = [cached]
        try storage.saveBudgets(budgets)
        let (responses, continuation) = AsyncStream<Data>.makeStream()
        defer { continuation.finish() }
        let endpoint = try XCTUnwrap(URL(string: "https://rates.invalid/usdc"))
        let feed = RateFeed(nbp: #"[{"rates":[{"code":"EUR","mid":4.3},{"code":"USD","mid":4}]}]"#)
        let service = ExchangeRateService(bestChangeURL: endpoint) { url in
            if url == endpoint {
                for await data in responses { return data }
                throw URLError(.cancelled)
            }
            return try await feed.load(url)
        }
        let store = await BudgetStore.open(persistence: storage, exchangeRateService: service,
            localBackupService: LocalBackupService(directoryURL: root.appendingPathComponent("Backups")),
            userDefaults: defaults)
        budgets[2].exchangePanel?.quotes = []
        store.restoreImportedBackup(AppBackupEnvelope(updatedAt: now, budgets: budgets,
                                                     settings: AppSettings(), selectedBudgetID: .business))
        for _ in 0..<300 where store.feedProgress[.nbp] != true {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(store.selectedBudgetID, .business)
        XCTAssertEqual(store.feedProgress[.nbp], true)
        XCTAssertTrue(store.pendingFeeds.contains(.configured))
        XCTAssertEqual(store.budget(for: .business).exchangePanel?.quotes, [cached])
        let section = store.budget(for: .poland).sections[0]
        let accepted = await store.edit {
            store.upsertEntry(budgetID: .poland, sectionID: section.id, entryID: nil,
                              name: "After import", amount: 3, currency: .usd)
        }
        XCTAssertTrue(accepted)
        continuation.yield(Data(#"{"data":[1700000000,41.5]}"#.utf8))
        for _ in 0..<300 where !store.refreshingBudgets.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(store.feedProgress[.configured], false)
        XCTAssertTrue(store.pendingFeeds.isEmpty)
        XCTAssertEqual(store.metrics(for: .poland).totalIncome, 12)
        XCTAssertTrue(store.budget(for: .business).exchangePanel?.quotes.contains(cached) == true)
        guard case let .loaded(saved) = storage.loadBudgets() else { return XCTFail("Missing ledger") }
        XCTAssertEqual(saved, store.budgets)
    }
}

extension RateRegressionTests {
    func testFreshnessAndFutureCutoffsUseActualConversionAndDisplayedQuotes() throws {
        for offset in [-0.001, 0, 0.001] {
            var budgets = SeedData.defaultBudgets
            budgets[1].exchangePanel?.quotes = [usd(3, offset: -2)]
            budgets[2].exchangePanel?.quotes = [usd(4, offset: offset)]
            let book = ExchangeRateBook(budgets: budgets, now: now)
            let panel = try XCTUnwrap(budgets[1].exchangePanel)
            XCTAssertEqual(book.conversionResult(for: 10, from: .usd, to: .pln), .converted(offset > 0 ? 30 : 40))
            XCTAssertEqual(book.appliedPanel(panel).quotes.first?.value, offset > 0 ? 3 : 4)
            for bank in [false, true] {
                let quotes = [
                    usd(4, offset: bank ? -900 : -1),
                    ExchangeQuote(title: "EUR", sourceCurrency: .eur, targetCurrency: .pln,
                                  value: 5, fetchedAt: now.addingTimeInterval(-1)),
                    ExchangeQuote(title: "USDC", sourceCurrency: .usdc, targetCurrency: .usd, value: 1,
                                  fetchedAt: now.addingTimeInterval(bank ? -1 : -300))
                ]
                let panel = ExchangePanel(title: "Rates", provider: .businessDesk, quotes: quotes)
                let instant = now.addingTimeInterval(offset)
                XCTAssertEqual(panel.needsRefresh(at: instant), offset > 0)
                budgets[2].exchangePanel = panel
                let rates = ExchangeRateBook(budgets: [budgets[2]], now: instant)
                XCTAssertEqual(rates.conversionResult(for: 10, from: .usdc, to: .pln), .converted(40))
                XCTAssertEqual(rates.oldestRateDate(from: .usdc, to: .pln), now.addingTimeInterval(bank ? -900 : -300))
            }
        }
    }

    @MainActor
    func testSingleAllAndStaleRefreshRetryFeedAndLedgerFailures() async throws {
        for kind in ["single", "all", "stale"] {
            let domain = UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(domain)
            defer {
                defaults.removePersistentDomain(forName: domain)
                try? FileManager.default.removeItem(at: root)
            }
            let path = root.appendingPathComponent("ledger")
            let storage = BudgetPersistence(storageURL: path)
            var budgets = SeedData.defaultBudgets
            budgets[1].exchangePanel?.quotes = [usd(3, offset: -1)]
            budgets[1].sections[0].items = [BudgetEntry(name: "Pay", amount: 10, currency: .usd)]
            try storage.saveBudgets(budgets)
            let directory = root.appendingPathComponent("Backups")
            let backups = LocalBackupService(directoryURL: directory)
            let latest = directory.appendingPathComponent("latest.expenses-backup.json")
            let blocked = OSAllocatedUnfairLock(initialState: true)
            let feed = RateFeed(nbp: #"[{"rates":[{"code":"EUR","mid":4.3},{"code":"USD","mid":4}]}]"#,
                                nbu: #"[{"cc":"USD","rate":42},{"cc":"EUR","rate":45},{"cc":"PLN","rate":10}]"#,
                                usdc: #"{"error":[],"result":{"USDCUSD":{"c":["1","200"]}}}"#)
            let service = ExchangeRateService(bestChangeURL: nil) { url in
                if blocked.withLock({ $0 }) { throw URLError(.timedOut) }
                return try await feed.load(url)
            }
            let store = await BudgetStore.open(persistence: storage, exchangeRateService: service,
                                                localBackupService: backups, userDefaults: defaults)
            await store.flushPendingBackup()
            let before = try StoreObservation(store, defaults, path)
            let bytes = try Data(contentsOf: latest)
            XCTAssertEqual(store.metrics(for: .poland).totalIncome, 30)
            let expected: [ExchangeRateService.Feed] = kind == "single" ? [.nbp] : [.nbp, .nbu, .kraken]
            func refresh() async {
                store.alertState = nil
                switch kind {
                case "single": await store.refreshRates(for: .poland)
                case "all": await store.refreshAllRates()
                default: await store.refreshStaleRates()
                }
                XCTAssertTrue(store.pendingFeeds.isEmpty)
                XCTAssertTrue(store.refreshingBudgets.isEmpty)
            }
            await refresh()
            XCTAssertEqual(store.feedProgress, Dictionary(uniqueKeysWithValues: expected.map { ($0, false) }))
            if kind == "stale" { XCTAssertNil(store.alertState) }
            else {
                let ui = UIStrings(language: store.language)
                XCTAssertEqual(store.alertState?.title, ui.text("partialRateRefreshTitle"))
                XCTAssertEqual(store.alertState?.message, ui.text("failedFeeds", kind == "single" ? "NBP" : "NBP, NBU, USDC/USD"))
            }
            XCTAssertEqual(try StoreObservation(store, defaults, path), before)
            XCTAssertEqual(try Data(contentsOf: latest), bytes)
            blocked.withLock { $0 = false }
            try setWritable(root, false)
            await refresh()
            try setWritable(root, true)
            checkAlert(store, "saveFailedTitle", "fileNoPermission")
            XCTAssertEqual(store.feedProgress, Dictionary(uniqueKeysWithValues: expected.map { ($0, true) }))
            XCTAssertEqual(try StoreObservation(store, defaults, path), before)
            XCTAssertEqual(try Data(contentsOf: latest), bytes)
            await refresh()
            XCTAssertNil(store.alertState)
            XCTAssertEqual(store.metrics(for: .poland).totalIncome, 40)
            XCTAssertEqual(store.contentRevision, before.revision)
            XCTAssertEqual(defaults.double(forKey: "cloudSyncLastLocalChangeAt"), before.changedAt)
            if kind != "single" {
                XCTAssertEqual(store.budget(for: .ukraine).exchangePanel?.quotes.map(\.value), [42, 45, 10])
                XCTAssertEqual(store.budget(for: .business).exchangePanel?.quotes.map(\.value), [4, 4.3, 1])
            }
            await store.flushPendingBackup()
            let saved = try await backups.loadLatestAvailableBackupAsync()
            XCTAssertEqual(saved.budgets, store.budgets)
            XCTAssertTrue(try backups.availableSnapshots().isEmpty)
            let reopened = await BudgetStore.open(persistence: storage, localBackupService: backups, userDefaults: defaults)
            XCTAssertEqual(reopened.metrics(for: .poland).totalIncome, 40)
            XCTAssertEqual(reopened.budgets, store.budgets)
        }
    }
}
