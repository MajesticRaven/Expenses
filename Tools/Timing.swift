import Foundation

@main struct Timings {
  struct Fixture {
    let base: URL
    let name: String
    let defaults: UserDefaults
    init() throws {
      name = UUID().uuidString
      base = FileManager.default.temporaryDirectory.appendingPathComponent(name)
      defaults = UserDefaults(suiteName: name)!
      try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }
    func cleanUp() {
      defaults.removePersistentDomain(forName: name)
      try? FileManager.default.removeItem(at: base)
    }
  }
  @MainActor
  static func main() async throws {
    for size in [100, 20000] {
      let f = try Fixture()
      defer { f.cleanUp() }
      let db = BudgetPersistence(storageURL: f.base.appendingPathComponent("perf.json"))
      var b = SeedData.defaultBudgets
      for i in [0, 1] {
        for j in [0, 1] {
          let c = b[i].baseCurrency
          b[i].sections[j].items = (0..<(size / 4)).map {
            BudgetEntry(name: "Expense #\($0)", amount: 123.45, currency: c)
          }
        }
      }
      try db.saveBudgets(b)
      var loads = [Double]()
      var saves = [Double]()
      var totals = [Double]()
      var searches = [Double]()
      func ms() -> Double { ProcessInfo.processInfo.systemUptime * 1000 }
      for _ in 0..<5 {
        let t = ms()
        guard case .loaded = db.loadBudgets() else { fatalError() }
        loads.append(ms() - t)
      }
      let backups = LocalBackupService(directoryURL: f.base.appendingPathComponent("Measure"))
      let startup = ms()
      let s = await BudgetStore.open(
        persistence: db, localBackupService: backups, userDefaults: f.defaults)
      let open = ms() - startup
      let section = s.budget(for: .poland).sections[0]
      let entry = section.items.last!
      for i in 0..<13 {
        let t = ms()
        let result = await s.edit {
          s.upsertEntry(
            budgetID: .poland, sectionID: section.id, entryID: entry.id, name: "Renamed \(i)",
            amount: 123.45, currency: .pln,
            expectedEntry: s.budget(for: .poland).sections[0].items.last)
        }
        saves.append(ms() - t)
        precondition(result)
        let start = ms()
        let balance = s.metrics(for: .poland).remainder
        totals.append(ms() - start)
        precondition(balance == 0)
      }
      for _ in 0..<5 {
        let request = BudgetSearchRequest(
          query: "needle", language: .english, budget: s.budget(for: .poland), company: b[2])
        let start = ms()
        let matches = await request.matches()
        searches.append(ms() - start)
        precondition(matches.count == 0)
      }
      let burstStart = ms()
      var requests: [Task<[BudgetSearchRequest.Match], Never>] = []
      for prefix in ["n", "ne", "nee", "need", "needl", "needle", "Renamed 12"] {
        requests.last?.cancel()
        let request = BudgetSearchRequest(
          query: prefix, language: .english,
          budget: s.budget(for: .poland), company: b[2])
        requests.append(Task { await request.debouncedMatches() })
        try await Task.sleep(for: .milliseconds(10))
      }
      var completed = [UUID]()
      for task in requests { completed += await task.value.map(\.id) }
      let burst = ms() - burstStart
      precondition(completed == [entry.id])
      let hist = f.base.appendingPathComponent("HistoryBench")
      let service = LocalBackupService(directoryURL: hist)
      let backup = AppBackupEnvelope(
        updatedAt: Date(), budgets: b, settings: AppSettings(), selectedBudgetID: .ukraine)
      let url = try service.createSnapshot(backup, label: "manual")
      for i in 1...29 {
        try FileManager.default.copyItem(
          at: url,
          to: url.deletingLastPathComponent().appendingPathComponent(
            "manual-\(i).expenses-backup.json"))
      }
      let reader = LocalBackupService(directoryURL: hist)
      let collapsedStart = ms()
      let collapsed = try await LocalBackupService(directoryURL: hist).metadataAsync(
        includeDetails: false)
      let summary = ms() - collapsedStart
      precondition(
        collapsed.snapshots.count == 30 && collapsed.snapshots.allSatisfy { $0.entryCount == nil })
      let start = ms()
      let metadata = try await reader.metadataAsync()
      let cold = ms() - start
      precondition(
        metadata.snapshots.count == 30 && metadata.snapshots.allSatisfy { $0.entryCount == size })
      let warm = ms()
      _ = try await reader.metadataAsync()
      let cached = ms() - warm
      print(
        "EXPENSES-AUDIT count=\(size) load=\(loads.sorted()[2]) save0=\(saves[0]) save=\(saves.dropFirst().sorted()[5...6].reduce(0,+)/2) metrics=\(totals.sorted()[6]) search=\(searches.sorted()[2]) cold=\(cold) warm=\(cached) open=\(open) collapsed=\(summary) burst=\(burst)"
      )
    }
  }
}
