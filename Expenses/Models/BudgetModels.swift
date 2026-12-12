import Foundation

enum BudgetContentLimits {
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
        let fresh = now.addingTimeInterval(-15 * 60)...now
        let legacy = legacyQuoteDate
        func hasRate(_ source: CurrencyCode, _ target: CurrencyCode) -> Bool {
            quotes.contains { quote in
                guard quote.sourceCurrency == source, quote.targetCurrency == target,
                      let date = quote.fetchedAt ?? legacy else { return false }
                return fresh.contains(date)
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

    var hasMissingExchangeRates: Bool {
        excludedEntryCount > 0
    }
}

struct AppAlertState: Identifiable, Equatable {
    let id = UUID()
    let title: String
    let message: String
}
