import SwiftUI

extension View {
    func storeAlert(using store: BudgetStore, isEnabled: Bool = true) -> some View {
        let ui = UIStrings(language: store.language)
        let alert = store.alertState

        return self.alert(
            alert?.title ?? ui.alertErrorTitle,
            isPresented: Binding(
                get: { isEnabled && store.alertState != nil },
                set: { isPresented in
                    if isEnabled, !isPresented, let alert, store.alertState?.id == alert.id {
                        store.alertState = nil
                    }
                }
            )
        ) {
            Button(ui.ok, role: .cancel) { }
        } message: {
            Text(alert?.message ?? "")
        }
    }
}
