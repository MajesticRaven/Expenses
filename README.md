# Expenses

Simple personal iOS budget tracker built with SwiftUI.

Current project version: **1.1 (5)**. All app screens use native iOS navigation and forms.
See `DesignReview/README.md` for the earlier design review. Its installation notes describe the previous build.

## December 12, 2026 review

Folder sync now stops if a similarly capitalized filename, a duplicate placeholder or an unexpected file type would make the destination ambiguous. Check the selected folder in Files before retrying. Import and local restore confirmations expire after a budget or settings change. An installation that previously saved version 4 settings enters recovery if those settings disappear, even when backup storage is unavailable.

Automatic refresh checks each required currency pair, retries incomplete panels on activation, and applies successful responses in one save while retaining intervening edits. Rate requests use a 15-second request timeout and a 1 MiB response limit. The dashboard defers reading history dates until the backup list is needed.

Large saves reuse validated entries and encoded groups of 256 records. Every save still checks identifiers and size limits and atomically replaces the same JSON array. The cache holds one version. A separate randomized check decoded 320 successive saves, compared 642,551 entries, and verified that 35 rejected writes preserved the previous file byte for byte.

The following measurements compare commit `deb8bc6` with the revised code on the same Mac, using optimized Swift builds, 20,000 synthetic entries in four sections and 30 local history files. Each column reports the median of five runs. Repeated operations use 24 samples per run after the first edit.

| Operation | Before | After |
| --- | ---: | ---: |
| First edit after loading | 53.92 ms | 52.82 ms |
| Repeated edit and save | 33.64 ms | 6.67 ms |
| Read totals for all three tabs after an edit | 8.82 ms | 4.35 ms |
| Save a rate change with a warm cache | 32.86 ms | 4.77 ms |
| Background startup work until the latest backup date is available | 340.21 ms | 68.01 ms |

With 100 entries, repeated saves took 2.60 ms before and 2.71 ms after. The first large save still encodes all entries. Opening history for the first time can still read every snapshot. A separate cold history read after the edit benchmark took 270 ms before and 333 ms after. These measurements cover local operations on a Mac. They do not measure iPhone launch time or frame rate.

Releasing temporary file buffers on each read reduced the median increase in resident memory when listing 30 snapshots from 66.2 MiB to 8.5 MiB over three isolated runs. After 600 edits in 12 batches with automatic backups, the primary file and the latest backup matched the in-memory budgets. History held 30 files. Resident memory stayed around 70 MiB during the last 200 edits. This short run cannot rule out leaks during longer sessions.

The unsigned iPhone Release build, test build and Release analysis passed. Under Mac Catalyst, 120 of 122 tests passed with system file coordination. The same two file-coordination tests failed on the baseline. All 122 passed when those two tests used a direct coordinator with temporary files. Interactive iPhone use and live cloud-provider sync remain unverified.

## November 26, 2026 review

The app preserves local backups when the primary budget file is missing and retries reading the primary file when the app becomes active. A currency-rate refresh updates the latest backup without consuming a history slot. When a record has changed since its editor or deletion confirmation opened, Expenses keeps the newer version and asks the user to reopen it.

Currency conversion and balances use decimal arithmetic through the final rounding step. Newly selected paydays and withdrawal dates retain their calendar day across time zones. Poland and the company reuse one NBP table during an automatic refresh. Budget totals are cached until the underlying data or day changes, and entry search runs off the main thread.

The second review reproduced an unreadable preferences record replacing a 12,345 PLN withdrawal total with zero in the latest backup. Settings can now be restored separately while preserving newer transactions. The app can recreate a deleted automatic backup and keeps an unreadable backup outside the rolling history. Folder restores detect edits made while the provider is reading, and older partial backups can gain missing tabs even at the 500-category limit.

The company budget can update its NBP and USDC quotes independently. Cached quotes retain their individual refresh dates. A local optimized-build benchmark with 20,000 entries measured a median save time of 42.3 ms over 12 edits, down from 67.7 ms. The primary file remains a validated JSON array written atomically.

Xcode 27.2 built the iPhone app and test target and completed Release analysis. The project test bundle ran 96 tests under Mac Catalyst. With the system file coordinator, 94 passed and the host denied file coordination in two folder tests. A second run passed all 96 with a test coordinator supplied to those two tests and actual temporary files. The salary, withdrawal and warning cards rendered in both Russian and English. Interactive iPhone use and live sync between providers or devices remain unverified. The optional Google Drive implementation compares revisions before uploading. Concurrent clients can still modify the file between that check and the upload.

## What is included

- Native iOS navigation and three budget tabs for Ukraine, Poland, and company finances
- English and Russian interfaces with a language choice that persists on each device
- Layout tuned for iPhone 15 Pro Max, with light/dark appearance and Dynamic Type
- Company salary expenses split into salary after tax and a tax reserve; linked net income appears automatically in Poland
- Income and expense sections with add/edit/delete flows
- Category management for each budget
- Search by entry name, category, currency code or currency symbol, including hidden categories and linked salaries
- Payday tracking and daily allowance calculations
- Safe local persistence in Application Support with file protection and recovery copies
- Automatic rolling local backup history (up to 30 versions)
- Manual backup, restore of a selected version, and JSON file export/import through the Files picker
- Exchange-rate refresh from NBU, NBP, and Kraken for USDC/USD, with an optional USDC/UAH URL
- Dedicated NBP refresh in the Poland budget and conversions through multiple available currency pairs
- Optional folder sync through Files, including a Dropbox folder, without an app OAuth client
- Unit tests for persistence failures, safe migrations, local backup import/export and retention,
  salary-tax handling, settings compatibility, exchange-rate conversion, and Google Drive conflicts

## Salary workflow

The company overview includes a separate **Umowa o dzieło** progress card showing the
manually entered withdrawn total, limit, and remaining allowance in PLN. Tap the card
or open Settings → Umowa o dzieło to edit both values and optionally choose the date
the total was last updated, so you can check whether the latest salary was included.
The card displays that date, or “Not set” for older records. The initial limit is 240,000 PLN.
The card warns from 80% usage and shows an excess when the total exceeds the limit.
There is no automatic year change or reset, and this tracker does not alter budget totals.
Both values and the selected date are included in local backups, exports, restores, and folder sync.

Checked on October 20, 2026: simulator build, Xcode analysis, and all 49 tests passed.
Checks cover manual-total and selected-date persistence, date-only edits and clearing,
legacy records without a date, remaining/excess calculations, backup round trips,
invalid values, and sync fingerprints. Measured app line coverage was 35.7%
(3,089 of 8,653 executable lines); this is not full UI or live-provider coverage.
The company card was previously inspected on an iPhone 15 Pro Max simulator with iOS 27
on October 14. Visual verification of the new date picker was unavailable because desktop
screen capture failed. No remote SonarQube gate is configured.

In **Company → Expenses → Add salary**, enter the gross salary and your tax percentage.
The expense shows **Salary after tax** and **Reserve for tax** separately.
Company expense totals reserve the entire gross amount. Poland income includes only net pay.
The calculation uses the entered percentage; it does not calculate statutory Polish payroll contributions.

Linked Poland income is derived from the company entry, so edits, deletions, category deletion,
and restored backups cannot leave a stale duplicate. Tap the linked income to edit its source.
Use **Move to company** to move an existing taxed salary from the Poland budget.
The move saves both budgets together and preserves the net income without double counting.
For compatibility with existing backup files, salary `amount` stores net while `grossAmount`
is used when totaling company expenses.

## Code review: October 11, 2026

The review covered startup and migrations, local persistence and backup recovery, folder-sync
decisions, currency conversion, salary accounting, settings and the SwiftUI editing flows.
No external dependencies were added.

| Problem | Implemented correction |
| --- | --- |
| A failed load left editable empty budgets that could overwrite saved data and good backups. | Recovery mode pauses writes, automatic backups and sync. Settings can restore a valid local copy or import a backup. The unreadable file remains protected from ordinary edits. |
| Legacy migration deleted entries based only on eight matching names. | Removed automatic deletion. User records survive upgrades regardless of matching names or amounts. |
| Deleting the final entry could cause folder sync to download old records again. | Sync uses the last synchronized content fingerprint before treating an empty budget as a new installation. Independent changes still require conflict resolution. |
| Folder downloads removed cached exchange rates. | Folder restore preserves this device's rate cache, including when an older backup lacks Poland's exchange panel. |
| Duplicate currency pairs used whichever budget happened to appear last. Some valid conversions required more than one intermediate currency. | More recently refreshed panels take precedence. Conversion searches available pairs without revisiting currencies and excludes overflowing results. |
| Small decimal amounts accumulated binary rounding errors in totals. | Totals accumulate using decimal arithmetic and balances are rounded to currency precision. |
| Files were read into memory before the backup size limit was checked. | Local imports, history, folder sync and primary storage read at most the limit plus one byte. Oversized primary writes are rejected before replacing the saved file. |
| Decodable local files could contain duplicate identifiers or inconsistent amounts and taxes. | Primary storage now uses the same content validation as imports; backup validation also checks cached quotes and representable amounts. |
| A stale folder bookmark always disconnected sync. | Renew the bookmark when its resolved folder is still accessible, following [Apple's bookmark guidance](https://developer.apple.com/documentation/foundation/nsurl/urlbyresolvingbookmarkdata%3Aoptions%3Arelativetourl%3Abookmarkdataisstale%3Aerror%3A). |

Search opens from the magnifying-glass button on each budget screen. It includes hidden
categories and linked company salaries; selecting a result opens its editor. The search
controller exists only in its sheet, so regular tab navigation and scrolling do not host it.
No-results feedback and search hints are available in Russian and English.

Tab selection persists locally without scheduling a backup or sync. Money and rate formatters
are reused by language, currency and precision without mutating cached instances. An optimized
Mac microbenchmark formatting 5,000 PLN amounts took 268 ms before and 10.5 ms after the change;
420 formatting outputs across both languages, all currencies and different precisions matched
the previous implementation exactly. These measurements are not iPhone frame-rate measurements.

This repository has no SonarQube profile, scanner configuration or CI quality gate. Xcode build,
analysis and XCTest results are local verification; they do not certify a remote Sonar gate.
The retained Google Drive OAuth implementation is not exposed by the current UI. Live cloud-provider
conflicts, device file protection while locked, and physical-device UI interaction need device testing.

## Open and run

The app targets iOS 17 or later. The current design is built with Xcode 27 and checked on iOS 27 for iPhone 15 Pro Max.

1. Open `Expenses.xcodeproj` in Xcode.
2. If Xcode asks to update project settings, accept the recommended settings.
3. Select an available iPhone simulator, for example `iPhone 17`.
4. Press `Cmd + R`.

## Configuration

Local backup, restore, export and import work without an account. Open Settings → Local backups to create a manual copy, select a previous version, export a portable JSON file or import one.

To sync through Dropbox, install Dropbox on each iPhone and enable it as a location in Files. In Expenses, open Settings → Sync through Files and choose the same Dropbox folder on each device. The app stores access to the chosen folder, checks it when the app becomes active, and saves changes after edits. Choose a dedicated folder for Expenses. It also works with other cloud providers that support folders in Files.

When both copies change independently, the app asks which version to keep and saves a local recovery copy before replacing data. If the file provider creates a separate conflicting copy, review that file in Files before syncing again. Sync depends on the provider transferring the file; it does not run while Expenses is closed.

Business USD/PLN and EUR/PLN rates use NBP. The company budget uses Kraken's public USDC/USD quote with NBP's USD/PLN rate. Set `BestChangeUSDCUAHRateURL` to use a USDC/UAH feed for this budget. Use a backend or a device Keychain integration if an authenticated provider is added later.

Google Drive OAuth and CloudKit are not used by the current sync flow. The folder picker works with a free Apple development team.

## Build and test

On October 11, 2026, the reviewed source passed all 46 tests on an iPhone 15 Pro Max simulator
with iOS 27, with no failures or skipped tests. Existing suites now also exercise corrupt-file
recovery, preservation during upgrades, oversized-write rollback, bounded file reads,
multi-step conversions, freshness ordering, decimal totals and folder-sync deletion/conflict decisions.
After the navigation performance changes, all 46 tests passed again, including verification
that changing tabs persists the selection without changing the backup or edit timestamp.
The signed iPhone Release build and Xcode analysis succeeded. The app was launched and its
home screen, including the search button, was inspected in a separate simulator.

Measured app line coverage was 37.3%; this is not full UI or live-provider coverage. The only build
warning was skipped App Intents metadata extraction because the app does not use App Intents.
The iOS 26.5 verification attempt stalled in the simulator infrastructure and was stopped; this
revision is not runtime-verified on iOS 26.5. The signed Release update was installed over the
existing app on the connected iPhone; the budgets file remains present. Automatic launch was
blocked by the locked phone. Physical-device scrolling and tab responsiveness await verification;
Time Profiler could not attach to the device process. Live Dropbox sync has not been tested.
No remote SonarQube gate was available.

```sh
xcodebuild build-for-testing -project Expenses.xcodeproj -scheme Expenses -configuration Debug -destination 'platform=iOS Simulator,name=iPhone 17,OS=latest' -derivedDataPath /tmp/expenses-derived-data
xcodebuild test-without-building -project Expenses.xcodeproj -scheme Expenses -destination 'platform=iOS Simulator,name=iPhone 17,OS=latest' -derivedDataPath /tmp/expenses-derived-data
```

## Run on your iPhone

Copy `.env.example` to `.env` in the project root. Set `EXPENSES_BUNDLE_ID` to your app’s
bundle identifier and `EXPENSES_DEVELOPMENT_TEAM` to your Apple Developer Team ID.
Xcode reads these settings for Debug and Release. When upgrading an existing installation, use
the same bundle identifier so the app retains access to its data.

1. Connect the iPhone to your Mac with a cable or make sure wireless debugging is enabled.
2. On the iPhone, enable Developer Mode if iOS asks for it.
3. In Xcode, select your iPhone as the run destination.
4. Press `Cmd + R` to build and install.
5. On the first launch, trust the developer certificate on the phone:
   `Settings -> General -> VPN & Device Management -> Developer App -> Trust`.

## Archive or share to the phone later

1. In Xcode choose `Product -> Archive`.
2. Open the created archive in Organizer.
3. Use `Distribute App` if you later want TestFlight or Ad Hoc distribution.

## Important local prerequisites

- Full Xcode must be installed, not only Command Line Tools.
- The Apple/Xcode license must be accepted on the Mac.
