import XCTest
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
            return Data(usdc.utf8)
        default:
            throw URLError(.unsupportedURL)
        }
    }
}
