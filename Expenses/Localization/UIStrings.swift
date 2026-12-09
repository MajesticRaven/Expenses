import Foundation

struct UIStrings {
    let language: AppLanguage

    private final class ResourceScope {}
    private static let appBundle = Bundle(for: ResourceScope.self)
    private static let translations = Dictionary(uniqueKeysWithValues: AppLanguage.allCases.map { language in
        let code = language == .english ? "en" : "ru"
        let bundle = appBundle.url(forResource: code, withExtension: "lproj").flatMap(Bundle.init(url:))
        return (language, bundle ?? appBundle)
    })

    func text(_ key: String, _ arguments: CVarArg...) -> String {
        let bundle = Self.translations[language] ?? Self.appBundle
        let translated = bundle.localizedString(forKey: key, value: nil, table: "Translations")
        let format = translated == key
            ? Self.translations[.english]?.localizedString(forKey: key, value: nil, table: "Translations") ?? key
            : translated
        return arguments.isEmpty ? format : String(format: format, locale: language.locale, arguments: arguments)
    }

    var annualWithdrawalTitle: String { text("annualWithdrawalTitle") }
    var annualWithdrawalSettings: String { text("annualWithdrawalSettings") }
    var annualWithdrawalRemaining: String { text("annualWithdrawalRemaining") }
    var annualWithdrawalTotal: String { text("annualWithdrawalTotal") }
    var annualWithdrawalLimit: String { text("annualWithdrawalLimit") }
    var annualWithdrawalExceeded: String { text("annualWithdrawalExceeded") }
    var annualWithdrawalReached: String { text("annualWithdrawalReached") }
    var annualWithdrawalNearLimit: String { text("annualWithdrawalNearLimit") }
    var annualWithdrawalEdit: String { text("annualWithdrawalEdit") }
    var annualWithdrawalUpdatedAt: String { text("annualWithdrawalUpdatedAt") }
    var annualWithdrawalSetUpdatedAt: String { text("annualWithdrawalSetUpdatedAt") }
    var annualWithdrawalDateNotSet: String { text("annualWithdrawalDateNotSet") }
    var annualWithdrawalDateHint: String { text("annualWithdrawalDateHint") }
    var annualWithdrawalHint: String { text("annualWithdrawalHint") }
    var annualWithdrawalManualHint: String { text("annualWithdrawalManualHint") }
    var annualWithdrawalLimitHint: String { text("annualWithdrawalLimitHint") }
    var annualWithdrawalInvalid: String { text("annualWithdrawalInvalid") }

    var search: String { text("search") }
    var searchEntries: String { text("searchEntries") }
    var noSearchResults: String { text("noSearchResults") }
    var searchHint: String { text("searchHint") }
    var storageRecoveryMessage: String { text("storageRecoveryMessage") }
    var settingsRecoveryMessage: String { text("settingsRecoveryMessage") }
    var restoreOnlySettings: String { text("restoreOnlySettings") }
    var resetSettings: String { text("resetSettings") }
    var resetSettingsConfirmationTitle: String { text("resetSettingsConfirmationTitle") }
    var resetSettingsConfirmationMessage: String { text("resetSettingsConfirmationMessage") }
    var changedDataAlert: AppAlertState {
        AppAlertState(
            title: text("changedDataTitle"),
            message: text("changedDataMessage")
        )
    }

    var results: String { text("results") }
    var dailyAllowanceTitle: String { text("dailyAllowanceTitle") }
    var totalBalanceTitle: String { text("totalBalanceTitle") }
    var required: String { text("required") }
    var remainder: String { text("remainder") }
    var refresh: String { text("refresh") }
    var updatedAtPrefix: String { text("updatedAtPrefix") }
    var rateDateUnknown: String { text("rateDateUnknown") }
    var paydayPickerTitle: String { text("paydayPickerTitle") }
    var paydayDateTitle: String { text("paydayDateTitle") }
    var today: String { text("today") }
    var add: String { text("add") }
    var save: String { text("save") }
    var done: String { text("done") }
    var cancel: String { text("cancel") }
    var delete: String { text("delete") }
    var deleteEntryConfirmationTitle: String { text("deleteEntryConfirmationTitle") }
    func deleteEntryConfirmationMessage(name: String) -> String {
        text("deleteEntryConfirmationMessage", String(describing: name))
    }
    var daysUntilIncome: String { text("daysUntilIncome") }
    var ratesAutoTitle: String { text("ratesAutoTitle") }
    var ratesAutoSubtitle: String { text("ratesAutoSubtitle") }
    func missingExchangeRatesWarning(excludedEntryCount: Int) -> String {
        text("missingExchangeRatesWarning", String(describing: excludedEntryCount))
    }
    var emptyIncomeSection: String { text("emptyIncomeSection") }
    var emptyExpenseSection: String { text("emptyExpenseSection") }
    var emptySectionHint: String { text("emptySectionHint") }
    var edit: String { text("edit") }
    var newProfit: String { text("newProfit") }
    var newIncome: String { text("newIncome") }
    var newExpense: String { text("newExpense") }
    var incomeNamePlaceholder: String { text("incomeNamePlaceholder") }
    var profitNamePlaceholder: String { text("profitNamePlaceholder") }
    var expenseNamePlaceholder: String { text("expenseNamePlaceholder") }
    var namePlaceholder: String { text("namePlaceholder") }
    var amount: String { text("amount") }
    var grossSalary: String { text("grossSalary") }
    var taxPercent: String { text("taxPercent") }
    var salaryTaxCalculation: String { text("salaryTaxCalculation") }
    var taxAmount: String { text("taxAmount") }
    var netSalary: String { text("netSalary") }
    var salary: String { text("salary") }
    var companySalary: String { text("companySalary") }
    var salaryTransfer: String { text("salaryTransfer") }
    var salaryReserve: String { text("salaryReserve") }
    var salaryCompanyTotal: String { text("salaryCompanyTotal") }
    var salaryIncoming: String { text("salaryIncoming") }
    var salaryLinkedHint: String { text("salaryLinkedHint") }
    var salaryCalculationHint: String { text("salaryCalculationHint") }
    var salarySyncHint: String { text("salarySyncHint") }
    var moveSalary: String { text("moveSalary") }
    var moveSalaryHint: String { text("moveSalaryHint") }
    var noOtherIncome: String { text("noOtherIncome") }
    var plannedIncome: String { text("plannedIncome") }
    var plannedExpenses: String { text("plannedExpenses") }
    var availableBalance: String { text("availableBalance") }
    var dailyNeedsDate: String { text("dailyNeedsDate") }
    var addSalary: String { text("addSalary") }
    var currency: String { text("currency") }
    var ambiguousAmountHint: String {
        text("ambiguousAmountHint")
    }

    func localBackupErrorDescription(_ error: LocalBackupService.BackupError) -> String {
        switch error {
        case .storageUnavailable:
            return text("backupStorageUnavailable")
        case .noBackupFound:
            return text("backupNotFound")
        case .fileTooLarge:
            return text("backupFileTooLarge")
        case let .unsupportedSchemaVersion(version):
            return text("backupUnsupportedVersion", String(describing: version))
        case .invalidContents:
            return text("backupInvalidContents")
        }
    }
    func errorDescription(_ error: Error) -> String {
        switch error {
        case let error as LocalBackupService.BackupError:
            return localBackupErrorDescription(error)
        case let error as FolderSyncService.SyncError:
            return folderSyncErrorDescription(error)
        case let error as GoogleDriveBackupService.ServiceError:
            return driveErrorDescription(error)
        case let failure as BudgetPersistence.PersistenceFailure:
            guard let url = failure.url else { return errorDescription(failure.underlyingError) }
            if let backup = failure.backupURL {
                return text("storageLoadWithRecovery", url.lastPathComponent, backup.lastPathComponent)
            }
            return text("storageLoadWithoutRecovery", url.lastPathComponent, errorDescription(failure.underlyingError))
        case is BudgetPersistence.StorageError:
            return text("storageUnavailable")
        case is DecodingError:
            return text("backupInvalidContents")
        case let error as CocoaError:
            switch error.code {
            case .fileNoSuchFile, .fileReadNoSuchFile: return text("fileMissing")
            case .fileReadNoPermission, .fileWriteNoPermission: return text("fileNoPermission")
            case .fileWriteOutOfSpace: return text("storageFull")
            case .fileReadCorruptFile: return text("fileCorrupt")
            default: break
            }
        case let error as URLError:
            switch error.code {
            case .notConnectedToInternet, .networkConnectionLost: return text("networkUnavailable")
            case .timedOut: return text("networkTimeout")
            default: return text("networkRequestFailed", String(error.errorCode))
            }
        default:
            break
        }
        return text("unexpectedError", String((error as NSError).code))
    }

    func folderSyncErrorDescription(_ error: FolderSyncService.SyncError) -> String {
        switch error {
        case .noFolder: return text("syncNoFolder")
        case .folderUnavailable: return text("syncFolderUnavailable")
        case .missingBackup: return text("syncMissingBackup")
        case .invalidBackup: return text("syncInvalidBackup")
        case .conflict: return text("syncFileChanged")
        case .conflictingFiles: return text("syncConflictingFiles")
        case .localChanged: return text("syncLocalChanged")
        case .sessionChanged: return text("syncSessionChanged")
        }
    }

    func driveErrorDescription(_ error: GoogleDriveBackupService.ServiceError) -> String {
        switch error {
        case .notConfigured: return googleDriveSetupRequired
        case .authenticationUnavailable: return text("driveAuthenticationUnavailable")
        case .authorizationCancelled: return text("driveAuthorizationCancelled")
        case .authorizationFailed: return text("driveAuthorizationFailed")
        case .invalidAuthorizationResponse: return text("driveInvalidAuthorization")
        case .tokenExchangeFailed: return text("driveTokenExchangeFailed")
        case .notSignedIn: return googleDriveNotConnected
        case .backupTooLarge: return text("driveBackupTooLarge")
        case .backupChanged: return text("driveBackupChanged")
        case let .unsupportedBackupVersion(version): return text("driveBackupUnsupported", String(version))
        case .invalidBackupContents: return text("driveBackupInvalid")
        case let .invalidServerResponse(statusCode, _): return text("driveServerError", String(statusCode))
        }
    }

    var categories: String { text("categories") }
    var categoriesSubtitle: String { text("categoriesSubtitle") }
    var currentSections: String { text("currentSections") }
    var newCategory: String { text("newCategory") }
    var categoryNamePlaceholder: String { text("categoryNamePlaceholder") }
    var addCategory: String { text("addCategory") }
    var deleteCategoryConfirmationTitle: String { text("deleteCategoryConfirmationTitle") }
    func deleteCategoryConfirmationMessage(title: String, entryCount: Int) -> String {
        text("deleteCategoryConfirmationMessage", String(describing: title), String(describing: entryCount))
    }
    var appVersion: String { text("appVersion") }
    var settings: String { text("settings") }
    var settingsSubtitle: String { text("settingsSubtitle") }
    var languageTitle: String { text("languageTitle") }
    var theme: String { text("theme") }
    var auto: String { text("auto") }
    var tabsOrder: String { text("tabsOrder") }
    var moveUp: String { text("moveUp") }
    var moveDown: String { text("moveDown") }
    var visibleBlocks: String { text("visibleBlocks") }
    var screen: String { text("screen") }
    var exchangeRatesBlock: String { text("exchangeRatesBlock") }
    var paydayBlock: String { text("paydayBlock") }
    var categoryType: String { text("categoryType") }
    var alertErrorTitle: String { text("alertErrorTitle") }
    var ok: String { text("ok") }
    var russian: String { text("russian") }
    var english: String { text("english") }
    var dark: String { text("dark") }
    var light: String { text("light") }
    var chooseNextIncomeDate: String { text("chooseNextIncomeDate") }
    var saveDate: String { text("saveDate") }
    var clearDate: String { text("clearDate") }
    var chooseIncomeDatePlaceholder: String { text("chooseIncomeDatePlaceholder") }
    var localBackup: String { text("localBackup") }
    var localBackupSubtitle: String { text("localBackupSubtitle") }
    var localBackupAutomaticHint: String { text("localBackupAutomaticHint") }
    var localBackupLastBackup: String { text("localBackupLastBackup") }
    var localBackupNoBackupYet: String { text("localBackupNoBackupYet") }
    var localBackupCreate: String { text("localBackupCreate") }
    var localBackupRestore: String { text("localBackupRestore") }
    var localBackupExport: String { text("localBackupExport") }
    var localBackupImport: String { text("localBackupImport") }
    func localBackupHistory(_ count: Int) -> String {
        text("localBackupHistory", String(describing: count))
    }
    func localBackupSnapshotLabel(_ label: String) -> String {
        switch label {
        case "manual":
            return text("snapshotManual")
        case "automatic":
            return text("snapshotAutomatic")
        case "before-file-import":
            return text("snapshotBeforeImport")
        case "before-local-restore":
            return text("snapshotBeforeLocalRestore")
        case "before-google-drive-restore":
            return text("snapshotBeforeDriveRestore")
        case "before-folder-restore":
            return text("snapshotBeforeFolderRestore")
        case "before-folder-replace":
            return text("snapshotBeforeFolderReplace")
        case "before-storage-migration":
            return text("snapshotBeforeMigration")
        case "google-drive-conflict-local":
            return text("snapshotLocalDriveConflict")
        case "google-drive-conflict-remote":
            return text("snapshotRemoteDriveConflict")
        default:
            return text("snapshotRecovery")
        }
    }
    var localBackupRestoreConfirmationTitle: String { text("localBackupRestoreConfirmationTitle") }
    func localBackupRestoreMessage(snapshot: String?) -> String {
        if let snapshot {
            return text("backupRestoreNamed", String(describing: snapshot))
        }
        return text("backupRestoreLatest")
    }
    var localBackupImportConfirmationTitle: String { text("localBackupImportConfirmationTitle") }
    func localBackupImportMessage(fileName: String) -> String {
        text("localBackupImportMessage", String(describing: fileName))
    }
    var backupCurrentStateNotice: String { text("backupCurrentStateNotice") }
    var backupWithDefaultSettingsNotice: String { text("backupWithDefaultSettingsNotice") }
    var localBackupExportedTitle: String { text("localBackupExportedTitle") }
    var localBackupExportedMessage: String { text("localBackupExportedMessage") }
    var localBackupExportFailedTitle: String { text("localBackupExportFailedTitle") }
    var localBackupImportFailedTitle: String { text("localBackupImportFailedTitle") }
    var folderSync: String { text("folderSync") }
    var folderSyncSubtitle: String { text("folderSyncSubtitle") }
    var folderSyncFolder: String { text("folderSyncFolder") }
    var folderSyncChooseHint: String { text("folderSyncChooseHint") }
    var folderSyncChooseFolder: String { text("folderSyncChooseFolder") }
    var folderSyncChangeFolder: String { text("folderSyncChangeFolder") }
    var folderSyncDisconnect: String { text("folderSyncDisconnect") }
    var folderSyncing: String { text("folderSyncing") }
    var folderSyncLastSync: String { text("folderSyncLastSync") }
    var folderSyncNotSyncedYet: String { text("folderSyncNotSyncedYet") }
    var folderSyncNow: String { text("folderSyncNow") }
    var folderSyncConflict: String { text("folderSyncConflict") }
    var folderSyncUseFolder: String { text("folderSyncUseFolder") }
    var folderSyncKeepLocal: String { text("folderSyncKeepLocal") }
    var folderSyncUseFolderConfirmationTitle: String { text("folderSyncUseFolderConfirmationTitle") }
    var folderSyncUseFolderConfirmationMessage: String { text("folderSyncUseFolderConfirmationMessage") }
    var folderSyncKeepLocalConfirmationTitle: String { text("folderSyncKeepLocalConfirmationTitle") }
    var folderSyncKeepLocalConfirmationMessage: String { text("folderSyncKeepLocalConfirmationMessage") }
    var googleDriveBackup: String { text("googleDriveBackup") }
    var googleDriveBackupSubtitle: String { text("googleDriveBackupSubtitle") }
    var googleDriveConnect: String { text("googleDriveConnect") }
    var googleDriveDisconnect: String { text("googleDriveDisconnect") }
    var googleDriveConnected: String { text("googleDriveConnected") }
    var googleDriveNotConnected: String { text("googleDriveNotConnected") }
    var googleDriveBackupNow: String { text("googleDriveBackupNow") }
    var googleDriveRestore: String { text("googleDriveRestore") }
    var googleDriveLastBackup: String { text("googleDriveLastBackup") }
    var googleDriveNoBackupYet: String { text("googleDriveNoBackupYet") }
    var googleDriveAutoBackupHint: String { text("googleDriveAutoBackupHint") }
    var googleDriveSetupRequired: String { text("googleDriveSetupRequired") }
    var googleDriveSyncingNow: String { text("googleDriveSyncingNow") }
    var googleDriveAutoBackupEnabled: String { text("googleDriveAutoBackupEnabled") }
    var googleDriveRestoreConfirmationTitle: String { text("googleDriveRestoreConfirmationTitle") }
    var googleDriveRestoreConfirmationMessage: String { text("googleDriveRestoreConfirmationMessage") }
    var googleDriveDisconnectConfirmationTitle: String { text("googleDriveDisconnectConfirmationTitle") }
    var googleDriveDisconnectConfirmationMessage: String { text("googleDriveDisconnectConfirmationMessage") }

    func budgetTitle(for budgetID: BudgetID) -> String {
        switch budgetID {
        case .ukraine, .poland:
            return text("budget")
        case .business:
            return text("company")
        }
    }

    func budgetSubtitle(for budgetID: BudgetID) -> String {
        switch budgetID {
        case .ukraine:
            return text("ukraineSubtitle")
        case .poland:
            return text("polandSubtitle")
        case .business:
            return text("companySubtitle")
        }
    }

    func budgetTabTitle(for budgetID: BudgetID) -> String {
        switch budgetID {
        case .ukraine:
            return text("ukraineTab")
        case .poland:
            return text("polandTab")
        case .business:
            return text("company")
        }
    }

    func exchangePanelTitle(for provider: ExchangeProvider) -> String {
        switch provider {
        case .nbu:
            return text("nbuRates")
        case .nbp:
            return text("nbpRates")
        case .businessDesk:
            return text("companyRates")
        }
    }

    func rateTitle(for quote: ExchangeQuote) -> String {
        let source = quote.sourceCurrency.rawValue
        let target = quote.targetCurrency.rawValue
        let storedPair = "\(source) -> \(target)"
        switch quote.title {
        case source, storedPair:
            return text("ratePair", source, target)
        case "\(storedPair) • NBP":
            return text("ratePairWithSource", source, target, text("rateNBP"))
        case "\(storedPair) • Kraken":
            return text("ratePairWithSource", source, target, "Kraken")
        case "\(storedPair) • BestChange":
            return text("ratePairWithSource", source, target, "BestChange")
        default:
            return quote.title
        }
    }

    func displayTitle(for section: BudgetSection, in budgetID: BudgetID) -> String {
        switch (budgetID, section.kind) {
        case (.ukraine, .income), (.poland, .income):
            if matchesDefaultTitle(section.title, variants: ["Доходы", "Income"]) {
                return text("sectionIncome")
            }
        case (.ukraine, .expense), (.poland, .expense):
            if matchesDefaultTitle(section.title, variants: ["Обязательные расходы", "Required expenses"]) {
                return text("sectionRequiredExpenses")
            }
        case (.business, .income):
            if matchesDefaultTitle(section.title, variants: ["Прибыль", "Profit"]) {
                return text("sectionProfit")
            }
        case (.business, .expense):
            if matchesDefaultTitle(section.title, variants: ["Расходы", "Expenses"]) {
                return text("sectionExpenses")
            }
            if section.icon == "person.crop.circle", matchesDefaultTitle(section.title, variants: ["Зарплата", "Salary"]) {
                return salary
            }
        }

        return section.title
    }

    static func hasDuplicateTitle(for candidate: BudgetSection, in budget: BudgetModel) -> Bool {
        AppLanguage.allCases.contains { language in
            let ui = UIStrings(language: language)
            let proposed = normalizedTitle(ui.displayTitle(for: candidate, in: budget.id))
            return budget.sections.contains { existing in
                normalizedTitle(ui.displayTitle(for: existing, in: budget.id)) == proposed
            }
        }
    }

    func sectionKindLabel(_ kind: SectionKind) -> String {
        switch kind {
        case .income:
            return text("entryIncome")
        case .expense:
            return text("entryExpense")
        }
    }

    func salaryTaxSummary(
        grossAmount: Double,
        taxPercent: Double,
        taxAmount: Double,
        currency: CurrencyCode
    ) -> String {
        text("salaryTaxSummary",
             DisplayFormatter.amountWithCurrency(grossAmount, currency: currency, language: language),
             DisplayFormatter.amount(taxPercent, language: language),
             DisplayFormatter.amountWithCurrency(taxAmount, currency: currency, language: language))
    }

    private func matchesDefaultTitle(_ title: String, variants: [String]) -> Bool {
        let key = Self.normalizedTitle(title)
        return variants.contains { Self.normalizedTitle($0) == key }
    }

    private static func normalizedTitle(_ title: String) -> String {
        title.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }
}

extension CurrencyCode {
    func localizedTitle(_ language: AppLanguage) -> String {
        UIStrings(language: language).text("currency.\(rawValue)")
    }
}
