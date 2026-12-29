import SwiftUI

@main
struct ExpensesApp: App {
    @State private var store: BudgetStore?
    @State private var loading = false
    @State private var launchError: String?

    var body: some Scene {
        WindowGroup {
            if let store {
                LoadedContent(store: store)
            } else if let launchError {
                Text(launchError)
            } else {
                ProgressView().task {
                    guard !loading else { return }
                    loading = true
                    do { store = try await openStore() }
                    catch { launchError = error.localizedDescription }
                }
            }
        }
    }

    private func openStore() async throws -> BudgetStore {
        let process = ProcessInfo.processInfo
        #if DEBUG
        if process.arguments.contains("-ExpensesUITest") { return try await openTestStore() }
        #endif
        if process.environment["XCTestConfigurationFilePath"] != nil {
            let name = "Expenses-TestHost-\(process.processIdentifier)"
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
            guard let defaults = UserDefaults(suiteName: name) else { throw CocoaError(.fileWriteUnknown) }
            return await BudgetStore.open(
                persistence: BudgetPersistence(storageURL: root.appendingPathComponent("budgets.json")),
                localBackupService: LocalBackupService(directoryURL: root.appendingPathComponent("Backups")),
                userDefaults: defaults
            )
        }
        return await BudgetStore.open()
    }

    #if DEBUG
    // UI tests supply small synthetic envelopes. Never read or write the app's real files or defaults.
    private func openTestStore() async throws -> BudgetStore {
        let name = "Expenses-UI-" + UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        guard let defaults = UserDefaults(suiteName: name) else { throw CocoaError(.fileWriteUnknown) }
        let storage = BudgetPersistence(storageURL: root.appendingPathComponent("budgets.json"))
        let backups = LocalBackupService(directoryURL: root.appendingPathComponent("Backups"))
        let environment = ProcessInfo.processInfo.environment
        if let json = environment["EXPENSES_TEST_LOCAL"] {
            let local = try backups.importedEnvelope(from: Data(json.utf8))
            try backups.saveAutomaticBackup(local)
            if environment["EXPENSES_TEST_MISSING"] != "ledger" { try storage.saveBudgets(local.budgets) }
            if environment["EXPENSES_TEST_MISSING"] != "settings" {
                defaults.set(try JSONEncoder().encode(local.settings), forKey: "appSettings")
            }
            defaults.set(4, forKey: "storageVersion")
            defaults.set(local.selectedBudgetID.rawValue, forKey: "selectedBudgetID")
            defaults.set(local.settings.language.rawValue, forKey: "preferredLanguage")
        }
        return await BudgetStore.open(persistence: storage, localBackupService: backups, userDefaults: defaults)
    }
    #endif
}

private struct LoadedContent: View {
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var store: BudgetStore

    var body: some View {
        ContentView()
            .environmentObject(store)
            .environment(\.locale, store.language.locale)
            .preferredColorScheme(store.preferredColorScheme)
            .task { await store.handleAppActivation() }
            .onChange(of: scenePhase) { _, phase in
                switch phase {
                case .active: Task { await store.handleAppActivation() }
                case .background: Task { await store.flushPendingBackup() }
                default: break
                }
            }
    }
}
