import SwiftUI

@main
struct ExpensesApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var store: BudgetStore

    init() {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            let processID = ProcessInfo.processInfo.processIdentifier
            let testRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("Expenses-TestHost-\(processID)", isDirectory: true)
            let defaults = UserDefaults(suiteName: "Expenses-TestHost-\(processID)") ?? .standard
            _store = StateObject(
                wrappedValue: BudgetStore(
                    persistence: BudgetPersistence(storageURL: testRoot.appendingPathComponent("budgets.json")),
                    localBackupService: LocalBackupService(directoryURL: testRoot.appendingPathComponent("Backups")),
                    userDefaults: defaults
                )
            )
        } else {
            _store = StateObject(wrappedValue: BudgetStore())
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
                .environment(\.locale, store.language.locale)
                .preferredColorScheme(store.preferredColorScheme)
                .task {
                    await store.handleAppActivation()
                }
                .onChange(of: scenePhase) { _, newPhase in
                    guard newPhase == .active else { return }

                    Task {
                        await store.handleAppActivation()
                    }
                }
        }
    }
}
