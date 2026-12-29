import Foundation

struct ExchangeRateBook {
    enum ConversionResult: Equatable {
        case converted(Double)
        case missingRate(source: CurrencyCode, target: CurrencyCode)
    }

    private struct Pair: Hashable {
        let source: CurrencyCode
        let target: CurrencyCode
    }

    private struct Rate {
        var oldest: Date = .distantFuture
        var numerator: Decimal = 1
        var denominator: Decimal = 1

        func followed(by next: Rate) -> Rate? {
            guard let top = Self.multiply(numerator, next.numerator),
                  let bottom = Self.multiply(denominator, next.denominator),
                  top > 0, bottom > 0 else { return nil }
            return Rate(oldest: min(oldest, next.oldest), numerator: top, denominator: bottom)
        }

        func convert(_ amount: Decimal) -> Decimal? {
            if numerator == denominator { return amount }
            if let product = Self.multiply(amount, numerator) {
                return Self.divide(product, denominator)
            }
            // An intermediate product can exceed Decimal even when the final amount fits.
            guard let scaled = Self.divide(amount, denominator) else { return nil }
            return Self.multiply(scaled, numerator)
        }

        private static func multiply(_ lhs: Decimal, _ rhs: Decimal) -> Decimal? {
            if rhs == 1 { return lhs }
            let result = lhs * rhs
            // Foundation can wrap an underflowing exponent to a large positive exponent.
            guard !result.isNaN, rhs >= 1 || abs(result) <= abs(lhs) else { return nil }
            return result
        }

        private static func divide(_ amount: Decimal, _ denominator: Decimal) -> Decimal? {
            if denominator == 1 { return amount }
            let result = amount / denominator
            guard !result.isNaN, denominator <= 1 || abs(result) <= abs(amount) else { return nil }
            return result
        }
    }

    private let rates: [Pair: Rate]
    private let directQuotes: [Pair: ExchangeQuote]

    init(budgets: [BudgetModel], now: Date = Date()) {
        var direct: [Pair: Rate] = [:]
        var quotes: [Pair: ExchangeQuote] = [:]
        for panel in budgets.compactMap(\.exchangePanel) {
            let legacyDate = panel.legacyQuoteDate
            for var quote in panel.quotes {
                guard quote.sourceCurrency != quote.targetCurrency, let value = SalaryTaxDetails.decimal(quote.value),
                      value > 0 else { continue }
                let pair = Pair(source: quote.sourceCurrency, target: quote.targetCurrency)
                let inverse = Pair(source: quote.targetCurrency, target: quote.sourceCurrency)
                quote.fetchedAt = quote.fetchedAt ?? legacyDate
                let date = quote.fetchedAt ?? .distantPast
                guard date <= now else { continue }
                if let previous = quotes[pair] {
                    let prior = previous.fetchedAt ?? .distantPast
                    guard date > prior || (date == prior && (quote.id, quote.value) < (previous.id, previous.value))
                    else { continue }
                }
                direct[pair] = Rate(oldest: date, numerator: value)
                direct[inverse] = Rate(oldest: date, denominator: value)
                quotes[pair] = quote
                quotes[inverse] = quote
            }
        }

        directQuotes = quotes
        // Resolve the shortest routes once for all entries in a budget summary.
        guard !direct.isEmpty else {
            rates = [:]
            return
        }
        var resolved = direct
        let currencies: [CurrencyCode] = [.pln, .uah, .usd, .eur, .usdc]
        for source in currencies {
            var queue = [(source, Rate())]
            var visited: Set<CurrencyCode> = [source]
            var index = 0
            while index < queue.count {
                let (current, previousRate) = queue[index]
                index += 1
                for next in currencies where !visited.contains(next) {
                    guard let step = direct[Pair(source: current, target: next)],
                          let combined = previousRate.followed(by: step) else { continue }
                    visited.insert(next)
                    resolved[Pair(source: source, target: next)] = combined
                    queue.append((next, combined))
                }
            }
        }
        rates = resolved
    }

    func oldestRateDate(from: CurrencyCode, to: CurrencyCode) -> Date? {
        guard let date = rates[Pair(source: from, target: to)]?.oldest, date != .distantPast else { return nil }
        return date
    }

    func decimalConversion(for amount: Double, from: CurrencyCode, to target: CurrencyCode) -> Decimal? {
        guard let decimal = SalaryTaxDetails.decimal(amount) else { return nil }
        if from == target { return decimal }
        return rates[Pair(source: from, target: target)]?.convert(decimal)
    }

    func appliedPanel(_ panel: ExchangePanel) -> ExchangePanel {
        var result = panel
        var included: Set<Pair> = []
        result.quotes = panel.quotes.compactMap { shown in
            let pair = Pair(source: shown.sourceCurrency, target: shown.targetCurrency)
            guard included.insert(pair).inserted, let selected = directQuotes[pair] else { return nil }
            if selected.sourceCurrency == pair.source { return selected }
            guard let inverse = rates[pair]?.convert(1) else { return nil }
            return ExchangeQuote(title: "\(pair.source.rawValue) -> \(pair.target.rawValue)",
                                 sourceCurrency: pair.source, targetCurrency: pair.target,
                                 value: SalaryTaxDetails.double(inverse), fetchedAt: selected.fetchedAt)
        }
        result.updatedAt = result.quotes.compactMap(\.fetchedAt).max()
        return result
    }

    func conversionResult(for amount: Double, from: CurrencyCode, to target: CurrencyCode) -> ConversionResult {
        guard let result = decimalConversion(for: amount, from: from, to: target) else {
            return .missingRate(source: from, target: target)
        }
        return .converted(SalaryTaxDetails.double(result))
    }
}
