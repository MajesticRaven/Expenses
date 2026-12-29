import Combine
import Foundation
import SwiftUI

@MainActor
final class BudgetStore: ObservableObject {
    private static let selectedBudgetKey = "selectedBudgetID"
    private static let storageVersionKey = "storageVersion"
    private static let settingsKey = "appSettings"
    private static let originalSettingsKey = "appSettingsBeforeRecovery"
    private static let preferredLanguageKey = "preferredLanguage"
    private static let lastLocalChangeKey = "cloudSyncLastLocalChangeAt"
    private static let lastLocalChangeSecondsKey = "cloudSyncLastLocalChangeSeconds"
    private static let completedRestoreKey = "completedRestoreID"
    private static let currentStorageVersion = 4
    private static let localBackupDebounceNanoseconds: UInt64 = 400_000_000

    @Published private(set) var budgets: [BudgetModel] {
        didSet {
            // Every budget can use rates from any tab. Only Poland also depends on
            // another tab's entries, through the company's linked net salaries.
            if oldValue.compactMap(\.exchangePanel) != budgets.compactMap(\.exchangePanel) {
                cachedRateBook = nil
                cachedMetrics.removeAll(keepingCapacity: true)
            }
            for budget in budgets where oldValue.first(where: { $0.id == budget.id }) != budget {
                cachedMetrics[budget.id] = nil
                if budget.id == .business {
                    cachedBusinessSalaries = nil
                    cachedMetrics[.poland] = nil
                }
            }
        }
    }
    @Published private(set) var selectedBudgetID: BudgetID
    @Published private(set) var settings: AppSettings
    @Published private(set) var language: AppLanguage
    @Published private(set) var needsStorageRecovery = false
    @Published private(set) var needsSettingsRecovery = false
    @Published private(set) var feedProgress: [ExchangeRateService.Feed: Bool] = [:]
    @Published private(set) var pendingFeeds: Set<ExchangeRateService.Feed> = []
    private var rateGeneration = 0
    @Published private(set) var refreshingBudgets: Set<BudgetID> = []
    private(set) var lastLocalBackupAt: Date?
    private(set) var localBackupSnapshots: [LocalBackupSnapshot] = []
    @Published var alertState: AppAlertState?

    private var ui: UIStrings { UIStrings(language: language) }

    private let persistence: BudgetPersistence
    private let exchangeRateService: ExchangeRateService
    private let localBackupService: LocalBackupService
    private let userDefaults: UserDefaults
    private let calendar: Calendar
    private var cachedMetrics: [BudgetID: (day: Date, metrics: BudgetMetrics)] = [:]
    private var cachedBusinessSalaries: [BudgetEntry]?
    private var cachedRateBook: ExchangeRateBook?

    private var rateBook: ExchangeRateBook {
        if let cachedRateBook { return cachedRateBook }
        let book = ExchangeRateBook(budgets: budgets)
        cachedRateBook = book
        return book
    }

    private var lastLocalChangeAt: Date
    private(set) var contentRevision: UInt64 = 0
    private var pendingLocalBackupTask: Task<Void, Never>?
    private var localBackupGeneration = 0
    private var isBackupMetadataVisible = false
    private var historyExpanded = false
    private var metadataGeneration = 0
    enum HistoryStatus { case loading, empty, ready, partial, unavailable }
    @Published private(set) var historyStatus = HistoryStatus.loading
    private var isHandlingAppActivation = false

    private var primaryIdentity: BudgetPersistence.Identity
    @Published private(set) var isSaving = false
    var canEdit: Bool { !needsStorageRecovery && !isSaving }
    private var preparingEdit = false
    private var preparedEdit: [BudgetModel]?
    private static let localPendingKey = "pendingAutomaticBackup"
    private static let cleanupKey = "pendingHistoryCleanup"
    private var cleanupID: String? { userDefaults.string(forKey: Self.cleanupKey) }
    var hasPendingHistoryCleanup: Bool { cleanupID != nil }
    var hasPendingBackup: Bool { hasPendingHistoryCleanup || userDefaults.bool(forKey: Self.localPendingKey) }

    struct Startup: Sendable {
        let identity: BudgetPersistence.Identity
        let result: BudgetPersistence.LoadResult
        let hasBackups: Bool?
        let replay: BudgetPersistence.Restore?

        nonisolated static func read(_ storage: BudgetPersistence, backups: LocalBackupService,
                                     existing: Bool, completedID: String?) -> Startup {
            let origin = storage.identity()
            do {
                let replay = try storage.pendingRestore(completedID: completedID)
                let result = storage.loadBudgets()
                let hasBackups = try? backups.hasStoredBackups()
                let saved: [BudgetModel]?
                switch result {
                case .missing where !existing && hasBackups == false && (try? storage.hasRecoveryCopy()) == false:
                    saved = nil
                case .loaded(let budgets): saved = budgets
                case .failed(let failure) where failure.backupURL == nil:
                    return Startup(identity: .unavailable, result: result, hasBackups: hasBackups, replay: nil)
                default:
                    return Startup(identity: origin, result: result, hasBackups: hasBackups, replay: nil)
                }
                let normalized = normalizedBudgets(hydratedBudgets(from: saved))
                let identity: BudgetPersistence.Identity
                if saved != normalized && replay == nil {
                    identity = try storage.saveBudgets(normalized, expected: origin)
                } else {
                    guard storage.identity().matches(origin) else { throw BudgetPersistence.StorageError.localChanged }
                    identity = origin
                }
                return Startup(identity: identity, result: .loaded(normalized),
                               hasBackups: hasBackups, replay: replay)
            } catch {
                let failure = BudgetPersistence.PersistenceFailure(url: nil, underlyingError: error, backupURL: nil)
                return Startup(identity: .unavailable, result: .failed(failure), hasBackups: nil, replay: nil)
            }
        }
    }

    private static func hasPriorState(_ defaults: UserDefaults) -> Bool {
        // An interrupted preferences restore can leave even a single key. Check
        // for its presence, including legacy sync keys, regardless of its value.
        let keys = [storageVersionKey, settingsKey, originalSettingsKey, preferredLanguageKey,
                    selectedBudgetKey, lastLocalChangeKey, lastLocalChangeSecondsKey, completedRestoreKey,
                    localPendingKey, cleanupKey, "pendingFolderSync", "syncFolderBookmark", "syncFolderName",
                    "folderSyncOmittedBudgets", "folderSyncLastSyncedStateFingerprint", "folderSyncLastCompletedAt",
                    "googleDriveAccount", "googleDriveLastBackupAt", "googleDriveLastSyncedStateFingerprint"]
        return keys.contains { defaults.object(forKey: $0) != nil }
    }

    private static func replay(_ restore: BudgetPersistence.Restore, into defaults: UserDefaults) throws {
        defaults.set(try JSONEncoder().encode(restore.settings), forKey: settingsKey)
        defaults.set(restore.selection.rawValue, forKey: selectedBudgetKey)
        persistChangeDate(restore.updatedAt, into: defaults)
        defaults.set(currentStorageVersion, forKey: storageVersionKey)
        defaults.set(true, forKey: localPendingKey)
        defaults.set(restore.id?.uuidString, forKey: completedRestoreKey)
        // The journal must outlive the asynchronous defaults write.
        guard defaults.synchronize() else {
            defaults.removeObject(forKey: completedRestoreKey)
            throw BudgetPersistence.StorageError.storageUnavailable
        }
    }

    static func open(
        persistence: BudgetPersistence = BudgetPersistence(),
        exchangeRateService: ExchangeRateService = ExchangeRateService(),
        localBackupService: LocalBackupService = LocalBackupService(),
        userDefaults: UserDefaults = .standard
    ) async -> BudgetStore {
        let existing = hasPriorState(userDefaults)
        let completedID = userDefaults.string(forKey: completedRestoreKey)
        let startup: Startup
        do {
            let loaded = try await persistence.perform {
                Startup.read($0, backups: localBackupService, existing: existing, completedID: completedID)
            }
            if let replay = loaded.replay {
                try Self.replay(replay, into: userDefaults)
                try await persistence.perform { try $0.finishRestore() }
            }
            startup = loaded
        } catch {
            let failure = BudgetPersistence.PersistenceFailure(url: nil, underlyingError: error, backupURL: nil)
            startup = Startup(identity: .unavailable, result: .failed(failure), hasBackups: nil, replay: nil)
        }
        return BudgetStore(persistence: persistence, exchangeRateService: exchangeRateService,
                           localBackupService: localBackupService,
                           userDefaults: userDefaults, startup: startup)
    }

    init(
        persistence: BudgetPersistence = BudgetPersistence(),
        exchangeRateService: ExchangeRateService = ExchangeRateService(),
        localBackupService: LocalBackupService? = nil,
        userDefaults: UserDefaults = .standard,
        calendar: Calendar = .autoupdatingCurrent,
        startup: Startup? = nil
    ) {
        let resolvedLocalBackupService = localBackupService ?? LocalBackupService()

        self.persistence = persistence
        self.exchangeRateService = exchangeRateService
        self.localBackupService = resolvedLocalBackupService
        self.userDefaults = userDefaults
        self.calendar = calendar

        let loaded = startup ?? Startup.read(persistence, backups: resolvedLocalBackupService,
                                             existing: Self.hasPriorState(userDefaults),
                                             completedID: userDefaults.string(forKey: Self.completedRestoreKey))
        primaryIdentity = loaded.identity
        var loadResult = loaded.result
        if startup == nil, let replay = loaded.replay {
            do {
                try Self.replay(replay, into: userDefaults)
                try persistence.finishRestore()
            } catch {
                primaryIdentity = .unavailable
                loadResult = .failed(.init(url: nil, underlyingError: error, backupURL: nil))
            }
        }
        let savedSettings = Self.loadSettings(from: userDefaults, hasBackups: loaded.hasBackups)
        let loadedSettings = savedSettings ?? AppSettings()
        let preferredLanguage = userDefaults.string(forKey: Self.preferredLanguageKey)
            .flatMap(AppLanguage.init(rawValue:)) ?? loadedSettings.language
        let strings = UIStrings(language: preferredLanguage)
        let persistedBudgets: [BudgetModel]?
        let shouldPersistInitialState: Bool
        let startupAlert: AppAlertState?

        switch loadResult {
        case .missing:
            persistedBudgets = nil
            shouldPersistInitialState = false
            startupAlert = AppAlertState(
                title: strings.text("dataRecoveryRequiredTitle"),
                message: strings.storageRecoveryMessage
            )
        case let .loaded(budgets):
            persistedBudgets = budgets
            shouldPersistInitialState = true
            startupAlert = nil
        case let .failed(failure):
            persistedBudgets = nil
            shouldPersistInitialState = false
            startupAlert = AppAlertState(
                title: strings.text("loadFailedTitle"),
                message: strings.errorDescription(failure)
            )
        }

        let normalizedBudgets = persistedBudgets ?? SeedData.defaultBudgets
        let normalizedSettings = Self.normalizedSettings(
            loadedSettings,
            budgets: normalizedBudgets
        )
        let restoredSelectedBudgetID = Self.restoredSelectedBudgetID(
            from: userDefaults,
            budgets: normalizedBudgets
        )

        budgets = normalizedBudgets
        selectedBudgetID = restoredSelectedBudgetID
        settings = normalizedSettings
        language = preferredLanguage
        needsSettingsRecovery = shouldPersistInitialState && savedSettings == nil
        needsStorageRecovery = !shouldPersistInitialState || savedSettings == nil
        lastLocalBackupAt = nil
        localBackupSnapshots = []
        lastLocalChangeAt = Self.initialLocalChangeDate(
            from: userDefaults,
            identity: loaded.identity,
            budgets: normalizedBudgets,
            settings: normalizedSettings
        )
        alertState = startupAlert

        if needsSettingsRecovery && alertState == nil { showStorageRecoveryAlert() }
        if !needsStorageRecovery {
            userDefaults.set(preferredLanguage.rawValue, forKey: Self.preferredLanguageKey)
            userDefaults.set(Self.currentStorageVersion, forKey: Self.storageVersionKey)
            persistSettings()
            persistSelectedBudget(selectedBudgetID)
            persistLastLocalChangeAt()
            scheduleAutomaticLocalBackup(immediate: true, refreshesMetadataOnCompletion: true)
        } else {
            refreshLocalBackupMetadata()
        }
    }

    func selectBudget(_ budgetID: BudgetID) {
        guard !isSaving, budgets.contains(where: { $0.id == budgetID }) else { return }
        guard selectedBudgetID != budgetID else { return }
        selectedBudgetID = budgetID
        persistSelectedBudget(budgetID)
    }

    func budget(for budgetID: BudgetID) -> BudgetModel {
        budgets.first(where: { $0.id == budgetID })
            ?? SeedData.defaultBudgets.first(where: { $0.id == budgetID })
            ?? SeedData.defaultBudgets[0]
    }

    var orderedBudgetIDs: [BudgetID] {
        settings.tabOrder
    }

    var preferredColorScheme: ColorScheme? {
        switch settings.theme {
        case .system:
            return nil
        case .dark:
            return .dark
        case .light:
            return .light
        }
    }

    func createLocalBackup() {
        guard !needsStorageRecovery else {
            showStorageRecoveryAlert()
            return
        }
        let envelope = makeLocalBackupEnvelope()
        Task { [weak self] in
            guard let self = self else { return }
            let pending = self.cleanupID
            do {
                let result = try await self.localBackupService.createSnapshotAsync(
                    envelope,
                    label: "manual", includeDetails: self.historyExpanded
                )
                self.finishHistoryCleanup(pending)
                self.applyLocalBackupMetadata(result.metadata, publishesChanges: false)
                self.alertState = AppAlertState(
                    title: self.ui.text("backupCreatedTitle"),
                    message: self.ui.text("backupCreatedMessage")
                )
            } catch let failure as LocalBackupService.HistoryCleanupError {
                self.reportHistoryCleanupFailure(failure)
            } catch {
                self.showLocalBackupError(
                    error,
                    titleKey: "createBackupFailed"
                )
            }
        }
    }

    func restoreLatestLocalBackup() {
        restoreLocalBackup(snapshotID: nil)
    }

    func previewLocalBackup(snapshotID: String?) async -> LocalBackupService.RestoreSource? {
        do { return try await localBackupService.previewAsync(snapshotID: snapshotID) }
        catch {
            showLocalBackupError(error, titleKey: "restoreLocalBackupFailed")
            refreshLocalBackupMetadata()
            return nil
        }
    }

    func restoreLocalBackup(snapshotID: String?, expectedRevision: UInt64? = nil,
                            confirmed: LocalBackupService.RestoreSource? = nil) {
        let revision = expectedRevision ?? contentRevision
        guard revision == contentRevision else { showLocalRestoreRaceAlert(); return }
        Task {
            do {
                let source = try await localBackupService.beginRestoreAsync(snapshotID: snapshotID)
                defer { localBackupService.endRestore(source.token) }
                if let confirmed, confirmed.envelope != source.envelope {
                    showLocalRestoreRaceAlert()
                    return
                }
                try await restore(source.envelope, source: .local, revision: revision)
                alertState = AppAlertState(title: ui.text("localDataRestoredTitle"), message: ui.text("localDataRestoredMessage"))
            } catch BudgetPersistence.StorageError.localChanged {
                showLocalRestoreRaceAlert()
            } catch let error as BudgetPersistence.StorageError {
                reportSaveFailure(error)
            } catch {
                showLocalBackupError(error, titleKey: "restoreLocalBackupFailed")
            }
        }
    }

    func exportBackupDataAsync() async -> Data? {
        guard !needsStorageRecovery else {
            showStorageRecoveryAlert()
            return nil
        }
        do {
            return try await localBackupService.exportDataAsync(for: makeLocalBackupEnvelope())
        } catch {
            guard !Task.isCancelled else { return nil }
            showLocalBackupError(error, titleKey: "prepareExportFailed")
            return nil
        }
    }

    func importedBackup(at url: URL) async -> AppBackupEnvelope? {
        do {
            return try await localBackupService.importedEnvelope(at: url)
        } catch {
            guard !Task.isCancelled else { return nil }
            showLocalBackupError(error, titleKey: "readBackupFileFailed")
            return nil
        }
    }

    func restoreImportedBackup(_ backup: AppBackupEnvelope, expectedRevision: UInt64? = nil) {
        let revision = expectedRevision ?? contentRevision
        guard revision == contentRevision else { showLocalRestoreRaceAlert(); return }
        Task {
            do {
                try await restore(backup, source: .file, revision: revision)
                alertState = AppAlertState(title: ui.text("fileImportedTitle"), message: ui.text("fileImportedMessage"))
            } catch BudgetPersistence.StorageError.localChanged {
                showLocalRestoreRaceAlert()
            } catch let error as BudgetPersistence.StorageError {
                reportSaveFailure(error)
            } catch {
                showLocalBackupError(error, titleKey: "importBackupFailed")
            }
        }
    }

    var businessSalaries: [BudgetEntry] {
        if let cachedBusinessSalaries { return cachedBusinessSalaries }
        let salaries = budget(for: .business).sections.lazy
            .filter { $0.kind == .expense }
            .flatMap(\.items)
            .filter(\.usesSalaryTax)
        let result = Array(salaries)
        cachedBusinessSalaries = result
        return result
    }

    func metrics(for budgetID: BudgetID) -> BudgetMetrics {
        let today = calendar.startOfDay(for: Date())
        if let cached = cachedMetrics[budgetID], cached.day == today { return cached.metrics }
        let result = metrics(for: budget(for: budgetID))
        cachedMetrics[budgetID] = (today, result)
        return result
    }

    func appliedExchangePanel(for panel: ExchangePanel) -> ExchangePanel {
        rateBook.appliedPanel(panel)
    }

    @discardableResult
    func moveSalaryToBusiness(entryID: UUID, sectionID: UUID) -> Bool {
        guard let polandIndex = budgets.firstIndex(where: { $0.id == .poland }),
              let businessIndex = budgets.firstIndex(where: { $0.id == .business }),
              let sourceIndex = budgets[polandIndex].sections.firstIndex(where: {
                  $0.id == sectionID && $0.kind == .income
              }),
              let entry = budgets[polandIndex].sections[sourceIndex].items.first(where: {
                  $0.id == entryID && $0.usesSalaryTax
              }) else { return false }

        var updatedBudgets = budgets
        var business = budgets[businessIndex]
        let destinationIndex: Int
        if let index = business.sections.firstIndex(where: {
            $0.kind == .expense && !isSectionHidden($0.id, in: .business)
                && $0.allowedCurrencies.contains(entry.currency)
                && $0.items.count < BudgetContentLimits.maximumEntriesPerSection
        }) {
            destinationIndex = index
        } else {
            guard sectionCount < BudgetContentLimits.maximumSectionCount else {
                showSectionLimitAlert()
                return false
            }
            var destination = BudgetSection(
                title: "Salary",
                kind: .expense,
                icon: "person.crop.circle",
                allowedCurrencies: allowedCurrencies(for: .business, kind: .expense),
                showsCurrencySubtitle: true,
                items: []
            )
            if !destination.allowedCurrencies.contains(entry.currency) { destination.allowedCurrencies.append(entry.currency) }
            var number = 2
            while UIStrings.hasDuplicateTitle(for: destination, in: business) {
                destination.title = "Salary \(number)"
                number += 1
            }
            business.sections.append(destination)
            destinationIndex = business.sections.count - 1
        }
        business.sections[destinationIndex].items.append(entry)
        updatedBudgets[businessIndex] = business
        updatedBudgets[polandIndex].sections[sourceIndex].items.removeAll { $0.id == entryID }
        Self.normalizeCurrencies(in: &updatedBudgets[polandIndex].sections[sourceIndex], for: .poland)
        return submit(updatedBudgets)
    }

    func metrics(for budget: BudgetModel) -> BudgetMetrics {
        let payday = upcomingPayday(for: budget)
        return BudgetMetrics(budget: budget, linkedSalaries: budget.id == .poland ? businessSalaries : [],
                             rates: rateBook, hasPayday: payday != nil, daysUntilPayday: remainingDays(until: payday))
    }

    func upcomingPayday(for budget: BudgetModel) -> Date? {
        guard let payday = budget.paydayDate(in: calendar),
              calendar.startOfDay(for: payday) >= calendar.startOfDay(for: Date()) else {
            return nil
        }
        return payday
    }

    @discardableResult
    func updatePayday(_ date: Date, for budgetID: BudgetID) -> Bool {
        guard var budget = mutableBudget(for: budgetID) else { return false }
        guard BudgetCalendarDay.isValid(date, utcOffset: nil),
              calendar.startOfDay(for: date) >= calendar.startOfDay(for: Date()) else {
            alertState = AppAlertState(
                title: ui.text("invalidPaydayTitle"),
                message: ui.text("invalidPaydayMessage")
            )
            return false
        }
        let day = calendar.startOfDay(for: date)
        budget.payday = day
        budget.paydayUTCOffset = calendar.timeZone.secondsFromGMT(for: day)
        return replaceBudget(budget)
    }

    @discardableResult
    func clearPayday(for budgetID: BudgetID) -> Bool {
        guard var budget = mutableBudget(for: budgetID) else { return false }
        budget.payday = nil
        budget.paydayUTCOffset = nil
        return replaceBudget(budget)
    }

    @discardableResult
    func addSection(title: String, kind: SectionKind, to budgetID: BudgetID) -> Bool {
        guard var budget = mutableBudget(for: budgetID) else { return false }

        let normalizedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedTitle.isEmpty else { return false }
        guard normalizedTitle.count <= BudgetContentLimits.maximumSectionTitleLength else {
            alertState = AppAlertState(
                title: ui.text("categoryNameTooLongTitle"),
                message: ui.text("categoryNameTooLongMessage", String(describing: BudgetContentLimits.maximumSectionTitleLength))
            )
            return false
        }
        guard sectionCount < BudgetContentLimits.maximumSectionCount else {
            showSectionLimitAlert()
            return false
        }
        let section = BudgetSection(
            title: normalizedTitle,
            kind: kind,
            icon: defaultIcon(for: kind),
            allowedCurrencies: allowedCurrencies(for: budgetID, kind: kind),
            showsCurrencySubtitle: showsCurrencySubtitle(for: budgetID, kind: kind),
            items: []
        )
        guard !UIStrings.hasDuplicateTitle(for: section, in: budget) else {
            alertState = AppAlertState(
                title: ui.text("duplicateCategoryTitle"),
                message: ui.text("duplicateCategoryMessage")
            )
            return false
        }

        budget.sections.append(section)
        return replaceBudget(budget)
    }

    @discardableResult
    func deleteSection(_ sectionID: UUID, from budgetID: BudgetID) -> Bool {
        guard var budget = mutableBudget(for: budgetID) else { return false }
        budget.sections.removeAll { $0.id == sectionID }
        return replaceBudget(budget)
    }

    @discardableResult
    func upsertEntry(
        budgetID: BudgetID,
        sectionID: UUID,
        entryID: UUID?,
        name: String,
        amount: Double,
        currency: CurrencyCode,
        taxDetails: SalaryTaxDetails? = nil,
        expectedEntry: BudgetEntry? = nil
    ) -> Bool {
        guard var budget = mutableBudget(for: budgetID),
              let sectionIndex = budget.sections.firstIndex(where: { $0.id == sectionID }) else {
            alertState = ui.changedDataAlert
            return false
        }

        let normalizedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedName.isEmpty else { return false }
        guard normalizedName.count <= BudgetContentLimits.maximumEntryNameLength else {
            alertState = AppAlertState(
                title: ui.text("entryNameTooLongTitle"),
                message: ui.text("entryNameTooLongMessage", String(describing: BudgetContentLimits.maximumEntryNameLength))
            )
            return false
        }

        let existingEntryIndex = entryID.flatMap { id in
            budget.sections[sectionIndex].items.firstIndex { $0.id == id }
        }
        let existingEntry = existingEntryIndex.map { budget.sections[sectionIndex].items[$0] }
        if entryID != nil && (existingEntry == nil || (expectedEntry != nil && expectedEntry != existingEntry)) {
            alertState = ui.changedDataAlert
            return false
        }

        let supportsSalaryTax = SalaryTaxPolicy.isAvailable(
            budgetID: budgetID,
            sectionKind: budget.sections[sectionIndex].kind
        )
        let resolvedTaxDetails = supportsSalaryTax
            ? taxDetails.map {
                SalaryTaxDetails.calculate(
                    grossAmount: $0.grossAmount,
                    taxPercent: $0.taxPercent,
                    preserving: existingEntry?.currency == currency ? existingEntry : nil
                )
            }
            : nil

        if let resolvedTaxDetails {
            guard resolvedTaxDetails.grossAmount.isFinite,
                  resolvedTaxDetails.taxPercent.isFinite,
                  resolvedTaxDetails.taxAmount.isFinite,
                  resolvedTaxDetails.netAmount.isFinite,
                  resolvedTaxDetails.grossAmount > 0,
                  resolvedTaxDetails.taxPercent >= 0,
                  resolvedTaxDetails.netAmount > 0 else {
                alertState = AppAlertState(
                    title: ui.text("invalidTaxTitle"),
                    message: ui.text("invalidTaxMessage")
                )
                return false
            }
        }

        let effectiveAmount = resolvedTaxDetails?.netAmount ?? amount
        guard effectiveAmount.isFinite else {
            alertState = AppAlertState(
                title: ui.text("nonFiniteAmountTitle"),
                message: ui.text("nonFiniteAmountMessage")
            )
            return false
        }
        let unchanged = existingEntry.flatMap { entry in
            !entry.usesSalaryTax && resolvedTaxDetails == nil && currency == entry.currency
                && (amount == entry.amount || amount == SalaryTaxDetails.roundedMoney(entry.amount)) ? entry.amount : nil
        }
        let roundedAmount = unchanged ?? SalaryTaxDetails.roundedMoney(effectiveAmount)
        guard unchanged != nil || (resolvedTaxDetails?.grossAmount ?? amount) <= BudgetContentLimits.maximumInputAmount
                || (existingEntry?.currency == currency && existingEntry?.grossAmount == resolvedTaxDetails?.grossAmount
                    && existingEntry?.usesSalaryTax == true && resolvedTaxDetails != nil) else {
            alertState = AppAlertState(title: ui.amount, message: ui.text("amountMaximum"))
            return false
        }
        guard roundedAmount.isFinite, roundedAmount > 0 else {
            alertState = AppAlertState(
                title: ui.text("nonPositiveAmountTitle"),
                message: ui.text("nonPositiveAmountMessage")
            )
            return false
        }

        guard budget.sections[sectionIndex].allowedCurrencies.contains(currency) else {
            alertState = AppAlertState(
                title: ui.text("unsupportedCurrencyTitle"),
                message: ui.text("unsupportedCurrencyMessage")
            )
            return false
        }

        if entryID == nil {
            guard budget.sections[sectionIndex].items.count < BudgetContentLimits.maximumEntriesPerSection,
                  entryCount < BudgetContentLimits.maximumEntryCount else {
                alertState = AppAlertState(
                    title: ui.text("entryLimitReachedTitle"),
                    message: ui.text("entryLimitReachedMessage")
                )
                return false
            }
        }

        let entry = BudgetEntry(
            id: entryID ?? UUID(),
            name: normalizedName,
            amount: resolvedTaxDetails?.netAmount ?? roundedAmount,
            currency: currency,
            grossAmount: resolvedTaxDetails?.grossAmount,
            taxPercent: resolvedTaxDetails?.taxPercent,
            taxAmount: resolvedTaxDetails?.taxAmount,
            taxMode: resolvedTaxDetails == nil ? nil : .polishSalary
        )

        if let entryIndex = existingEntryIndex {
            budget.sections[sectionIndex].items[entryIndex] = entry
            Self.normalizeCurrencies(in: &budget.sections[sectionIndex], for: budgetID)
        } else {
            budget.sections[sectionIndex].items.append(entry)
        }

        return replaceBudget(budget)
    }

    @discardableResult
    func deleteEntry(_ entryID: UUID, from sectionID: UUID, in budgetID: BudgetID, expectedEntry: BudgetEntry? = nil) -> Bool {
        guard var budget = mutableBudget(for: budgetID),
              let sectionIndex = budget.sections.firstIndex(where: { $0.id == sectionID }),
              let entryIndex = budget.sections[sectionIndex].items.firstIndex(where: { $0.id == entryID }),
              expectedEntry == nil || budget.sections[sectionIndex].items[entryIndex] == expectedEntry else {
            alertState = ui.changedDataAlert
            return false
        }

        budget.sections[sectionIndex].items.remove(at: entryIndex)
        Self.normalizeCurrencies(in: &budget.sections[sectionIndex], for: budgetID)
        return replaceBudget(budget)
    }

    private var sectionCount: Int {
        budgets.reduce(0) { $0 + $1.sections.count }
    }

    private var entryCount: Int {
        budgets.reduce(0) { count, budget in
            budget.sections.reduce(count) { $0 + $1.items.count }
        }
    }

    private func showSectionLimitAlert() {
        alertState = AppAlertState(
            title: ui.text("categoryLimitReachedTitle"),
            message: ui.text("categoryLimitReachedMessage")
        )
    }

    func isRefreshing(_ budgetID: BudgetID) -> Bool {
        refreshingBudgets.contains(budgetID)
    }

    func setLanguage(_ language: AppLanguage) {
        guard self.language != language else { return }
        self.language = language
        userDefaults.set(language.rawValue, forKey: Self.preferredLanguageKey)
    }

    func setTheme(_ theme: AppTheme) {
        guard canEdit else { showStorageRecoveryAlert(); return }
        guard settings.theme != theme else { return }
        settings.theme = theme
        persistSettings()
        markLocalStateChanged()
    }

    func updateAnnualWithdrawal(_ withdrawal: AnnualWithdrawal) -> Bool {
        guard canEdit else { return false }
        var rounded = withdrawal
        if rounded.updatedAt == nil { rounded.updatedAtUTCOffset = nil }
        guard rounded.isValid else { return false }
        if let selected = rounded.updateDate(in: calendar) {
            let previous = settings.annualWithdrawal
            if let saved = previous.updateDate(in: calendar), calendar.isDate(selected, inSameDayAs: saved) {
                rounded.updatedAt = previous.updatedAt
                rounded.updatedAtUTCOffset = previous.updatedAtUTCOffset
            } else if rounded.updatedAtUTCOffset == nil {
                rounded.updatedAtUTCOffset = calendar.timeZone.secondsFromGMT(for: selected)
            }
        }
        rounded.limit = SalaryTaxDetails.roundedMoney(withdrawal.limit)
        rounded.withdrawn = SalaryTaxDetails.roundedMoney(withdrawal.withdrawn)
        guard rounded.isValid else { return false }
        guard settings.annualWithdrawal != rounded else { return true }
        settings.annualWithdrawal = rounded
        persistSettings()
        markLocalStateChanged()
        return true
    }

    func moveTabs(fromOffsets: IndexSet, toOffset: Int) {
        guard canEdit else { showStorageRecoveryAlert(); return }
        var order = settings.tabOrder
        order.move(fromOffsets: fromOffsets, toOffset: toOffset)
        let normalizedOrder = Self.normalizedTabOrder(order)
        guard settings.tabOrder != normalizedOrder else { return }
        settings.tabOrder = normalizedOrder
        persistSettings()
        markLocalStateChanged()
    }

    func isSystemBlockHidden(_ block: DashboardSystemBlock, in budgetID: BudgetID) -> Bool {
        settings.hiddenSystemBlocksByBudget[budgetID.rawValue]?.contains(block) == true
    }

    func setSystemBlock(_ block: DashboardSystemBlock, hidden: Bool, in budgetID: BudgetID) {
        guard canEdit else { showStorageRecoveryAlert(); return }
        guard isSystemBlockHidden(block, in: budgetID) != hidden else { return }
        var hiddenBlocks = settings.hiddenSystemBlocksByBudget[budgetID.rawValue] ?? []
        if hidden {
            hiddenBlocks.insert(block)
        } else {
            hiddenBlocks.remove(block)
        }

        if hiddenBlocks.isEmpty {
            settings.hiddenSystemBlocksByBudget.removeValue(forKey: budgetID.rawValue)
        } else {
            settings.hiddenSystemBlocksByBudget[budgetID.rawValue] = hiddenBlocks
        }

        persistSettings()
        markLocalStateChanged()
    }

    func isSectionHidden(_ sectionID: UUID, in budgetID: BudgetID) -> Bool {
        settings.hiddenSectionIDsByBudget[budgetID.rawValue]?.contains(sectionID) == true
    }

    func setSection(_ sectionID: UUID, hidden: Bool, in budgetID: BudgetID) {
        guard canEdit else { showStorageRecoveryAlert(); return }
        guard budget(for: budgetID).sections.contains(where: { $0.id == sectionID }) else { return }
        guard isSectionHidden(sectionID, in: budgetID) != hidden else { return }
        var hiddenSections = settings.hiddenSectionIDsByBudget[budgetID.rawValue] ?? []
        if hidden {
            hiddenSections.insert(sectionID)
        } else {
            hiddenSections.remove(sectionID)
        }

        if hiddenSections.isEmpty {
            settings.hiddenSectionIDsByBudget.removeValue(forKey: budgetID.rawValue)
        } else {
            settings.hiddenSectionIDsByBudget[budgetID.rawValue] = hiddenSections
        }

        persistSettings()
        markLocalStateChanged()
    }

    func refreshRates(for budgetID: BudgetID, silently: Bool = false) async {
        guard let panel = mutableBudget(for: budgetID)?.exchangePanel else { return }
        await refreshRates([budgetID: panel], silently: silently)
    }

    func refreshAllRates() async {
        var requests: [BudgetID: ExchangePanel] = [:]
        for budget in budgets { requests[budget.id] = budget.exchangePanel }
        await refreshRates(requests, silently: false)
    }

    func refreshStaleRates(now: Date = Date()) async {
        var requests: [BudgetID: ExchangePanel] = [:]
        for budget in budgets {
            if let panel = budget.exchangePanel, panel.needsRefresh(at: now) {
                requests[budget.id] = panel
            }
        }
        await refreshRates(requests, silently: true)
    }

    private func refreshRates(_ panels: [BudgetID: ExchangePanel], silently: Bool) async {
        #if DEBUG
        guard !ProcessInfo.processInfo.arguments.contains("-ExpensesUITest") else { return }
        #endif
        let requests = panels.filter { !refreshingBudgets.contains($0.key) }
        guard !needsStorageRecovery, !requests.isEmpty, !Task.isCancelled else { return }
        let generation = rateGeneration
        refreshingBudgets.formUnion(requests.keys)
        defer { if generation == rateGeneration { refreshingBudgets.subtract(requests.keys) } }

        let service = exchangeRateService
        let feeds = Set(requests.values.flatMap { service.feeds(for: $0.provider) })
        pendingFeeds.formUnion(feeds)
        typealias Result = (ExchangeRateService.Feed, [ExchangeQuote]?)
        let results = await withTaskGroup(of: Result.self) { group in
            for feed in feeds {
                group.addTask { (feed, try? await service.fetch(feed, allowingCachedNBP: silently)) }
            }
            var completed: [ExchangeRateService.Feed: [ExchangeQuote]] = [:]
            for await (feed, quotes) in group {
                guard generation == rateGeneration else { continue }
                pendingFeeds.remove(feed)
                feedProgress[feed] = quotes != nil
                completed[feed] = quotes
            }
            return completed
        }

        guard !Task.isCancelled, generation == rateGeneration, !needsStorageRecovery else { return }
        // A foreground edit owns the primary until its write completes.
        while isSaving { await withCheckedContinuation { saveWaiters.append($0) } }
        guard !Task.isCancelled, generation == rateGeneration, canEdit else { return }
        var candidate = budgets
        for index in candidate.indices {
            let id = candidate[index].id
            guard let original = requests[id], candidate[index].exchangePanel == original else { continue }
            let quotes = service.feeds(for: original.provider).flatMap { results[$0] ?? [] }
            guard !quotes.isEmpty else { continue }
            candidate[index].exchangePanel = ExchangeRateService.Update(quotes: quotes).applying(to: original)
        }
        if candidate != budgets { _ = await write(candidate, ratesOnly: true) }
        let failed = feeds.filter { results[$0] == nil }.map(\.rawValue).sorted()
        if !silently, !failed.isEmpty {
            alertState = AppAlertState(title: ui.text("partialRateRefreshTitle"),
                                       message: ui.text("failedFeeds", failed.joined(separator: ", ")))
        }
    }

    private var saveWaiters: [CheckedContinuation<Void, Never>] = []

    private func finishSaving() {
        isSaving = false
        let waiting = saveWaiters
        saveWaiters.removeAll()
        for waiter in waiting { waiter.resume() }
    }

    func handleAppActivation() async {
        guard !isHandlingAppActivation else { return }
        isHandlingAppActivation = true
        defer { isHandlingAppActivation = false }
        if needsStorageRecovery, !(await reloadPrimaryIfAvailable()) { return }
        if hasPendingBackup { await flushPendingBackup() }
        guard !isOffline else { return }
        await refreshStaleRates()
    }

    private var isOffline: Bool {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-ExpensesUITest") { return true }
        #endif
        return ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    private func reloadPrimaryIfAvailable() async -> Bool {
        guard !isSaving else { return false }
        isSaving = true
        defer { finishSaving() }
        do {
            let backups = localBackupService
            let completedID = userDefaults.string(forKey: Self.completedRestoreKey)
            let startup = try await persistence.perform {
                Startup.read($0, backups: backups, existing: true, completedID: completedID)
            }
            primaryIdentity = startup.identity
            guard case .loaded(let saved) = startup.result else { return false }
            if let replay = startup.replay {
                try Self.replay(replay, into: userDefaults)
                try await persistence.perform { try $0.finishRestore() }
            }
            guard let savedSettings = Self.loadSettings(from: userDefaults, hasBackups: startup.hasBackups) else {
                budgets = saved
                needsSettingsRecovery = true
                showStorageRecoveryAlert()
                return false
            }
            resumeUsingPrimary(saved, settings: savedSettings)
            return true
        } catch {
            primaryIdentity = .unavailable
            reportSaveFailure(error)
            return false
        }
    }

    private func resumeUsingPrimary(_ saved: [BudgetModel], settings savedSettings: AppSettings) {
        contentRevision &+= 1
        budgets = saved
        settings = Self.normalizedSettings(savedSettings, budgets: saved)
        selectedBudgetID = Self.restoredSelectedBudgetID(from: userDefaults, budgets: saved)
        lastLocalChangeAt = Self.initialLocalChangeDate(from: userDefaults, identity: primaryIdentity,
                                                       budgets: saved, settings: settings)
        needsStorageRecovery = false
        needsSettingsRecovery = false
        alertState = nil
        persistSettings()
        persistSelectedBudget(selectedBudgetID)
        persistLastLocalChangeAt()
        userDefaults.set(Self.currentStorageVersion, forKey: Self.storageVersionKey)
        scheduleAutomaticLocalBackup(immediate: true, refreshesMetadataOnCompletion: true)
    }

    func restoreSettingsFromLatestBackup() {
        guard needsSettingsRecovery else { return }
        Task {
            do {
                let backup = try await localBackupService.loadLatestAvailableBackupAsync()
                await restoreSettings(backup.settings)
            } catch {
                guard needsSettingsRecovery else { return }
                showLocalBackupError(error, titleKey: "restoreSettingsFailed")
            }
        }
    }

    func resetUnreadableSettings() {
        guard needsSettingsRecovery, !isSaving, persistence.identity().matches(primaryIdentity),
              case let .loaded(current) = persistence.loadBudgets(),
              persistence.identity().matches(primaryIdentity) else { return }
        recoverSettings(AppSettings(), current: current)
    }

    func restoreSettings(_ recovered: AppSettings, revision: UInt64? = nil) async {
        guard needsSettingsRecovery, !isSaving, revision == nil || contentRevision == revision
        else { showLocalRestoreRaceAlert(); return }
        isSaving = true
        defer { finishSaving() }
        let expected = primaryIdentity
        guard let current = try? await persistence.perform({ storage -> [BudgetModel]? in
            guard storage.identity().matches(expected), case .loaded(let current) = storage.loadBudgets(),
                  storage.identity().matches(expected) else { return nil }
            return current
        }) else { showLocalRestoreRaceAlert(); return }
        recoverSettings(recovered, current: current)
    }

    private func recoverSettings(_ recovered: AppSettings, current: [BudgetModel]) {
        guard recovered.annualWithdrawal.isValid, needsSettingsRecovery else { return }
        preserveUnreadableSettings()
        resumeUsingPrimary(Self.normalizedBudgets(Self.hydratedBudgets(from: current)), settings: recovered)
        markLocalStateChanged()
        alertState = AppAlertState(title: ui.text("settingsRestoredTitle"), message: ui.text("settingsRestoredMessage"))
    }

    private func preserveUnreadableSettings() {
        guard needsSettingsRecovery, let original = userDefaults.object(forKey: Self.settingsKey) else { return }
        userDefaults.set(original, forKey: Self.originalSettingsKey)
    }

    private func mutableBudget(for budgetID: BudgetID) -> BudgetModel? {
        budgets.first(where: { $0.id == budgetID })
    }

    @discardableResult
    private func replaceBudget(_ budget: BudgetModel) -> Bool {
        guard let index = budgets.firstIndex(where: { $0.id == budget.id }) else { return false }
        guard budgets[index] != budget else { return true }
        var updatedBudgets = budgets
        updatedBudgets[index] = budget
        return submit(updatedBudgets)
    }

    // One UI operation prepares a value synchronously. Nothing is published or backed
    // up until its serialized primary write succeeds. Never suspend while preparing.
    @discardableResult
    func edit(_ operation: () -> Bool) async -> Bool {
        while isSaving { await withCheckedContinuation { saveWaiters.append($0) } }
        guard !Task.isCancelled, canEdit, !preparingEdit else { alertState = ui.changedDataAlert; return false }
        preparedEdit = nil
        preparingEdit = true
        let accepted = operation()
        preparingEdit = false
        let candidate = preparedEdit
        preparedEdit = nil
        guard accepted else { return false }
        guard let candidate else { return true }
        return await write(candidate)
    }

    private func submit(_ candidate: [BudgetModel]) -> Bool {
        guard canEdit else { showStorageRecoveryAlert(); return false }
        if preparingEdit {
            guard preparedEdit == nil else { return false }
            preparedEdit = candidate
            return true
        }
        do {
            primaryIdentity = try persistence.saveBudgets(candidate, expected: primaryIdentity)
            publish(candidate)
            return true
        } catch {
            reportSaveFailure(error)
            return false
        }
    }

    private func write(_ candidate: [BudgetModel], ratesOnly: Bool = false) async -> Bool {
        guard canEdit else { return false }
        isSaving = true
        defer { finishSaving() }
        do {
            let expected = primaryIdentity
            primaryIdentity = try await persistence.perform { storage in
                try storage.saveBudgets(candidate, expected: expected)
            }
            if ratesOnly {
                budgets = candidate
                scheduleAutomaticLocalBackup()
            } else {
                publish(candidate)
            }
            return true
        } catch {
            reportSaveFailure(error)
            return false
        }
    }

    private func publish(_ candidate: [BudgetModel]) {
        budgets = candidate
        normalizeSettingsIfNeeded()
        markLocalStateChanged()
    }

    private func reportSaveFailure(_ error: Error) {
        alertState = AppAlertState(title: ui.text("saveFailedTitle"), message: ui.errorDescription(error))
    }

    private func persistSettings() {
        guard !needsStorageRecovery else { return }
        guard let data = try? JSONEncoder().encode(settings) else { return }
        userDefaults.set(data, forKey: Self.settingsKey)
    }

    private func persistSelectedBudget(_ budgetID: BudgetID) {
        guard !needsStorageRecovery else { return }
        userDefaults.set(budgetID.rawValue, forKey: Self.selectedBudgetKey)
    }

    private func persistLastLocalChangeAt() {
        Self.persistChangeDate(lastLocalChangeAt, into: userDefaults)
    }

    private static func persistChangeDate(_ date: Date, into defaults: UserDefaults) {
        defaults.set(date.timeIntervalSince1970, forKey: lastLocalChangeKey)
        defaults.set(BackupTimestamp.referenceSecondsIfNeeded(date), forKey: lastLocalChangeSecondsKey)
    }

    private func markLocalStateChanged() {
        guard !needsStorageRecovery else { return }
        contentRevision &+= 1
        lastLocalChangeAt = Date()
        persistLastLocalChangeAt()
        scheduleAutomaticLocalBackup()
    }

    private func preservingOmittedBudgets(in backup: AppBackupEnvelope) -> AppBackupEnvelope {
        var restoredBackup = backup
        let includedIDs = Set(restoredBackup.budgets.map(\.id))
        let omitted = budgets.filter { !includedIDs.contains($0.id) }
        let preserved = omitted.filter { budget in
            let hasHiddenSections = settings.hiddenSectionIDsByBudget[budget.id.rawValue]?.isEmpty == false
            return hasHiddenSections || Self.hasMeaningfulLocalContent(
                budgets: [budget], settings: AppSettings(), allowsMissingDefaultSections: true
            )
        }
        let preservedIDs = Set(preserved.map(\.id))
        let requiredSections = (restoredBackup.budgets + preserved).reduce(0) { $0 + $1.sections.count }
        var seedSlots = max(0, BudgetContentLimits.maximumSectionCount - requiredSections)

        for var budget in omitted {
            if !preservedIDs.contains(budget.id) {
                // Older backups can use the whole category limit. Keep their contents and
                // allocate any spare slots to the unmodified defaults on missing tabs.
                budget.sections = Array(budget.sections.prefix(seedSlots))
                seedSlots -= budget.sections.count
            }
            restoredBackup.budgets.append(budget)
            let key = budget.id.rawValue
            restoredBackup.settings.hiddenSectionIDsByBudget[key] = settings.hiddenSectionIDsByBudget[key]
            restoredBackup.settings.hiddenSystemBlocksByBudget[key] = settings.hiddenSystemBlocksByBudget[key]
            if budget.id == .business {
                restoredBackup.settings.annualWithdrawal = settings.annualWithdrawal
            }
        }
        return restoredBackup
    }

    private func restoredBudgets(from saved: [BudgetModel]) -> [BudgetModel] {
        var restored = Self.normalizedBudgets(Self.hydratedBudgets(from: saved))
        for index in restored.indices where restored[index].exchangePanel?.quotes.isEmpty != false {
            let id = restored[index].id
            guard let cached = budgets.first(where: { $0.id == id })?.exchangePanel else { continue }
            var panel = restored[index].exchangePanel ?? cached
            panel.quotes = cached.quotes
            panel.updatedAt = cached.updatedAt
            panel.discardFutureQuotes()
            restored[index].exchangePanel = panel
        }
        return restored
    }

    private func makeLocalBackupEnvelope() -> AppBackupEnvelope {
        AppBackupEnvelope(
            updatedAt: lastLocalChangeAt,
            budgets: budgets,
            settings: settings,
            selectedBudgetID: selectedBudgetID
        )
    }

    func flushPendingBackup() async {
        guard hasPendingBackup, !needsStorageRecovery else { return }
        if let pending = cleanupID, !userDefaults.bool(forKey: Self.localPendingKey) {
            do {
                try await localBackupService.retryHistoryCleanupAsync(preserving: pending)
                finishHistoryCleanup(pending)
                refreshLocalBackupMetadata()
            } catch {
                guard pending == cleanupID else { return }
                showLocalBackupError(error, titleKey: "backupCleanupFailed")
            }
            return
        }
        scheduleAutomaticLocalBackup(immediate: true, refreshesMetadataOnCompletion: true)
        await pendingLocalBackupTask?.value
    }

    private func finishHistoryCleanup(_ pending: String?) {
        if let pending, pending == cleanupID { userDefaults.removeObject(forKey: Self.cleanupKey) }
    }

    private func reportHistoryCleanupFailure(_ failure: LocalBackupService.HistoryCleanupError) {
        // An empty ID means the latest file was saved without adding an archive.
        userDefaults.set(failure.protectedSnapshotID ?? "", forKey: Self.cleanupKey)
        refreshLocalBackupMetadata()
        showLocalBackupError(failure, titleKey: "backupCleanupFailed")
    }

    private func scheduleAutomaticLocalBackup(
        immediate: Bool = false,
        refreshesMetadataOnCompletion: Bool = false
    ) {
        guard !needsStorageRecovery else { return }
        userDefaults.set(true, forKey: Self.localPendingKey)
        pendingLocalBackupTask?.cancel()
        localBackupGeneration += 1
        let generation = localBackupGeneration

        pendingLocalBackupTask = Task { [weak self] in
            if !immediate {
                do {
                    try await Task.sleep(nanoseconds: Self.localBackupDebounceNanoseconds)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled, let self, !self.needsStorageRecovery,
                  generation == self.localBackupGeneration else { return }
            let envelope = self.makeLocalBackupEnvelope()
            let pending = self.cleanupID
            do {
                _ = try await self.localBackupService.saveAutomaticBackupAsync(envelope, preservingHistoryID: pending)
                guard !Task.isCancelled, !self.needsStorageRecovery,
                      generation == self.localBackupGeneration else { return }

                self.userDefaults.removeObject(forKey: Self.localPendingKey)
                self.finishHistoryCleanup(pending)
                if self.isBackupMetadataVisible || pending != nil {
                    self.refreshLocalBackupMetadata()
                } else if refreshesMetadataOnCompletion {
                    // The dashboard never lists history. Reading capture dates on a cold
                    // start would scan up to 30 full JSON files on the backup queue.
                    let date = try await self.localBackupService.latestRestoreDateAsync()
                    guard !Task.isCancelled, generation == self.localBackupGeneration else { return }
                    self.lastLocalBackupAt = date
                }
                self.pendingLocalBackupTask = nil
            } catch {
                guard !self.needsStorageRecovery, generation == self.localBackupGeneration else { return }
                self.pendingLocalBackupTask = nil
                if let failure = error as? LocalBackupService.HistoryCleanupError {
                    self.userDefaults.removeObject(forKey: Self.localPendingKey)
                    self.reportHistoryCleanupFailure(failure)
                    return
                }
                self.showLocalBackupError(
                    error,
                    titleKey: "automaticBackupFailed"
                )
            }
        }
    }

    private func saveRecoverySnapshot(label: String) async throws {
        // Never archive placeholder budgets as if they were the user's saved state.
        // The unreadable file is handled by BudgetPersistence's recovery copy.
        guard !needsStorageRecovery || needsSettingsRecovery else { return }
        let result = try await localBackupService.createSnapshotAsync(
            makeLocalBackupEnvelope(),
            label: label, includeDetails: historyExpanded
        )
        applyLocalBackupMetadata(result.metadata, publishesChanges: false)
    }

    func refreshLocalBackupMetadata() {
        metadataGeneration += 1
        let generation = metadataGeneration
        historyStatus = .loading
        Task {
            do {
                let metadata = try await localBackupService.metadataAsync(includeDetails: historyExpanded)
                guard generation == metadataGeneration else { return }
                applyLocalBackupMetadata(metadata)
            } catch {
                guard generation == metadataGeneration else { return }
                lastLocalBackupAt = nil
                localBackupSnapshots = []
                historyStatus = .unavailable
            }
        }
    }

    func setBackupMetadataVisible(_ visible: Bool, includeDetails: Bool = true) {
        isBackupMetadataVisible = visible
        historyExpanded = visible && includeDetails
        if visible { refreshLocalBackupMetadata() }
    }

    private func applyLocalBackupMetadata(
        _ metadata: LocalBackupMetadata,
        publishesChanges: Bool = true
    ) {
        let empty = metadata.latestBackupDate == nil && metadata.snapshots.isEmpty
        if metadata.historyUnavailable || metadata.hasUnreadableFiles {
            historyStatus = empty ? .unavailable : .partial
        } else {
            historyStatus = empty ? .empty : .ready
        }
        guard lastLocalBackupAt != metadata.latestBackupDate
            || localBackupSnapshots != metadata.snapshots else {
            return
        }
        if publishesChanges {
            objectWillChange.send()
        }
        lastLocalBackupAt = metadata.latestBackupDate
        localBackupSnapshots = metadata.snapshots
    }

    private enum RestoreSource {
        case local, file

        var label: String {
            switch self {
            case .local: return "before-local-restore"
            case .file: return "before-file-import"
            }
        }
    }

    private func restore(_ backup: AppBackupEnvelope, source: RestoreSource, revision: UInt64) async throws {
        guard revision == contentRevision, !isSaving else { throw BudgetPersistence.StorageError.localChanged }
        guard backup.schemaVersion == AppBackupEnvelope.currentSchemaVersion,
              LocalBackupService.hasValidContents(backup) else { throw LocalBackupService.BackupError.invalidContents }
        let expected = primaryIdentity
        let previous = needsStorageRecovery && !needsSettingsRecovery ? nil : budgets
        let completedID = userDefaults.string(forKey: Self.completedRestoreKey)
        let available = try await persistence.perform { storage in
            let current = storage.identity()
            guard current != .unavailable else { throw BudgetPersistence.StorageError.storageUnavailable }
            guard current.matches(expected), try storage.pendingRestore(completedID: completedID) == nil else { return false }
            switch storage.loadBudgets() {
            case .loaded(let saved): return saved == previous
            case .missing: return previous == nil && expected == .missing
            case .failed(let failure): return previous == nil && failure.backupURL != nil
            }
        }
        guard available else {
            if !needsStorageRecovery { needsStorageRecovery = true }
            if await reloadPrimaryIfAvailable() {
                alertState = AppAlertState(title: ui.text("dataRecoveryRequiredTitle"), message: ui.text("primaryChanged"))
            }
            throw BudgetPersistence.StorageError.localChanged
        }
        guard revision == contentRevision, !isSaving else { throw BudgetPersistence.StorageError.localChanged }
        var prepared = backup
        if case .file = source, !backup.omittedBudgetIDs.isEmpty {
            // Only a readable ledger can supply omitted tabs. The company tab
            // also owns the withdrawal total stored in preferences.
            guard previous != nil, !needsSettingsRecovery || !backup.omittedBudgetIDs.contains(.business) else {
                throw LocalBackupService.BackupError.invalidContents
            }
            prepared = preservingOmittedBudgets(in: backup)
        }
        prepared.budgets = restoredBudgets(from: prepared.budgets)
        prepared.settings = Self.normalizedSettings(prepared.settings, budgets: prepared.budgets)
        guard LocalBackupService.hasValidContents(prepared) else { throw LocalBackupService.BackupError.invalidContents }
        try await saveRecoverySnapshot(label: source.label)
        guard revision == contentRevision, !isSaving else { throw BudgetPersistence.StorageError.localChanged }
        isSaving = true
        defer { finishSaving() }
        let replacement = prepared.budgets
        let state = BudgetPersistence.Restore(settings: prepared.settings, selection: prepared.selectedBudgetID,
                                              updatedAt: Date())
        preserveUnreadableSettings()
        primaryIdentity = try await persistence.perform { storage in
            try storage.saveBudgets(replacement, expected: expected, restore: state)
        }
        do {
            try Self.replay(state, into: userDefaults)
            try await persistence.perform { try $0.finishRestore() }
        } catch {
            needsStorageRecovery = true
            needsSettingsRecovery = false
            primaryIdentity = .unavailable
            throw error
        }
        rateGeneration += 1
        refreshingBudgets = []
        pendingFeeds = []
        feedProgress = [:]
        contentRevision &+= 1
        budgets = replacement
        settings = state.settings
        selectedBudgetID = state.selection
        lastLocalChangeAt = state.updatedAt
        needsStorageRecovery = false
        needsSettingsRecovery = false
        scheduleAutomaticLocalBackup(immediate: true)
        if !isOffline || exchangeRateService.isInjected { Task { await refreshStaleRates() } }
    }

    private func showLocalRestoreRaceAlert() {
        guard alertState?.message != ui.text("primaryChanged") else { return }
        alertState = AppAlertState(
            title: ui.text("localRestoreChangedTitle"),
            message: ui.text("localRestoreChangedMessage")
        )
    }

    private func showStorageRecoveryAlert() {
        if needsSettingsRecovery {
            alertState = AppAlertState(
                title: ui.text("settingsRecoveryRequiredTitle"),
                message: ui.text("settingsRecoveryRequiredMessage")
            )
            return
        }
        alertState = AppAlertState(
            title: ui.text("dataRecoveryRequiredTitle"),
            message: ui.text("dataRecoveryRequiredMessage")
        )
    }

    private func showLocalBackupError(_ error: Error, titleKey: String) {
        alertState = AppAlertState(title: ui.text(titleKey), message: ui.errorDescription(error))
    }

    private func normalizeSettingsIfNeeded() {
        let normalized = Self.normalizedSettings(settings, budgets: budgets)
        guard normalized != settings else { return }
        settings = normalized
        persistSettings()
    }

    private func remainingDays(until payday: Date?) -> Int {
        guard let payday else { return 0 }

        let startOfToday = calendar.startOfDay(for: Date())
        let startOfPayday = calendar.startOfDay(for: payday)
        let dayDelta = calendar.dateComponents([.day], from: startOfToday, to: startOfPayday).day ?? 0
        return max(dayDelta, 0)
    }

    nonisolated private static func normalizedBudgets(_ budgets: [BudgetModel]) -> [BudgetModel] {
        let defaultPanels = Dictionary(uniqueKeysWithValues: SeedData.defaultBudgets.map { ($0.id, $0.exchangePanel) })
        return budgets.map { budget in
            var updatedBudget = budget
            for index in updatedBudget.sections.indices {
                normalizeCurrencies(in: &updatedBudget.sections[index], for: budget.id)
            }

            if var exchangePanel = updatedBudget.exchangePanel {
                exchangePanel.discardFutureQuotes()
                exchangePanel.provider = preferredExchangeProvider(for: updatedBudget.id)
                updatedBudget.exchangePanel = exchangePanel
            } else {
                updatedBudget.exchangePanel = defaultPanels[updatedBudget.id] ?? nil
            }

            return updatedBudget
        }
    }

    nonisolated private static func normalizeCurrencies(in section: inout BudgetSection, for budgetID: BudgetID) {
        let supported = supportedCurrencies(for: budgetID, kind: section.kind)
        guard section.allowedCurrencies != supported else { return }
        // Keep historical currencies available for as long as this category still uses them.
        section.allowedCurrencies = section.items.reduce(into: supported) { currencies, entry in
            if !currencies.contains(entry.currency) { currencies.append(entry.currency) }
        }
    }

    nonisolated private static func hydratedBudgets(from storedBudgets: [BudgetModel]?) -> [BudgetModel] {
        let storedByID = (storedBudgets ?? []).reduce(into: [BudgetID: BudgetModel]()) { result, budget in
            if result[budget.id] == nil {
                result[budget.id] = budget
            }
        }
        let existingCount = storedByID.values.reduce(0) { $0 + $1.sections.count }
        var availableSections = max(0, BudgetContentLimits.maximumSectionCount - existingCount)
        return SeedData.defaultBudgets.map { defaultBudget in
            if let stored = storedByID[defaultBudget.id] { return stored }
            var added = defaultBudget
            added.sections = Array(added.sections.prefix(availableSections))
            availableSections -= added.sections.count
            return added
        }
    }

    private static func loadSettings(from userDefaults: UserDefaults, hasBackups: Bool?) -> AppSettings? {
        guard let stored = userDefaults.object(forKey: Self.settingsKey) else {
            // Version 4 installs always persist settings. A temporarily inaccessible
            // backup may still be the only copy of the manual withdrawal total.
            let expectsSettings = userDefaults.integer(forKey: storageVersionKey) >= 4
            if expectsSettings || hasBackups == true { return nil }
            return AppSettings()
        }
        guard let data = stored as? Data, let decoded = try? JSONDecoder().decode(AppSettings.self, from: data),
              decoded.annualWithdrawal.isValid else { return nil }
        return decoded
    }

    private static func initialLocalChangeDate(
        from userDefaults: UserDefaults,
        identity: BudgetPersistence.Identity,
        budgets: [BudgetModel],
        settings: AppSettings
    ) -> Date {
        if let timestamp = userDefaults.object(forKey: Self.lastLocalChangeKey) as? TimeInterval {
            let seconds = userDefaults.object(forKey: Self.lastLocalChangeSecondsKey) as? TimeInterval
            let date = BackupTimestamp.date(unixSeconds: timestamp, referenceSeconds: seconds)
            if date == .distantPast || BudgetCalendarDay.isValid(date, utcOffset: nil) { return date }
        }

        guard hasMeaningfulLocalContent(budgets: budgets, settings: settings) else {
            return .distantPast
        }

        if case .file(let stamp, _) = identity { return stamp.modified }
        return Date()
    }

    nonisolated static func normalizedSettings(_ settings: AppSettings, budgets: [BudgetModel]) -> AppSettings {
        var normalized = settings
        normalized.tabOrder = normalizedTabOrder(settings.tabOrder)
        if !settings.annualWithdrawal.isValid {
            normalized.annualWithdrawal = AnnualWithdrawal()
        }

        let validBudgetIDs = Set(budgets.map { $0.id.rawValue })
        let validSystemBlocks = Set(DashboardSystemBlock.allCases)
        let validSectionIDsByBudget = Dictionary(uniqueKeysWithValues: budgets.map { budget in
            (budget.id.rawValue, Set(budget.sections.map(\.id)))
        })

        normalized.hiddenSystemBlocksByBudget = settings.hiddenSystemBlocksByBudget.reduce(into: [:]) { result, element in
            guard validBudgetIDs.contains(element.key) else { return }
            let filtered = element.value.intersection(validSystemBlocks)
            if !filtered.isEmpty {
                result[element.key] = filtered
            }
        }

        normalized.hiddenSectionIDsByBudget = settings.hiddenSectionIDsByBudget.reduce(into: [:]) { result, element in
            guard let validSectionIDs = validSectionIDsByBudget[element.key] else { return }
            let filtered = Set(element.value.filter { validSectionIDs.contains($0) })
            if !filtered.isEmpty {
                result[element.key] = filtered
            }
        }

        return normalized
    }

    nonisolated private static func normalizedTabOrder(_ order: [BudgetID]) -> [BudgetID] {
        let unique = order.reduce(into: [BudgetID]()) { partialResult, budgetID in
            if !partialResult.contains(budgetID) {
                partialResult.append(budgetID)
            }
        }

        let missing = BudgetID.allCases.filter { !unique.contains($0) }
        return unique + missing
    }

    private static func restoredSelectedBudgetID(
        from userDefaults: UserDefaults,
        budgets: [BudgetModel]
    ) -> BudgetID {
        guard let rawValue = userDefaults.string(forKey: Self.selectedBudgetKey),
              let restoredBudgetID = BudgetID(rawValue: rawValue),
              budgets.contains(where: { $0.id == restoredBudgetID }) else {
            return budgets.first?.id ?? .ukraine
        }

        return restoredBudgetID
    }

    nonisolated static func hasMeaningfulLocalContent(
        budgets: [BudgetModel],
        settings: AppSettings,
        allowsMissingDefaultSections: Bool = false
    ) -> Bool {
        var localSettings = settings
        localSettings.language = .defaultLanguage
        if localSettings != AppSettings() {
            return true
        }

        let defaultBudgetsByID = Dictionary(uniqueKeysWithValues: SeedData.defaultBudgets.map { ($0.id, $0) })

        return budgets.contains { budget in
            if budget.payday != nil {
                return true
            }

            if budget.sections.contains(where: { !$0.items.isEmpty }) {
                return true
            }

            guard let defaultBudget = defaultBudgetsByID[budget.id] else {
                return true
            }

            let wrongSectionCount = allowsMissingDefaultSections
                ? budget.sections.count > defaultBudget.sections.count
                : budget.sections.count != defaultBudget.sections.count
            if budget.title != defaultBudget.title || budget.subtitle != defaultBudget.subtitle
                || budget.flag != defaultBudget.flag || budget.baseCurrency != defaultBudget.baseCurrency
                || budget.summaryMode != defaultBudget.summaryMode
                || budget.exchangePanel?.provider != defaultBudget.exchangePanel?.provider
                || budget.exchangePanel?.title != defaultBudget.exchangePanel?.title
                || wrongSectionCount {
                return true
            }

            return zip(budget.sections, defaultBudget.sections).contains { section, defaultSection in
                Self.normalizedKey(for: section.title) != Self.normalizedKey(for: defaultSection.title)
                    || section.kind != defaultSection.kind
                    || section.icon != defaultSection.icon
                    || section.allowedCurrencies != defaultSection.allowedCurrencies
                    || section.showsCurrencySubtitle != defaultSection.showsCurrencySubtitle
            }
        }
    }

    private func allowedCurrencies(for budgetID: BudgetID, kind: SectionKind) -> [CurrencyCode] {
        Self.supportedCurrencies(for: budgetID, kind: kind)
    }

    private func showsCurrencySubtitle(for budgetID: BudgetID, kind: SectionKind) -> Bool {
        switch budgetID {
        case .business:
            return true
        case .ukraine:
            return kind == .income
        case .poland:
            return false
        }
    }

    private func defaultIcon(for kind: SectionKind) -> String {
        switch kind {
        case .income:
            return "chart.line.uptrend.xyaxis"
        case .expense:
            return "wallet.bifold"
        }
    }

    nonisolated private static func normalizedKey(for title: String) -> String {
        title
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }

    nonisolated private static func supportedCurrencies(for budgetID: BudgetID, kind: SectionKind) -> [CurrencyCode] {
        switch (budgetID, kind) {
        case (.ukraine, .income), (.poland, .income):
            return [.usd, .eur, .pln, .uah]
        case (.business, _):
            return [.usd, .eur, .pln, .uah, .usdc]
        case (.ukraine, .expense):
            return [.usd, .eur, .uah]
        case (.poland, .expense):
            return [.pln]
        }
    }

    nonisolated private static func preferredExchangeProvider(for budgetID: BudgetID) -> ExchangeProvider {
        switch budgetID {
        case .ukraine:
            return .nbu
        case .poland:
            return .nbp
        case .business:
            return .businessDesk
        }
    }
}
