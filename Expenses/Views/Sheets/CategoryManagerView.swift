import SwiftUI

struct CategoryManagerView: View {
    let budgetID: BudgetID
    @EnvironmentObject private var store: BudgetStore
    @Environment(\.dismiss) private var dismiss
    @State private var newSectionTitle = ""
    @State private var newSectionKind: SectionKind = .income
    @State private var pendingSectionDeletion: BudgetSection?
    @State private var didAddCategory = false

    private var ui: UIStrings { UIStrings(language: store.language) }
    private var canAddCategory: Bool {
        let title = newSectionTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return !title.isEmpty && title.count <= BudgetContentLimits.maximumSectionTitleLength
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(ui.categoryNamePlaceholder, text: $newSectionTitle)
                    let count = newSectionTitle.trimmingCharacters(in: .whitespacesAndNewlines).count
                    Text("\(count) / \(BudgetContentLimits.maximumSectionTitleLength)").font(.caption)
                        .foregroundStyle(count > BudgetContentLimits.maximumSectionTitleLength ? Color.danger : .secondary)
                    if count > BudgetContentLimits.maximumSectionTitleLength {
                        Text(ui.text("categoryNameTooLongMessage", String(BudgetContentLimits.maximumSectionTitleLength)))
                    }
                    Picker(ui.categoryType, selection: $newSectionKind) {
                        ForEach(SectionKind.allCases) { kind in
                            Text(ui.sectionKindLabel(kind)).tag(kind)
                        }
                    }
                    Button(ui.addCategory, systemImage: "plus.circle", action: addCategory)
                        .disabled(!canAddCategory || store.needsStorageRecovery)
                } header: {
                    Text(ui.newCategory)
                } footer: {
                    Text(ui.categoriesSubtitle)
                }
                Section(ui.currentSections) {
                    ForEach(store.budget(for: budgetID).sections) { section in
                        HStack {
                            Label {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(ui.displayTitle(for: section, in: budgetID))
                                    Text("\(ui.sectionKindLabel(section.kind)) · \(section.items.count)")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            } icon: {
                                Image(systemName: section.icon).foregroundStyle(Color.accentPurple)
                            }
                            Spacer(minLength: 8)
                            Button(role: .destructive) { pendingSectionDeletion = section } label: {
                                Image(systemName: "trash").frame(minWidth: 44, minHeight: 44)
                            }
                            .buttonStyle(.borderless)
                            .disabled(store.needsStorageRecovery)
                            .accessibilityLabel("\(ui.delete): \(ui.displayTitle(for: section, in: budgetID))")
                        }
                        .swipeActions {
                            Button(ui.delete, role: .destructive) { pendingSectionDeletion = section }
                                .disabled(store.needsStorageRecovery)
                        }
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(ui.categories)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(ui.done) { dismiss() }
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button(ui.done) { UIApplication.dismissKeyboard() }
                }
            }
            .confirmationDialog(ui.deleteCategoryConfirmationTitle, isPresented: Binding(
                get: { pendingSectionDeletion != nil },
                set: { if !$0 { pendingSectionDeletion = nil } }
            ), titleVisibility: .visible, presenting: pendingSectionDeletion) { section in
                Button(ui.delete, role: .destructive) {
                    pendingSectionDeletion = nil
                    Task {
                        await store.edit {
                            guard store.budget(for: budgetID).sections.contains(section) else {
                                store.alertState = ui.changedDataAlert
                                return false
                            }
                            return store.deleteSection(section.id, from: budgetID)
                        }
                    }
                }
                Button(ui.cancel, role: .cancel) { pendingSectionDeletion = nil }
            } message: { section in
                Text(ui.deleteCategoryConfirmationMessage(
                    title: ui.displayTitle(for: section, in: budgetID), entryCount: section.items.count)
                    + ui.linkedDeletion(section.items, in: budgetID))
            }
            .disabled(store.isSaving)
            .interactiveDismissDisabled(store.isSaving)
            .storeAlert(using: store)
        }
        .tint(Color.accentPurple)
        .sensoryFeedback(.success, trigger: didAddCategory)
    }

    private func addCategory() {
        guard canAddCategory else { return }
        Task {
            if await store.edit({ store.addSection(title: newSectionTitle, kind: newSectionKind, to: budgetID) }) {
                newSectionTitle = ""
                didAddCategory.toggle()
                UIApplication.dismissKeyboard()
            }
        }
    }
}
