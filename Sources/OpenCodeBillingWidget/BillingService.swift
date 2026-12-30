import Foundation

struct RefreshOutcome: Sendable {
  let snapshot: Snapshot?
  let error: String?
  let nextDelay: TimeInterval
  let failureCount: Int
}

enum ServiceError: LocalizedError {
  case message(String)

  var errorDescription: String? {
    switch self {
    case .message(let text): return text
    }
  }
}

/// Fetches Arvan billing data and joins it with local OpenCode token logs.
/// Refreshes are serialized by the actor; failures back off exponentially
/// (honouring Retry-After) so the widget stays friendly to Arvan's rate limits.
actor BillingService {
  static let refreshInterval: TimeInterval = 20
  static let maxBackoff: TimeInterval = 300
  private static let priceTTL: TimeInterval = 6 * 3600

  private struct ResolvedTargets: Sendable {
    let domainID: String
    let domainName: String
    let userID: String
    let userName: String
    let budgetIRR: Double?
    let modelIDs: [String]?
  }

  private struct PriceCache: Codable {
    var fetchedAt: Date
    var prices: [String: ModelPrice]
  }

  private let config: Config
  private let client: ArvanClient
  private var targets: ResolvedTargets?
  private var cachedPrices: PriceCache?
  /// Arvan-reported usage per period. Past months are final, so they are kept
  /// for the lifetime of the process; the current month is always re-fetched.
  private var monthlyUsage: [String: MonthlyUsage] = [:]
  private var failureCount = 0

  private var priceFileURL: URL {
    config.supportDirectory.appendingPathComponent("prices.json")
  }

  init(config: Config) {
    self.config = config
    self.client = ArvanClient(apiKey: config.apiKey)
    if let data = try? Data(contentsOf: config.supportDirectory.appendingPathComponent("prices.json")),
       let cache = try? JSONDecoder().decode(PriceCache.self, from: data) {
      self.cachedPrices = cache
    }
  }

  /// Refreshes wallet, current-month usage and the spend for `range` (defaults
  /// to today). Other months the range touches are fetched once from Arvan
  /// and cached in memory.
  func refresh(range requestedRange: SpendRange? = nil, now: Date = Date()) async -> RefreshOutcome {
    do {
      let targets = try await resolveTargets()
      let wallet = try await client.wallet()
      let calendar = Billing.calendar()

      let currentUsage = try await client.usage(domainID: targets.domainID, userID: targets.userID)
      monthlyUsage[currentUsage.period] = currentUsage

      let selection = (requestedRange ?? SpendRange.today(now: now, calendar: calendar))
        .clamped(now: now, calendar: calendar)
      for period in Billing.periodsCovered(by: selection, calendar: calendar) {
        guard period != currentUsage.period else { continue }
        if monthlyUsage[period] == nil {
          monthlyUsage[period] = try await client.usage(
            domainID: targets.domainID,
            userID: targets.userID,
            period: period
          )
        }
      }

      let prices = await prices(for: targets.modelIDs, now: now)
      let records = OpenCodeUsage.load(dbPath: config.opencodeDBPath)
      let snapshot = Billing.snapshot(
        now: now,
        walletIRR: wallet.balanceIRR,
        currentUsage: currentUsage,
        monthlyUsage: monthlyUsage,
        range: selection,
        records: records,
        prices: prices,
        domainName: targets.domainName,
        accessUserName: targets.userName,
        calendar: calendar
      )
      failureCount = 0
      return RefreshOutcome(snapshot: snapshot, error: nil, nextDelay: Self.refreshInterval, failureCount: 0)
    } catch {
      if let arvan = error as? ArvanError, arvan.status == 404 {
        targets = nil // domain/user ids may have changed; resolve again next time
        monthlyUsage.removeAll()
      }
      failureCount += 1
      var delay = min(Self.maxBackoff, Self.refreshInterval * pow(2, Double(failureCount - 1)))
      if let arvan = error as? ArvanError, let retryAfter = arvan.retryAfter {
        delay = max(delay, min(retryAfter, Self.maxBackoff))
      }
      return RefreshOutcome(
        snapshot: nil,
        error: Self.describe(error),
        nextDelay: delay,
        failureCount: failureCount
      )
    }
  }

  private func resolveTargets() async throws -> ResolvedTargets {
    if let targets { return targets }
    let domains = try await client.domains()
    guard let domain = domains.first(where: { $0.name == config.domainName }) ?? domains.first else {
      throw ServiceError.message("No AIaaS domain found for this Arvan account.")
    }
    let users = try await client.accessUsers(domainID: domain.id)
    guard let user = users.first(where: { $0.name == config.accessUserName }) else {
      let names = users.map(\.name).joined(separator: ", ")
      throw ServiceError.message("AIaaS user “\(config.accessUserName)” not found in “\(domain.name)” (found: \(names.isEmpty ? "none" : names)).")
    }
    let resolved = ResolvedTargets(
      domainID: domain.id,
      domainName: domain.name,
      userID: user.id,
      userName: user.name,
      budgetIRR: user.budgetIRR,
      modelIDs: user.modelIDs
    )
    targets = resolved
    return resolved
  }

  /// Returns model prices keyed by Arvan model name, limited to the models the
  /// access user may call. Uses a 6-hour disk cache and keeps stale prices if
  /// the catalogue request fails.
  private func prices(for modelIDs: [String]?, now: Date) async -> [String: ModelPrice] {
    if let cache = cachedPrices, !cache.prices.isEmpty, now.timeIntervalSince(cache.fetchedAt) < Self.priceTTL {
      return cache.prices
    }
    do {
      let models = try await client.models()
      var map: [String: ModelPrice] = [:]
      if let modelIDs, !modelIDs.isEmpty {
        for model in models where modelIDs.contains(model.id) {
          if let price = model.modelPrice { map[model.name] = price }
        }
      }
      if map.isEmpty {
        for model in models {
          if let price = model.modelPrice { map[model.name] = price }
        }
      }
      if !map.isEmpty {
        let cache = PriceCache(fetchedAt: now, prices: map)
        cachedPrices = cache
        persist(cache)
        return map
      }
    } catch {
      // Fall through to stale cache.
    }
    return cachedPrices?.prices ?? [:]
  }

  private func persist(_ cache: PriceCache) {
    do {
      try FileManager.default.createDirectory(at: config.supportDirectory, withIntermediateDirectories: true)
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
      let data = try encoder.encode(cache)
      try data.write(to: priceFileURL, options: .atomic)
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: priceFileURL.path)
    } catch {
      // Non-fatal: prices stay cached in memory.
    }
  }

  private static func describe(_ error: Error) -> String {
    if let localized = error as? LocalizedError, let description = localized.errorDescription {
      return description
    }
    return error.localizedDescription
  }

  /// Human-readable dump used by `--snapshot` and tests.
  static func diagnosticText(for outcome: RefreshOutcome) -> String {
    var lines: [String] = []
    if let error = outcome.error {
      lines.append("error: \(error)")
      lines.append("retry in: \(Int(outcome.nextDelay))s (failure #\(outcome.failureCount))")
    }
    guard let s = outcome.snapshot else { return lines.joined(separator: "\n") }
    lines.append("updated: \(ISO8601DateFormatter().string(from: s.updatedAt))")
    lines.append("target: domain=\(s.domainName) access_user=\(s.accessUserName) period=\(s.period)")
    lines.append("menu bar: \(s.menuBarTitle)")
    lines.append("wallet: \(Billing.grouped(s.walletToman)) Toman (rounded \(Billing.grouped(s.roundedBalanceToman)))")
    lines.append("today: \(Billing.grouped(s.todayToman)) Toman | \(Billing.tokenLine(s.today.total))")
    let r = s.range
    lines.append("range: \(Billing.isoDay(r.range.fromDay)) → \(Billing.isoDay(r.range.toDay)) (Asia/Tehran) | \(Billing.grouped(r.spendToman)) Toman\(r.isExact ? "" : " (allocated)") | \(Billing.tokenLine(r.usage.total))")
    for month in r.months {
      let kind = month.isWholeMonth ? "whole month, Arvan reported" : "partial month, allocated share"
      lines.append("  \(month.period): \(Billing.grouped(Billing.irrToToman(month.allocatedSpendIRR))) Toman of \(Billing.grouped(Billing.irrToToman(month.reportedSpendIRR))) reported | \(month.requests) requests | \(kind)")
    }
    let budget = s.monthBudgetIRR.map { " / budget \(Billing.grouped($0 / 10)) Toman (\(Int((s.budgetFraction ?? 0) * 100))%)" } ?? ""
    lines.append("month: \(Billing.grouped(s.monthToman)) Toman\(budget) | \(s.monthRequests) requests | \(Billing.tokenLine(s.month.total))")
    if let fraction = s.budgetFraction {
      lines.append(String(format: "budget used: %.1f%%", fraction * 100))
    }
    lines.append("prices: \(s.pricesAvailable ? "\(s.prices.count) model(s)" : "unavailable (partial months and today cannot be allocated)")")
    lines.append("opencode records: \(s.dbRecordCount)")
    for model in r.usage.modelsSorted(prices: s.prices) {
      let t = r.usage.byModel[model] ?? TokenTotals()
      lines.append("  \(model): in \(t.input) out \(t.output) cache_read \(t.cacheRead) cache_write \(t.cacheWrite)")
    }
    return lines.joined(separator: "\n")
  }
}
