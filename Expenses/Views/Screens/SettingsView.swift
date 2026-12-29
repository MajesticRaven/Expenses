import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
  private enum ConfirmationAction {
    case restoreLocalBackup(LocalBackupService.RestoreSource, revision: UInt64)
    case recoverSettings(AppBackupEnvelope, revision: UInt64)
    case importBackupFile(AppBackupEnvelope, fileName: String, revision: UInt64)
    case resetSettings

    func title(using ui: UIStrings) -> String {
      switch self {
      case .restoreLocalBackup, .recoverSettings:
        return ui.localBackupRestoreConfirmationTitle
      case .importBackupFile:
        return ui.localBackupImportConfirmationTitle
      case .resetSettings:
        return ui.resetSettingsConfirmationTitle
      }
    }

    func message(using ui: UIStrings, recoveryNotice: String?) -> String {
      switch self {
      case .restoreLocalBackup(let source, _):
        let date = DisplayFormatter.timestamp(source.envelope.createdAt, language: ui.language)
        let description = (source.snapshotID ?? ui.text("backupAutomaticFile")) + " · " + date
        return [ui.localBackupRestoreMessage(snapshot: description), ui.summary(source.envelope), recoveryNotice]
          .compactMap { $0 }.joined(separator: "\n")
      case .recoverSettings(let backup, _):
        return ui.restoreOnlySettings + "\n" + ui.summary(backup)
      case .importBackupFile(let backup, let fileName, _):
        let omitted = backup.omittedBudgetIDs
        let tabs = omitted.map { ui.budgetTabTitle(for: $0) }.joined(separator: ", ")
        let captured = DisplayFormatter.timestamp(backup.createdAt, language: ui.language)
        return [
          ui.localBackupImportMessage(fileName: fileName),
          ui.text("fileCaptured", captured),
          ui.summary(backup, includeWithdrawal: !omitted.contains(.business)),
          omitted.isEmpty ? nil : ui.text("keepTabs", tabs),
          omitted.contains(.business) ? ui.text("keepWithdrawal") : nil,
          ui.text("keepRates"), recoveryNotice
        ].compactMap { $0 }.joined(separator: "\n")
      case .resetSettings:
        return ui.resetSettingsConfirmationMessage
      }
    }

    func confirmationLabel(using ui: UIStrings) -> String {
      switch self {
      case .recoverSettings:
        return ui.restoreOnlySettings
      case .restoreLocalBackup:
        return ui.localBackupRestore
      case .importBackupFile:
        return ui.localBackupImport
      case .resetSettings:
        return ui.resetSettings
      }
    }
  }

  private enum BackupFileJob: Equatable {
    case prepareExport
    case readImport(URL, revision: UInt64)
  }

  @EnvironmentObject private var store: BudgetStore
  @Environment(\.dismiss) private var dismiss

  @State private var focusedBudgetID: BudgetID
  @State private var confirmationAction: ConfirmationAction?
  @State private var exportDocument: BackupFileDocument?
  @State private var isExportingBackup = false
  @State private var isPickingFile = false
  @State private var historyExpanded = false
  @State private var readingPreview = false
  @State private var fileJob: BackupFileJob?

  init(initialBudgetID: BudgetID) {
    _focusedBudgetID = State(initialValue: initialBudgetID)
  }

  private var ui: UIStrings {
    UIStrings(language: store.language)
  }

  private var focusedBudget: BudgetModel {
    store.budget(for: focusedBudgetID)
  }

  private var recoveryNotice: String? {
    if store.needsSettingsRecovery { return ui.backupWithDefaultSettingsNotice }
    return store.needsStorageRecovery ? nil : ui.backupCurrentStateNotice
  }

  private var hasLocalBackups: Bool {
    store.lastLocalBackupAt != nil || !store.localBackupSnapshots.isEmpty
  }

  private var languageBinding: Binding<AppLanguage> {
    Binding(
      get: { store.language },
      set: { store.setLanguage($0) }
    )
  }

  private var themeBinding: Binding<AppTheme> {
    Binding(
      get: { store.settings.theme },
      set: { store.setTheme($0) }
    )
  }

  private var isShowingConfirmation: Binding<Bool> {
    Binding(
      get: { confirmationAction != nil },
      set: { isPresented in
        if !isPresented {
          confirmationAction = nil
        }
      }
    )
  }

  var body: some View {
    NavigationStack {
      Form {
        if store.needsStorageRecovery {
          Section {
            if store.needsSettingsRecovery {
              Label(ui.settingsRecoveryMessage, systemImage: "exclamationmark.triangle")
              Text(ui.text("unknownWithdrawal"))
              Button(ui.restoreOnlySettings) { preview(nil, settingsOnly: true) }
                .disabled(!hasLocalBackups)
              Button(ui.resetSettings, role: .destructive) { confirmationAction = .resetSettings }
            } else {
              Label(ui.storageRecoveryMessage, systemImage: "exclamationmark.triangle")
            }
          }
        }
        fileTransferSection
        Section {
          Picker(ui.languageTitle, selection: languageBinding) {
            Text(ui.english).tag(AppLanguage.english)
            Text(ui.russian).tag(AppLanguage.russian)
          }
          Picker(ui.theme, selection: themeBinding) {
            Text(ui.auto).tag(AppTheme.system)
            Text(ui.dark).tag(AppTheme.dark)
            Text(ui.light).tag(AppTheme.light)
          }
          .disabled(store.needsStorageRecovery)
        }
        Section(ui.tabsOrder) {
          ForEach(store.orderedBudgetIDs) { budgetID in
            Label(ui.budgetTabTitle(for: budgetID), systemImage: budgetID.iconName)
          }
          .onMove(perform: store.moveTabs)
          .moveDisabled(store.needsStorageRecovery)
        }

        if !store.needsStorageRecovery {
          visibleBlocksSection
          annualWithdrawalSection
        }
        localBackupSection

        Section {
          LabeledContent(ui.appVersion) {
            Text("\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—") (\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "—"))")
          }
        }
      }
      .disabled(fileJob != nil || readingPreview || store.isSaving)
      .environment(\.editMode, .constant(.active))
      .navigationTitle(ui.settings)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button(ui.done) { dismiss() }
        }
      }
      .onAppear {
        store.setBackupMetadataVisible(true, includeDetails: historyExpanded)
      }
      .onDisappear {
        store.setBackupMetadataVisible(false)
      }
      .confirmationDialog(
        confirmationAction?.title(using: ui) ?? "",
        isPresented: isShowingConfirmation,
        titleVisibility: .visible,
        presenting: confirmationAction
      ) { action in
        Button(ui.cancel, role: .cancel) {
          confirmationAction = nil
        }

        Button(action.confirmationLabel(using: ui), role: .destructive) {
          performConfirmation(action)
        }
      } message: { action in
        Text(action.message(using: ui, recoveryNotice: recoveryNotice))
      }
      .fileExporter(
        isPresented: $isExportingBackup,
        document: exportDocument,
        contentType: .json,
        defaultFilename: backupExportFileName
      ) { result in
        exportDocument = nil
        handleBackupExportResult(result)
      }
      .fileImporter(
        isPresented: $isPickingFile,
        allowedContentTypes: [.json],
        onCompletion: handleFileSelection
      )
    }
    .task(id: fileJob) { await prepareBackupFile() }
    .storeAlert(using: store, isEnabled: confirmationAction == nil && !isPickingFile && !isExportingBackup)
    .tint(Color.accentPurple)
  }

  private var visibleBlocksSection: some View {
    Section(ui.visibleBlocks) {
      Picker(ui.screen, selection: $focusedBudgetID) {
        ForEach(store.orderedBudgetIDs) { budgetID in
          Text(ui.budgetTabTitle(for: budgetID)).tag(budgetID)
        }
      }
      if focusedBudget.exchangePanel != nil {
        Toggle(ui.exchangeRatesBlock, isOn: Binding(
          get: { !store.isSystemBlockHidden(.exchangeRates, in: focusedBudgetID) },
          set: { store.setSystemBlock(.exchangeRates, hidden: !$0, in: focusedBudgetID) }
        ))
      }
      if focusedBudget.summaryMode == .dailyAllowance {
        Toggle(ui.paydayBlock, isOn: Binding(
          get: { !store.isSystemBlockHidden(.payday, in: focusedBudgetID) },
          set: { store.setSystemBlock(.payday, hidden: !$0, in: focusedBudgetID) }
        ))
      }
      ForEach(focusedBudget.sections) { section in
        Toggle(ui.displayTitle(for: section, in: focusedBudgetID), isOn: Binding(
          get: { !store.isSectionHidden(section.id, in: focusedBudgetID) },
          set: { store.setSection(section.id, hidden: !$0, in: focusedBudgetID) }
        ))
      }
    }
  }

  private var localBackupSection: some View {
    Section {
      switch store.historyStatus {
      case .loading: ProgressView(ui.text("historyLoading"))
      case .empty: Text(ui.text("historyEmpty"))
      case .ready: EmptyView()
      case .partial, .unavailable:
        Text(ui.text(store.historyStatus == .partial ? "historyPartial" : "historyUnavailable"))
        Button(ui.text("retry")) { store.refreshLocalBackupMetadata() }
      }
      if let date = store.lastLocalBackupAt {
        LabeledContent(ui.localBackupLastBackup, value: DisplayFormatter.timestamp(date, language: ui.language))
      }
      if store.hasPendingBackup {
        Button(ui.text(store.hasPendingHistoryCleanup ? "backupCleanupRetry" : "backupPending")) {
          Task { await store.flushPendingBackup() }
        }
      }
      Button(ui.localBackupCreate, systemImage: "externaldrive.badge.plus", action: store.createLocalBackup)
        .disabled(store.needsStorageRecovery)
      Button(ui.localBackupRestore, systemImage: "arrow.counterclockwise") {
        preview(nil)
      }
      .disabled(!hasLocalBackups)
      if readingPreview { ProgressView() }
      if !store.localBackupSnapshots.isEmpty {
        DisclosureGroup(ui.localBackupHistory(store.localBackupSnapshots.count), isExpanded: $historyExpanded) {
          ForEach(store.localBackupSnapshots) { snapshot in
            Button {
              preview(snapshot.id)
            } label: {
              VStack(alignment: .leading, spacing: 4) {
                if let archived = snapshot.archivedAt, let count = snapshot.entryCount {
                  Text(ui.text("historyContent", DisplayFormatter.timestamp(snapshot.createdAt, language: ui.language),
                               String(count)))
                  Text(ui.text("historyArchive", DisplayFormatter.timestamp(archived, language: ui.language)))
                } else {
                  Text(DisplayFormatter.timestamp(snapshot.createdAt, language: ui.language))
                }
                Text(ui.localBackupSnapshotLabel(snapshot.label))
                  .font(.caption).foregroundStyle(.secondary)
              }
            }
          }
        }
        .onChange(of: historyExpanded) { _, value in
          store.setBackupMetadataVisible(true, includeDetails: value)
        }
      }
    } header: {
      Text(ui.localBackup)
    } footer: {
      Text(ui.localBackupSubtitle + " " + ui.localBackupAutomaticHint)
    }
  }

  private var annualWithdrawalSection: some View {
    Section {
      NavigationLink {
        AnnualWithdrawalEditorView()
      } label: {
        LabeledContent(ui.annualWithdrawalEdit) {
          Text(DisplayFormatter.amountWithCurrency(
            store.settings.annualWithdrawal.limit, currency: .pln, language: ui.language
          ))
        }
      }
    } header: {
      Text(ui.annualWithdrawalTitle)
    } footer: {
      Text(ui.annualWithdrawalManualHint)
    }
  }

  private var fileTransferSection: some View {
    Section {
      Button(ui.localBackupExport, systemImage: "square.and.arrow.up") { fileJob = .prepareExport }
        .disabled(store.needsStorageRecovery)
      Button(ui.localBackupImport, systemImage: "square.and.arrow.down") { isPickingFile = true }
      if fileJob != nil { ProgressView() }
    } header: {
      Text(ui.text("fileTransfer"))
    } footer: {
      Text(ui.text("fileTransferHint"))
    }
  }

  private func preview(_ id: String?, settingsOnly: Bool = false) {
    let revision = store.contentRevision
    readingPreview = true
    Task {
      defer { readingPreview = false }
      guard let source = await store.previewLocalBackup(snapshotID: id) else { return }
      confirmationAction = settingsOnly ? .recoverSettings(source.envelope, revision: revision)
        : .restoreLocalBackup(source, revision: revision)
    }
  }

  private func performConfirmation(_ action: ConfirmationAction) {
    confirmationAction = nil
    switch action {
    case .restoreLocalBackup(let source, let revision):
      store.restoreLocalBackup(snapshotID: source.snapshotID, expectedRevision: revision, confirmed: source)
    case .recoverSettings(let backup, let revision):
      Task { await store.restoreSettings(backup.settings, revision: revision) }
    case .importBackupFile(let backup, _, let revision):
      store.restoreImportedBackup(backup, expectedRevision: revision)
    case .resetSettings:
      Task { await store.restoreSettings(AppSettings()) }
    }
  }

  private var backupExportFileName: String {
    "Expenses-\(Self.fileNameDateFormatter.string(from: Date()))"
  }

  private func prepareBackupFile() async {
    guard let fileJob else { return }
    defer { if !Task.isCancelled { self.fileJob = nil } }
    switch fileJob {
    case .prepareExport:
      guard let data = await store.exportBackupDataAsync(), !Task.isCancelled else { return }
      exportDocument = BackupFileDocument(data: data)
      isExportingBackup = true
    case .readImport(let url, let revision):
      guard let backup = await store.importedBackup(at: url), !Task.isCancelled else { return }
      confirmationAction = .importBackupFile(backup, fileName: url.lastPathComponent, revision: revision)
    }
  }

  private func handleBackupExportResult(_ result: Result<URL, Error>) {
    switch result {
    case .success:
      store.alertState = AppAlertState(
        title: ui.localBackupExportedTitle,
        message: ui.localBackupExportedMessage
      )
    case .failure(let error):
      guard !Self.isUserCancellation(error) else { return }
      store.alertState = AppAlertState(
        title: ui.localBackupExportFailedTitle,
        message: ui.errorDescription(error)
      )
    }
  }

  private func handleFileSelection(_ result: Result<URL, Error>) {
    switch result {
    case .success(let url):
      fileJob = .readImport(url, revision: store.contentRevision)
    case .failure(let error):
      guard !Self.isUserCancellation(error) else { return }
      store.alertState = AppAlertState(
        title: ui.localBackupImportFailedTitle,
        message: ui.errorDescription(error)
      )
    }
  }

  private static func isUserCancellation(_ error: Error) -> Bool {
    (error as? CocoaError)?.code == .userCancelled || error is CancellationError
  }

  private static let fileNameDateFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd-HHmmss"
    return formatter
  }()
}

private struct BackupFileDocument: FileDocument {
  static var readableContentTypes: [UTType] { [.json] }

  let data: Data

  init(data: Data) {
    self.data = data
  }

  init(configuration: ReadConfiguration) throws {
    guard let data = configuration.file.regularFileContents else {
      throw CocoaError(.fileReadCorruptFile)
    }

    self.data = data
  }

  func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
    FileWrapper(regularFileWithContents: data)
  }
}
