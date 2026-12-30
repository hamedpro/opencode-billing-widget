import Foundation

// Pure billing logic: day ranges, token aggregation, spend allocation and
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

  mutating func merge(_ other: PeriodUsage) {
    total += other.total
    for (model, tokens) in other.byModel {
      byModel[model, default: TokenTotals()] += tokens
    }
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

/// Day-granular selection in the billing calendar (Asia/Tehran). Both days are
/// inclusive; `fromDay` and `toDay` are start-of-day instants.
struct SpendRange: Equatable, Sendable {
  var fromDay: Date
  var toDay: Date

  static func today(now: Date, calendar: Calendar = Billing.calendar()) -> SpendRange {
    let day = calendar.startOfDay(for: now)
    return SpendRange(fromDay: day, toDay: day)
  }

  /// Keeps the selection within reported time (no future days) and from <= to.
  func clamped(now: Date, calendar: Calendar = Billing.calendar()) -> SpendRange {
    let today = calendar.startOfDay(for: now)
    let from = min(calendar.startOfDay(for: fromDay), today)
    var to = min(calendar.startOfDay(for: toDay), today)
    if to < from { to = from }
    return SpendRange(fromDay: from, toDay: to)
  }
}

/// Calendar boundaries for "today" and the current month.
struct PeriodWindow: Equatable, Sendable {
  var todayStart: Date
  var monthStart: Date
  var monthEnd: Date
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

/// One calendar month intersected with the selected range.
struct RangeMonth: Equatable, Sendable {
  var period: String
  var reportedSpendIRR: Double
  var requests: Int
  /// Spend attributed to the selected portion of this month.
  var allocatedSpendIRR: Double
  /// True when the selection covers the whole month (or the whole month to
  /// date for the current month), so `allocatedSpendIRR == reportedSpendIRR`.
  var isWholeMonth: Bool
  /// Tokens recorded inside the selected portion of this month.
  var usage: PeriodUsage
}

/// Spend and tokens for the selected day range.
struct RangeResult: Equatable, Sendable {
  var range: SpendRange
  var spendIRR: Double
  var usage: PeriodUsage
  var months: [RangeMonth]

  var spendToman: Double { Billing.irrToToman(spendIRR) }

  /// True when every covered month is whole, i.e. the total is exactly
  /// Arvan's reported spend with no token-cost allocation involved.
  var isExact: Bool { !months.isEmpty && months.allSatisfy(\.isWholeMonth) }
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
  var month: PeriodUsage
  var todayToman: Double
  var today: PeriodUsage
  var range: RangeResult
  var prices: [String: ModelPrice]
  var dbRecordCount: Int
  var pricesAvailable: Bool

  var walletToman: Double { Billing.irrToToman(walletIRR) }
  var roundedBalanceToman: Double { Billing.roundedDownTo50k(walletToman) }
  var monthToman: Double { Billing.irrToToman(monthSpendIRR) }

  /// Budget usage for the current month, 0...1, when a budget is configured.
  var budgetFraction: Double? {
    guard let budget = monthBudgetIRR, budget > 0 else { return nil }
    return min(max(monthSpendIRR / budget, 0), 1)
  }

  /// Menu bar always tracks today, independent of the range selected in the dropdown.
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
    let todayStart = calendar.startOfDay(for: now)
    let monthComponents = calendar.dateComponents([.year, .month], from: todayStart)
    let monthStart = calendar.date(from: monthComponents)!
    let monthEnd = calendar.date(byAdding: .month, value: 1, to: monthStart)!
    return PeriodWindow(todayStart: todayStart, monthStart: monthStart, monthEnd: monthEnd)
  }

  static func periodString(for date: Date, calendar: Calendar = Billing.calendar()) -> String {
    let c = calendar.dateComponents([.year, .month], from: date)
    return String(format: "%04d%02d", c.year ?? 0, c.month ?? 0)
  }

  /// Arvan period strings (`YYYYMM`) for every month the range touches, oldest first.
  static func periodsCovered(by range: SpendRange, calendar: Calendar = Billing.calendar()) -> [String] {
    let first = calendar.date(from: calendar.dateComponents([.year, .month], from: range.fromDay))!
    let last = calendar.date(from: calendar.dateComponents([.year, .month], from: range.toDay))!
    var periods: [String] = []
    var cursor = first
    while cursor <= last {
      periods.append(periodString(for: cursor, calendar: calendar))
      cursor = calendar.date(byAdding: .month, value: 1, to: cursor)!
    }
    return periods
  }

  static func weightedCost(_ usage: PeriodUsage, prices: [String: ModelPrice]) -> Double {
    usage.byModel.reduce(0) { partial, entry in
      partial + (prices[entry.key]?.cost(of: entry.value) ?? 0)
    }
  }

  /// Spend and tokens for an arbitrary day range.
  ///
  /// Arvan's per-user usage endpoint only reports monthly spend, so each month
  /// the range touches is handled like this:
  /// - whole month (or the whole current month to date): Arvan's reported spend
  ///   for that month, exactly;
  /// - partial month: that month's reported spend × the share of the month's
  ///   token cost that falls inside the range (per Arvan list prices). If the
  ///   month has no local token cost there is no share to compute and the
  ///   partial month contributes 0.
  ///
  /// A whole month never needs local records: the reported spend is used even
  /// if OpenCode's database is empty.
  static func rangeResult(
    range: SpendRange,
    now: Date,
    monthlyUsage: [String: MonthlyUsage],
    records: [UsageRecord],
    prices: [String: ModelPrice],
    calendar: Calendar = Billing.calendar()
  ) -> RangeResult {
    let selection = range.clamped(now: now, calendar: calendar)
    let rangeStart = selection.fromDay
    let dayAfterTo = calendar.date(byAdding: .day, value: 1, to: selection.toDay)!
    // Nothing after `now` has been reported or recorded yet.
    let endExclusive = min(dayAfterTo, now)

    let periods = periodsCovered(by: selection, calendar: calendar)
    let periodSet = Set(periods)

    var fullUsageByPeriod: [String: PeriodUsage] = [:]
    var rangeUsageByPeriod: [String: PeriodUsage] = [:]
    for record in records {
      let ts = record.timestamp
      guard ts <= now, prices[record.model] != nil else { continue }
      let period = periodString(for: ts, calendar: calendar)
      guard periodSet.contains(period) else { continue }
      fullUsageByPeriod[period, default: PeriodUsage()].add(record)
      if ts >= rangeStart && ts < endExclusive {
        rangeUsageByPeriod[period, default: PeriodUsage()].add(record)
      }
    }

    var result = RangeResult(range: selection, spendIRR: 0, usage: PeriodUsage(), months: [])
    guard let firstMonth = calendar.date(from: calendar.dateComponents([.year, .month], from: rangeStart)) else {
      return result
    }
    var cursor = firstMonth
    while cursor <= selection.toDay {
      let period = periodString(for: cursor, calendar: calendar)
      let monthEnd = calendar.date(byAdding: .month, value: 1, to: cursor)!
      let monthUsage = monthlyUsage[period]
      let reported = monthUsage?.spendIRR ?? 0
      let fullUsage = fullUsageByPeriod[period] ?? PeriodUsage()
      let fullCost = weightedCost(fullUsage, prices: prices)
      let rangeUsage = rangeUsageByPeriod[period] ?? PeriodUsage()
      let rangeCost = weightedCost(rangeUsage, prices: prices)

      // The current month only has data up to `now`; a past month has all of it.
      let monthEndEffective = min(monthEnd, now)
      let isWholeMonth = rangeStart <= cursor && endExclusive >= monthEndEffective

      let allocated: Double
      if reported <= 0 {
        allocated = 0
      } else if fullCost > 0 {
        allocated = min(max(reported * rangeCost / fullCost, 0), reported)
      } else if isWholeMonth {
        allocated = reported
      } else {
        allocated = 0
      }

      result.months.append(
        RangeMonth(
          period: period,
          reportedSpendIRR: reported,
          requests: monthUsage?.requests ?? 0,
          allocatedSpendIRR: allocated,
          isWholeMonth: isWholeMonth,
          usage: rangeUsage
        )
      )
      result.spendIRR += allocated
      result.usage.merge(rangeUsage)
      cursor = monthEnd
    }
    return result
  }

  /// Builds a full snapshot: current-month budget/today figures plus the
  /// selected range. `monthlyUsage` must contain every period the range
  /// touches; `currentUsage` always wins for the current month.
  static func snapshot(
    now: Date,
    walletIRR: Double,
    currentUsage: MonthlyUsage,
    monthlyUsage: [String: MonthlyUsage],
    range: SpendRange,
    records: [UsageRecord],
    prices: [String: ModelPrice],
    domainName: String,
    accessUserName: String,
    calendar: Calendar = Billing.calendar()
  ) -> Snapshot {
    let pricedRecords = prices.isEmpty ? [] : records.filter { prices[$0.model] != nil }
    let window = windows(now: now, calendar: calendar)

    var monthUsage = PeriodUsage()
    var todayUsage = PeriodUsage()
    for record in pricedRecords where record.timestamp >= window.monthStart && record.timestamp < window.monthEnd && record.timestamp <= now {
      monthUsage.add(record)
      if record.timestamp >= window.todayStart {
        todayUsage.add(record)
      }
    }

    let monthSpendIRR = currentUsage.spendIRR
    let monthCost = weightedCost(monthUsage, prices: prices)
    var todaySpendIRR = 0.0
    if monthCost > 0 {
      todaySpendIRR = min(max(monthSpendIRR * weightedCost(todayUsage, prices: prices) / monthCost, 0), monthSpendIRR)
    }

    var usageByPeriod = monthlyUsage
    usageByPeriod[currentUsage.period] = currentUsage
    let currentPeriod = periodString(for: now, calendar: calendar)
    if usageByPeriod[currentPeriod] == nil {
      usageByPeriod[currentPeriod] = currentUsage
    }

    let rangeResult = rangeResult(
      range: range,
      now: now,
      monthlyUsage: usageByPeriod,
      records: pricedRecords,
      prices: prices,
      calendar: calendar
    )

    return Snapshot(
      updatedAt: now,
      domainName: domainName,
      accessUserName: accessUserName,
      period: currentUsage.period,
      walletIRR: walletIRR,
      monthSpendIRR: monthSpendIRR,
      monthBudgetIRR: currentUsage.budgetIRR,
      monthRequests: currentUsage.requests,
      month: monthUsage,
      todayToman: irrToToman(todaySpendIRR),
      today: todayUsage,
      range: rangeResult,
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

  /// ISO calendar day in the billing timezone, e.g. 2026-12-31.
  static func isoDay(_ date: Date, calendar: Calendar = Billing.calendar()) -> String {
    let c = calendar.dateComponents([.year, .month, .day], from: date)
    return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
  }

  private static let shortDayFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = defaultTimeZone
    formatter.dateFormat = "d MMM yyyy"
    return formatter
  }()

  /// Human label for the range, e.g. "31 Dec 2026" or "20 Jan 2025 – 20 Dec 2026".
  static func rangeLabel(fromDay: Date, toDay: Date) -> String {
    let from = shortDayFormatter.string(from: fromDay)
    let to = shortDayFormatter.string(from: toDay)
    return from == to ? from : "\(from) – \(to)"
  }
}
