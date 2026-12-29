import Foundation

enum BudgetID: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case ukraine
    case poland
    case business

    var id: String { rawValue }

    var iconName: String {
        switch self {
        case .ukraine:
            return "wallet.bifold"
        case .poland:
            return "banknote"
        case .business:
            return "briefcase"
        }
    }
}

enum AppLanguage: String, Codable, CaseIterable, Identifiable, Sendable {
    case english
    case russian

    static let defaultLanguage: Self = .english

    var id: String { rawValue }

    var locale: Locale {
        switch self {
        case .russian:
            return Locale(identifier: "ru_RU")
        case .english:
            return Locale(identifier: "en_US")
        }
    }
}

enum AppTheme: String, Codable, CaseIterable, Identifiable, Sendable {
    case system
    case dark
    case light

    var id: String { rawValue }
}

enum DashboardSystemBlock: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case exchangeRates
    case payday

    var id: String { rawValue }
}

struct AppSettings: Codable, Equatable, Sendable {
    // Kept in the backup format for compatibility with versions that synced the language.
    var language: AppLanguage = .defaultLanguage
    var theme: AppTheme = .dark
    var tabOrder: [BudgetID] = BudgetID.allCases
    var hiddenSystemBlocksByBudget: [String: Set<DashboardSystemBlock>] = [:]
    var hiddenSectionIDsByBudget: [String: Set<UUID>] = [:]
    var annualWithdrawal = AnnualWithdrawal()

    private enum CodingKeys: String, CodingKey {
        case version
        case language
        case theme
        case tabOrder
        case hiddenSystemBlocksByBudget
        case hiddenSectionIDsByBudget
        case annualWithdrawal
    }

    init(
        language: AppLanguage = .defaultLanguage,
        theme: AppTheme = .dark,
        tabOrder: [BudgetID] = BudgetID.allCases,
        hiddenSystemBlocksByBudget: [String: Set<DashboardSystemBlock>] = [:],
        hiddenSectionIDsByBudget: [String: Set<UUID>] = [:],
        annualWithdrawal: AnnualWithdrawal = AnnualWithdrawal()
    ) {
        self.language = language
        self.theme = theme
        self.tabOrder = tabOrder
        self.hiddenSystemBlocksByBudget = hiddenSystemBlocksByBudget
        self.hiddenSectionIDsByBudget = hiddenSectionIDsByBudget
        self.annualWithdrawal = annualWithdrawal
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = container.contains(.version) ? try container.decode(Int.self, forKey: .version) : nil
        guard version == nil || version == 1 else {
            throw DecodingError.dataCorruptedError(forKey: .version, in: container, debugDescription: "Unknown settings version")
        }
        language = try container.decodeIfPresent(String.self, forKey: .language)
            .flatMap(AppLanguage.init(rawValue:)) ?? .defaultLanguage
        theme = try container.decodeIfPresent(String.self, forKey: .theme)
            .flatMap(AppTheme.init(rawValue:)) ?? .dark
        tabOrder = try container.decodeIfPresent([String].self, forKey: .tabOrder)?
            .compactMap(BudgetID.init(rawValue:)) ?? BudgetID.allCases
        hiddenSystemBlocksByBudget = try container.decodeIfPresent(
            [String: Set<String>].self,
            forKey: .hiddenSystemBlocksByBudget
        )?.mapValues { Set($0.compactMap(DashboardSystemBlock.init(rawValue:))) } ?? [:]
        if version != nil || container.contains(.annualWithdrawal) {
            annualWithdrawal = try container.decode(AnnualWithdrawal.self, forKey: .annualWithdrawal)
        }
        hiddenSectionIDsByBudget = try container.decodeIfPresent(
            [String: Set<UUID>].self,
            forKey: .hiddenSectionIDsByBudget
        ) ?? [:]
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(1, forKey: .version)
        try container.encode(language, forKey: .language)
        try container.encode(theme, forKey: .theme)
        try container.encode(tabOrder, forKey: .tabOrder)
        try container.encode(hiddenSystemBlocksByBudget, forKey: .hiddenSystemBlocksByBudget)
        try container.encode(hiddenSectionIDsByBudget, forKey: .hiddenSectionIDsByBudget)
        try container.encode(annualWithdrawal, forKey: .annualWithdrawal)
    }
}

struct AnnualWithdrawal: Codable, Equatable, Sendable {
    var limit: Double = 240_000
    var withdrawn: Double = 0
    var updatedAt: Date?
    var updatedAtUTCOffset: Int? = nil

    var isValid: Bool {
        limit.isFinite && limit > 0 && withdrawn.isFinite && withdrawn >= 0
            && SalaryTaxDetails.roundedMoney(limit) > 0
            && SalaryTaxDetails.roundedMoney(withdrawn).isFinite
            && BudgetCalendarDay.isValid(updatedAt, utcOffset: updatedAtUTCOffset)
    }

    func updateDate(in calendar: Calendar) -> Date? {
        BudgetCalendarDay.localDate(updatedAt, utcOffset: updatedAtUTCOffset, in: calendar)
    }

    private var balance: Decimal {
        guard let limit = SalaryTaxDetails.decimal(limit), let withdrawn = SalaryTaxDetails.decimal(withdrawn)
        else { return .nan }
        return SalaryTaxDetails.rounded(limit) - SalaryTaxDetails.rounded(withdrawn)
    }

    var remaining: Double { SalaryTaxDetails.double(max(balance, 0)) }
    var excess: Double { SalaryTaxDetails.double(max(-balance, 0)) }
    var progress: Double { min(withdrawn / limit, 1) }
}
