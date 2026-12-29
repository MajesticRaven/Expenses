import SwiftUI

struct EntryEditorState: Identifiable {
  let id = UUID()
  let sectionID: UUID
  let originalEntry: BudgetEntry?
  var entryID: UUID? { originalEntry?.id }
  let allowedCurrencies: [CurrencyCode]
  let language: AppLanguage
  var name: String
  var amount: String
  var currency: CurrencyCode
  var taxPercent: String
  var usesSalaryTax: Bool

  var inputAmount: Double? {
    if let original = originalEntry, currency == original.currency {
      let value = original.grossAmount ?? original.amount
      if amount == DisplayFormatter.editingAmount(value, language: language) { return value }
    }
    return DisplayFormatter.parseEditingAmount(amount, language: language)
  }

  init(section: BudgetSection, entry: BudgetEntry? = nil, language: AppLanguage) {
    sectionID = section.id
    originalEntry = entry
    self.language = language
    allowedCurrencies = section.allowedCurrencies
    name = entry?.name ?? ""
    amount = entry.map { DisplayFormatter.editingAmount($0.grossAmount ?? $0.amount, language: language) } ?? ""
    currency = entry?.currency ?? section.allowedCurrencies.first ?? .pln
    taxPercent =
      entry?.taxPercent.map { DisplayFormatter.editingAmount($0, language: language) } ?? (entry == nil ? "" : "0")
    usesSalaryTax = entry?.usesSalaryTax ?? false
  }
}

struct EntryEditorCard: View {
    @EnvironmentObject private var store: BudgetStore

    enum Action {
        case dismiss
        case save(name: String, amount: Double, currency: CurrencyCode, taxDetails: SalaryTaxDetails?)
    }

    let budgetID: BudgetID
    let section: BudgetSection
    let onAction: (Action) -> Void
    private let isLegacySalary: Bool
    @State private var state: EntryEditorState

    init(budgetID: BudgetID, section: BudgetSection, initialState: EntryEditorState,
         onAction: @escaping (Action) -> Void) {
        self.budgetID = budgetID
        self.section = section
        self.onAction = onAction
        isLegacySalary = budgetID == .poland && initialState.usesSalaryTax
        _state = State(initialValue: initialState)
    }

    private var ui: UIStrings { UIStrings(language: store.language) }
    private var isCompanySalary: Bool { budgetID == .business && section.kind == .expense }
    private var canChooseSalary: Bool {
        isCompanySalary || isLegacySalary
    }
    private func salaryDetails(for gross: Double?) -> SalaryTaxDetails? {
        guard state.usesSalaryTax,
              let gross,
              let percent = DisplayFormatter.parseEditingAmount(state.taxPercent, language: state.language),
              gross > 0, percent >= 0, percent < 100, percent == SalaryTaxDetails.roundedMoney(percent) else { return nil }
        let previous = state.originalEntry?.currency == state.currency ? state.originalEntry : nil
        let details = SalaryTaxDetails.calculate(grossAmount: gross, taxPercent: percent, preserving: previous)
        guard details.netAmount.isFinite, details.netAmount > 0 else { return nil }
        return details
    }
    private func canSave(amount: Double?, salaryDetails: SalaryTaxDetails?) -> Bool {
        let name = state.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard store.canEdit, !name.isEmpty,
              name.count <= BudgetContentLimits.maximumEntryNameLength,
              let amount else { return false }
        if state.usesSalaryTax { return salaryDetails != nil }
        let rounded = SalaryTaxDetails.roundedMoney(amount)
        return rounded.isFinite && rounded > 0
    }

    var body: some View {
        let amount = state.inputAmount
        let salaryDetails = salaryDetails(for: amount)
        let canSave = canSave(amount: amount, salaryDetails: salaryDetails)
        NavigationStack {
            Form {
                Section {
                    TextField(ui.namePlaceholder, text: $state.name)
                        .textInputAutocapitalization(.sentences)
                    let count = state.name.trimmingCharacters(in: .whitespacesAndNewlines).count
                    Text("\(count) / \(BudgetContentLimits.maximumEntryNameLength)")
                        .font(.caption).foregroundStyle(count > BudgetContentLimits.maximumEntryNameLength ? Color.danger : .secondary)
                    if count == 0 { Text(ui.text("nameRequired")).font(.footnote) }
                    if count > BudgetContentLimits.maximumEntryNameLength {
                        Text(ui.text("entryNameTooLongMessage", String(BudgetContentLimits.maximumEntryNameLength)))
                            .font(.footnote)
                    }
                    if canChooseSalary {
                        Toggle(isCompanySalary ? ui.companySalary : ui.salaryTaxCalculation, isOn: $state.usesSalaryTax)
                            .accessibilityIdentifier("entry.salary")
                        if !state.usesSalaryTax && SalaryTaxPolicy.supportsTax(
                            budgetID: budgetID, sectionKind: section.kind, entryName: state.name
                        ) {
                            Button(ui.text("salarySuggestion")) { state.usesSalaryTax = true }
                        }
                    }
                    Picker(ui.currency, selection: $state.currency) {
                        ForEach(state.allowedCurrencies) { currency in
                            Text(currency.rawValue).tag(currency)
                        }
                    }
                } header: {
                    Text(ui.displayTitle(for: section, in: budgetID))
                }

                Section {
                    amountField(state.usesSalaryTax ? ui.grossSalary : ui.amount, text: $state.amount)
                    if amount == nil {
                        Text(ui.text("amountMaximum")).font(.footnote)
                    } else if let amount, SalaryTaxDetails.roundedMoney(amount) <= 0 {
                        Text(ui.text("nonPositiveAmountMessage")).font(.footnote)
                    }
                    if state.usesSalaryTax {
                        amountField(ui.taxPercent, text: $state.taxPercent)
                        if let rate = DisplayFormatter.parseEditingAmount(state.taxPercent, language: state.language),
                           rate >= 0, rate < 100, SalaryTaxDetails.roundedMoney(rate) == rate {
                            if let amount, amount > 0, salaryDetails == nil {
                                Text(ui.text("zeroNet")).foregroundStyle(Color.danger)
                            }
                        } else {
                            Text(ui.text("taxPrecision")).font(.footnote)
                        }
                        if state.originalEntry?.hasLegacyRounding == true {
                            Text(ui.text("legacyRounding")).font(.footnote)
                        }
                    }
                } footer: {
                    if state.usesSalaryTax { Text(ui.salaryCalculationHint) }
                }

                if state.usesSalaryTax {
                    Section {
                        SalaryBreakdown(
                            net: salaryDetails?.netAmount,
                            tax: salaryDetails?.taxAmount,
                            gross: salaryDetails?.grossAmount,
                            currency: state.currency,
                            language: store.language,
                            isCompanyExpense: isCompanySalary
                        )
                        .padding(.vertical, 8)
                    } header: {
                        Text(isCompanySalary ? ui.salaryCompanyTotal : ui.salary)
                    } footer: {
                        Text(isCompanySalary ? ui.salarySyncHint : ui.moveSalaryHint)
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(state.entryID == nil
                ? (section.kind == .income ? ui.newIncome : ui.newExpense) : ui.edit)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(ui.cancel) { onAction(.dismiss) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(ui.save) {
                        guard canSave, let amount else { return }
                        onAction(.save(name: state.name, amount: amount, currency: state.currency,
                                       taxDetails: salaryDetails))
                    }
                    .fontWeight(.semibold)
                    .disabled(!canSave)
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button(ui.done) { UIApplication.dismissKeyboard() }
                }
            }
            .disabled(store.isSaving)
            .interactiveDismissDisabled(store.isSaving)
            .storeAlert(using: store)
        }
        .tint(Color.accentPurple)
    }

    private func amountField(_ title: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.subheadline).foregroundStyle(.secondary)
            TextField("0", text: text)
                .keyboardType(.decimalPad)
                .font(.title2.weight(.semibold))
                .monospacedDigit()
                .accessibilityLabel(title)
            if DisplayFormatter.hasAmbiguousEditingComma(text.wrappedValue, language: state.language) {
                Text(ui.ambiguousAmountHint).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 6)
    }
}
