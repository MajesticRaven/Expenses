import SwiftUI

struct BudgetScreen: View {
    private enum ActiveSheet: String, Identifiable {
        case categoryManager, paydayPicker, annualWithdrawal
        var id: String { rawValue }
    }

    private struct EntryEditorPresentation: Identifiable {
        let budgetID: BudgetID
        let section: BudgetSection
        let state: EntryEditorState
        var id: UUID { state.id }
    }

    private struct EntryDeletion {
        let entry: BudgetEntry
        let sectionID: UUID
    }

    let budgetID: BudgetID
    let isShowingSettings: Bool
    let onOpenSettings: () -> Void
    @EnvironmentObject private var store: BudgetStore
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var editorPresentation: EntryEditorPresentation?
    @State private var activeSheet: ActiveSheet?
    @State private var pendingEntryDeletion: EntryDeletion?
    @State private var movedSalaryID: UUID?
    @State private var isShowingSearch = false
    @State private var searchSelection: EntryEditorPresentation?

    private var ui: UIStrings { UIStrings(language: store.language) }
    private var budget: BudgetModel { store.budget(for: budgetID) }
    private var appliedExchangePanel: ExchangePanel? {
        budget.exchangePanel.map { store.appliedExchangePanel(for: $0) }
    }
    private var visibleSections: [BudgetSection] {
        let sections = budget.sections.filter { !store.isSectionHidden($0.id, in: budgetID) }
        if budgetID == .business {
            return sections.filter { $0.kind == .expense } + sections.filter { $0.kind == .income }
        }
        return sections
    }

    var body: some View {
        List {
            if store.needsStorageRecovery {
                Section {
                    WarningCard(message: store.needsSettingsRecovery ? ui.text("unknownWithdrawal") : ui.text("unknownData"))
                    Text(store.needsSettingsRecovery ? ui.settingsRecoveryMessage : ui.storageRecoveryMessage)
                    Button(ui.settings, action: onOpenSettings).accessibilityIdentifier("recovery.settings")
                    Button(ui.text("retry")) { Task { await store.handleAppActivation() } }
                }
            }
            if !store.needsStorageRecovery || store.needsSettingsRecovery {
                if !store.needsStorageRecovery {
                    Section {
                        overview(store.metrics(for: budgetID))
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                    }
                }
                accountSections.disabled(!store.canEdit)
                if let panel = appliedExchangePanel, !store.isSystemBlockHidden(.exchangeRates, in: budgetID) {
                    exchangeSection(panel)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Color.appBackground)
        .navigationTitle(ui.budgetTabTitle(for: budgetID))
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(ui.search, systemImage: "magnifyingglass") { isShowingSearch = true }
                    .disabled(!store.canEdit)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button(ui.categories, systemImage: "square.stack.3d.up") { activeSheet = .categoryManager }
                        .disabled(!store.canEdit)
                    Button(ui.settings, systemImage: "gearshape", action: onOpenSettings)
                } label: {
                    Image(systemName: "ellipsis")
                }
                .accessibilityLabel(ui.settings + ", " + ui.categories)
                .accessibilityIdentifier("dashboard.menu")
            }
        }
        .refreshable { await store.refreshRates(for: budgetID) }
        .confirmationDialog(ui.moveSalary, isPresented: Binding(
            get: { movedSalaryID != nil },
            set: { if !$0 { movedSalaryID = nil } }
        ), titleVisibility: .visible, presenting: movedSalaryID) { id in
            if let section = store.budget(for: .business).sections.first(where: { $0.items.contains { $0.id == id } }),
               let salary = section.items.first(where: { $0.id == id }) {
                Button(ui.text("movedTo", ui.displayTitle(for: section, in: .business))) {
                    presentEditor(section: section, entry: salary, in: .business)
                }
            }
            Button(ui.done, role: .cancel) { movedSalaryID = nil }
        }
        .sheet(isPresented: $isShowingSearch, onDismiss: {
            editorPresentation = searchSelection
            searchSelection = nil
        }) {
            BudgetSearchView(budgetID: budgetID) { sourceBudgetID, section, entry in
                searchSelection = EntryEditorPresentation(
                    budgetID: sourceBudgetID, section: section,
                    state: EntryEditorState(section: section, entry: entry, language: ui.language)
                )
                isShowingSearch = false
            }
        }
        .sheet(item: $editorPresentation) { presentation in
            EntryEditorCard(budgetID: presentation.budgetID, section: presentation.section,
                            initialState: presentation.state) { action in
                switch action {
                case .dismiss:
                    editorPresentation = nil
                case let .save(name, amount, currency, taxDetails):
                    Task {
                        if await store.edit({
                            store.upsertEntry(budgetID: presentation.budgetID, sectionID: presentation.section.id,
                                              entryID: presentation.state.entryID, name: name, amount: amount,
                                              currency: currency, taxDetails: taxDetails,
                                              expectedEntry: presentation.state.originalEntry)
                        }) { editorPresentation = nil }
                    }
                }
            }
            .presentationDragIndicator(.visible)
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .categoryManager:
                CategoryManagerView(budgetID: budgetID)
                    .presentationDragIndicator(.visible)
            case .paydayPicker:
                PaydayPickerView(budgetID: budgetID)
                    .presentationDragIndicator(.visible)
            case .annualWithdrawal:
                NavigationStack {
                    AnnualWithdrawalEditorView()
                }
                .storeAlert(using: store)
                .presentationDragIndicator(.visible)
            }
        }
        .confirmationDialog(ui.deleteEntryConfirmationTitle, isPresented: Binding(
            get: { pendingEntryDeletion != nil },
            set: { if !$0 { pendingEntryDeletion = nil } }
        ), titleVisibility: .visible, presenting: pendingEntryDeletion) { deletion in
            Button(ui.delete, role: .destructive) {
                Task {
                    await store.edit {
                        store.deleteEntry(deletion.entry.id, from: deletion.sectionID, in: budgetID,
                                          expectedEntry: deletion.entry)
                    }
                }
                pendingEntryDeletion = nil
            }
            Button(ui.cancel, role: .cancel) { pendingEntryDeletion = nil }
        } message: { deletion in
            Text(ui.deleteEntryConfirmationMessage(name: deletion.entry.name)
                 + ui.linkedDeletion([deletion.entry], in: budgetID))
        }
        .storeAlert(using: store, isEnabled: store.selectedBudgetID == budgetID
                    && editorPresentation == nil && activeSheet == nil && pendingEntryDeletion == nil
                    && !isShowingSettings && !isShowingSearch)
    }

    @ViewBuilder private var accountSections: some View {
        let salaries = budgetID == .poland ? store.businessSalaries : []
        if !salaries.isEmpty {
            Section {
                ForEach(salaries) { entry in
                    linkedSalary(entry)
                }
            } header: {
                Label(ui.companySalary, systemImage: "link")
            } footer: {
                Text(ui.salaryLinkedHint)
            }
        }

        ForEach(visibleSections) { section in
            Section {
                ForEach(section.items) { entry in
                    entryRow(entry, section: section)
                        .swipeActions {
                            Button(ui.delete, role: .destructive) {
                                pendingEntryDeletion = EntryDeletion(
                                    entry: entry,
                                    sectionID: section.id
                                )
                            }
                        }
                }
                if section.items.isEmpty {
                    Text(emptySectionTitle(section, hasLinkedSalaries: !salaries.isEmpty))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 6)
                }
                Button {
                    presentEditor(section: section, in: budgetID)
                } label: {
                    Label(ui.add, systemImage: "plus.circle.fill")
                        .frame(minHeight: 32)
                }
                .buttonStyle(.borderless)
                .disabled(store.needsStorageRecovery)
                if budgetID == .business && section.kind == .expense {
                    Button {
                        presentEditor(section: section, in: budgetID, salary: true)
                    } label: {
                        Label(ui.addSalary, systemImage: "person.crop.circle.badge.plus")
                            .frame(minHeight: 32)
                    }
                    .buttonStyle(.borderless)
                    .disabled(store.needsStorageRecovery)
                }
            } header: {
                Text(ui.displayTitle(for: section, in: budgetID))
            }
        }
    }

    private func overview(_ metrics: BudgetMetrics) -> some View {
        let upcomingPayday = store.upcomingPayday(for: budget)
        return VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Text(metrics.hasMissingExchangeRates ? ui.text("preliminary") : ui.availableBalance)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                AdaptiveAmount(money(metrics.remainder))
                    .font(.system(.largeTitle, design: .rounded, weight: .bold))
                    .foregroundStyle(metrics.remainder < 0 ? Color.danger : Color.primaryText)
                    .monospacedDigit()
            }
            .padding(.top, 16)
            .accessibilityElement(children: .combine)

            if store.settings.hiddenSectionIDsByBudget[budgetID.rawValue]?.isEmpty == false {
                Button(ui.text("hiddenIncluded"), systemImage: "eye.slash", action: onOpenSettings)
                    .buttonStyle(.borderless)
            }
            rateDetails(metrics)
            let columns = dynamicTypeSize.isAccessibilitySize
                ? [GridItem(.flexible())] : [GridItem(.adaptive(minimum: 145), spacing: 12)]
            LazyVGrid(columns: columns, spacing: 12) {
                summaryMetric(ui.plannedIncome, value: metrics.totalIncome, icon: "arrow.down.left", color: .highlightCyan)
                summaryMetric(ui.plannedExpenses, value: metrics.totalExpenses, icon: "arrow.up.right", color: .primaryText)
            }

            if budgetID == .business {
                Button { activeSheet = .annualWithdrawal } label: {
                    AnnualWithdrawalCard(withdrawal: store.settings.annualWithdrawal,
                                         language: ui.language)
                }
                .buttonStyle(.plain)
                .accessibilityHint(ui.annualWithdrawalEdit)
                .disabled(store.needsStorageRecovery)
            }

            if budget.summaryMode == .dailyAllowance,
               upcomingPayday != nil || !store.isSystemBlockHidden(.payday, in: budgetID) {
                VStack(alignment: .leading, spacing: 12) {
                    if upcomingPayday != nil && !metrics.hasMissingExchangeRates {
                        let layout = dynamicTypeSize.isAccessibilitySize
                            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                            : AnyLayout(HStackLayout(spacing: 8))
                        layout {
                            Label(ui.dailyAllowanceTitle, systemImage: "sun.max")
                                .font(.subheadline)
                            if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 8) }
                            AdaptiveAmount(money(metrics.primaryValue))
                                .font(.headline).monospacedDigit()
                        }
                        .foregroundStyle(metrics.primaryValue < 0 ? Color.danger : Color.highlightCyan)
                    }
                    if !store.isSystemBlockHidden(.payday, in: budgetID) {
                        if upcomingPayday != nil { Divider() }
                        Button { activeSheet = .paydayPicker } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "calendar").foregroundStyle(Color.accentPurple)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(upcomingPayday == nil ? ui.chooseIncomeDatePlaceholder
                                         : DisplayFormatter.date(upcomingPayday, language: store.language))
                                        .font(.subheadline.weight(.medium)).foregroundStyle(Color.primaryText)
                                    Text(upcomingPayday == nil ? ui.dailyNeedsDate
                                         : "\(ui.daysUntilIncome): \(metrics.daysUntilPayday)")
                                        .font(.caption).foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(store.needsStorageRecovery)
                    }
                }
                .padding(16)
                .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: 20))
            }
        }
        .padding(.bottom, 4)
    }

    @ViewBuilder private func rateDetails(_ metrics: BudgetMetrics) -> some View {
        if metrics.hasMissingExchangeRates {
            DisclosureGroup(ui.missingExchangeRatesWarning(excludedEntryCount: metrics.excludedEntryCount)) {
                ForEach(SectionKind.allCases) { kind in
                    if let totals = metrics.excluded[kind] {
                        Text(ui.sectionKindLabel(kind) + " · " + ui.currencyTotals(totals))
                    }
                }
            }
        }
        if metrics.usesExchangeRates {
            Text(metrics.oldestRateDate.map { ui.text("oldestRate", DisplayFormatter.timestamp($0, language: ui.language)) }
                 ?? ui.rateDateUnknown)
                .font(.footnote).foregroundStyle(.secondary)
        }
        let failed = store.feedProgress.filter { !$0.value }.keys.map(\.rawValue).sorted()
        if !failed.isEmpty {
            Text(ui.text("failedFeeds", failed.joined(separator: ", "))).font(.footnote)
        }
        if !store.pendingFeeds.isEmpty {
            let ready = store.feedProgress.filter { $0.value && !store.pendingFeeds.contains($0.key) }
            if !ready.isEmpty {
                Text(ui.text("rateReady", ready.keys.map(\.rawValue).sorted().joined(separator: ", ")))
            }
            ProgressView(ui.text("rateProgress", store.pendingFeeds.map(\.rawValue).sorted().joined(separator: ", ")))
        } else if metrics.hasMissingExchangeRates || metrics.usesExchangeRates || !failed.isEmpty {
            Button(ui.refresh, systemImage: "arrow.clockwise") { Task { await store.refreshAllRates() } }
                .buttonStyle(.borderless).disabled(!store.canEdit)
        }
    }

    private func summaryMetric(_ title: String, value: Double, icon: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: icon)
                .font(.caption.weight(.medium)).foregroundStyle(.secondary)
            AdaptiveAmount(money(value))
                .font(.system(.title3, design: .rounded, weight: .semibold))
                .foregroundStyle(color).monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: 20))
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func entryRow(_ entry: BudgetEntry, section: BudgetSection) -> some View {
        if budgetID == .business && section.kind == .expense && entry.usesSalaryTax {
            VStack(alignment: .leading, spacing: 16) {
                Button { presentEditor(section: section, entry: entry, in: budgetID) } label: {
                    HStack {
                        Label(entry.name, systemImage: "person.crop.circle.fill")
                            .font(.headline).foregroundStyle(Color.primaryText)
                        Spacer()
                        Image(systemName: "pencil").foregroundStyle(Color.accentPurple)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                SalaryBreakdown(net: entry.amount, tax: entry.taxAmount, gross: entry.grossAmount,
                                currency: entry.currency, language: store.language)
                if entry.hasLegacyRounding { Text(ui.text("legacyRounding")).font(.footnote) }
                Label(ui.salarySyncHint, systemImage: "link")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 6)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Button { presentEditor(section: section, entry: entry, in: budgetID) } label: {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) {
                            entryName(entry, section: section)
                            Spacer(minLength: 12)
                            entryAmount(entry, kind: section.kind)
                        }
                        VStack(alignment: .leading, spacing: 10) {
                            entryName(entry, section: section)
                            entryAmount(entry, kind: section.kind)
                        }
                    }
                    .frame(minHeight: 52)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if budgetID == .poland && section.kind == .income && entry.usesSalaryTax {
                    if entry.hasLegacyRounding { Text(ui.text("legacyRounding")).font(.footnote) }
                    Button(ui.moveSalary, systemImage: "arrow.right.circle") {
                        Task {
                            if await store.edit({
                                guard store.budget(for: .poland).sections.first(where: { $0.id == section.id })?
                                    .items.contains(entry) == true else {
                                    store.alertState = ui.changedDataAlert
                                    return false
                                }
                                return store.moveSalaryToBusiness(entryID: entry.id, sectionID: section.id)
                            }) { movedSalaryID = entry.id }
                        }
                    }
                    .buttonStyle(.borderless)
                    .font(.subheadline)
                    .padding(.bottom, 8)
                }
            }
        }
    }

    private func entryName(_ entry: BudgetEntry, section: BudgetSection) -> some View {
        Label {
            Text(entry.name).foregroundStyle(Color.primaryText)
        } icon: {
            Image(systemName: section.icon)
                .foregroundStyle(section.kind == .income ? Color.highlightCyan : Color.accentPurple)
        }
    }

    private func entryAmount(_ entry: BudgetEntry, kind: SectionKind) -> some View {
        AdaptiveAmount(DisplayFormatter.amountWithCurrency(entry.amount, currency: entry.currency,
                                                language: store.language))
            .font(.body.weight(.semibold)).monospacedDigit()
            .foregroundStyle(kind == .income ? Color.highlightCyan : Color.primaryText)
    }

    private func linkedSalary(_ entry: BudgetEntry) -> some View {
        Button {
            if let section = store.budget(for: .business).sections.first(where: {
                $0.kind == .expense && $0.items.contains(where: { $0.id == entry.id })
            }) {
                presentEditor(section: section, entry: entry, in: .business)
            }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(entry.name).font(.headline).foregroundStyle(Color.primaryText)
                    Spacer()
                    Image(systemName: "arrow.up.right").font(.caption.weight(.semibold))
                }
                Text(ui.salaryIncoming).font(.subheadline).foregroundStyle(.secondary)
                AdaptiveAmount(DisplayFormatter.amountWithCurrency(entry.amount, currency: entry.currency,
                                                        language: store.language))
                    .font(.system(.title, design: .rounded, weight: .semibold))
                    .foregroundStyle(Color.highlightCyan).monospacedDigit()
            }
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(ui.edit + " · sp. z o.o.")
    }

    private func exchangeSection(_ panel: ExchangePanel) -> some View {
        let mixedDates = panel.hasMixedQuoteDates
        return Section {
            ForEach(panel.quotes) { quote in
                LabeledContent(ui.rateTitle(for: quote)) {
                    VStack(alignment: .trailing) {
                        Text(DisplayFormatter.rate(quote.value, digits: 4,
                                                   language: ui.language)).monospacedDigit()
                        if mixedDates {
                            Text(quote.fetchedAt.map { DisplayFormatter.timestamp($0, language: ui.language) }
                                 ?? ui.rateDateUnknown)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Button {
                Task { await store.refreshRates(for: budgetID) }
            } label: {
                HStack {
                    Label(ui.refresh, systemImage: "arrow.clockwise")
                    Spacer()
                    if store.isRefreshing(budgetID) { ProgressView() }
                }
            }
            .disabled(store.isRefreshing(budgetID) || store.needsStorageRecovery)
        } header: {
            Text(ui.exchangePanelTitle(for: panel.provider))
        } footer: {
            if !mixedDates, let date = panel.updatedAt {
                Text(ui.text("rateUpdatedAt", DisplayFormatter.timestamp(date, language: ui.language)))
            } else if !mixedDates { Text(ui.ratesAutoSubtitle) }
        }
    }

    private func presentEditor(section: BudgetSection, entry: BudgetEntry? = nil,
                               in budgetID: BudgetID, salary: Bool = false) {
        var state = EntryEditorState(section: section, entry: entry, language: ui.language)
        let baseCurrency = store.budget(for: budgetID).baseCurrency
        if entry == nil && section.allowedCurrencies.contains(baseCurrency) {
            state.currency = baseCurrency
        }
        if salary {
            state.name = ui.salary
            state.usesSalaryTax = true
        }
        editorPresentation = EntryEditorPresentation(budgetID: budgetID, section: section, state: state)
    }

    private func emptySectionTitle(_ section: BudgetSection, hasLinkedSalaries: Bool) -> String {
        if section.kind == .expense { return ui.emptyExpenseSection }
        if hasLinkedSalaries { return ui.noOtherIncome }
        return ui.emptyIncomeSection
    }

    private func money(_ value: Double) -> String {
        DisplayFormatter.amountWithCurrency(value, currency: budget.baseCurrency, language: store.language)
    }

}

struct BudgetSearchRequest: Equatable, Sendable {
    struct Match: Identifiable, Sendable {
        let budgetID: BudgetID
        let section: BudgetSection
        let title: String
        let entry: BudgetEntry
        var id: UUID { entry.id }
    }

    let query: String
    let language: AppLanguage
    let budget: BudgetModel
    let company: BudgetModel?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.query == rhs.query && lhs.language == rhs.language && lhs.budget.id == rhs.budget.id
            && lhs.budget.sections == rhs.budget.sections
            && (lhs.company?.sections == rhs.company?.sections || lhs.linkedSections == rhs.linkedSections)
    }

    private var linkedSections: [BudgetSection] {
        (company?.sections ?? []).compactMap { section in
            guard section.kind == .expense else { return nil }
            var linked = section
            linked.items = section.items.filter(\.usesSalaryTax)
            return linked.items.isEmpty ? nil : linked
        }
    }

    nonisolated func debouncedMatches() async -> [Match] {
        guard !query.isEmpty else { return [] }
        do { try await Task.sleep(for: .milliseconds(160)) } catch { return [] }
        return await matches()
    }

    nonisolated func matches() async -> [Match] {
        guard !query.isEmpty else { return [] }
        let ui = UIStrings(language: language)
        let currencies = Set(CurrencyCode.allCases.filter {
            $0.rawValue.localizedStandardContains(query) || $0.symbol.localizedStandardContains(query)
        })
        var matches: [Match] = []
        for source in [budget, company].compactMap({ $0 }) {
            let linked = source.id != budget.id
            for section in source.sections where !linked || section.kind == .expense {
                let title = ui.displayTitle(for: section, in: source.id)
                let matchesCategory = title.localizedStandardContains(query)
                    || (title != section.title && section.title.localizedStandardContains(query))
                    || (linked && ui.companySalary.localizedStandardContains(query))
                for entry in section.items {
                    if Task.isCancelled { return [] }
                    guard !linked || entry.usesSalaryTax else { continue }
                    if matchesCategory || currencies.contains(entry.currency) || entry.name.localizedStandardContains(query) {
                        matches.append(Match(budgetID: source.id, section: section,
                                             title: linked ? ui.companySalary : title, entry: entry))
                    }
                }
            }
        }
        return matches
    }
}

private struct BudgetSearchView: View {
    let budgetID: BudgetID
    let onSelect: (BudgetID, BudgetSection, BudgetEntry) -> Void
    @EnvironmentObject private var store: BudgetStore
    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""
    @State private var completedRequest: BudgetSearchRequest?
    @State private var matches: [BudgetSearchRequest.Match] = []

    private var ui: UIStrings { UIStrings(language: store.language) }

    var body: some View {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let request = BudgetSearchRequest(query: query, language: ui.language, budget: store.budget(for: budgetID),
                                          company: budgetID == .poland ? store.budget(for: .business) : nil)
        let resultsAreCurrent = completedRequest == request
        NavigationStack {
            List {
                if !query.isEmpty && !resultsAreCurrent {
                    ProgressView()
                } else if !query.isEmpty && matches.isEmpty {
                    Label(ui.noSearchResults, systemImage: "magnifyingglass")
                }
                ForEach(resultsAreCurrent ? matches : []) { result in
                    Button {
                        onSelect(result.budgetID, result.section, result.entry)
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(result.entry.name).foregroundStyle(.primary)
                            Text(result.title)
                                .font(.caption).foregroundStyle(.secondary)
                            let gross = budgetID == .business && result.section.kind == .expense && result.entry.usesSalaryTax
                                ? result.entry.grossAmount : nil
                            let amount = DisplayFormatter.amountWithCurrency(
                                gross ?? result.entry.amount, currency: result.entry.currency, language: ui.language
                            )
                            Text(gross == nil ? amount : "\(ui.salaryCompanyTotal) · \(amount)").monospacedDigit()
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                Text(ui.searchHint).font(.caption).foregroundStyle(.secondary)
                    .padding().frame(maxWidth: .infinity).background(.bar)
            }
            .navigationTitle(ui.search)
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: Text(ui.searchEntries))
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(ui.done) { dismiss() }
                }
            }
        }
        .task(id: request) {
            let results = await request.debouncedMatches()
            guard !Task.isCancelled else { return }
            matches = results
            completedRequest = request
        }
        .tint(Color.accentPurple)
        .storeAlert(using: store)
    }
}
