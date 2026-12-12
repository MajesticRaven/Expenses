import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
  private enum ConfirmationAction {
    case restoreLocalBackup(LocalBackupSnapshot?, revision: UInt64)
    case importBackupFile(AppBackupEnvelope, fileName: String, revision: UInt64)
    case resetSettings
    case useFolderBackup(BudgetStore.FolderConflict)
    case keepLocalInFolder(BudgetStore.FolderConflict)

    func title(using ui: UIStrings) -> String {
      switch self {
      case .restoreLocalBackup:
        return ui.localBackupRestoreConfirmationTitle
      case .importBackupFile:
        return ui.localBackupImportConfirmationTitle
      case .resetSettings:
        return ui.resetSettingsConfirmationTitle
      case .useFolderBackup:
        return ui.folderSyncUseFolderConfirmationTitle
      case .keepLocalInFolder:
        return ui.folderSyncKeepLocalConfirmationTitle
      }
    }

    func message(using ui: UIStrings, recoveryNotice: String?) -> String {
      switch self {
      case .restoreLocalBackup(let snapshot, _):
        let description = snapshot.map {
          ui.localBackupSnapshotLabel($0.label) + " · " + DisplayFormatter.timestamp($0.createdAt, language: ui.language)
        }
        return [ui.localBackupRestoreMessage(snapshot: description), recoveryNotice].compactMap { $0 }.joined(separator: " ")
      case .importBackupFile(_, let fileName, _):
        return [ui.localBackupImportMessage(fileName: fileName), recoveryNotice].compactMap { $0 }.joined(separator: " ")
      case .resetSettings:
        return ui.resetSettingsConfirmationMessage
      case .useFolderBackup:
        return ui.folderSyncUseFolderConfirmationMessage
      case .keepLocalInFolder:
        return ui.folderSyncKeepLocalConfirmationMessage
      }
    }

    func confirmationLabel(using ui: UIStrings) -> String {
      switch self {
      case .restoreLocalBackup:
        return ui.localBackupRestore
      case .importBackupFile:
        return ui.localBackupImport
      case .resetSettings:
        return ui.resetSettings
      case .useFolderBackup:
        return ui.folderSyncUseFolder
      case .keepLocalInFolder:
        return ui.folderSyncKeepLocal
      }
    }

  }

  private enum PickerPurpose {
    case backup, syncFolder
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
  @State private var pickerPurpose = PickerPurpose.backup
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
              Button(ui.restoreOnlySettings) { store.restoreSettingsFromLatestBackup() }
                .disabled(!hasLocalBackups)
              Button(ui.resetSettings, role: .destructive) { confirmationAction = .resetSettings }
            } else {
              Label(ui.storageRecoveryMessage, systemImage: "exclamationmark.triangle")
            }
          }
        }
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

        visibleBlocksSection.disabled(store.needsStorageRecovery)
        annualWithdrawalSection.disabled(store.needsStorageRecovery)
        localBackupSection
        folderSyncSection

        Section {
          LabeledContent(ui.appVersion) {
            Text("\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—") (\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "—"))")
          }
        }
      }
      .disabled(fileJob != nil)
      .environment(\.editMode, .constant(.active))
      .navigationTitle(ui.settings)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button(ui.done) { dismiss() }
        }
      }
      .onAppear {
        store.setBackupMetadataVisible(true)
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
        allowedContentTypes: pickerPurpose == .syncFolder ? [.folder] : [.json],
        allowsMultipleSelection: false,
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
      LabeledContent(ui.localBackupLastBackup) {
        Text(store.lastLocalBackupAt.map {
          DisplayFormatter.timestamp($0, language: ui.language)
        } ?? ui.localBackupNoBackupYet)
      }
      Button(ui.localBackupCreate, systemImage: "externaldrive.badge.plus", action: store.createLocalBackup)
        .disabled(store.needsStorageRecovery)
      Button(ui.localBackupRestore, systemImage: "arrow.counterclockwise") {
        confirmationAction = .restoreLocalBackup(nil, revision: store.contentRevision)
      }
      .disabled(!hasLocalBackups)
      Button(ui.localBackupExport, systemImage: "square.and.arrow.up") { fileJob = .prepareExport }
        .disabled(store.needsStorageRecovery)
      Button(ui.localBackupImport, systemImage: "square.and.arrow.down") { showPicker(.backup) }
      if fileJob != nil { ProgressView() }
      if !store.localBackupSnapshots.isEmpty {
        DisclosureGroup(ui.localBackupHistory(store.localBackupSnapshots.count)) {
          ForEach(store.localBackupSnapshots) { snapshot in
            Button {
              confirmationAction = .restoreLocalBackup(snapshot, revision: store.contentRevision)
            } label: {
              VStack(alignment: .leading, spacing: 4) {
                Text(DisplayFormatter.timestamp(snapshot.createdAt, language: ui.language))
                Text(ui.localBackupSnapshotLabel(snapshot.label))
                  .font(.caption).foregroundStyle(.secondary)
              }
            }
          }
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

  private var folderSyncSection: some View {
    Section {
      if let folderName = store.selectedSyncFolderName {
        LabeledContent(ui.folderSyncFolder, value: folderName)
      } else {
        Text(ui.folderSyncChooseHint).foregroundStyle(.secondary)
      }
      if store.isFolderSyncing {
        HStack {
          Text(ui.folderSyncing)
          Spacer()
          ProgressView()
        }
      }
      if store.selectedSyncFolderName == nil {
        if let problem = store.folderSyncProblem {
          Label(problem, systemImage: "exclamationmark.triangle")
            .foregroundStyle(.secondary)
        }
        Button(ui.folderSyncChooseFolder, systemImage: "folder.badge.plus") {
          showPicker(.syncFolder)
        }
        .disabled(store.needsStorageRecovery)
      } else if let conflict = store.folderConflict {
        Label(ui.folderSyncConflict, systemImage: "exclamationmark.triangle")
        Button(ui.folderSyncUseFolder) { confirmationAction = .useFolderBackup(conflict) }
          .disabled(store.isFolderSyncing || store.needsStorageRecovery)
        Button(ui.folderSyncKeepLocal) { confirmationAction = .keepLocalInFolder(conflict) }
          .disabled(store.isFolderSyncing || store.needsStorageRecovery)
      } else if let problem = store.folderSyncProblem {
        Label(problem, systemImage: "exclamationmark.triangle")
          .foregroundStyle(.secondary)
      } else {
        LabeledContent(ui.folderSyncLastSync) {
          Text(store.lastFolderSyncAt.map {
            DisplayFormatter.timestamp($0, language: ui.language)
          } ?? ui.folderSyncNotSyncedYet)
        }
      }
      if store.selectedSyncFolderName != nil {
        Button(ui.folderSyncNow, systemImage: "arrow.triangle.2.circlepath") {
          Task { await store.retryFolderSync() }
        }
        .disabled(store.isFolderSyncing || store.hasFolderSyncConflict || store.needsStorageRecovery)
        Button(ui.folderSyncChangeFolder, systemImage: "folder") {
          showPicker(.syncFolder)
        }
        .disabled(store.needsStorageRecovery)
        Button(ui.folderSyncDisconnect, role: .destructive) {
          Task { await store.disconnectSyncFolder() }
        }
      }
    } header: {
      Text(ui.folderSync)
    } footer: {
      Text(ui.folderSyncSubtitle)
    }
  }

  private func performConfirmation(_ action: ConfirmationAction) {
    confirmationAction = nil
    switch action {
    case .restoreLocalBackup(let snapshot, let revision):
      store.restoreLocalBackup(snapshotID: snapshot?.id, expectedRevision: revision)
    case .importBackupFile(let backup, _, let revision):
      store.restoreImportedBackup(backup, expectedRevision: revision)
    case .resetSettings:
      store.resetUnreadableSettings()
    case let .useFolderBackup(conflict):
      Task { await store.useFolderBackup(confirmedConflict: conflict) }
    case let .keepLocalInFolder(conflict):
      Task { await store.keepLocalDataInFolder(confirmedConflict: conflict) }
    }
  }

  private var backupExportFileName: String {
    "Expenses-\(Self.fileNameDateFormatter.string(from: Date()))"
  }

  private func showPicker(_ purpose: PickerPurpose) {
    pickerPurpose = purpose
    isPickingFile = true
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

  private func handleFileSelection(_ result: Result<[URL], Error>) {
    switch result {
    case .success(let urls):
      guard let url = urls.first else { return }
      switch pickerPurpose {
      case .backup:
        fileJob = .readImport(url, revision: store.contentRevision)
      case .syncFolder:
        Task { await store.selectSyncFolder(url) }
      }
    case .failure(let error):
      guard !Self.isUserCancellation(error) else { return }
      store.alertState = AppAlertState(
        title: pickerPurpose == .backup ? ui.localBackupImportFailedTitle : ui.folderSync,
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
    formatter.dateFormat = "yyyy-MM-dd-HHmm"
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
