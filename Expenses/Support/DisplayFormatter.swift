import Foundation

enum DisplayFormatter {
    private static let currencyFormatters = NSCache<NSString, NumberFormatter>()
    private static let decimalFormatters = NSCache<NSString, NumberFormatter>()

    static func amount(_ value: Double, language: AppLanguage) -> String {
        amount(value, maximumFractionDigits: 2, language: language)
    }

    static func amountWithCurrency(
        _ value: Double,
        currency: CurrencyCode,
        maximumFractionDigits: Int = 2,
        language: AppLanguage
    ) -> String {
        let key = "\(language.rawValue):\(currency.rawValue):\(maximumFractionDigits)" as NSString
        let formatter: NumberFormatter
        if let cached = currencyFormatters.object(forKey: key) {
            formatter = cached
        } else {
            formatter = NumberFormatter()
            formatter.locale = language.locale
            formatter.numberStyle = .currency
            formatter.currencyCode = currency.rawValue
            formatter.currencySymbol = currency.symbol
            formatter.minimumFractionDigits = 0
            formatter.maximumFractionDigits = maximumFractionDigits
            formatter.roundingMode = .halfUp
            formatter.usesGroupingSeparator = true
            currencyFormatters.setObject(formatter, forKey: key)
        }
        return formatter.string(from: NSNumber(value: value)) ?? "\(value) \(currency.symbol)"
    }

    static func amount(
        _ value: Double,
        maximumFractionDigits: Int,
        language: AppLanguage
    ) -> String {
        let formatter = decimalFormatter(minimumFractionDigits: 0,
                                         maximumFractionDigits: maximumFractionDigits, language: language)
        return formatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    static func rate(_ value: Double, digits: Int, language: AppLanguage) -> String {
        let formatter = decimalFormatter(minimumFractionDigits: digits,
                                         maximumFractionDigits: digits, language: language)
        return formatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    private static func decimalFormatter(
        minimumFractionDigits: Int,
        maximumFractionDigits: Int,
        language: AppLanguage
    ) -> NumberFormatter {
        let key = "\(language.rawValue):\(minimumFractionDigits):\(maximumFractionDigits)" as NSString
        if let cached = decimalFormatters.object(forKey: key) { return cached }
        let formatter = NumberFormatter()
        formatter.locale = language.locale
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = minimumFractionDigits
        formatter.maximumFractionDigits = maximumFractionDigits
        formatter.roundingMode = .halfUp
        formatter.usesGroupingSeparator = true
        decimalFormatters.setObject(formatter, forKey: key)
        return formatter
    }

    static func date(_ date: Date?, language: AppLanguage) -> String {
        guard let date else { return UIStrings(language: language).chooseIncomeDatePlaceholder }
        return date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, locale: language.locale))
    }

    static func timestamp(_ date: Date, language: AppLanguage) -> String {
        date.formatted(Date.FormatStyle(date: .numeric, time: .shortened, locale: language.locale))
    }

    static func editingAmount(_ value: Double, language: AppLanguage) -> String {
        value.formatted(.number.locale(language.locale).grouping(.never)
            .precision(.fractionLength(0...2)).rounded(rule: .toNearestOrAwayFromZero))
    }

    private static let ungroupedAmount = #/[+-]?(?:[0-9]+(?:[.,][0-9]*)?|[.,][0-9]+)/#
    private static let spaceGroupedAmount = #/[+-]?[0-9]{1,3}(?:[ \u{00A0}\u{202F}][0-9]{3})+(?:[.,][0-9]*)?/#
    private static let commaGroupedAmount = #/[+-]?[0-9]{1,3}(?:,[0-9]{3})+(?:\.[0-9]*)?/#

    private static let singleGroupedComma = #/[+-]?[0-9]{1,3},[0-9]{3}/#
    private static let zeroFraction = #/[+-]?0{1,3},[0-9]{3}/#

    static func hasAmbiguousEditingComma(_ text: String, language: AppLanguage) -> Bool {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return language == .english && input.wholeMatch(of: singleGroupedComma) != nil
            && input.wholeMatch(of: zeroFraction) == nil
    }

    static func parseEditingAmount(_ text: String, language: AppLanguage) -> Double? {
        guard !hasAmbiguousEditingComma(text, language: language) else { return nil }
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if language == .english, input.wholeMatch(of: zeroFraction) != nil {
            return parseAmount(input, language: .russian)
        }
        return parseAmount(input, language: language)
    }

    static func parseAmount(_ text: String, language: AppLanguage = .russian) -> Double? {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized: String
        if (language == .english || input.contains(".")), input.wholeMatch(of: commaGroupedAmount) != nil {
            normalized = input.replacingOccurrences(of: ",", with: "")
        } else if input.wholeMatch(of: ungroupedAmount) != nil {
            normalized = input.replacingOccurrences(of: ",", with: ".")
        } else if input.wholeMatch(of: spaceGroupedAmount) != nil {
            normalized = input.filter { !$0.isWhitespace }.replacingOccurrences(of: ",", with: ".")
        } else {
            return nil
        }
        guard let value = Double(normalized), value.isFinite else { return nil }
        return value
    }
}
