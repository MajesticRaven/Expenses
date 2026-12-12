import Combine
import CryptoKit
import Foundation
import SwiftUI

@MainActor
final class BudgetStore: ObservableObject {
    enum SyncDecision: Equatable {
        case upload
        case download
        case noop
        case conflict
    }

    struct FolderConflict: Equatable {
        let changeTag: String
        let revision: UInt64
        let folderGeneration: Int
    }

    private static let selectedBudgetKey = "selectedBudgetID"
    private static let storageVersionKey = "storageVersion"
    private static let settingsKey = "appSettings"
    private static let preferredLanguageKey = "preferredLanguage"
    private static let lastLocalChangeKey = "cloudSyncLastLocalChangeAt"
    private static let lastGoogleDriveStateFingerprintKey = "googleDriveLastSyncedStateFingerprint"
    private static let currentStorageVersion = 4
    private static let localBackupDebounceNanoseconds: UInt64 = 400_000_000
    private static let syncDebounceNanoseconds: UInt64 = 1_500_000_000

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
    @Published private(set) var refreshingBudgets: Set<BudgetID> = []
    @Published private(set) var googleDriveAccount: GoogleDriveAccount?
    @Published private(set) var lastGoogleDriveBackupAt: Date?
    private(set) var lastLocalBackupAt: Date?
    private(set) var localBackupSnapshots: [LocalBackupSnapshot] = []
    @Published private(set) var isGoogleDriveSyncing = false
    @Published private(set) var isFolderSyncing = false
    @Published private(set) var lastFolderSyncAt: Date?
    @Published private var folderSyncError: Error?
    var folderSyncProblem: String? { folderSyncError.map(ui.errorDescription) }
    @Published private(set) var folderConflict: FolderConflict?
    var hasFolderSyncConflict: Bool { folderConflict != nil }
    @Published private(set) var selectedSyncFolderName: String?
    @Published var alertState: AppAlertState?

    private var ui: UIStrings { UIStrings(language: language) }

    private let persistence: BudgetPersistence
    private let exchangeRateService: ExchangeRateService
    private let googleDriveBackupService: GoogleDriveBackupService
    private let folderSyncService: FolderSyncService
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
    private var lastGoogleDriveStateFingerprint: String?
    private var lastFolderSyncFingerprint: String?
    private var pendingLocalBackupTask: Task<Void, Never>?
    private var localBackupGeneration = 0
    private var isBackupMetadataVisible = false
    private var pendingGoogleDriveSyncTask: Task<Void, Never>?
    private var pendingFolderSyncTask: Task<Void, Never>?
    private var isFolderSyncInProgress = false
    private var needsFolderSyncAfterCurrent = false
    private var folderSyncGeneration = 0
    private var changingSyncFolder = false
    private var isGoogleDriveSyncInProgress = false
    private var needsGoogleDriveSyncAfterCurrent = false
    private var googleDriveSessionGeneration = 0
    private var isHandlingAppActivation = false

    init(
        persistence: BudgetPersistence = BudgetPersistence(),
        exchangeRateService: ExchangeRateService = ExchangeRateService(),
        googleDriveBackupService: GoogleDriveBackupService? = nil,
        folderSyncService: FolderSyncService? = nil,
        localBackupService: LocalBackupService? = nil,
        userDefaults: UserDefaults = .standard,
        calendar: Calendar = .autoupdatingCurrent
    ) {
        let resolvedGoogleDriveBackupService = googleDriveBackupService ?? GoogleDriveBackupService(
            userDefaults: userDefaults
        )
        let resolvedLocalBackupService = localBackupService ?? LocalBackupService()

        self.persistence = persistence
        self.exchangeRateService = exchangeRateService
        self.googleDriveBackupService = resolvedGoogleDriveBackupService
        self.folderSyncService = folderSyncService ?? FolderSyncService(userDefaults: userDefaults)
        self.localBackupService = resolvedLocalBackupService
        self.userDefaults = userDefaults
        self.calendar = calendar

        let loadResult = persistence.loadBudgets()
        let primaryExists: Bool
        if case .loaded = loadResult { primaryExists = true } else { primaryExists = false }
        let savedSettings = Self.loadSettings(from: userDefaults, backups: resolvedLocalBackupService,
                                              primaryExists: primaryExists)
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
            // A missing primary file can also belong to an existing installation.
            // Preserve its latest backup (and any history) until the user restores it.
            shouldPersistInitialState = (try? resolvedLocalBackupService.hasStoredBackups()) == false
            startupAlert = shouldPersistInitialState ? nil : AppAlertState(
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

        let hydratedBudgets = Self.hydratedBudgets(from: persistedBudgets)
        let normalizedBudgets = Self.normalizedBudgets(hydratedBudgets)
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
        googleDriveAccount = resolvedGoogleDriveBackupService.cachedAccount
        lastGoogleDriveBackupAt = resolvedGoogleDriveBackupService.cachedLastBackupAt
        lastLocalBackupAt = nil
        localBackupSnapshots = []
        lastLocalChangeAt = Self.initialLocalChangeDate(
            from: userDefaults,
            persistence: persistence,
            budgets: normalizedBudgets,
            settings: normalizedSettings
        )
        lastGoogleDriveStateFingerprint = userDefaults.string(
            forKey: Self.lastGoogleDriveStateFingerprintKey
        )
        lastFolderSyncFingerprint = userDefaults.string(forKey: FolderSyncService.fingerprintKey)
        selectedSyncFolderName = userDefaults.string(forKey: FolderSyncService.folderNameKey)
        lastFolderSyncAt = userDefaults.object(forKey: FolderSyncService.lastSyncDateKey) as? Date
        alertState = startupAlert
        userDefaults.set(preferredLanguage.rawValue, forKey: Self.preferredLanguageKey)

        var didPersistInitialState = false
        if shouldPersistInitialState {
            let didPersistBudgets: Bool
            if let persistedBudgets, persistedBudgets == normalizedBudgets {
                didPersistBudgets = true
            } else {
                didPersistBudgets = persist(recovering: needsSettingsRecovery)
            }
            didPersistInitialState = didPersistBudgets && !needsStorageRecovery
            if didPersistInitialState {
                userDefaults.set(Self.currentStorageVersion, forKey: Self.storageVersionKey)
                if savedSettings != normalizedSettings || userDefaults.object(forKey: Self.settingsKey) == nil {
                    persistSettings()
                }
                persistSelectedBudget(selectedBudgetID)
                persistLastLocalChangeAt()
            }
        }

        if needsSettingsRecovery && alertState == nil { showStorageRecoveryAlert() }
        if didPersistInitialState {
            scheduleAutomaticLocalBackup(immediate: true, refreshesMetadataOnCompletion: true)
        } else {
            refreshLocalBackupMetadata()
        }
    }

    func selectBudget(_ budgetID: BudgetID) {
        guard budgets.contains(where: { $0.id == budgetID }) else { return }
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

    var isGoogleDriveConfigured: Bool {
        googleDriveBackupService.isConfigured
    }

    func signInToGoogleDrive() async {
        let generation = googleDriveSessionGeneration
        do {
            let previousEmail = googleDriveAccount?.email
            let account = try await googleDriveBackupService.signIn()
            guard generation == googleDriveSessionGeneration else { return }
            let isSameAccount = previousEmail.map {
                $0.caseInsensitiveCompare(account.email) == .orderedSame
            } ?? false
            if !isSameAccount {
                lastGoogleDriveStateFingerprint = nil
                userDefaults.removeObject(forKey: Self.lastGoogleDriveStateFingerprintKey)
            }
            googleDriveSessionGeneration += 1
            pendingGoogleDriveSyncTask?.cancel()
            pendingGoogleDriveSyncTask = nil
            isGoogleDriveSyncInProgress = false
            needsGoogleDriveSyncAfterCurrent = false
            googleDriveAccount = account
            lastGoogleDriveBackupAt = googleDriveBackupService.cachedLastBackupAt
            await syncWithGoogleDrive(forceUploadIfRemoteMissing: true, showsAlertOnFailure: true)
        } catch {
            guard generation == googleDriveSessionGeneration else { return }
            alertState = AppAlertState(
                title: ui.text("googleSignInFailedTitle"),
                message: ui.errorDescription(error)
            )
        }
    }

    func signOutFromGoogleDrive() async {
        googleDriveSessionGeneration += 1
        pendingGoogleDriveSyncTask?.cancel()
        pendingGoogleDriveSyncTask = nil
        needsGoogleDriveSyncAfterCurrent = false
        isGoogleDriveSyncInProgress = false
        isGoogleDriveSyncing = false
        googleDriveAccount = nil
        lastGoogleDriveBackupAt = nil
        lastGoogleDriveStateFingerprint = nil
        userDefaults.removeObject(forKey: Self.lastGoogleDriveStateFingerprintKey)
        await googleDriveBackupService.signOut()
    }

    func backupNowToGoogleDrive() async {
        await syncWithGoogleDrive(
            forceUploadIfRemoteMissing: true,
            forceUploadOnConflict: true,
            showsAlertOnFailure: true
        )
    }

    func createLocalBackup() {
        guard !needsStorageRecovery else {
            showStorageRecoveryAlert()
            return
        }
        let envelope = makeLocalBackupEnvelope()
        Task { [weak self] in
            guard let self = self else { return }
            do {
                let result = try await self.localBackupService.createSnapshotAsync(
                    envelope,
                    label: "manual"
                )
                self.applyLocalBackupMetadata(result.metadata, publishesChanges: false)
                self.alertState = AppAlertState(
                    title: self.ui.text("backupCreatedTitle"),
                    message: self.ui.text("backupCreatedMessage")
                )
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

    func restoreLocalBackup(snapshotID: String?, expectedRevision: UInt64? = nil) {
        guard expectedRevision == nil || expectedRevision == contentRevision else {
            showLocalRestoreRaceAlert()
            return
        }
        let revision = contentRevision
        Task { [weak self] in
            guard let self = self else { return }
            do {
                let source = try await self.localBackupService.beginRestoreAsync(snapshotID: snapshotID)
                defer { self.localBackupService.endRestore(source.token) }
                guard self.contentRevision == revision else {
                    self.showLocalRestoreRaceAlert()
                    return
                }

                try await self.saveRecoverySnapshot(label: "before-local-restore")
                guard self.contentRevision == revision else {
                    self.showLocalRestoreRaceAlert()
                    return
                }

                if self.applyLocalBackup(source.envelope) {
                    self.alertState = AppAlertState(
                        title: self.ui.text("localDataRestoredTitle"),
                        message: self.ui.text("localDataRestoredMessage")
                    )
                }
            } catch {
                self.showLocalBackupError(
                    error,
                    titleKey: "restoreLocalBackupFailed"
                )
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
        guard expectedRevision == nil || expectedRevision == contentRevision else {
            showLocalRestoreRaceAlert()
            return
        }
        let revision = contentRevision
        Task { [weak self] in
            guard let self = self else { return }
            do {
                try await self.saveRecoverySnapshot(label: "before-file-import")
                guard self.contentRevision == revision else {
                    self.showLocalRestoreRaceAlert()
                    return
                }

                if self.applyLocalBackup(backup) {
                    self.alertState = AppAlertState(
                        title: self.ui.text("fileImportedTitle"),
                        message: self.ui.text("fileImportedMessage")
                    )
                }
            } catch {
                self.showLocalBackupError(
                    error,
                    titleKey: "importBackupFailed"
                )
            }
        }
    }

    func restoreFromGoogleDrive() async {
        guard googleDriveAccount != nil else { return }
        guard !isGoogleDriveSyncInProgress else {
            alertState = AppAlertState(
                title: ui.text("driveAlreadySyncingTitle"),
                message: ui.text("driveAlreadySyncingMessage")
            )
            return
        }

        let sessionGeneration = googleDriveSessionGeneration
        let revisionAtStart = contentRevision
        isGoogleDriveSyncInProgress = true
        isGoogleDriveSyncing = true
        defer {
            if sessionGeneration == googleDriveSessionGeneration {
                isGoogleDriveSyncInProgress = false
                isGoogleDriveSyncing = false
            }
        }

        do {
            let record = try await googleDriveBackupService.fetchLatestBackup()
            guard isCurrentGoogleDriveSession(sessionGeneration) else { return }
            guard let remoteBackup = record?.envelope else {
                alertState = AppAlertState(
                    title: ui.text("driveBackupNotFoundTitle"),
                    message: ui.text("driveBackupNotFoundMessage")
                )
                return
            }

            guard contentRevision == revisionAtStart else {
                alertState = AppAlertState(
                    title: ui.text("driveRestoreChangedTitle"),
                    message: ui.text("driveRestoreChangedMessage")
                )
                return
            }

            _ = await applyRemoteBackup(
                remoteBackup,
                expectedSessionGeneration: sessionGeneration
            )
        } catch {
            guard sessionGeneration == googleDriveSessionGeneration else { return }
            alertState = AppAlertState(
                title: ui.text("driveRestoreFailedTitle"),
                message: ui.errorDescription(error)
            )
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
            $0.kind == .expense && $0.allowedCurrencies.contains(entry.currency)
                && $0.items.count < BudgetContentLimits.maximumEntriesPerSection
        }) {
            destinationIndex = index
        } else {
            guard sectionCount < BudgetContentLimits.maximumSectionCount else {
                showSectionLimitAlert()
                return false
            }
            business.sections.append(BudgetSection(
                title: "Salary",
                kind: .expense,
                icon: "person.crop.circle",
                allowedCurrencies: allowedCurrencies(for: .business, kind: .expense),
                showsCurrencySubtitle: true,
                items: []
            ))
            destinationIndex = business.sections.count - 1
        }
        business.sections[destinationIndex].items.append(entry)
        updatedBudgets[businessIndex] = business
        updatedBudgets[polandIndex].sections[sourceIndex].items.removeAll { $0.id == entryID }
        Self.normalizeCurrencies(in: &updatedBudgets[polandIndex].sections[sourceIndex], for: .poland)
        guard persist(updatedBudgets) else { return false }
        budgets = updatedBudgets
        markLocalStateChanged()
        return true
    }

    func metrics(for budget: BudgetModel) -> BudgetMetrics {
        let income = totalAmount(for: budget, kind: .income, using: rateBook)
        let expenses = totalAmount(for: budget, kind: .expense, using: rateBook)
        let balance = income.amount - expenses.amount
        let remainder = SalaryTaxDetails.double(SalaryTaxDetails.rounded(balance))
        let payday = upcomingPayday(for: budget)
        let daysUntilPayday = remainingDays(until: payday)

        let primaryValue: Double
        switch budget.summaryMode {
        case .dailyAllowance:
            if payday == nil {
                primaryValue = 0
            } else {
                let divisor = max(daysUntilPayday, 1)
                primaryValue = SalaryTaxDetails.double(SalaryTaxDetails.rounded(balance / Decimal(divisor)))
            }
        case .balance:
            primaryValue = remainder
        }

        return BudgetMetrics(
            totalIncome: SalaryTaxDetails.double(SalaryTaxDetails.rounded(income.amount)),
            totalExpenses: SalaryTaxDetails.double(SalaryTaxDetails.rounded(expenses.amount)),
            remainder: remainder,
            primaryValue: primaryValue,
            daysUntilPayday: daysUntilPayday,
            excludedEntryCount: income.excludedEntryCount + expenses.excludedEntryCount
        )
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

    func deleteSection(_ sectionID: UUID, from budgetID: BudgetID) {
        guard var budget = mutableBudget(for: budgetID) else { return }
        budget.sections.removeAll { $0.id == sectionID }
        replaceBudget(budget)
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
        let roundedAmount = SalaryTaxDetails.roundedMoney(effectiveAmount)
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

    func deleteEntry(_ entryID: UUID, from sectionID: UUID, in budgetID: BudgetID, expectedEntry: BudgetEntry? = nil) {
        guard var budget = mutableBudget(for: budgetID),
              let sectionIndex = budget.sections.firstIndex(where: { $0.id == sectionID }),
              let entryIndex = budget.sections[sectionIndex].items.firstIndex(where: { $0.id == entryID }),
              expectedEntry == nil || budget.sections[sectionIndex].items[entryIndex] == expectedEntry else {
            alertState = ui.changedDataAlert
            return
        }

        budget.sections[sectionIndex].items.remove(at: entryIndex)
        Self.normalizeCurrencies(in: &budget.sections[sectionIndex], for: budgetID)
        replaceBudget(budget)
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
        guard !needsStorageRecovery else { showStorageRecoveryAlert(); return }
        guard settings.theme != theme else { return }
        settings.theme = theme
        persistSettings()
        markLocalStateChanged()
    }

    func updateAnnualWithdrawal(_ withdrawal: AnnualWithdrawal) -> Bool {
        guard !needsStorageRecovery else { return false }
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
        guard !needsStorageRecovery else { showStorageRecoveryAlert(); return }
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
        guard !needsStorageRecovery else { showStorageRecoveryAlert(); return }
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
        guard !needsStorageRecovery else { showStorageRecoveryAlert(); return }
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
        let requests = panels.filter { !refreshingBudgets.contains($0.key) }
        guard !needsStorageRecovery, !requests.isEmpty, !Task.isCancelled else { return }
        refreshingBudgets.formUnion(requests.keys)
        defer { refreshingBudgets.subtract(requests.keys) }

        let service = exchangeRateService
        typealias Result = (BudgetID, ExchangeRateService.Update?)
        let updates = await withTaskGroup(of: Result.self) { group in
            for (id, panel) in requests {
                group.addTask {
                    let result = try? await service.fetchUpdate(for: panel.provider, allowingCachedNBP: silently)
                    return (id, result)
                }
            }
            var successful: [BudgetID: ExchangeRateService.Update] = [:]
            for await (id, update) in group { successful[id] = update }
            return successful
        }
        guard !Task.isCancelled, !needsStorageRecovery else { return }
        if updates.isEmpty {
            if !silently {
                alertState = AppAlertState(title: ui.text("ratesRefreshFailedTitle"),
                                           message: ui.text("ratesRefreshFailedMessage"))
            }
            return
        }

        // Merge into the current entries, not the snapshot taken before the requests.
        // A restore may also have replaced the panel while the network was busy.
        var candidate = budgets
        for index in candidate.indices {
            let id = candidate[index].id
            guard let update = updates[id], let original = requests[id],
                  candidate[index].exchangePanel == original else { continue }
            candidate[index].exchangePanel = update.applying(to: original)
        }
        if candidate != budgets {
            guard persist(candidate) else { return }
            budgets = candidate
            scheduleAutomaticLocalBackup()
        }
        if !silently, let source = updates.values.first?.unavailableSource {
            alertState = AppAlertState(title: ui.text("partialRateRefreshTitle"),
                                       message: ui.text("partialRateRefreshMessage", source))
        }
    }

    func handleAppActivation() async {
        guard !isHandlingAppActivation else { return }
        isHandlingAppActivation = true
        defer { isHandlingAppActivation = false }
        // File protection may have made the primary file unreadable during a locked launch.
        if needsStorageRecovery {
            guard reloadPrimaryIfAvailable() else { return }
        }

        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return
        }

        async let rates: Void = refreshStaleRates()
        await syncWithFolder()
        await rates
    }

    private func reloadPrimaryIfAvailable() -> Bool {
        let savedSettings = Self.loadSettings(from: userDefaults, backups: localBackupService, primaryExists: true)
        if needsSettingsRecovery && savedSettings == nil { return false }
        guard case let .loaded(saved) = persistence.loadBudgets() else { return false }
        guard let savedSettings else {
            budgets = Self.normalizedBudgets(Self.hydratedBudgets(from: saved))
            needsSettingsRecovery = true
            showStorageRecoveryAlert()
            return false
        }
        return resumeUsingPrimary(saved, settings: savedSettings)
    }

    private func resumeUsingPrimary(_ saved: [BudgetModel], settings savedSettings: AppSettings) -> Bool {
        let restored = Self.normalizedBudgets(Self.hydratedBudgets(from: saved))
        guard restored == saved || persist(restored, recovering: true) else { return false }

        contentRevision &+= 1
        budgets = restored
        settings = Self.normalizedSettings(savedSettings, budgets: restored)
        selectedBudgetID = Self.restoredSelectedBudgetID(from: userDefaults, budgets: restored)
        lastLocalChangeAt = Self.initialLocalChangeDate(from: userDefaults, persistence: persistence,
                                                       budgets: restored, settings: settings)
        needsStorageRecovery = false
        needsSettingsRecovery = false
        alertState = nil
        persistSettings()
        persistSelectedBudget(selectedBudgetID)
        persistLastLocalChangeAt()
        userDefaults.set(Self.currentStorageVersion, forKey: Self.storageVersionKey)
        scheduleAutomaticLocalBackup(immediate: true, refreshesMetadataOnCompletion: true)
        return true
    }

    func restoreSettingsFromLatestBackup() {
        guard needsSettingsRecovery else { return }
        Task {
            do {
                let backup = try await localBackupService.loadLatestAvailableBackupAsync()
                recoverSettings(backup.settings)
            } catch {
                guard needsSettingsRecovery else { return }
                showLocalBackupError(error, titleKey: "restoreSettingsFailed")
            }
        }
    }

    func resetUnreadableSettings() {
        recoverSettings(AppSettings())
    }

    private func recoverSettings(_ recovered: AppSettings) {
        guard needsSettingsRecovery else { return }
        guard case let .loaded(current) = persistence.loadBudgets() else {
            needsSettingsRecovery = false
            showStorageRecoveryAlert()
            return
        }
        preserveUnreadableSettings()
        guard resumeUsingPrimary(current, settings: recovered) else { return }
        markLocalStateChanged()
        alertState = AppAlertState(
            title: ui.text("settingsRestoredTitle"),
            message: ui.text("settingsRestoredMessage")
        )
    }

    private func preserveUnreadableSettings() {
        guard needsSettingsRecovery, let original = userDefaults.object(forKey: Self.settingsKey) else { return }
        userDefaults.set(original, forKey: "appSettingsBeforeRecovery")
    }

    private func totalAmount(
        for budget: BudgetModel,
        kind: SectionKind,
        using rateBook: ExchangeRateBook
    ) -> (amount: Decimal, excludedEntryCount: Int) {
        var total = Decimal.zero
        var excludedEntryCount = 0
        func include(_ entry: BudgetEntry) {
            // Salary storage keeps net for backup compatibility; the company reserves gross.
            let amount = budget.id == .business && kind == .expense && entry.usesSalaryTax
                ? entry.grossAmount ?? entry.amount : entry.amount
            guard let converted = rateBook.decimalConversion(for: amount, from: entry.currency, to: budget.baseCurrency)
            else {
                excludedEntryCount += 1
                return
            }
            let sum = total + converted
            guard !sum.isNaN else { excludedEntryCount += 1; return }
            total = sum
        }
        for section in budget.sections where section.kind == kind {
            section.items.forEach(include)
        }
        if budget.id == .poland && kind == .income {
            businessSalaries.forEach(include)
        }
        return (total, excludedEntryCount)
    }

    private func mutableBudget(for budgetID: BudgetID) -> BudgetModel? {
        budgets.first(where: { $0.id == budgetID })
    }

    @discardableResult
    private func replaceBudget(_ budget: BudgetModel) -> Bool {
        guard let index = budgets.firstIndex(where: { $0.id == budget.id }) else { return false }
        guard budgets[index] != budget else { return true }
        let removedSections = budget.sections.count < budgets[index].sections.count
        var updatedBudgets = budgets
        updatedBudgets[index] = budget
        guard persist(updatedBudgets) else { return false }
        budgets = updatedBudgets
        if removedSections { normalizeSettingsIfNeeded() }

        markLocalStateChanged()

        return true
    }

    @discardableResult
    private func persist(_ candidate: [BudgetModel]? = nil, recovering: Bool = false) -> Bool {
        guard !needsStorageRecovery || recovering else {
            showStorageRecoveryAlert()
            return false
        }
        do {
            try persistence.saveBudgets(candidate ?? budgets)
            return true
        } catch {
            alertState = AppAlertState(
                title: ui.text("saveFailedTitle"),
                message: ui.errorDescription(error)
            )
            return false
        }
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
        userDefaults.set(lastLocalChangeAt.timeIntervalSince1970, forKey: Self.lastLocalChangeKey)
    }

    private func markLocalStateChanged() {
        guard !needsStorageRecovery else { return }
        contentRevision &+= 1
        lastLocalChangeAt = Date()
        persistLastLocalChangeAt()
        scheduleAutomaticLocalBackup()

        scheduleFolderSync()
    }

    func retryFolderSync() async {
        await syncWithFolder()
    }

    func selectSyncFolder(_ url: URL) async {
        folderSyncGeneration += 1
        let generation = folderSyncGeneration
        pendingFolderSyncTask?.cancel()
        changingSyncFolder = true
        do {
            let folderName = try await folderSyncService.selectFolder(url, generation: generation)
            guard generation == folderSyncGeneration else { return }
            changingSyncFolder = false
            // Another selection may have committed its bookmark before this task resumed.
            lastFolderSyncFingerprint = userDefaults.string(forKey: FolderSyncService.fingerprintKey)
            lastFolderSyncAt = userDefaults.object(forKey: FolderSyncService.lastSyncDateKey) as? Date
            folderConflict = nil
            folderSyncError = nil
            selectedSyncFolderName = folderName
            await syncWithFolder()
        } catch {
            guard generation == folderSyncGeneration else { return }
            changingSyncFolder = false
            folderSyncError = error
        }
    }

    func disconnectSyncFolder() async {
        folderSyncGeneration += 1
        let generation = folderSyncGeneration
        pendingFolderSyncTask?.cancel()
        changingSyncFolder = true
        await folderSyncService.disconnect(generation: generation)
        guard generation == folderSyncGeneration else { return }
        changingSyncFolder = false
        selectedSyncFolderName = nil
        lastFolderSyncFingerprint = nil
        lastFolderSyncAt = nil
        folderConflict = nil
        folderSyncError = nil
    }

    func useFolderBackup(confirmedConflict: FolderConflict? = nil) async {
        await syncWithFolder(resolution: .useFolder, confirmedConflict: confirmedConflict)
    }

    func keepLocalDataInFolder(confirmedConflict: FolderConflict? = nil) async {
        await syncWithFolder(resolution: .keepLocal, confirmedConflict: confirmedConflict)
    }

    private enum FolderSyncResolution {
        case useFolder
        case keepLocal
    }

    private func scheduleFolderSync() {
        guard selectedSyncFolderName != nil else { return }
        pendingFolderSyncTask?.cancel()
        pendingFolderSyncTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: Self.syncDebounceNanoseconds)
            } catch {
                return
            }
            await self?.syncWithFolder()
        }
    }

    private func syncWithFolder(
        resolution: FolderSyncResolution? = nil,
        confirmedConflict: FolderConflict? = nil
    ) async {
        guard !needsStorageRecovery else { return }
        guard selectedSyncFolderName != nil, !changingSyncFolder else { return }
        guard !isFolderSyncInProgress else {
            if resolution == nil {
                needsFolderSyncAfterCurrent = true
            } else {
                alertState = AppAlertState(
                    title: ui.text("folderAlreadySyncingTitle"),
                    message: ui.text("folderAlreadySyncingMessage")
                )
            }
            return
        }

        isFolderSyncInProgress = true
        isFolderSyncing = true
        let syncGeneration = folderSyncGeneration
        defer {
            isFolderSyncInProgress = false
            isFolderSyncing = false
            if needsFolderSyncAfterCurrent {
                needsFolderSyncAfterCurrent = false
                scheduleFolderSync()
            }
        }

        do {
            do {
                try await performFolderSync(resolution: resolution, confirmedConflict: confirmedConflict,
                                            syncGeneration: syncGeneration)
            } catch FolderSyncService.SyncError.conflict where resolution == nil {
                // A stale read is not necessarily a conflict. The other device may have
                // written the same change while this device was preparing to upload.
                guard syncGeneration == folderSyncGeneration else { return }
                try await performFolderSync(resolution: nil, confirmedConflict: nil, syncGeneration: syncGeneration)
            }
        } catch {
            guard syncGeneration == folderSyncGeneration else { return }
            folderConflict = nil
            switch error as? FolderSyncService.SyncError {
            case .localChanged:
                if resolution == nil { needsFolderSyncAfterCurrent = true }
                folderSyncError = nil
                showLocalRestoreRaceAlert()
            default:
                folderSyncError = error
            }
        }
    }

    private func performFolderSync(
        resolution: FolderSyncResolution?,
        confirmedConflict: FolderConflict?,
        syncGeneration: Int
    ) async throws {
        let revisionBeforeRead = contentRevision
        let remote = try await folderSyncService.fetchState(generation: syncGeneration)
        guard syncGeneration == folderSyncGeneration else { return }
        if let confirmedConflict {
            guard confirmedConflict.folderGeneration == syncGeneration,
                  confirmedConflict.changeTag == remote?.changeTag else {
                throw FolderSyncService.SyncError.conflict
            }
            guard confirmedConflict.revision == contentRevision else {
                throw FolderSyncService.SyncError.localChanged
            }
        }
        if resolution != nil, revisionBeforeRead != contentRevision {
            throw FolderSyncService.SyncError.localChanged
        }

        let revisionAtStart = contentRevision
        let local = makeFolderSyncEnvelope()
        let fingerprints = try await Self.folderSyncFingerprints(
            local: local,
            remote: remote?.envelope,
            anchor: lastFolderSyncFingerprint
        )
        guard syncGeneration == folderSyncGeneration else { return }
        guard contentRevision == revisionAtStart else { throw FolderSyncService.SyncError.localChanged }

        if resolution == .useFolder {
            guard let remote, let remoteFingerprint = fingerprints.remote else {
                throw FolderSyncService.SyncError.missingBackup
            }
            try await restoreFolderBackup(
                remote, remoteFingerprint: remoteFingerprint, revisionAtStart: revisionAtStart,
                syncGeneration: syncGeneration
            )
            return
        }
        if resolution == .keepLocal, let remote {
            let result = try await localBackupService.createSnapshotAsync(
                remote.envelope, label: "before-folder-replace"
            )
            applyLocalBackupMetadata(result.metadata)
            guard syncGeneration == folderSyncGeneration else { return }
            guard contentRevision == revisionAtStart else { throw FolderSyncService.SyncError.localChanged }
        }

        let decision = resolution == .keepLocal ? .upload : Self.folderSyncDecision(
            localFingerprint: fingerprints.local,
            remoteFingerprint: fingerprints.remote,
            lastSyncedFingerprint: fingerprints.anchor,
            hasMeaningfulLocalContent: Self.hasMeaningfulLocalContent(budgets: budgets, settings: settings)
        )
        switch decision {
        case .download:
            guard let remote, let remoteFingerprint = fingerprints.remote else { return }
            try await restoreFolderBackup(
                remote, remoteFingerprint: remoteFingerprint, revisionAtStart: revisionAtStart,
                syncGeneration: syncGeneration
            )
        case .upload:
            try await folderSyncService.saveState(local, expectedChangeTag: remote?.changeTag, generation: syncGeneration)
            guard syncGeneration == folderSyncGeneration else { return }
            rememberFolderSync(fingerprints.local)
        case .noop:
            if let remoteFingerprint = fingerprints.remote {
                rememberFolderSync(Self.syncAnchor(local: fingerprints.local, remote: remoteFingerprint))
            } else {
                folderConflict = nil
                folderSyncError = nil
            }
        case .conflict:
            guard let remote else { return }
            folderConflict = FolderConflict(changeTag: remote.changeTag, revision: revisionAtStart,
                                            folderGeneration: syncGeneration)
            folderSyncError = nil
        }
    }

    nonisolated static func folderSyncDecision(
        localFingerprint: String,
        remoteFingerprint: String?,
        lastSyncedFingerprint: String?,
        hasMeaningfulLocalContent: @autoclosure () -> Bool
    ) -> SyncDecision {
        guard let remoteFingerprint else {
            return lastSyncedFingerprint != nil || hasMeaningfulLocalContent() ? .upload : .noop
        }
        if localFingerprint == remoteFingerprint { return .noop }
        if let lastSyncedFingerprint {
            return decisionSinceSync(local: localFingerprint, remote: remoteFingerprint, anchor: lastSyncedFingerprint)
        }
        return hasMeaningfulLocalContent() ? .conflict : .download
    }

    private func restoreFolderBackup(
        _ remote: FolderSyncRecord,
        remoteFingerprint: String,
        revisionAtStart: UInt64,
        syncGeneration: Int
    ) async throws {
        var restoredBackup = remote.envelope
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
        restoredBackup.budgets = Self.normalizedBudgets(Self.hydratedBudgets(from: restoredBackup.budgets))
        restoredBackup.settings = Self.normalizedSettings(restoredBackup.settings, budgets: restoredBackup.budgets)
        restoredBackup.selectedBudgetID = selectedBudgetID
        guard LocalBackupService.hasValidContents(restoredBackup) else {
            throw FolderSyncService.SyncError.invalidBackup
        }
        let restoredFingerprint = try await Self.folderSyncFingerprints(local: restoredBackup, remote: nil, anchor: nil).local
        guard syncGeneration == folderSyncGeneration else { throw FolderSyncService.SyncError.sessionChanged }
        guard contentRevision == revisionAtStart else { throw FolderSyncService.SyncError.localChanged }

        try await saveRecoverySnapshot(label: "before-folder-restore")
        let latestTag = try await folderSyncService.fetchState(generation: syncGeneration)?.changeTag
        guard syncGeneration == folderSyncGeneration else {
            throw FolderSyncService.SyncError.sessionChanged
        }
        guard contentRevision == revisionAtStart else {
            throw FolderSyncService.SyncError.localChanged
        }
        guard latestTag == remote.changeTag else { throw FolderSyncService.SyncError.conflict }
        restoredBackup.budgets = mergedBudgetsPreservingLocalRuntimeData(from: restoredBackup.budgets)
        restoredBackup.selectedBudgetID = selectedBudgetID
        guard applyLocalBackup(restoredBackup, scheduleSync: false) else {
            throw FolderSyncService.SyncError.invalidBackup
        }
        rememberFolderSync(Self.syncAnchor(local: restoredFingerprint, remote: remoteFingerprint))
    }

    private func makeFolderSyncEnvelope() -> AppBackupEnvelope {
        AppBackupEnvelope(updatedAt: lastLocalChangeAt, budgets: Self.syncableBudgets(from: budgets),
                          settings: settings, selectedBudgetID: selectedBudgetID)
    }

    private func rememberFolderSync(_ fingerprint: String?) {
        lastFolderSyncFingerprint = fingerprint
        if let fingerprint {
            userDefaults.set(fingerprint, forKey: FolderSyncService.fingerprintKey)
        }
        folderConflict = nil
        folderSyncError = nil
        let date = Date()
        lastFolderSyncAt = date
        userDefaults.set(date, forKey: FolderSyncService.lastSyncDateKey)
    }

    private nonisolated static func folderSyncFingerprints(
        local: AppBackupEnvelope,
        remote: AppBackupEnvelope?,
        anchor: String?
    ) async throws -> (local: String, remote: String?, anchor: String?) {
        guard let localHash = syncStateFingerprint(budgets: local.budgets, settings: local.settings) else {
            throw FolderSyncService.SyncError.invalidBackup
        }
        guard let remote else { return (localHash, nil, anchor) }
        guard let remoteHash = syncStateFingerprint(budgets: remote.budgets, settings: remote.settings) else {
            throw FolderSyncService.SyncError.invalidBackup
        }
        let migrated = migratedSyncAnchor(anchor, local: (localHash, local.budgets, local.settings),
                                          remote: (remoteHash, remote.budgets, remote.settings))
        return (localHash, remoteHash, migrated)
    }

    private func scheduleGoogleDriveSync() {
        pendingGoogleDriveSyncTask?.cancel()
        pendingGoogleDriveSyncTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: Self.syncDebounceNanoseconds)
            } catch {
                return
            }

            await self?.syncWithGoogleDrive()
        }
    }

    private func syncWithGoogleDrive(
        forceUploadIfRemoteMissing: Bool = false,
        forceUploadOnConflict: Bool = false,
        showsAlertOnFailure: Bool = false
    ) async {
        guard !needsStorageRecovery else { return }
        guard googleDriveBackupService.isConfigured, googleDriveAccount != nil else { return }
        guard !isGoogleDriveSyncInProgress else {
            needsGoogleDriveSyncAfterCurrent = true
            return
        }
        let sessionGeneration = googleDriveSessionGeneration
        isGoogleDriveSyncInProgress = true
        isGoogleDriveSyncing = true
        defer {
            if sessionGeneration == googleDriveSessionGeneration {
                isGoogleDriveSyncInProgress = false
                isGoogleDriveSyncing = false
                if needsGoogleDriveSyncAfterCurrent {
                    needsGoogleDriveSyncAfterCurrent = false
                    scheduleGoogleDriveSync()
                }
            }
        }

        do {
            let record = try await googleDriveBackupService.fetchLatestBackup()
            guard isCurrentGoogleDriveSession(sessionGeneration) else { return }
            let remoteBackup = record?.envelope
            let revisionAtStart = contentRevision
            let localBackup = makeGoogleDriveBackupEnvelope()
            let decision = Self.googleDriveSyncDecision(
                remoteBackup: remoteBackup,
                localBackup: localBackup,
                lastSuccessfulBackupAt: lastGoogleDriveBackupAt,
                forceUploadIfRemoteMissing: forceUploadIfRemoteMissing,
                hasMeaningfulLocalContent: Self.hasMeaningfulLocalContent(budgets: budgets, settings: settings),
                lastSyncedStateFingerprint: lastGoogleDriveStateFingerprint
            )

            switch decision {
            case .noop:
                if let remoteBackup {
                    rememberGoogleDriveSyncState(localBackup, remote: remoteBackup)
                    lastGoogleDriveBackupAt = remoteBackup.backedUpAt
                    googleDriveBackupService.rememberSuccessfulSync(at: remoteBackup.backedUpAt)
                }
                return
            case .upload:
                let uploadEnvelope = preparedBackupForUpload(from: localBackup)
                let backupDate = try await googleDriveBackupService.uploadBackup(uploadEnvelope, replacing: record?.file)
                guard isCurrentGoogleDriveSession(sessionGeneration) else { return }
                lastGoogleDriveBackupAt = backupDate
                rememberGoogleDriveSyncState(uploadEnvelope)
            case .download:
                if let remoteBackup {
                    _ = await applyRemoteBackup(
                        remoteBackup,
                        expectedSessionGeneration: sessionGeneration,
                        preserveSelectedBudget: true
                    )
                }
            case .conflict:
                if forceUploadOnConflict {
                    if let remoteBackup {
                        _ = try await saveGoogleDriveConflictSnapshot(
                            remoteBackup,
                            label: "google-drive-conflict-remote"
                        )
                        guard isCurrentGoogleDriveSession(sessionGeneration) else { return }
                        guard revisionAtStart == contentRevision else {
                            showLocalRestoreRaceAlert()
                            return
                        }
                    }
                    let uploadEnvelope = preparedBackupForUpload(from: localBackup)
                    let backupDate = try await googleDriveBackupService.uploadBackup(uploadEnvelope, replacing: record?.file)
                    guard isCurrentGoogleDriveSession(sessionGeneration) else { return }
                    lastGoogleDriveBackupAt = backupDate
                    rememberGoogleDriveSyncState(uploadEnvelope)
                } else {
                    let snapshotURL: URL
                    do {
                        snapshotURL = try await saveGoogleDriveConflictSnapshot(
                            localBackup,
                            label: "google-drive-conflict-local"
                        )
                    } catch {
                        guard isCurrentGoogleDriveSession(sessionGeneration) else { return }
                        showLocalBackupError(error, titleKey: "saveDriveConflictFailed")
                        return
                    }
                    guard isCurrentGoogleDriveSession(sessionGeneration) else { return }
                    let location = snapshotURL.lastPathComponent
                    alertState = AppAlertState(
                        title: ui.text("driveConflictTitle"),
                        message: ui.text("driveConflictMessage", String(describing: location))
                    )
                }
            }
        } catch {
            guard sessionGeneration == googleDriveSessionGeneration else { return }
            let message = error.localizedDescription
            print("Google Drive sync skipped: \(message)")

            if showsAlertOnFailure {
                alertState = AppAlertState(
                    title: ui.text("driveSyncFailedTitle"),
                    message: ui.errorDescription(error)
                )
            }
        }
    }

    nonisolated static func googleDriveSyncDecision(
        remoteBackup: GoogleDriveBackupEnvelope?,
        localBackup: GoogleDriveBackupEnvelope,
        lastSuccessfulBackupAt: Date?,
        forceUploadIfRemoteMissing: Bool,
        hasMeaningfulLocalContent: @autoclosure () -> Bool,
        lastSyncedStateFingerprint: String? = nil
    ) -> SyncDecision {
        guard let remoteBackup else {
            return forceUploadIfRemoteMissing || lastSyncedStateFingerprint != nil || hasMeaningfulLocalContent() ? .upload : .noop
        }

        let remoteFingerprint = googleDriveStateFingerprint(remoteBackup)
        let localFingerprint = googleDriveStateFingerprint(localBackup)

        if let remoteFingerprint, let localFingerprint {
            if remoteFingerprint == localFingerprint {
                return .noop
            }

            if let lastSyncedStateFingerprint = migratedSyncAnchor(
                lastSyncedStateFingerprint,
                local: (localFingerprint, localBackup.budgets, localBackup.settings),
                remote: (remoteFingerprint, remoteBackup.budgets, remoteBackup.settings)
            ) {
                return decisionSinceSync(local: localFingerprint, remote: remoteFingerprint,
                                         anchor: lastSyncedStateFingerprint)
            }
        }

        // A newly connected device has no shared revision. Its clock cannot tell us
        // which of two independently created budgets the user intended to keep.
        if lastSuccessfulBackupAt == nil && localBackup.backedUpAt == .distantPast {
            return hasMeaningfulLocalContent() ? .conflict : .download
        }
        if remoteBackup.updatedAt == localBackup.updatedAt {
            return .conflict
        }

        let syncAnchor = lastSuccessfulBackupAt ?? localBackup.backedUpAt
        let localChangedAfterAnchor = localBackup.updatedAt > syncAnchor
        let remoteChangedAfterAnchor = remoteBackup.updatedAt > syncAnchor

        if localChangedAfterAnchor && remoteChangedAfterAnchor {
            return .conflict
        }

        if remoteBackup.updatedAt > localBackup.updatedAt {
            return .download
        }

        if localBackup.updatedAt > remoteBackup.updatedAt {
            return .upload
        }

        return .noop
    }

    nonisolated static func googleDriveStateFingerprint(
        _ envelope: GoogleDriveBackupEnvelope
    ) -> String? {
        syncStateFingerprint(budgets: envelope.budgets, settings: envelope.settings)
    }

    // Importing older files can add a missing budget or normalize settings. Remember the
    // actual states on each side so that normalization never looks like a second edit.
    nonisolated static func syncAnchor(local: String, remote: String) -> String {
        local == remote ? local : local + "|" + remote
    }

    private nonisolated static func decisionSinceSync(local: String, remote: String, anchor: String) -> SyncDecision {
        let halves = anchor.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
        let localMatches = halves.first == Substring(local)
        let remoteMatches = halves.last == Substring(remote)
        switch (localMatches, remoteMatches) {
        case (true, true): return .noop
        case (true, false): return .download
        case (false, true): return .upload
        case (false, false): return .conflict
        }
    }

    // Older fingerprints included the active tab. Check the three historical encodings
    // once so an upgrade can still recognize the last shared budget after switching tabs.
    private nonisolated static func migratedSyncAnchor(
        _ anchor: String?,
        local: (hash: String, budgets: [BudgetModel], settings: AppSettings),
        remote: (hash: String, budgets: [BudgetModel], settings: AppSettings)
    ) -> String? {
        guard let anchor, local.hash != remote.hash, anchor != local.hash, anchor != remote.hash,
              !anchor.contains("|") else { return anchor }
        for state in [local, remote] {
            if anchor.hasPrefix("2:") {
                // Files manually copied into a sync folder could include the device's rate cache.
                if state.budgets.contains(where: { $0.exchangePanel?.updatedAt != nil || $0.exchangePanel?.quotes.isEmpty == false }),
                   syncStateFingerprint(budgets: state.budgets, settings: state.settings, includesRuntimeRates: true) == anchor {
                    return state.hash
                }
            } else if BudgetID.allCases.contains(where: {
                syncStateFingerprint(budgets: state.budgets, settings: state.settings, selectedBudgetID: $0) == anchor
            }) {
                return state.hash
            }
        }
        return anchor
    }

    private nonisolated static func syncStateFingerprint(
        budgets: [BudgetModel],
        settings: AppSettings,
        selectedBudgetID: BudgetID? = nil,
        includesRuntimeRates: Bool = false
    ) -> String? {
        struct CanonicalState: Encodable {
            let budgets: [BudgetModel]
            let language: AppLanguage
            let theme: AppTheme
            let tabOrder: [BudgetID]
            let hiddenSystemBlocksByBudget: [String: [String]]
            let hiddenSectionIDsByBudget: [String: [String]]
            let selectedBudgetID: BudgetID?
            // Omit the initial value to preserve sync fingerprints from older backups.
            let annualWithdrawal: AnnualWithdrawal?
        }

        let canonicalState = CanonicalState(
            budgets: includesRuntimeRates || selectedBudgetID != nil ? budgets : syncableBudgets(from: budgets),
            language: settings.language,
            theme: settings.theme,
            tabOrder: settings.tabOrder,
            hiddenSystemBlocksByBudget: settings.hiddenSystemBlocksByBudget.mapValues {
                $0.map(\.rawValue).sorted()
            },
            hiddenSectionIDsByBudget: settings.hiddenSectionIDsByBudget.mapValues {
                $0.map(\.uuidString).sorted()
            },
            selectedBudgetID: selectedBudgetID,
            annualWithdrawal: settings.annualWithdrawal == AnnualWithdrawal() ? nil : settings.annualWithdrawal
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(canonicalState) else { return nil }
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return selectedBudgetID == nil ? "2:" + hash : hash
    }

    private func saveGoogleDriveConflictSnapshot(
        _ envelope: GoogleDriveBackupEnvelope,
        label: String
    ) async throws -> URL {
        let result = try await localBackupService.createSnapshotAsync(
            AppBackupEnvelope(
                createdAt: Date(),
                updatedAt: envelope.updatedAt,
                budgets: envelope.budgets,
                settings: envelope.settings,
                selectedBudgetID: envelope.selectedBudgetID
            ),
            label: label
        )
        applyLocalBackupMetadata(result.metadata, publishesChanges: false)
        return result.url
    }

    private func makeGoogleDriveBackupEnvelope() -> GoogleDriveBackupEnvelope {
        GoogleDriveBackupEnvelope(
            updatedAt: lastLocalChangeAt,
            backedUpAt: lastGoogleDriveBackupAt ?? .distantPast,
            budgets: Self.syncableBudgets(from: budgets),
            settings: settings,
            selectedBudgetID: selectedBudgetID
        )
    }

    private func rememberGoogleDriveSyncState(
        _ envelope: GoogleDriveBackupEnvelope, remote: GoogleDriveBackupEnvelope? = nil
    ) {
        let localHash = Self.googleDriveStateFingerprint(envelope)
        if let localHash, let remote, let remoteHash = Self.googleDriveStateFingerprint(remote) {
            lastGoogleDriveStateFingerprint = Self.syncAnchor(local: localHash, remote: remoteHash)
        } else {
            lastGoogleDriveStateFingerprint = localHash
        }
        if let lastGoogleDriveStateFingerprint {
            userDefaults.set(
                lastGoogleDriveStateFingerprint,
                forKey: Self.lastGoogleDriveStateFingerprintKey
            )
        } else {
            userDefaults.removeObject(forKey: Self.lastGoogleDriveStateFingerprintKey)
        }
    }

    private func preparedBackupForUpload(from envelope: GoogleDriveBackupEnvelope) -> GoogleDriveBackupEnvelope {
        let effectiveUpdatedAt = envelope.updatedAt.timeIntervalSince1970 > 0
            ? envelope.updatedAt
            : Date()
        let effectiveBackupDate = Date()
        if effectiveUpdatedAt != lastLocalChangeAt {
            lastLocalChangeAt = effectiveUpdatedAt
            persistLastLocalChangeAt()
        }

        var updatedBackup = envelope
        updatedBackup.updatedAt = effectiveUpdatedAt
        updatedBackup.backedUpAt = effectiveBackupDate
        return updatedBackup
    }

    @discardableResult
    private func applyRemoteBackup(
        _ backup: GoogleDriveBackupEnvelope,
        expectedSessionGeneration: Int? = nil,
        preserveSelectedBudget: Bool = false
    ) async -> Bool {
        pendingGoogleDriveSyncTask?.cancel()
        pendingGoogleDriveSyncTask = nil
        let revisionAtStart = contentRevision

        do {
            try await saveRecoverySnapshot(label: "before-google-drive-restore")
        } catch {
            showLocalBackupError(
                error,
                titleKey: "createDriveRecoveryFailed"
            )
            return false
        }
        if let expectedSessionGeneration,
           !isCurrentGoogleDriveSession(expectedSessionGeneration) {
            return false
        }
        guard contentRevision == revisionAtStart else {
            showLocalRestoreRaceAlert()
            return false
        }

        let restoredBudgets = mergedBudgetsPreservingLocalRuntimeData(from: backup.budgets)
        let restoredSettings = Self.normalizedSettings(backup.settings, budgets: restoredBudgets)
        let selection = preserveSelectedBudget ? selectedBudgetID : backup.selectedBudgetID
        let restoredSelectedBudgetID = restoredBudgets.contains(where: { $0.id == selection })
            ? selection : restoredBudgets.first?.id ?? .ukraine

        guard persist(restoredBudgets) else { return false }
        budgets = restoredBudgets
        settings = restoredSettings
        selectedBudgetID = restoredSelectedBudgetID
        contentRevision &+= 1
        lastLocalChangeAt = backup.updatedAt
        lastGoogleDriveBackupAt = backup.backedUpAt

        persistSettings()
        persistSelectedBudget(selectedBudgetID)
        persistLastLocalChangeAt()
        rememberGoogleDriveSyncState(makeGoogleDriveBackupEnvelope(), remote: backup)
        googleDriveBackupService.rememberSuccessfulSync(at: backup.backedUpAt)
        scheduleAutomaticLocalBackup(immediate: true)
        return true
    }

    private func isCurrentGoogleDriveSession(_ generation: Int) -> Bool {
        generation == googleDriveSessionGeneration && googleDriveAccount != nil
    }

    private func mergedBudgetsPreservingLocalRuntimeData(from remoteBudgets: [BudgetModel]) -> [BudgetModel] {
        let remoteHydratedBudgets = Self.hydratedBudgets(from: remoteBudgets)
        let localBudgetsByID = budgets.reduce(into: [BudgetID: BudgetModel]()) { result, budget in
            result[budget.id] = budget
        }

        let mergedBudgets = remoteHydratedBudgets.map { remoteBudget in
            guard let localBudget = localBudgetsByID[remoteBudget.id] else {
                return remoteBudget
            }

            var mergedBudget = remoteBudget
            if let localPanel = localBudget.exchangePanel {
                var remotePanel = remoteBudget.exchangePanel ?? localPanel
                remotePanel.quotes = localPanel.quotes
                remotePanel.updatedAt = localPanel.updatedAt
                mergedBudget.exchangePanel = remotePanel
            }

            return mergedBudget
        }

        return Self.normalizedBudgets(mergedBudgets)
    }

    private func makeLocalBackupEnvelope() -> AppBackupEnvelope {
        AppBackupEnvelope(
            updatedAt: lastLocalChangeAt,
            budgets: budgets,
            settings: settings,
            selectedBudgetID: selectedBudgetID
        )
    }

    private func scheduleAutomaticLocalBackup(
        immediate: Bool = false,
        refreshesMetadataOnCompletion: Bool = false
    ) {
        guard !needsStorageRecovery else { return }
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
            guard !Task.isCancelled, let self, generation == self.localBackupGeneration else { return }
            let envelope = self.makeLocalBackupEnvelope()
            do {
                _ = try await self.localBackupService.saveAutomaticBackupAsync(envelope)
                guard !Task.isCancelled, generation == self.localBackupGeneration else { return }

                if self.isBackupMetadataVisible {
                    let metadata = try await self.localBackupService.metadataAsync()
                    guard !Task.isCancelled, generation == self.localBackupGeneration else { return }
                    self.applyLocalBackupMetadata(metadata)
                } else if refreshesMetadataOnCompletion {
                    // The dashboard never lists history. Reading capture dates on a cold
                    // start would scan up to 30 full JSON files on the backup queue.
                    let date = try await self.localBackupService.latestRestoreDateAsync()
                    guard !Task.isCancelled, generation == self.localBackupGeneration else { return }
                    self.lastLocalBackupAt = date
                }
                self.pendingLocalBackupTask = nil
            } catch {
                guard generation == self.localBackupGeneration else { return }
                self.pendingLocalBackupTask = nil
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
            label: label
        )
        applyLocalBackupMetadata(result.metadata, publishesChanges: false)
    }

    func refreshLocalBackupMetadata() {
        Task { [weak self] in
            guard let self = self else { return }
            guard let metadata = try? await self.localBackupService.metadataAsync() else { return }
            self.applyLocalBackupMetadata(metadata)
        }
    }

    func setBackupMetadataVisible(_ visible: Bool) {
        isBackupMetadataVisible = visible
        if visible { refreshLocalBackupMetadata() }
    }

    private func applyLocalBackupMetadata(
        _ metadata: LocalBackupMetadata,
        publishesChanges: Bool = true
    ) {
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

    @discardableResult
    private func applyLocalBackup(_ backup: AppBackupEnvelope, scheduleSync: Bool = true) -> Bool {
        guard backup.schemaVersion == AppBackupEnvelope.currentSchemaVersion,
              LocalBackupService.hasValidContents(backup) else {
            showLocalBackupError(LocalBackupService.BackupError.invalidContents,
                                 titleKey: "restoreDataFailed")
            return false
        }
        let restoredBudgets = Self.normalizedBudgets(
            Self.hydratedBudgets(from: backup.budgets)
        )
        let restoredSettings = Self.normalizedSettings(backup.settings, budgets: restoredBudgets)
        let restoredSelectedBudgetID = restoredBudgets.contains(where: { $0.id == backup.selectedBudgetID })
            ? backup.selectedBudgetID
            : restoredBudgets.first?.id ?? .ukraine

        guard persist(restoredBudgets, recovering: true) else { return false }
        preserveUnreadableSettings()
        contentRevision &+= 1
        budgets = restoredBudgets
        settings = restoredSettings
        selectedBudgetID = restoredSelectedBudgetID
        lastLocalChangeAt = Date()

        needsStorageRecovery = false
        needsSettingsRecovery = false
        persistSettings()
        persistSelectedBudget(selectedBudgetID)
        persistLastLocalChangeAt()
        userDefaults.set(Self.currentStorageVersion, forKey: Self.storageVersionKey)
        scheduleAutomaticLocalBackup(immediate: true)
        if scheduleSync {
            scheduleFolderSync()
        }
        return true
    }

    private func showLocalRestoreRaceAlert() {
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

    private static func normalizedBudgets(_ budgets: [BudgetModel]) -> [BudgetModel] {
        let defaultPanels = Dictionary(uniqueKeysWithValues: SeedData.defaultBudgets.map { ($0.id, $0.exchangePanel) })
        return budgets.map { budget in
            var updatedBudget = budget
            for index in updatedBudget.sections.indices {
                normalizeCurrencies(in: &updatedBudget.sections[index], for: budget.id)
            }

            if var exchangePanel = updatedBudget.exchangePanel {
                exchangePanel.provider = preferredExchangeProvider(for: updatedBudget.id)
                updatedBudget.exchangePanel = exchangePanel
            } else {
                updatedBudget.exchangePanel = defaultPanels[updatedBudget.id] ?? nil
            }

            return updatedBudget
        }
    }

    private static func normalizeCurrencies(in section: inout BudgetSection, for budgetID: BudgetID) {
        let supported = supportedCurrencies(for: budgetID, kind: section.kind)
        guard section.allowedCurrencies != supported else { return }
        // Keep historical currencies available for as long as this category still uses them.
        section.allowedCurrencies = section.items.reduce(into: supported) { currencies, entry in
            if !currencies.contains(entry.currency) { currencies.append(entry.currency) }
        }
    }

    private static func hydratedBudgets(from storedBudgets: [BudgetModel]?) -> [BudgetModel] {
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

    nonisolated private static func syncableBudgets(from budgets: [BudgetModel]) -> [BudgetModel] {
        guard budgets.contains(where: { $0.exchangePanel?.updatedAt != nil || $0.exchangePanel?.quotes.isEmpty == false })
        else { return budgets }
        return budgets.map { budget in
            var syncableBudget = budget
            if var panel = syncableBudget.exchangePanel {
                panel.quotes = []
                panel.updatedAt = nil
                syncableBudget.exchangePanel = panel
            }
            return syncableBudget
        }
    }

    private static func loadSettings(from userDefaults: UserDefaults, backups: LocalBackupService,
                                     primaryExists: Bool) -> AppSettings? {
        guard let stored = userDefaults.object(forKey: Self.settingsKey) else {
            // Version 4 installs always persist settings. A temporarily inaccessible
            // backup may still be the only copy of the manual withdrawal total.
            let expectsSettings = userDefaults.integer(forKey: storageVersionKey) >= 4
            if primaryExists, expectsSettings || (try? backups.hasStoredBackups()) == true { return nil }
            return AppSettings()
        }
        guard let data = stored as? Data, let decoded = try? JSONDecoder().decode(AppSettings.self, from: data),
              decoded.annualWithdrawal.isValid else { return nil }
        return decoded
    }

    private static func initialLocalChangeDate(
        from userDefaults: UserDefaults,
        persistence: BudgetPersistence,
        budgets: [BudgetModel],
        settings: AppSettings
    ) -> Date {
        if let timestamp = userDefaults.object(forKey: Self.lastLocalChangeKey) as? TimeInterval {
            let date = Date(timeIntervalSince1970: timestamp)
            if date == .distantPast || BudgetCalendarDay.isValid(date, utcOffset: nil) { return date }
        }

        guard hasMeaningfulLocalContent(budgets: budgets, settings: settings) else {
            return .distantPast
        }

        return persistence.storageModificationDate() ?? Date()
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

    private static func supportedCurrencies(for budgetID: BudgetID, kind: SectionKind) -> [CurrencyCode] {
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

    private static func preferredExchangeProvider(for budgetID: BudgetID) -> ExchangeProvider {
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
