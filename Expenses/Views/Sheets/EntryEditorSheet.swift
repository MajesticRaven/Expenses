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
    @State private var didChooseTaxMode = false

    init(budgetID: BudgetID, section: BudgetSection, initialState: EntryEditorState,
         onAction: @escaping (Action) -> Void) {
        self.budgetID = budgetID
        self.section = section
        self.onAction = onAction
        isLegacySalary = budgetID == .poland && initialState.usesSalaryTax
        _state = State(initialValue: initialState)
        _didChooseTaxMode = State(initialValue: initialState.usesSalaryTax)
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
              gross > 0, percent >= 0, percent < 100 else { return nil }
        let previous = state.originalEntry?.currency == state.currency ? state.originalEntry : nil
        let details = SalaryTaxDetails.calculate(grossAmount: gross, taxPercent: percent, preserving: previous)
        guard details.netAmount.isFinite, details.netAmount > 0 else { return nil }
        return details
    }
    private func canSave(amount: Double?, salaryDetails: SalaryTaxDetails?) -> Bool {
        let name = state.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !store.needsStorageRecovery, !name.isEmpty,
              name.count <= BudgetContentLimits.maximumEntryNameLength,
              let amount else { return false }
        if state.usesSalaryTax { return salaryDetails != nil }
        let rounded = SalaryTaxDetails.roundedMoney(amount)
        return rounded.isFinite && rounded > 0
    }

    var body: some View {
        let amount = DisplayFormatter.parseEditingAmount(state.amount, language: state.language)
        let salaryDetails = salaryDetails(for: amount)
        let canSave = canSave(amount: amount, salaryDetails: salaryDetails)
        NavigationStack {
            Form {
                Section {
                    TextField(ui.namePlaceholder, text: $state.name)
                        .textInputAutocapitalization(.sentences)
                    if canChooseSalary {
                        Toggle(isCompanySalary ? ui.companySalary : ui.salaryTaxCalculation, isOn: Binding(
                            get: { state.usesSalaryTax },
                            set: { value in
                                state.usesSalaryTax = value
                                didChooseTaxMode = true
                            }
                        ))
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
                    if state.usesSalaryTax {
                        amountField(ui.taxPercent, text: $state.taxPercent)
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
            .onChange(of: state.name) { _, name in
                guard isCompanySalary, state.entryID == nil, !didChooseTaxMode else { return }
                state.usesSalaryTax = SalaryTaxPolicy.supportsTax(
                    budgetID: budgetID, sectionKind: section.kind, entryName: name)
            }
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
