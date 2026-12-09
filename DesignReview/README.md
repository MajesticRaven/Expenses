# Expenses design review — September 16, 2026

This review covered the Ukraine, Poland, and Company budgets, adding and editing
entries, salaries, settings, categories, and income-date selection. The screens
use standard SwiftUI components including `TabView`, `NavigationStack`, `List`, `Form`,
`Picker`, `Toggle`, and `DatePicker`.
This update replaced the custom buttons, settings cards, input fields, and
category swipe handler.

## Bottom tabs in build 5

The three tabs are **Budget ₴**, **Budget zł**, and **Company**. They use the
wallet (`wallet.bifold`), banknote (`banknote`), and briefcase (`briefcase`)
SF Symbols. Screen headings, settings, and linked salary prompts use the same
names.

The iOS 27 simulator build and physical iPhone build were checked. The icons
and full labels were inspected on an iPhone 15 Pro Max. Build 5 changed the
labels and icons. Calculations and the saved data format were unaffected.
The build 4 tests below were last run before this appearance update.

Version 1.1 (5) was installed on a physical iPhone.

[Updated tab bar](tabs-labels-ios27.png)

## Verification summary

| Area | Result |
| --- | --- |
| Main screens and linked salary | Inspected on iPhone 15 Pro Max with iOS 27 in light and dark mode |
| Salary editor, settings, categories, and income date | Built and inspected individual screens on iOS 27 |
| Persistence, migrations, import and export, local backups, exchange rates, salary, settings, and sync decisions | 46 tests passed |
| Physical iPhone build | A signed Debug build for arm64 using the iOS 27 SDK was built and installed |
| Add and salary buttons | Automated checks on iPhone 15 Pro Max with iOS 27 added entries on every tab, added a salary, moved it to Company directly from the list, and opened and saved the linked salary. The forms showed their fields. |
| Project configuration, `Info.plist`, privacy manifest, and entitlements | Format checks passed |
| NBU and NBP exchange rates | Live requests returned valid data |
| Physical iPhone | Confirmed iPhone 15 Pro Max on iOS 27.0 with version 1.1 (5) installed |

This pass fixed the income-date form closing after a save error, refreshed
backup information when Settings opened, and corrected the truncated title in
the date picker. The category deletion prompt now describes the deletion
itself. Settings displays the app version and build number.

## Blank sheet fix in build 3

The budget, category, and draft entry now travel together as the sheet state.
Previously, the category was looked up using a separate budget selection,
which could open a blank sheet. Add and move buttons in lists use their
own button style so moving a salary does not open a neighboring entry.
New entries default to the destination budget's currency.

XCUITest verified navigation and saving a linked salary in a temporary copy
with a separate bundle identifier. Test routing, sample amounts, and the
temporary test target stayed in that copy.

- [Add a salary](add-salary-buttons-ios27.png)
- [Add an entry in Company](add-business-buttons-ios27.png)
- [Result of moving a salary](salary-transferred-buttons-ios27.png)
- [Edit a linked salary](linked-salary-edit-buttons-ios27.png)
- [Add an entry in Poland](add-poland-buttons-ios27.png)
- [Add an entry in Ukraine](add-ukraine-buttons-ios27.png)

## Screenshots

These screenshots show the Russian interface with sample data. The example
salary is PLN 10,000 gross, with a 12% tax rate, PLN 8,800 net, and PLN 1,200
reserved for tax. Data on the physical iPhone was preserved.

- [Company in dark mode](company-dark.png)
- [Company in light mode](company-light.png)
- [Poland](poland-dark.png)
- [Salary editor](salary-editor-ios27.png)
- [Settings](settings-ios27.png)
- [Categories](categories-ios27.png)
- [Income date](payday-ios27.png)

The main screens were captured in the app. A temporary build with a separate
bundle identifier opened the additional forms at launch for screenshots.

## Testing every tab in build 4

XCUITest exercised the app on an iPhone 15 Pro Max simulator with iOS 27.0.
All scenarios below passed after fixes to the app and updates to the tests for
standard iOS 27 sheets. The tests used a temporary copy with a separate bundle
identifier and sample data.

| Tab or screen | Verified actions |
| --- | --- |
| Ukraine | Add income and expenses with a decimal comma, edit, cancel, save across restarts, delete, choose a currency, and refresh NBU rates |
| Poland | Repeat the income and expense checks, move an existing salary to Company without duplication, open the linked salary, and update its net amount |
| Company | Repeat the checks for profit and expenses, refresh NBP rates, choose a currency, add a salary, edit its name, gross amount, and tax rate, view net pay and the tax reserve separately, and remove linked income by deleting the source entry |
| Income date in Ukraine and Poland | Open the picker by tapping the empty part of the row, navigate months, select and save a day, reopen, choose a month and year, cancel, clear the date, and save today. The remaining days updated. |
| Categories on all three tabs | Create an expense category, reject an empty name, dismiss a duplicate-name alert, cancel deletion by tapping outside the system dialog, and confirm deletion |
| Settings | Reorder tabs while keeping Settings open and preserving the selected budget, switch to light mode, change the language, and hide and show the income-date section |
| Local backups and files | Create a backup and check that restore is available. Open and cancel the system import and export dialogs without an error. |

### Fixes in build 4

- The entire income-date row responds to taps, including the space between the
  text and the icon.
- Renaming a salary preserves its tax mode and keeps the gross amount and tax
  rate visible.
- Error alerts appear on the active screen or sheet. A single presenter
  prevents an alert from closing prematurely.
- Settings belongs to the main app screen. Reordering tabs keeps Settings open
  and rebuilds the tab view to avoid a blank screen.

All 46 existing tests passed on the final code using Xcode with the iOS 27 SDK
and an iOS 26.5 simulator. The UI scenarios above ran on iOS 27.0. The signed
iPhone build also succeeded and was installed as an update. The UI checks used
sample amounts.

### Screenshots from the successful scenarios

- [Selected income date in Poland](calendar-selected-poland-ios27.png)
- [Selected income date in Ukraine](calendar-selected-ukraine-ios27.png)
- [System month and year picker](calendar-month-picker-ios27.png)
- [Company exchange rates and currency](rates-company-ios27.png)
- [Ukraine exchange rates and currency](rates-ukraine-ios27.png)

## Verification limits

- Automated UI tests ran in the simulator, and installation was checked on a
  physical iPhone. Full manual coverage of VoiceOver, keyboard variants, and
  importing or exporting through a live file picker was outside the review.
  Existing tests cover data conversion and restoration.
- Google Drive OAuth used placeholder settings in this build. Live sign-in,
  upload, and restore were outside the review.
- `CloudKitSyncService` was disconnected from `BudgetStore` in the reviewed build.
- The optional USDC/UAH source was unconfigured in this build. The app showed a
  warning and excluded USDC amounts from totals when it lacked a rate.
- This review used Xcode checks and tests. The project had no SonarQube gate or
  separate Swift linter.
