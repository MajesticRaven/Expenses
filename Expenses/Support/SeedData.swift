import Foundation

enum SeedData {
    static var defaultBudgets: [BudgetModel] {
        [
            BudgetModel(
                id: .ukraine,
                title: "Бюджет",
                subtitle: "Ежедневный контроль",
                flag: "🇺🇦",
                summaryMode: .dailyAllowance,
                baseCurrency: .uah,
                payday: nil,
                sections: [
                    BudgetSection(
                        title: "Доходы",
                        kind: .income,
                        icon: "chart.line.uptrend.xyaxis",
                        allowedCurrencies: [.usd, .eur, .pln, .uah],
                        showsCurrencySubtitle: true,
                        items: []
                    ),
                    BudgetSection(
                        title: "Обязательные расходы",
                        kind: .expense,
                        icon: "wallet.bifold",
                        allowedCurrencies: [.usd, .eur, .uah],
                        showsCurrencySubtitle: false,
                        items: []
                    )
                ],
                exchangePanel: ExchangePanel(
                    title: "Курсы НБУ",
                    provider: .nbu,
                    quotes: []
                )
            ),
            BudgetModel(
                id: .poland,
                title: "Бюджет",
                subtitle: "Польский злотый",
                flag: "🇵🇱",
                summaryMode: .dailyAllowance,
                baseCurrency: .pln,
                payday: nil,
                sections: [
                    BudgetSection(
                        title: "Доходы",
                        kind: .income,
                        icon: "chart.line.uptrend.xyaxis",
                        allowedCurrencies: [.usd, .eur, .pln, .uah],
                        showsCurrencySubtitle: false,
                        items: []
                    ),
                    BudgetSection(
                        title: "Обязательные расходы",
                        kind: .expense,
                        icon: "wallet.bifold",
                        allowedCurrencies: [.pln],
                        showsCurrencySubtitle: false,
                        items: []
                    )
                ],
                exchangePanel: ExchangePanel(
                    title: "Курсы NBP",
                    provider: .nbp,
                    quotes: []
                )
            ),
            BudgetModel(
                id: .business,
                title: "SP ZOO",
                subtitle: "Бизнес учёт",
                flag: "🏢",
                summaryMode: .balance,
                baseCurrency: .pln,
                payday: nil,
                sections: [
                    BudgetSection(
                        title: "Прибыль",
                        kind: .income,
                        icon: "chart.line.uptrend.xyaxis",
                        allowedCurrencies: [.usd, .eur, .pln, .uah, .usdc],
                        showsCurrencySubtitle: true,
                        items: []
                    ),
                    BudgetSection(
                        title: "Расходы",
                        kind: .expense,
                        icon: "wallet.bifold",
                        allowedCurrencies: [.usd, .eur, .pln, .uah, .usdc],
                        showsCurrencySubtitle: true,
                        items: []
                    )
                ],
                exchangePanel: ExchangePanel(
                    title: "Межбанк курсы",
                    provider: .businessDesk,
                    quotes: []
                )
            )
        ]
    }
}
