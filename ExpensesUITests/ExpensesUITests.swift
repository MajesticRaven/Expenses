import XCTest

@MainActor
final class ExpensesUITests: XCTestCase {
    private let app = XCUIApplication()

    private func fixture(expense: Double, language: String = "english", salary: Bool = false) throws -> String {
        func budget(_ id: String, items: [[String: Any]]) -> [String: Any] {
            let section: [String: Any] = [
                "id": UUID().uuidString, "title": "Costs", "kind": "expense", "icon": "wallet.bifold",
                "allowedCurrencies": ["PLN"], "showsCurrencySubtitle": true, "items": items
            ]
            return ["id": id, "title": id, "subtitle": "", "flag": "", "summaryMode": "balance",
                    "baseCurrency": "PLN", "sections": [section]]
        }
        let bill: [String: Any] = ["id": UUID().uuidString, "name": "Invoice \(Int(expense))",
                                   "amount": expense, "currency": "PLN"]
        let pay: [String: Any] = [
            "id": UUID().uuidString, "name": "May payroll", "currency": "PLN", "amount": 90,
            "grossAmount": 100, "taxPercent": 10, "taxAmount": 10, "taxMode": "polishSalary"
        ]
        let data: [String: Any] = [
            "schemaVersion": 1, "createdAt": 1_700_000_000, "updatedAt": 1_700_000_000,
            "settings": ["language": language, "annualWithdrawal": ["withdrawn": 123, "limit": 999]],
            "selectedBudgetID": "poland",
            "budgets": [budget("poland", items: [bill]), budget("business", items: salary ? [pay] : [])]
        ]
        return String(decoding: try JSONSerialization.data(withJSONObject: data), as: UTF8.self)
    }

    private func launch(_ local: String, missing: String? = nil, largest: Bool = false) {
        continueAfterFailure = false
        app.launchArguments = ["-ExpensesUITest"]
        if largest {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        app.launchEnvironment = ["EXPENSES_TEST_LOCAL": local]
        app.launchEnvironment["EXPENSES_TEST_MISSING"] = missing
        app.launch()
        if missing != nil { tap(app.alerts.buttons["OK"]) }
    }

    private func visible(_ element: XCUIElement) {
        for _ in 0..<12 {
            if element.waitForExistence(timeout: 0.4) && element.isHittable { return }
            app.swipeUp()
        }
        XCTFail("Could not reach \(element)")
    }

    private func tap(_ element: XCUIElement) {
        visible(element)
        element.tap()
    }

    private func labeled(_ text: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    private func checkRecoveryActions() {
        visible(app.buttons["Import JSON file"])
        XCTAssertTrue(app.buttons["Import JSON file"].isEnabled)
        XCTAssertTrue(app.buttons["Export JSON file"].exists)
        XCTAssertFalse(app.buttons["Export JSON file"].isEnabled)
    }

    func testMissingLedgerRequiresExplicitRestore() throws {
        launch(try fixture(expense: 123), missing: "ledger")
        XCTAssertTrue(labeled("Data unavailable").waitForExistence(timeout: 5))
        XCTAssertFalse(labeled("Available balance").exists)
        tap(app.buttons["recovery.settings"])
        checkRecoveryActions()
        tap(app.buttons["Restore"])
        XCTAssertTrue(labeled("Entries: 1").waitForExistence(timeout: 5))
        tap(app.sheets.buttons["Restore"])
        tap(app.alerts.buttons["OK"])
        tap(app.buttons["Done"])
        visible(labeled("Invoice 123"))
    }

    func testSettingsLossKeepsRowsReadOnlyUntilRecovery() throws {
        launch(try fixture(expense: 321), missing: "settings")
        XCTAssertTrue(labeled("Withdrawal amount unknown").waitForExistence(timeout: 5))
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Invoice 321'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertFalse(row.isEnabled)
        tap(app.buttons["recovery.settings"])
        checkRecoveryActions()
        let label = "Restore only settings from backup"
        tap(app.buttons[label])
        tap(app.sheets.buttons[label])
        tap(app.alerts.buttons["OK"])
        tap(app.buttons["Done"])
        visible(row)
        XCTAssertTrue(row.isEnabled)
    }

    func testJSONTransferAndLocalCopiesInBothLanguages() throws {
        for language in ["english", "russian"] {
            launch(try fixture(expense: 111, language: language))
            let english = language == "english"
            visible(app.buttons["dashboard.menu"])
            XCTAssertFalse(app.buttons["dashboard.sync"].exists)
            tap(app.buttons["dashboard.menu"])
            tap(app.buttons[english ? "Settings" : "Настройки"])
            for label in [english ? "Export JSON file" : "Экспорт в файл JSON",
                          english ? "Import JSON file" : "Импорт из файла JSON",
                          english ? "Create backup" : "Создать копию"] {
                visible(app.buttons[label])
                XCTAssertTrue(app.buttons[label].isEnabled)
            }
            XCTAssertFalse(labeled("Google Drive").exists)
            XCTAssertFalse(labeled(english ? "Sync through Files" : "Синхронизация через «Файлы»").exists)
            app.terminate()
        }
    }

    func testLinkedIncomeOpensCompanySalaryEditor() throws {
        launch(try fixture(expense: 20, salary: true))
        let linked = app.buttons.matching(NSPredicate(format: "label CONTAINS 'May payroll'")).firstMatch
        visible(linked)
        XCTAssertTrue(linked.label.contains("90"))
        linked.tap()
        let salary = app.switches["entry.salary"]
        XCTAssertTrue(salary.waitForExistence(timeout: 5))
        XCTAssertEqual(salary.value as? String, "1")
        XCTAssertTrue(app.textFields.matching(NSPredicate(format: "value == 'May payroll'")).firstMatch.exists)
    }

    func testExtraTaxPrecisionExplainsDisabledSaveInBothLanguages() throws {
        for language in ["english", "russian"] {
            launch(try fixture(expense: 20, language: language, salary: true))
            tap(app.buttons.matching(NSPredicate(format: "label CONTAINS 'May payroll'")).firstMatch)
            let english = language == "english"
            let rate = app.textFields[english ? "Tax, %" : "Налог, %"]
            tap(rate)
            rate.typeText(english ? ".345" : ",345")
            visible(labeled(english ? "up to two decimal places" : "с точностью до двух знаков"))
            let save = app.buttons[english ? "Save" : "Сохранить"]
            XCTAssertTrue(save.exists)
            XCTAssertFalse(save.isEnabled)
            rate.typeText(XCUIKeyboardKey.delete.rawValue)
            XCTAssertTrue(save.isEnabled)
            rate.typeText(XCUIKeyboardKey.delete.rawValue)
            XCTAssertTrue(save.isEnabled)
            app.terminate()
        }
    }

    func testLargestTextRetainsNegativeBalanceInBothLanguages() throws {
        for language in ["english", "russian"] {
            launch(try fixture(expense: 9_876_543_210_123.45, language: language), largest: true)
            let amount = app.staticTexts.matching(NSPredicate(format: "label MATCHES %@", ".*[-−].*9.*876.*543.*210.*123[.,]45.*")).firstMatch
            visible(amount)
            XCTAssertTrue(app.frame.contains(amount.frame))
            app.terminate()
        }
    }
}
