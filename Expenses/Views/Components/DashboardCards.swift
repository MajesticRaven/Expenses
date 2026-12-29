import SwiftUI

struct AdaptiveAmount: View {
    let value: String
    init(_ value: String) { self.value = value }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            Text(value).fixedSize()
            Text(value.replacingOccurrences(of: "\u{00a0}", with: " ")
                .replacingOccurrences(of: "\u{202f}", with: " ")
                .replacingOccurrences(of: ",", with: ",\u{200b}"))
                .fixedSize(horizontal: false, vertical: true)
        }
        .monospacedDigit()
        .accessibilityLabel(value)
    }
}

struct AnnualWithdrawalCard: View {
    let withdrawal: AnnualWithdrawal
    let language: AppLanguage

    private var ui: UIStrings { UIStrings(language: language) }
    private var color: Color {
        if withdrawal.withdrawn >= withdrawal.limit { return .danger }
        if withdrawal.progress >= 0.8 { return .taxReserve }
        return .highlightCyan
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(ui.annualWithdrawalTitle).font(.headline)
                    Text(ui.annualWithdrawalSettings).font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Image(systemName: "slider.horizontal.3")
                    .foregroundStyle(Color.accentPurple)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(withdrawal.excess > 0 ? ui.annualWithdrawalExceeded : ui.annualWithdrawalRemaining)
                    .font(.subheadline).foregroundStyle(.secondary)
                AdaptiveAmount(money(withdrawal.excess > 0 ? withdrawal.excess : withdrawal.remaining))
                    .font(.system(.title, design: .rounded, weight: .bold))
                    .foregroundStyle(color).monospacedDigit()
            }
            ProgressView(value: withdrawal.progress)
                .tint(color)
                .accessibilityLabel(ui.annualWithdrawalTotal)
                .accessibilityValue("\(money(withdrawal.withdrawn)) / \(money(withdrawal.limit))")
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 16) {
                    amount(ui.annualWithdrawalTotal, value: withdrawal.withdrawn)
                    Spacer(minLength: 0)
                    amount(ui.annualWithdrawalLimit, value: withdrawal.limit)
                }
                VStack(alignment: .leading, spacing: 12) {
                    amount(ui.annualWithdrawalTotal, value: withdrawal.withdrawn)
                    amount(ui.annualWithdrawalLimit, value: withdrawal.limit)
                }
            }
            if withdrawal.withdrawn >= withdrawal.limit {
                Label(ui.annualWithdrawalReached, systemImage: "exclamationmark.circle.fill")
                    .font(.caption.weight(.medium)).foregroundStyle(color)
            } else if withdrawal.progress >= 0.8 {
                Label(ui.annualWithdrawalNearLimit, systemImage: "exclamationmark.circle")
                    .font(.caption.weight(.medium)).foregroundStyle(color)
            }
            LabeledContent(ui.annualWithdrawalUpdatedAt, value: withdrawal.updateDate(in: .current).map {
                DisplayFormatter.date($0, language: language)
            } ?? ui.annualWithdrawalDateNotSet)
                .font(.caption).foregroundStyle(.secondary)
            Text(ui.annualWithdrawalManualHint)
                .font(.caption).foregroundStyle(.secondary)
        }
        .foregroundStyle(Color.primaryText)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: 20))
    }

    private func amount(_ title: String, value: Double) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            AdaptiveAmount(money(value)).font(.subheadline.weight(.semibold)).monospacedDigit()
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }

    private func money(_ value: Double) -> String {
        DisplayFormatter.amountWithCurrency(value, currency: .pln, language: language)
    }
}

struct WarningCard: View {
    let message: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.body.weight(.semibold))
                .foregroundStyle(Color.danger)
                .accessibilityHidden(true)

            Text(message)
                .font(.footnote.weight(.medium))
                .foregroundStyle(Color.primaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.destructiveSoftFill)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(Color.danger.opacity(0.2), lineWidth: 1)
                )
        )
        .accessibilityElement(children: .combine)
    }
}

struct SalaryBreakdown: View {
    @ScaledMetric(relativeTo: .body) private var iconWidth = 24.0
    let net: Double?
    let tax: Double?
    let gross: Double?
    let currency: CurrencyCode
    let language: AppLanguage
    var isCompanyExpense = true

    private var ui: UIStrings { UIStrings(language: language) }
    private var grossLabel: String { isCompanyExpense ? ui.salaryCompanyTotal : ui.grossSalary }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            payment(ui.salaryTransfer, amount: net, icon: "creditcard.fill", color: .highlightCyan)
            payment(ui.salaryReserve, amount: tax, icon: "building.columns.fill", color: .taxReserve)
            Divider()
            ViewThatFits(in: .horizontal) {
                HStack {
                    Text(grossLabel)
                    Spacer(minLength: 8)
                    AdaptiveAmount(formatted(gross)).fontWeight(.semibold).monospacedDigit()
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(grossLabel)
                    AdaptiveAmount(formatted(gross)).fontWeight(.semibold).monospacedDigit()
                }
            }
            .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func payment(_ title: String, amount: Double?, icon: String, color: Color) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.body).frame(width: iconWidth).padding(.top, 3)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.subheadline.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                AdaptiveAmount(formatted(amount))
                    .font(.system(.title2, design: .rounded, weight: .bold))
                    .monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(color)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(color.opacity(0.09), in: RoundedRectangle(cornerRadius: 16))
        .accessibilityElement(children: .combine)
    }

    private func formatted(_ amount: Double?) -> String {
        guard let amount else { return "—" }
        return DisplayFormatter.amountWithCurrency(amount, currency: currency, language: language)
    }
}
