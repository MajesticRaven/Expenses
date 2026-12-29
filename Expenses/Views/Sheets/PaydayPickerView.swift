import SwiftUI

struct PaydayPickerView: View {
    let budgetID: BudgetID
    @EnvironmentObject private var store: BudgetStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var selectedDate = Date()
    @State private var originalDate: Date?
    @State private var didLoad = false
    @State private var editorCalendar = Calendar.current

    private var ui: UIStrings { UIStrings(language: store.language) }
    private var budget: BudgetModel { store.budget(for: budgetID) }
    private var canSave: Bool {
        guard didLoad, !store.needsStorageRecovery, let saveDate,
              saveDate >= Calendar.current.startOfDay(for: Date()) else { return false }
        guard let originalDate else { return true }
        return !editorCalendar.isDate(selectedDate, inSameDayAs: originalDate)
    }
    private var saveDate: Date? {
        BudgetCalendarDay.localDate(selectedDate, utcOffset: editorCalendar.timeZone.secondsFromGMT(for: selectedDate),
                                    in: .current)
    }
    private func checkOriginalDate() -> Bool {
        guard budget.paydayDate(in: editorCalendar) == originalDate else {
            store.alertState = ui.changedDataAlert
            return false
        }
        return true
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if dynamicTypeSize.isAccessibilitySize {
                        datePicker.datePickerStyle(.compact)
                    } else {
                        datePicker.datePickerStyle(.graphical)
                    }
                } footer: {
                    Text(ui.chooseNextIncomeDate)
                }
                if originalDate != nil {
                    Section {
                        Button(ui.clearDate, role: .destructive) {
                            Task {
                                if await store.edit({ checkOriginalDate() && store.clearPayday(for: budgetID) }) { dismiss() }
                            }
                        }
                        .disabled(store.needsStorageRecovery)
                    }
                }
            }
            .navigationTitle(ui.paydayPickerTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(ui.cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(ui.save) {
                        Task {
                            if let saveDate, await store.edit({
                                checkOriginalDate() && store.updatePayday(saveDate, for: budgetID)
                            }) { dismiss() }
                        }
                    }
                    .fontWeight(.semibold)
                    .disabled(!canSave)
                }
            }
            .onAppear {
                guard !didLoad else { return }
                let today = editorCalendar.startOfDay(for: Date())
                originalDate = budget.paydayDate(in: editorCalendar)
                selectedDate = max(originalDate ?? today, today)
                didLoad = true
            }
            .disabled(store.isSaving)
            .interactiveDismissDisabled(store.isSaving)
            .storeAlert(using: store)
        }
        .tint(Color.accentPurple)
    }

    private var datePicker: some View {
        DatePicker(ui.paydayDateTitle, selection: $selectedDate,
                   in: editorCalendar.startOfDay(for: Date())..., displayedComponents: .date)
            .environment(\.timeZone, editorCalendar.timeZone)
    }
}
