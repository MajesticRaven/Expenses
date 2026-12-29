import Foundation

enum BudgetContentLimits {
    static let maximumInputAmount = 9_999_999_999_999.99
    static let maximumSectionCount = 500
    static let maximumEntryCount = 20_000
    static let maximumEntriesPerSection = 5_000
    static let maximumSectionTitleLength = 200
    static let maximumEntryNameLength = 500
}

enum SummaryMode: String, Codable, Sendable {
    case dailyAllowance
    case balance
}

enum SectionKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case income
    case expense

    var id: String { rawValue }
}

enum CurrencyCode: String, Codable, CaseIterable, Identifiable, Sendable {
    case usd = "USD"
    case eur = "EUR"
    case pln = "PLN"
    case uah = "UAH"
    case usdc = "USDC"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .usd:
            return "$"
        case .eur:
            return "€"
        case .pln:
            return "zł"
        case .uah:
            return "₴"
        case .usdc:
            return "USDC"
        }
    }
}

struct BudgetEntry: Identifiable, Codable, Equatable, Sendable {
    var id: UUID = UUID()
    var name: String
    var amount: Double
    var currency: CurrencyCode
    var grossAmount: Double? = nil
    var taxPercent: Double? = nil
    var taxAmount: Double? = nil
    var taxMode: EntryTaxMode? = nil

    // Legacy salaries sometimes rounded a decimal half-cent down after binary conversion.
    // Accept only that exact split, keeping the originally transferred net amount.
    var hasLegacyRounding: Bool {
        guard let grossAmount, let taxPercent, let taxAmount,
              let gross = SalaryTaxDetails.decimal(grossAmount),
              let percent = SalaryTaxDetails.decimal(taxPercent),
              let tax = SalaryTaxDetails.decimal(taxAmount),
              let net = SalaryTaxDetails.decimal(amount),
              gross == SalaryTaxDetails.rounded(gross), percent == SalaryTaxDetails.rounded(percent),
              tax == SalaryTaxDetails.rounded(tax), net + tax == gross else { return false }
        return gross * percent / 100 - tax == Decimal(5) / 1000
    }

    var usesSalaryTax: Bool {
        taxMode == .polishSalary
            || (grossAmount != nil && taxPercent != nil && taxAmount != nil)
    }
}

enum EntryTaxMode: String, Codable, Sendable {
    case polishSalary
}

struct SalaryTaxDetails: Codable, Equatable {
    let grossAmount: Double
    let taxPercent: Double
    let taxAmount: Double
    let netAmount: Double

    private static let decimalLocale = Locale(identifier: "en_US_POSIX")

    static func calculate(
        grossAmount: Double, taxPercent: Double, preserving previous: BudgetEntry? = nil
    ) -> SalaryTaxDetails {
        guard let gross = decimal(grossAmount), let percent = decimal(taxPercent),
              gross > 0, percent >= 0, percent < 100 else {
            return SalaryTaxDetails(
                grossAmount: grossAmount,
                taxPercent: taxPercent,
                taxAmount: .nan,
                netAmount: .nan
            )
        }

        let roundedGross = rounded(gross)
        let roundedPercent = rounded(percent)
        if let previous, previous.usesSalaryTax,
           let previousGross = previous.grossAmount, roundedMoney(previousGross) == double(roundedGross),
           let previousPercent = previous.taxPercent, roundedMoney(previousPercent) == double(roundedPercent),
           let previousTax = previous.taxAmount {
            return SalaryTaxDetails(grossAmount: previousGross, taxPercent: previousPercent,
                                    taxAmount: previousTax, netAmount: previous.amount)
        }
        let taxAmount = rounded(roundedGross * (roundedPercent / 100))
        let netAmount = roundedGross - taxAmount

        return SalaryTaxDetails(
            grossAmount: double(roundedGross),
            taxPercent: double(roundedPercent),
            taxAmount: double(taxAmount),
            netAmount: double(netAmount)
        )
    }

    static func roundedMoney(_ value: Double) -> Double {
        guard let amount = decimal(value) else { return .nan }
        return double(rounded(amount))
    }

    static func decimal(_ value: Double) -> Decimal? {
        guard value.isFinite else { return nil }
        return Decimal(string: String(value), locale: decimalLocale)
    }

    static func double(_ value: Decimal) -> Double {
        Double(NSDecimalNumber(decimal: value).stringValue) ?? .nan
    }

    static func rounded(_ value: Decimal) -> Decimal {
        var input = value
        var result = Decimal()
        NSDecimalRound(&result, &input, 2, .plain)
        return result
    }
}

enum SalaryTaxPolicy {
    static func isAvailable(
        budgetID: BudgetID,
        sectionKind: SectionKind
    ) -> Bool {
        (budgetID == .poland && sectionKind == .income)
            || (budgetID == .business && sectionKind == .expense)
    }

    static func supportsTax(
        budgetID: BudgetID,
        sectionKind: SectionKind,
        entryName: String
    ) -> Bool {
        isAvailable(budgetID: budgetID, sectionKind: sectionKind)
            && salaryNames.contains(normalizedKey(for: entryName))
    }

    private static let salaryNames: Set<String> = ["зарплата", "salary"]

    private static func normalizedKey(for value: String) -> String {
        value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }
}

struct BudgetSection: Identifiable, Codable, Equatable, Sendable {
    var id: UUID = UUID()
    var title: String
    var kind: SectionKind
    var icon: String
    var allowedCurrencies: [CurrencyCode]
    var showsCurrencySubtitle: Bool
    var items: [BudgetEntry]
}

enum ExchangeProvider: String, Codable, Sendable {
    case nbu
    case nbp
    case businessDesk
}

struct ExchangeQuote: Codable, Equatable, Identifiable, Sendable {
    var title: String
    var sourceCurrency: CurrencyCode
    var targetCurrency: CurrencyCode
    var value: Double
    var fetchedAt: Date? = nil

    static func isUsableRate(_ rate: Double) -> Bool {
        guard rate > 0, let decimal = SalaryTaxDetails.decimal(rate) else { return false }
        return decimal > 0
    }

    var id: String {
        "\(sourceCurrency.rawValue)-\(targetCurrency.rawValue)-\(title)"
    }
}

struct ExchangePanel: Codable, Equatable, Sendable {
    var title: String
    var provider: ExchangeProvider
    var quotes: [ExchangeQuote]
    var updatedAt: Date? = nil

    // Older panels recorded one timestamp for all their quotes. Once individual timestamps
    // are present, a missing date means an undated quote carried forward from an old backup.
    var legacyQuoteDate: Date? {
        quotes.allSatisfy { $0.fetchedAt == nil } ? updatedAt : nil
    }

    func needsRefresh(at now: Date) -> Bool {
        if quotes.contains(where: { ($0.fetchedAt ?? legacyQuoteDate ?? .distantPast) > now }) { return true }
        let legacy = legacyQuoteDate
        func hasRate(_ source: CurrencyCode, _ target: CurrencyCode) -> Bool {
            quotes.contains { quote in
                guard quote.sourceCurrency == source, quote.targetCurrency == target,
                      let date = quote.fetchedAt ?? legacy else { return false }
                let lifetime: TimeInterval = source == .usdc ? 5 * 60 : 15 * 60
                return date <= now && now.timeIntervalSince(date) <= lifetime && ExchangeQuote.isUsableRate(quote.value)
            }
        }
        switch provider {
        case .nbu:
            return !hasRate(.usd, .uah) || !hasRate(.eur, .uah) || !hasRate(.pln, .uah)
        case .nbp:
            return !hasRate(.usd, .pln) || !hasRate(.eur, .pln)
        case .businessDesk:
            return !hasRate(.usd, .pln) || !hasRate(.eur, .pln)
                || !(hasRate(.usdc, .usd) || hasRate(.usdc, .uah))
        }
    }

    mutating func discardFutureQuotes(at now: Date = Date()) {
        let legacy = legacyQuoteDate
        quotes.removeAll { ($0.fetchedAt ?? legacy ?? .distantPast) > now }
        if let date = updatedAt, date > now { updatedAt = quotes.compactMap(\.fetchedAt).max() }
    }

    var hasMixedQuoteDates: Bool {
        guard let updatedAt else { return false }
        let legacy = legacyQuoteDate
        return quotes.contains { quote in
            guard let date = quote.fetchedAt ?? legacy else { return true }
            return !Calendar.current.isDate(date, equalTo: updatedAt, toGranularity: .minute)
        }
    }
}

struct BudgetModel: Identifiable, Codable, Equatable, Sendable {
    var id: BudgetID
    var title: String
    var subtitle: String
    var flag: String
    var summaryMode: SummaryMode
    var baseCurrency: CurrencyCode
    var payday: Date?
    var paydayUTCOffset: Int? = nil
    var sections: [BudgetSection]
    var exchangePanel: ExchangePanel?

    var hasValidPayday: Bool { BudgetCalendarDay.isValid(payday, utcOffset: paydayUTCOffset) }

    func paydayDate(in calendar: Calendar) -> Date? {
        BudgetCalendarDay.localDate(payday, utcOffset: paydayUTCOffset, in: calendar)
    }
}

// A date chosen in a picker represents a calendar day even when the device changes time zones.
// The optional original offset preserves the interpretation of older files that only have a Date.
enum BudgetCalendarDay {
    // Outside this interval Foundation may clamp dates during calendar or ISO-8601 conversion.
    private static let portableYears: Range<TimeInterval> = -62_135_596_800..<253_402_300_800

    static func isValid(_ date: Date?, utcOffset: Int?) -> Bool {
        guard let date else { return utcOffset == nil }
        guard portableYears.contains(date.timeIntervalSince1970) else { return false }
        return utcOffset.map { (-64_800...64_800).contains($0) } ?? true
    }

    static func localDate(_ date: Date?, utcOffset: Int?, in calendar: Calendar) -> Date? {
        guard let date, isValid(date, utcOffset: utcOffset) else { return nil }
        guard let utcOffset, let sourceZone = TimeZone(secondsFromGMT: utcOffset) else { return date }
        var source = Calendar(identifier: .gregorian)
        source.timeZone = sourceZone
        var destination = source
        destination.timeZone = calendar.timeZone
        return destination.date(from: source.dateComponents([.year, .month, .day], from: date))
    }
}

struct BudgetMetrics {
    let totalIncome: Double
    let totalExpenses: Double
    let remainder: Double
    let primaryValue: Double
    let daysUntilPayday: Int
    let excludedEntryCount: Int
    let excluded: [SectionKind: [CurrencyCode: Decimal]]
    let usesExchangeRates: Bool
    let oldestRateDate: Date?

    var hasMissingExchangeRates: Bool {
        excludedEntryCount > 0
    }
}

struct AppAlertState: Identifiable, Equatable {
    let id = UUID()
    let title: String
    let message: String
}

// Keep ISO dates readable by older versions and preserve the full fractional instant.
extension ExchangeQuote {
    private enum CodingKeys: String, CodingKey {
        case title, sourceCurrency, targetCurrency, value, fetchedAt, fetchedAtSeconds
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        title = try values.decode(String.self, forKey: .title)
        sourceCurrency = try values.decode(CurrencyCode.self, forKey: .sourceCurrency)
        targetCurrency = try values.decode(CurrencyCode.self, forKey: .targetCurrency)
        value = try values.decode(Double.self, forKey: .value)
        let date = try values.decodeIfPresent(Date.self, forKey: .fetchedAt)
        if let date, let seconds = try values.decodeIfPresent(Double.self, forKey: .fetchedAtSeconds),
           abs(date.timeIntervalSinceReferenceDate - seconds) < 1 {
            fetchedAt = Date(timeIntervalSinceReferenceDate: seconds)
        } else {
            fetchedAt = date
        }
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(title, forKey: .title)
        try values.encode(sourceCurrency, forKey: .sourceCurrency)
        try values.encode(targetCurrency, forKey: .targetCurrency)
        try values.encode(value, forKey: .value)
        try values.encodeIfPresent(fetchedAt, forKey: .fetchedAt)
        if let seconds = fetchedAt?.timeIntervalSinceReferenceDate, seconds != seconds.rounded() {
            try values.encode(seconds, forKey: .fetchedAtSeconds)
        }
    }
}

// Keep ISO dates readable by older versions and preserve the full fractional instant.
extension ExchangePanel {
    private enum CodingKeys: String, CodingKey {
        case title, provider, quotes, updatedAt, updatedAtSeconds
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        title = try values.decode(String.self, forKey: .title)
        provider = try values.decode(ExchangeProvider.self, forKey: .provider)
        quotes = try values.decode([ExchangeQuote].self, forKey: .quotes)
        let date = try values.decodeIfPresent(Date.self, forKey: .updatedAt)
        if let date, let seconds = try values.decodeIfPresent(Double.self, forKey: .updatedAtSeconds),
           abs(date.timeIntervalSinceReferenceDate - seconds) < 1 {
            updatedAt = Date(timeIntervalSinceReferenceDate: seconds)
        } else {
            updatedAt = date
        }
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(title, forKey: .title)
        try values.encode(provider, forKey: .provider)
        try values.encode(quotes, forKey: .quotes)
        try values.encodeIfPresent(updatedAt, forKey: .updatedAt)
        if let seconds = updatedAt?.timeIntervalSinceReferenceDate, seconds != seconds.rounded() {
            try values.encode(seconds, forKey: .updatedAtSeconds)
        }
    }
}

extension BudgetMetrics {
    init(budget: BudgetModel, linkedSalaries: [BudgetEntry], rates: ExchangeRateBook,
         hasPayday: Bool, daysUntilPayday: Int) {
        var income = Decimal.zero
        var expenses = Decimal.zero
        var missing: [SectionKind: [CurrencyCode: Decimal]] = [:]
        var missingCount = 0
        var oldest: Date?
        var usesRates = false
        var undated = false

        func include(_ entry: BudgetEntry, as kind: SectionKind) {
            let value = entry.budgetAmount(in: budget.id, kind: kind)
            let previous = kind == .income ? income : expenses
            guard let converted = rates.decimalConversion(for: value, from: entry.currency, to: budget.baseCurrency),
                  !(previous + converted).isNaN else {
                missingCount += 1
                missing[kind, default: [:]][entry.currency, default: 0] += SalaryTaxDetails.decimal(value) ?? 0
                return
            }
            if entry.currency != budget.baseCurrency {
                usesRates = true
                if let date = rates.oldestRateDate(from: entry.currency, to: budget.baseCurrency) {
                    oldest = min(oldest ?? date, date)
                } else {
                    undated = true
                }
            }
            if kind == .income { income += converted } else { expenses += converted }
        }
        for section in budget.sections {
            for entry in section.items { include(entry, as: section.kind) }
        }
        if budget.id == .poland {
            for salary in linkedSalaries { include(salary, as: .income) }
        }

        func money(_ value: Decimal) -> Double { SalaryTaxDetails.double(SalaryTaxDetails.rounded(value)) }
        let balance = income - expenses
        let daily = hasPayday && missingCount == 0 ? money(balance / Decimal(max(daysUntilPayday, 1))) : 0
        self.init(totalIncome: money(income), totalExpenses: money(expenses), remainder: money(balance),
                  primaryValue: budget.summaryMode == .balance ? money(balance) : daily,
                  daysUntilPayday: daysUntilPayday, excludedEntryCount: missingCount, excluded: missing,
                  usesExchangeRates: usesRates, oldestRateDate: undated ? nil : oldest)
    }
}

extension BudgetEntry {
    func budgetAmount(in budget: BudgetID, kind: SectionKind) -> Double {
        budget == .business && kind == .expense && usesSalaryTax ? grossAmount ?? amount : amount
    }
}
