import Foundation

// Pure billing logic: period windows, token aggregation, spend allocation and
// formatting. Everything here is deterministic and unit-tested in Tests/run.swift.

/// Token counters as reported by OpenCode (input excludes cached input).
struct TokenTotals: Equatable, Codable, Sendable {
  var input = 0
  var output = 0
  var cacheRead = 0
  var cacheWrite = 0

  static func + (lhs: TokenTotals, rhs: TokenTotals) -> TokenTotals {
    TokenTotals(
      input: lhs.input + rhs.input,
      output: lhs.output + rhs.output,
      cacheRead: lhs.cacheRead + rhs.cacheRead,
      cacheWrite: lhs.cacheWrite + rhs.cacheWrite
    )
  }

  static func += (lhs: inout TokenTotals, rhs: TokenTotals) {
    lhs = lhs + rhs
  }

  var cacheTotal: Int { cacheRead + cacheWrite }
  var total: Int { input + output + cacheRead + cacheWrite }
  var isEmpty: Bool { total == 0 }
}

/// Arvan list prices in IRR per single token.
struct ModelPrice: Equatable, Codable, Sendable {
  var input: Double
  var output: Double
  var cacheRead: Double
  var cacheWrite: Double

  func cost(of tokens: TokenTotals) -> Double {
    Double(tokens.input) * input
      + Double(tokens.output) * output
      + Double(tokens.cacheRead) * cacheRead
      + Double(tokens.cacheWrite) * cacheWrite
  }
}

/// One assistant message from OpenCode's local database.
struct UsageRecord: Equatable, Sendable {
  var timestamp: Date
  var model: String
  var tokens: TokenTotals
}

/// Tokens for one period, total and per model.
struct PeriodUsage: Equatable, Sendable {
  var total = TokenTotals()
  var byModel: [String: TokenTotals] = [:]

  mutating func add(_ record: UsageRecord) {
    total += record.tokens
    byModel[record.model, default: TokenTotals()] += record.tokens
  }

  /// Models sorted by cost (descending) when prices are available, else by tokens.
  func modelsSorted(prices: [String: ModelPrice]) -> [String] {
    byModel.keys.sorted { a, b in
      let ca = prices[a]?.cost(of: byModel[a] ?? TokenTotals()) ?? 0
      let cb = prices[b]?.cost(of: byModel[b] ?? TokenTotals()) ?? 0
      if ca != cb { return ca > cb }
      let ta = byModel[a]?.total ?? 0
      let tb = byModel[b]?.total ?? 0
      if ta != tb { return ta > tb }
      return a < b
    }
  }
}

/// Calendar boundaries for the three reporting periods (Asia/Tehran, week starts Saturday).
struct PeriodWindow: Equatable, Sendable {
  var todayStart: Date
  var weekStart: Date
  var monthStart: Date
  var monthEnd: Date
  var previousMonthStart: Date
  var previousMonthEnd: Date

  /// True when the current week began in the previous month, so week spend
  /// needs that month's reported spend as well.
  var weekCrossesMonth: Bool { weekStart < monthStart }
}

/// Which slice of the current month the week falls in.
struct UsageSummary: Equatable, Sendable {
  var today = PeriodUsage()
  var week = PeriodUsage()          // week-to-date (may reach into previous month)
  var weekInMonth = PeriodUsage()   // part of the week inside the current month
  var weekCarryIn = PeriodUsage()   // part of the week before the current month
  var month = PeriodUsage()         // current calendar month
  var previousMonth = PeriodUsage() // previous calendar month
}

/// Arvan-reported monthly usage for the access user.
struct MonthlyUsage: Equatable, Sendable {
  var period: String
  var requests: Int
  var inputTokens: Int
  var outputTokens: Int
  var spendMicroIRR: Double
  var budgetIRR: Double?

  /// Arvan reports spend in micro-IRR; the panel shows IRR.
  var spendIRR: Double { spendMicroIRR / 1_000_000 }
}

/// Everything the UI needs for one render.
struct Snapshot: Equatable, Sendable {
  var updatedAt: Date
  var domainName: String
  var accessUserName: String
  var period: String
  var walletIRR: Double
  var monthSpendIRR: Double
  var monthBudgetIRR: Double?
  var monthRequests: Int
  var todayToman: Double
  var weekToman: Double
  var monthToman: Double
  var today: PeriodUsage
  var week: PeriodUsage
  var month: PeriodUsage
  var prices: [String: ModelPrice]
  var dbRecordCount: Int
  var pricesAvailable: Bool

  var walletToman: Double { Billing.irrToToman(walletIRR) }
  var roundedBalanceToman: Double { Billing.roundedDownTo50k(walletToman) }

  /// Budget usage for the current month, 0...1, when a budget is configured.
  var budgetFraction: Double? {
    guard let budget = monthBudgetIRR, budget > 0 else { return nil }
    return min(max(monthSpendIRR / budget, 0), 1)
  }

  var menuBarTitle: String {
    Billing.menuBarTitle(todayToman: todayToman, balanceToman: walletToman)
  }

  var tooltip: String {
    "Today \(Billing.grouped(todayToman)) Toman · Balance \(Billing.grouped(walletToman)) Toman"
  }
}

enum Billing {
  static let defaultTimeZone = TimeZone(identifier: "Asia/Tehran") ?? TimeZone(secondsFromGMT: 12_600)!

  static func calendar(timeZone: TimeZone = defaultTimeZone) -> Calendar {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = timeZone
    cal.locale = Locale(identifier: "en_US_POSIX")
    return cal
  }

  static func windows(now: Date, calendar: Calendar = Billing.calendar()) -> PeriodWindow {
    let dayStart = calendar.startOfDay(for: now)
    // Gregorian weekday: 1 = Sunday ... 7 = Saturday. Iran's week starts Saturday.
    let weekday = calendar.component(.weekday, from: dayStart)
    let daysSinceSaturday = weekday % 7
    let weekStart = calendar.date(byAdding: .day, value: -daysSinceSaturday, to: dayStart)!
    let monthComponents = calendar.dateComponents([.year, .month], from: dayStart)
    let monthStart = calendar.date(from: monthComponents)!
    let monthEnd = calendar.date(byAdding: .month, value: 1, to: monthStart)!
    let previousMonthStart = calendar.date(byAdding: .month, value: -1, to: monthStart)!
    return PeriodWindow(
      todayStart: dayStart,
      weekStart: weekStart,
      monthStart: monthStart,
      monthEnd: monthEnd,
      previousMonthStart: previousMonthStart,
      previousMonthEnd: monthStart
    )
  }

  static func periodString(for date: Date, calendar: Calendar = Billing.calendar()) -> String {
    let c = calendar.dateComponents([.year, .month], from: date)
    return String(format: "%04d%02d", c.year ?? 0, c.month ?? 0)
  }

  static func aggregate(
    records: [UsageRecord],
    now: Date,
    calendar: Calendar = Billing.calendar()
  ) -> UsageSummary {
    let w = windows(now: now, calendar: calendar)
    var summary = UsageSummary()
    for record in records {
      let ts = record.timestamp
      guard ts < w.monthEnd, ts <= now else { continue }
      if ts >= w.previousMonthStart && ts < w.previousMonthEnd {
        summary.previousMonth.add(record)
      }
      if ts >= w.monthStart {
        summary.month.add(record)
      }
      if ts >= w.weekStart {
        summary.week.add(record)
        if ts >= w.monthStart {
          summary.weekInMonth.add(record)
        } else {
          summary.weekCarryIn.add(record)
        }
      }
      if ts >= w.todayStart {
        summary.today.add(record)
      }
    }
    return summary
  }

  static func weightedCost(_ usage: PeriodUsage, prices: [String: ModelPrice]) -> Double {
    usage.byModel.reduce(0) { partial, entry in
      partial + (prices[entry.key]?.cost(of: entry.value) ?? 0)
    }
  }

  /// Allocates Arvan's reported monthly spend to shorter periods by token-cost
  /// share. Arvan's per-user usage endpoint only reports monthly spend, so the
  /// month figure is exact and today/week are a share of that exact figure
  /// (never an independent token × list-price estimate).
  static func snapshot(
    now: Date,
    walletIRR: Double,
    usage: MonthlyUsage,
    previousMonthSpendIRR: Double?,
    records: [UsageRecord],
    prices: [String: ModelPrice],
    domainName: String,
    accessUserName: String,
    calendar: Calendar = Billing.calendar()
  ) -> Snapshot {
    let pricedRecords: [UsageRecord]
    if prices.isEmpty {
      pricedRecords = []
    } else {
      pricedRecords = records.filter { prices[$0.model] != nil }
    }
    let summary = aggregate(records: pricedRecords, now: now, calendar: calendar)
    let monthCost = weightedCost(summary.month, prices: prices)
    let monthSpendIRR = usage.spendIRR
    let monthToman = irrToToman(monthSpendIRR)

    var todaySpendIRR = 0.0
    var weekSpendIRR = 0.0
    if monthCost > 0 {
      todaySpendIRR = monthSpendIRR * weightedCost(summary.today, prices: prices) / monthCost
      weekSpendIRR = monthSpendIRR * weightedCost(summary.weekInMonth, prices: prices) / monthCost
    }
    if !summary.weekCarryIn.total.isEmpty, let previousSpend = previousMonthSpendIRR {
      let previousCost = weightedCost(summary.previousMonth, prices: prices)
      if previousCost > 0 {
        weekSpendIRR += previousSpend * weightedCost(summary.weekCarryIn, prices: prices) / previousCost
      }
    }
    // Defensive clamps: rounding and skewed local logs must not invent money.
    todaySpendIRR = min(max(todaySpendIRR, 0), monthSpendIRR)
    weekSpendIRR = max(weekSpendIRR, todaySpendIRR)

    return Snapshot(
      updatedAt: now,
      domainName: domainName,
      accessUserName: accessUserName,
      period: usage.period,
      walletIRR: walletIRR,
      monthSpendIRR: monthSpendIRR,
      monthBudgetIRR: usage.budgetIRR,
      monthRequests: usage.requests,
      todayToman: irrToToman(todaySpendIRR),
      weekToman: irrToToman(weekSpendIRR),
      monthToman: monthToman,
      today: summary.today,
      week: summary.week,
      month: summary.month,
      prices: prices,
      dbRecordCount: pricedRecords.count,
      pricesAvailable: !prices.isEmpty
    )
  }

  // MARK: - Formatting

  static func irrToToman(_ irr: Double) -> Double { irr / 10 }

  static func roundedDownTo50k(_ toman: Double) -> Double {
    guard toman > 0 else { return 0 }
    return floor(toman / 50_000) * 50_000
  }

  /// Compact number for the menu bar and token columns: 950, 166K, 1.23M.
  static func compact(_ value: Double) -> String {
    let v = abs(value)
    if v >= 1_000_000 { return trimDecimal(v / 1_000_000) + "M" }
    if v >= 1_000 { return trimDecimal(v / 1_000) + "K" }
    return String(format: "%.0f", value)
  }

  private static func trimDecimal(_ value: Double) -> String {
    let text: String
    if value >= 100 {
      text = String(format: "%.0f", value)
    } else if value >= 10 {
      text = String(format: "%.1f", value)
    } else {
      text = String(format: "%.2f", value)
    }
    if text.contains(".") {
      var s = text
      while s.hasSuffix("0") { s.removeLast() }
      if s.hasSuffix(".") { s.removeLast() }
      return s
    }
    return text
  }

  /// Full number with thousands separators, e.g. 504,024.
  static func grouped(_ value: Double, fractionDigits: Int = 0) -> String {
    let formatter = NumberFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.numberStyle = .decimal
    formatter.groupingSeparator = ","
    formatter.usesGroupingSeparator = true
    formatter.minimumFractionDigits = fractionDigits
    formatter.maximumFractionDigits = fractionDigits
    return formatter.string(from: NSNumber(value: value)) ?? String(format: "%.\(fractionDigits)f", value)
  }

  static func menuBarTitle(todayToman: Double, balanceToman: Double) -> String {
    let today = compact(max(0, todayToman))
    let left = compact(roundedDownTo50k(balanceToman))
    return "\(today) · \(left)"
  }

  /// One-line token summary used in the dropdown.
  static func tokenLine(_ tokens: TokenTotals) -> String {
    var parts = [
      "\(compact(Double(tokens.input))) in",
      "\(compact(Double(tokens.output))) out",
    ]
    if tokens.cacheTotal > 0 {
      parts.append("\(compact(Double(tokens.cacheTotal))) cache")
    }
    return parts.joined(separator: " · ")
  }
}
