import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var store: BudgetStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var isShowingSettings = false

    var body: some View {
        TabView(selection: Binding(
            get: { store.selectedBudgetID },
            set: { store.selectBudget($0) }
        )) {
            ForEach(store.orderedBudgetIDs) { budgetID in
                NavigationStack {
                    BudgetScreen(budgetID: budgetID, isShowingSettings: isShowingSettings,
                                 onOpenSettings: { isShowingSettings = true })
                }
                .tabItem {
                    Label(
                        UIStrings(language: store.language).budgetTabTitle(for: budgetID),
                        systemImage: budgetID.iconName
                    )
                }
                .tag(budgetID)
            }
        }
        .disabled(store.isSaving)
        .overlay { if store.isSaving { ProgressView().padding().background(.regularMaterial, in: Capsule()) } }
        .tint(Color.accentPurple)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
            store.objectWillChange.send()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { store.objectWillChange.send() }
        }
        .sheet(isPresented: $isShowingSettings) {
            SettingsView(initialBudgetID: store.selectedBudgetID)
                .presentationDragIndicator(.visible)
        }
    }
}
