import SwiftUI

struct AnnualWithdrawalEditorView: View {
    @EnvironmentObject private var store: BudgetStore
    @Environment(\.dismiss) private var dismiss
    @State private var withdrawn = ""
    @State private var limit = ""
    @State private var updatedAt: Date?
    @State private var original: AnnualWithdrawal?
    @State private var inputLanguage: AppLanguage = .defaultLanguage
    @State private var editorCalendar = Calendar.current

    private var ui: UIStrings { UIStrings(language: store.language) }
    private var withdrawal: AnnualWithdrawal? {
        guard let total = DisplayFormatter.parseEditingAmount(withdrawn, language: inputLanguage),
              let annualLimit = DisplayFormatter.parseEditingAmount(limit, language: inputLanguage) else { return nil }
        let offset = updatedAt.map { editorCalendar.timeZone.secondsFromGMT(for: $0) }
        let value = AnnualWithdrawal(limit: annualLimit, withdrawn: total, updatedAt: updatedAt,
                                     updatedAtUTCOffset: offset)
        guard value.isValid,
              SalaryTaxDetails.roundedMoney(annualLimit) == annualLimit,
              SalaryTaxDetails.roundedMoney(total) == total else { return nil }
        return value
    }

    var body: some View {
        let withdrawal = withdrawal
        Form {
            Section {
                amountField(ui.annualWithdrawalTotal, text: $withdrawn)
            } footer: {
                Text(ui.annualWithdrawalHint)
            }
            Section {
                if let updatedAt {
                    DatePicker(ui.annualWithdrawalUpdatedAt, selection: Binding(
                        get: { self.updatedAt ?? updatedAt },
                        set: { self.updatedAt = editorCalendar.startOfDay(for: $0) }
                    ), in: ...Date(), displayedComponents: .date)
                    .environment(\.timeZone, editorCalendar.timeZone)
                    Button(ui.clearDate, role: .destructive) { self.updatedAt = nil }
                } else {
                    Button(ui.annualWithdrawalSetUpdatedAt) {
                        updatedAt = editorCalendar.startOfDay(for: Date())
                    }
                }
            } footer: {
                Text(ui.annualWithdrawalDateHint)
            }
            Section {
                amountField(ui.annualWithdrawalLimit, text: $limit)
            } footer: {
                Text(ui.annualWithdrawalLimitHint)
            }
            if let withdrawal {
                Section {
                    AnnualWithdrawalCard(withdrawal: withdrawal, language: ui.language)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }
            } else {
                Section {
                    Text(ui.annualWithdrawalInvalid + " " + ui.text("amountMaximum")).font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(ui.annualWithdrawalTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(ui.cancel) { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(ui.save) {
                    guard let withdrawal else { return }
                    guard store.settings.annualWithdrawal == original else {
                        store.alertState = ui.changedDataAlert
                        return
                    }
                    if store.updateAnnualWithdrawal(withdrawal) { dismiss() }
                }
                .fontWeight(.semibold)
                .disabled(withdrawal == nil || !store.canEdit)
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button(ui.done) { UIApplication.dismissKeyboard() }
            }
        }
        .onAppear {
            guard original == nil else { return }
            let saved = store.settings.annualWithdrawal
            original = saved
            inputLanguage = ui.language
            withdrawn = DisplayFormatter.editingAmount(saved.withdrawn, language: inputLanguage)
            limit = DisplayFormatter.editingAmount(saved.limit, language: inputLanguage)
            updatedAt = saved.updateDate(in: editorCalendar)
        }
        .tint(Color.accentPurple)
    }

    private func amountField(_ title: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title + " · PLN").font(.subheadline).foregroundStyle(.secondary)
            TextField("0", text: text)
                .keyboardType(.decimalPad)
                .font(.title2.weight(.semibold)).monospacedDigit()
                .accessibilityLabel(title + " · PLN")
            if DisplayFormatter.hasAmbiguousEditingComma(text.wrappedValue, language: inputLanguage) {
                Text(ui.ambiguousAmountHint).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 6)
    }
}
