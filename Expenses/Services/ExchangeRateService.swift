import CoreFoundation
import Foundation

actor ExchangeRateService {
    struct Update: Sendable {
        var quotes: [ExchangeQuote]
        var unavailableSource: String? = nil

        func applying(to previous: ExchangePanel) -> ExchangePanel {
            var panel = previous
            panel.quotes = quotes
            panel.updatedAt = quotes.compactMap(\.fetchedAt).max()
            guard previous.provider == .businessDesk else { return panel }

            // NBP and the USDC feed can fail independently. Keep the last known quote
            // for a failed feed, even if it was quoted in a different currency.
            let legacyDate = previous.legacyQuoteDate
            let hasNewUSDC = quotes.contains { $0.sourceCurrency == .usdc }
            for var old in previous.quotes {
                let isBankRate = [.usd, .eur].contains(old.sourceCurrency) && old.targetCurrency == .pln
                let isUSDCRate = old.sourceCurrency == .usdc && !hasNewUSDC
                guard isBankRate || isUSDCRate,
                      !panel.quotes.contains(where: {
                          $0.sourceCurrency == old.sourceCurrency && $0.targetCurrency == old.targetCurrency
                      }) else { continue }
                old.fetchedAt = old.fetchedAt ?? legacyDate
                if (old.fetchedAt ?? .distantPast) <= Date() { panel.quotes.append(old) }
            }
            return panel
        }
    }

    private static let maximumResponseSize = 1_024 * 1_024
    let isInjected: Bool
    private let bestChangeURL: URL?
    private let loadData: @Sendable (URL) async throws -> Data
    private var cachedNBP: (time: ContinuousClock.Instant, quotes: [ExchangeQuote])?
    private var pendingNBP: Task<[ExchangeQuote], Error>?

    init(session: URLSession = .shared, bundle: Bundle = .main) {
        let configuredURL = (bundle.object(forInfoDictionaryKey: "BestChangeUSDCUAHRateURL") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.init(bestChangeURL: configuredURL.flatMap { $0.isEmpty ? nil : URL(string: $0) }, isInjected: false) { url in
            let request = URLRequest(url: url, timeoutInterval: 15)
            let (bytes, response) = try await session.bytes(for: request)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                throw URLError(.badServerResponse)
            }
            guard response.expectedContentLength <= Self.maximumResponseSize else {
                throw URLError(.dataLengthExceedsMaximum)
            }
            var data = Data()
            for try await byte in bytes {
                guard data.count < Self.maximumResponseSize else { throw URLError(.dataLengthExceedsMaximum) }
                data.append(byte)
            }
            return data
        }
    }

    init(bestChangeURL: URL?, isInjected: Bool = true, loadData: @escaping @Sendable (URL) async throws -> Data) {
        self.bestChangeURL = bestChangeURL
        self.isInjected = isInjected
        self.loadData = loadData
    }

    func fetchUpdate(
        for provider: ExchangeProvider,
        allowingCachedNBP: Bool = false
    ) async throws -> Update {
        try Task.checkCancellation()
        switch provider {
        case .nbu:
            let url = URL(string: "https://bank.gov.ua/NBUStatService/v1/statdirectory/exchange?json")!
            let data = try await loadData(url)
            let rates = try JSONDecoder().decode([NBUResponse].self, from: data)
            let fetchedAt = Date()
            let quotes = try [CurrencyCode.usd, .eur, .pln].map { currency in
                guard let rate = rates.first(where: { $0.cc == currency.rawValue })?.rate,
                      ExchangeQuote.isUsableRate(rate) else { throw URLError(.cannotParseResponse) }
                return ExchangeQuote(title: currency.rawValue, sourceCurrency: currency, targetCurrency: .uah,
                                     value: rate, fetchedAt: fetchedAt)
            }
            return Update(quotes: quotes)
        case .nbp:
            return Update(quotes: try await nbpQuotes(allowingCache: allowingCachedNBP))
        case .businessDesk:
            async let nbp = nbpQuotes(allowingCache: allowingCachedNBP)
            async let usdc = usdcQuote()
            let bankQuotes = try? await nbp
            let cryptoQuote = try? await usdc
            try Task.checkCancellation()
            switch (bankQuotes, cryptoQuote) {
            case let (bank?, crypto?): return Update(quotes: bank + [crypto])
            case let (bank?, nil):
                return Update(quotes: bank, unavailableSource: bestChangeURL == nil ? "USDC/USD" : "USDC/UAH")
            case let (nil, crypto?):   return Update(quotes: [crypto], unavailableSource: "NBP")
            case (nil, nil):           throw URLError(.badServerResponse)
            }
        }
    }

    private func usdcQuote() async throws -> ExchangeQuote {
        if let bestChangeURL {
            let rate = try Self.indicativeRate(from: await loadData(bestChangeURL))
            return ExchangeQuote(title: "USDC -> UAH • BestChange", sourceCurrency: .usdc,
                                 targetCurrency: .uah, value: rate, fetchedAt: Date())
        }

        let url = URL(string: "https://api.kraken.com/0/public/Ticker?pair=USDCUSD")!
        let payload = try await loadData(url)
        let ticker = try JSONDecoder().decode(KrakenTicker.self, from: payload)
        guard ticker.error.isEmpty, let price = ticker.result?["USDCUSD"]?.lastTrade.first,
              let rate = Self.numericRate(price) else { throw URLError(.cannotParseResponse) }
        return ExchangeQuote(title: "USDC -> USD • Kraken", sourceCurrency: .usdc,
                             targetCurrency: .usd, value: rate, fetchedAt: Date())
    }

    private func nbpQuotes(allowingCache: Bool) async throws -> [ExchangeQuote] {
        if let pendingNBP { return try await pendingNBP.value }
        // One activation refreshes both Poland and the company. Manual refresh bypasses this cache.
        if allowingCache, let cachedNBP, cachedNBP.time.duration(to: .now) < .seconds(60) {
            return cachedNBP.quotes
        }
        let request = Task { [loadData] in
            let url = URL(string: "https://api.nbp.pl/api/exchangerates/tables/a/?format=json")!
            let data = try await loadData(url)
            let tables = try JSONDecoder().decode([NBPTable].self, from: data)
            let fetchedAt = Date()
            return try [CurrencyCode.usd, .eur].map { currency in
                guard let rate = tables.first?.rates.first(where: { $0.code == currency.rawValue })?.mid,
                      ExchangeQuote.isUsableRate(rate) else { throw URLError(.cannotParseResponse) }
                return ExchangeQuote(title: "\(currency.rawValue) -> PLN • NBP", sourceCurrency: currency,
                                     targetCurrency: .pln, value: rate, fetchedAt: fetchedAt)
            }
        }
        pendingNBP = request
        defer { pendingNBP = nil }
        let quotes = try await request.value
        cachedNBP = (.now, quotes)
        return quotes
    }

    private static func indicativeRate(from data: Data) throws -> Double {
        if let text = String(data: data, encoding: .utf8), let rate = numericRate(text) {
            return rate
        }
        let json = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
        // A configured URL identifies this pair. Only a scalar or the documented
        // data.price object is accepted. Reject other pair/metadata fields.
        guard let root = json as? [String: Any],
              Set(root.keys).isSubset(of: ["result", "data", "pair"]),
              let data = root["data"] as? [String: Any],
              Set(data.keys).isSubset(of: ["price", "pair"]) else {
            throw URLError(.cannotParseResponse)
        }
        if let result = root["result"] {
            guard let success = result as? NSNumber, CFGetTypeID(success) == CFBooleanGetTypeID(),
                  success.boolValue else { throw URLError(.cannotParseResponse) }
        }
        for payload in [root, data] where payload["pair"] != nil {
            guard let pair = payload["pair"] as? String, ["USDC/UAH", "USDCUAH"].contains(pair) else {
                throw URLError(.cannotParseResponse)
            }
        }
        if let price = data["price"] as? String, let rate = numericRate(price) { return rate }
        guard let price = data["price"] as? NSNumber, CFGetTypeID(price) != CFBooleanGetTypeID(),
              ExchangeQuote.isUsableRate(price.doubleValue) else { throw URLError(.cannotParseResponse) }
        return price.doubleValue
    }

    private static func numericRate(_ text: String) -> Double? {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        guard let rate = Double(normalized), ExchangeQuote.isUsableRate(rate) else { return nil }
        return rate
    }

    enum Feed: String, CaseIterable, Sendable {
        case nbu = "NBU", nbp = "NBP", kraken = "USDC/USD", configured = "USDC/UAH"
    }

    nonisolated func feeds(for provider: ExchangeProvider) -> [Feed] {
        switch provider {
        case .nbu: return [.nbu]
        case .nbp: return [.nbp]
        case .businessDesk: return [.nbp, bestChangeURL == nil ? .kraken : .configured]
        }
    }

    func fetch(_ feed: Feed, allowingCachedNBP: Bool) async throws -> [ExchangeQuote] {
        switch feed {
        case .nbu: return try await fetchUpdate(for: .nbu).quotes
        case .nbp: return try await nbpQuotes(allowingCache: allowingCachedNBP)
        case .kraken, .configured: return [try await usdcQuote()]
        }
    }

    private struct NBUResponse: Decodable {
        let cc: String
        let rate: Double
    }

    private struct NBPTable: Decodable {
        struct Rate: Decodable {
            let code: String
            let mid: Double
        }
        let rates: [Rate]
    }

    private struct KrakenTicker: Decodable {
        struct Pair: Decodable {
            let lastTrade: [String]

            private enum CodingKeys: String, CodingKey { case lastTrade = "c" }
        }
        let error: [String]
        let result: [String: Pair]?
    }
}
