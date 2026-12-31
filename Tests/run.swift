import Foundation
import SQLite3

@main
struct TestRunner {
  static var failures = 0
  static var checks = 0

  static func expect(_ condition: Bool, _ message: String, line: UInt = #line) {
    checks += 1
    if !condition {
      failures += 1
      print("FAIL line \(line): \(message)")
    }
  }

  static func equal<T: Equatable>(_ actual: T, _ expected: T, _ message: String = "", line: UInt = #line) {
    checks += 1
    if actual != expected {
      failures += 1
      print("FAIL line \(line): \(message) — got \(actual), expected \(expected)")
    }
  }

  static func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, calendar: Calendar = Billing.calendar()) -> Date {
    calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
  }

  static func day(_ year: Int, _ month: Int, _ day: Int, calendar: Calendar = Billing.calendar()) -> Date {
    date(year, month, day, 0, 0, calendar: calendar)
  }

  static func main() {
    let cal = Billing.calendar()
    testFormatting()
    testWindows(cal)
    testSpendRange(cal)
    testSnapshotAllocation(cal)
    testRangeAcrossMonths(cal)
    testConfig()
    testOpenCodeParsing()
    testSQLiteRead()

    if failures == 0 {
      print("ok — \(checks) checks passed")
    } else {
      print("\(failures) failure(s) out of \(checks) checks")
      exit(1)
    }
  }

  // MARK: Tests

  static func testFormatting() {
    equal(Billing.irrToToman(5_040_244), 504_024.4, "IRR to Toman")

    equal(Billing.compact(0), "0")
    equal(Billing.compact(950), "950")
    equal(Billing.compact(999), "999")
    equal(Billing.compact(1_000), "1K")
    equal(Billing.compact(1_250), "1.25K")
    equal(Billing.compact(17_760), "17.8K")
    equal(Billing.compact(166_000), "166K")
    equal(Billing.compact(1_234_567), "1.23M")
    equal(Billing.compact(48_600_000), "48.6M")

    equal(Billing.compact(452_000), "452K")
    equal(Billing.compact(452_600), "453K")
    equal(Billing.grouped(504_024), "504,024")
    equal(Billing.grouped(1_234_567.8), "1,234,568")
    equal(Billing.menuBarTitle(todayToman: 166_123, balanceToman: 504_024.4), "166K · 504K", "balance rounded to nearest thousand")
    equal(Billing.menuBarTitle(todayToman: 166_123, balanceToman: 452_321), "166K · 452K", "balance is K, not floored to 50K")
    equal(Billing.menuBarTitle(todayToman: 0, balanceToman: 40_000), "0 · 40K", "small balance still shows in K")
    equal(Billing.menuBarTitle(todayToman: -5, balanceToman: -1), "0 · 0", "negative clamps to zero")

    let line = Billing.tokenLine(TokenTotals(input: 533_000, output: 129_000, cacheRead: 17_760_000, cacheWrite: 0))
    equal(line, "533K in · 129K out · 17.8M cache", "token line")
    equal(Billing.tokenLine(TokenTotals(input: 100, output: 50)), "100 in · 50 out", "token line without cache")
  }

  static func testWindows(_ cal: Calendar) {
    // Thursday 2026-12-31 02:19 in Tehran.
    let thursday = date(2026, 12, 31, 2, 19)
    let w = Billing.windows(now: thursday, calendar: cal)
    equal(w.todayStart, date(2026, 12, 31, 0, 0), "today start")
    equal(w.monthStart, date(2026, 12, 1, 0, 0), "month start")
    equal(w.monthEnd, date(2027, 1, 1, 0, 0), "month end")
    equal(Billing.periodString(for: thursday, calendar: cal), "202612")

    // Tehran midnight differs from UTC midnight.
    let utc = ISO8601DateFormatter().date(from: "2026-12-30T22:49:00Z")!
    let utcWindows = Billing.windows(now: utc, calendar: cal)
    equal(utcWindows.todayStart, date(2026, 12, 31, 0, 0), "UTC evening is already next day in Tehran")
    equal(utcWindows.todayStart.timeIntervalSince1970, 1_798_662_600, "Tehran midnight epoch")

    equal(Billing.isoDay(thursday, calendar: cal), "2026-12-31", "ISO day")
    equal(
      Billing.rangeLabel(fromDay: day(2026, 12, 31), toDay: day(2026, 12, 31)),
      "31 Dec 2026",
      "single-day label"
    )
    equal(
      Billing.rangeLabel(fromDay: day(2025, 1, 20), toDay: day(2026, 12, 20)),
      "20 Jan 2025 – 20 Dec 2026",
      "multi-day label"
    )
  }

  static func testSpendRange(_ cal: Calendar) {
    let now = date(2027, 1, 1, 12, 0)

    // Default selection is today..today.
    let today = SpendRange.today(now: now, calendar: cal)
    equal(today.fromDay, day(2027, 1, 1), "default from is today")
    equal(today.toDay, day(2027, 1, 1), "default to is today")

    equal(
      Billing.periodsCovered(by: SpendRange(fromDay: day(2026, 12, 26), toDay: day(2027, 1, 2)), calendar: cal),
      ["202612", "202701"],
      "range crossing a month boundary"
    )
    equal(Billing.periodsCovered(by: today, calendar: cal), ["202701"], "single-day range")

    let long = Billing.periodsCovered(by: SpendRange(fromDay: day(2025, 1, 20), toDay: day(2026, 12, 20)), calendar: cal)
    equal(long.count, 24, "20 Jan 2025 → 20 Dec 2026 spans 24 months")
    equal(long.first, "202501", "long range first period")
    equal(long.last, "202612", "long range last period")

    // Future days are clamped to today.
    let future = SpendRange(fromDay: day(2027, 1, 1), toDay: day(2027, 3, 5)).clamped(now: now, calendar: cal)
    equal(future.fromDay, day(2027, 1, 1), "today stays")
    equal(future.toDay, day(2027, 1, 1), "future end clamps to today")
    let futureStart = SpendRange(fromDay: day(2027, 2, 10), toDay: day(2027, 2, 12)).clamped(now: now, calendar: cal)
    equal(futureStart.fromDay, day(2027, 1, 1), "future start clamps to today")
    equal(futureStart.toDay, day(2027, 1, 1), "future range collapses to today")

    // Reversed past input becomes from == to.
    let reversed = SpendRange(fromDay: day(2026, 12, 29), toDay: day(2026, 12, 20)).clamped(now: now, calendar: cal)
    equal(reversed.fromDay, day(2026, 12, 29), "from kept")
    equal(reversed.toDay, day(2026, 12, 29), "to raised to from")
    // Reversed input whose end is in the future clamps the end to today.
    let reversedFuture = SpendRange(fromDay: day(2026, 12, 20), toDay: day(2027, 1, 5)).clamped(now: now, calendar: cal)
    equal(reversedFuture.fromDay, day(2026, 12, 20), "future reversed from kept")
    equal(reversedFuture.toDay, day(2027, 1, 1), "future reversed to clamps to today")
  }

  static func testSnapshotAllocation(_ cal: Calendar) {
    let model = "DeepSeek-V4.1-Flash-1214"
    let prices = [model: ModelPrice(input: 1.0, output: 2.0, cacheRead: 0.1, cacheWrite: 1.0)]
    let now = date(2026, 12, 31, 2, 19, calendar: cal)
    let records = [
      UsageRecord(timestamp: date(2026, 12, 30, 19, 0, calendar: cal), model: model, tokens: TokenTotals(input: 1_000_000)),
      UsageRecord(timestamp: date(2026, 12, 31, 1, 0, calendar: cal), model: model, tokens: TokenTotals(input: 3_000_000)),
      // Another provider's model must not dilute Arvan's spend split.
      UsageRecord(timestamp: date(2026, 12, 31, 1, 30, calendar: cal), model: "gpt-4o", tokens: TokenTotals(input: 9_000_000)),
    ]
    let usage = MonthlyUsage(period: "202612", requests: 42, inputTokens: 4_000_000, outputTokens: 0, spendMicroIRR: 4_000_000 * 1_000_000, budgetIRR: 6_000_000)

    func makeSnapshot(
      range: SpendRange,
      usage: MonthlyUsage = usage,
      monthly: [String: MonthlyUsage] = [:],
      records: [UsageRecord] = records,
      prices: [String: ModelPrice] = prices,
      walletIRR: Double = 5_040_244
    ) -> Snapshot {
      Billing.snapshot(
        now: now,
        walletIRR: walletIRR,
        currentUsage: usage,
        monthlyUsage: monthly,
        range: range,
        records: records,
        prices: prices,
        domainName: "personal",
        accessUserName: "opencode",
        calendar: cal
      )
    }

    // Default range: today..today. Month spend is Arvan's reported 4,000,000 IRR
    // (= 400,000 Toman); today holds 3M of the month's 4M token cost.
    let snap = makeSnapshot(range: SpendRange.today(now: now, calendar: cal))
    equal(snap.monthToman, 400_000, "month uses reported spend")
    equal(snap.todayToman, 300_000, "today is 3/4 of month cost")
    equal(snap.range.spendToman, 300_000, "today's range equals today's spend")
    expect(!snap.range.isExact, "a single day inside the month is an allocated share")
    equal(snap.range.months.count, 1, "today touches one month")
    equal(snap.range.months.first?.period, "202612", "today's month period")
    equal(snap.range.months.first?.isWholeMonth, false, "today is not the whole month")
    equal(snap.range.months.first?.reportedSpendIRR, 4_000_000, "reported month spend in IRR")
    equal(snap.range.usage.total.input, 3_000_000, "range tokens exclude unpriced model and other days")
    equal(snap.dbRecordCount, 2, "unpriced model excluded")
    equal(snap.month.byModel["gpt-4o"], nil, "other provider not in breakdown")
    equal(snap.range.usage.byModel["gpt-4o"], nil, "other provider not in range breakdown")
    equal(snap.range.usage.modelsSorted(prices: prices), [model], "model order")
    equal(snap.monthRequests, 42, "requests from Arvan")
    equal(snap.walletToman, 504_024.4, "wallet in Toman")
    equal(snap.menuBarTitle, "300K · 504K", "menu bar title still tracks today")
    expect(abs((snap.budgetFraction ?? 0) - 4_000_000.0 / 6_000_000.0) < 1e-9, "budget fraction")
    equal(snap.period, "202612", "period")

    // Dec 30..31 covers the whole month's recorded cost, so the allocation
    // returns the whole reported spend, but it is not a whole-month selection.
    let twoDays = makeSnapshot(range: SpendRange(fromDay: day(2026, 12, 30), toDay: day(2026, 12, 31)))
    equal(twoDays.range.spendToman, 400_000, "two days covering all cost allocate the full reported spend")
    equal(twoDays.range.usage.total.input, 4_000_000, "two-day tokens")
    expect(!twoDays.range.isExact, "Dec 30-31 does not cover Dec 1-29")
    equal(twoDays.todayToman, 300_000, "menu bar today unchanged by the range")

    // Dec 1..31 is the whole current month to date: exact reported spend, no
    // allocation needed. This holds even without prices or local records.
    let wholeMonth = makeSnapshot(range: SpendRange(fromDay: day(2026, 12, 1), toDay: day(2026, 12, 31)))
    expect(wholeMonth.range.isExact, "whole month-to-date is exact")
    equal(wholeMonth.range.spendToman, 400_000, "whole month reported spend")
    equal(wholeMonth.range.months.first?.allocatedSpendIRR, 4_000_000, "whole month allocated == reported")

    // Without prices the reported whole month still shows, but partial ranges
    // and today cannot be allocated.
    let noPrices = makeSnapshot(
      range: SpendRange.today(now: now, calendar: cal),
      records: records,
      prices: [:],
      walletIRR: 0
    )
    equal(noPrices.monthToman, 400_000, "month without prices")
    equal(noPrices.todayToman, 0, "today without prices")
    equal(noPrices.range.spendToman, 0, "today's range without prices")
    expect(noPrices.range.usage.total.isEmpty, "no tokens without prices")
    expect(!noPrices.pricesAvailable, "prices unavailable flag")

    let noPricesWhole = makeSnapshot(
      range: SpendRange(fromDay: day(2026, 12, 1), toDay: day(2026, 12, 31)),
      records: records,
      prices: [:],
      walletIRR: 0
    )
    expect(noPricesWhole.range.isExact, "whole month exact without prices")
    equal(noPricesWhole.range.spendToman, 400_000, "whole month reported spend without prices")

    // Zero month cost must not divide by zero.
    let emptyUsage = MonthlyUsage(period: "202612", requests: 0, inputTokens: 0, outputTokens: 0, spendMicroIRR: 0, budgetIRR: nil)
    let empty = makeSnapshot(
      range: SpendRange.today(now: now, calendar: cal),
      usage: emptyUsage,
      monthly: [:],
      records: [],
      walletIRR: 0
    )
    equal(empty.todayToman, 0, "empty today")
    equal(empty.range.spendToman, 0, "empty range")
    equal(empty.monthToman, 0, "empty month")
    expect(empty.budgetFraction == nil, "no budget fraction without budget")

    // A single record today is the whole month's token cost.
    let odd = makeSnapshot(
      range: SpendRange.today(now: now, calendar: cal),
      records: [records[1]],
      walletIRR: 0
    )
    equal(odd.todayToman, 400_000, "single record today is the whole month")
    equal(odd.range.spendToman, 400_000, "range equals the whole month too")

    // An explicit monthlyUsage entry for the current month must not override
    // the freshly fetched currentUsage.
    let staleCurrent = makeSnapshot(
      range: SpendRange.today(now: now, calendar: cal),
      monthly: ["202612": MonthlyUsage(period: "202612", requests: 1, inputTokens: 0, outputTokens: 0, spendMicroIRR: 1, budgetIRR: nil)]
    )
    equal(staleCurrent.monthToman, 400_000, "current usage wins over cached month")
    equal(staleCurrent.range.spendToman, 300_000, "range uses fresh current usage")
  }

  static func testRangeAcrossMonths(_ cal: Calendar) {
    let model = "DeepSeek-V4.1-Flash-1214"
    let prices = [model: ModelPrice(input: 1.0, output: 1.0, cacheRead: 0, cacheWrite: 0)]
    // Friday 2027-01-01 12:00 Tehran.
    let now = date(2027, 1, 1, 12, 0, calendar: cal)
    func record(_ year: Int, _ month: Int, _ day: Int, _ input: Int) -> UsageRecord {
      UsageRecord(timestamp: date(year, month, day, 10, 0, calendar: cal), model: model, tokens: TokenTotals(input: input))
    }
    let records = [
      record(2026, 12, 10, 2_000_000), // earlier in December, outside Dec 28+ ranges
      record(2026, 12, 28, 1_000_000),
      record(2026, 12, 29, 1_000_000),
      record(2027, 1, 1, 1_000_000),   // today, in January
    ]
    let december = MonthlyUsage(period: "202612", requests: 10, inputTokens: 4_000_000, outputTokens: 0, spendMicroIRR: 2_000_000 * 1_000_000, budgetIRR: nil)
    let january = MonthlyUsage(period: "202701", requests: 2, inputTokens: 1_000_000, outputTokens: 0, spendMicroIRR: 1_000_000 * 1_000_000, budgetIRR: nil)
    let november = MonthlyUsage(period: "202611", requests: 5, inputTokens: 0, outputTokens: 0, spendMicroIRR: 500_000 * 1_000_000, budgetIRR: nil)
    let monthly = ["202611": november, "202612": december, "202701": january]

    func makeSnapshot(range: SpendRange, usage: MonthlyUsage = january, records: [UsageRecord] = records) -> Snapshot {
      Billing.snapshot(
        now: now,
        walletIRR: 3_000_000,
        currentUsage: usage,
        monthlyUsage: monthly,
        range: range,
        records: records,
        prices: prices,
        domainName: "personal",
        accessUserName: "opencode",
        calendar: cal
      )
    }

    // Today (Jan 1): January reported 1,000,000 IRR, all of it today's cost.
    let todaySnap = makeSnapshot(range: SpendRange.today(now: now, calendar: cal))
    equal(todaySnap.monthToman, 100_000, "January month spend")
    equal(todaySnap.todayToman, 100_000, "today in January")
    equal(todaySnap.range.spendToman, 100_000, "today range in January")
    equal(todaySnap.range.months.count, 1, "today touches January only")
    expect(todaySnap.range.isExact, "today covers the whole current month to date: exact")
    equal(todaySnap.menuBarTitle, "100K · 300K", "menu bar title")

    // Dec 28..Jan 1: December partial (2/4 of its cost → 1,000,000 IRR) plus
    // January whole month-to-date (1,000,000 IRR) = 2,000,000 IRR = 200,000 Toman.
    let crossing = makeSnapshot(range: SpendRange(fromDay: day(2026, 12, 28), toDay: day(2027, 1, 1)))
    equal(crossing.range.spendToman, 200_000, "crossing range = December share + January reported")
    equal(crossing.range.months.map(\.period), ["202612", "202701"], "months in range, oldest first")
    equal(crossing.range.months[0].isWholeMonth, false, "December portion is partial")
    equal(crossing.range.months[0].allocatedSpendIRR, 1_000_000, "December allocated share")
    equal(crossing.range.months[0].reportedSpendIRR, 2_000_000, "December reported spend")
    equal(crossing.range.months[1].isWholeMonth, true, "January is whole to date")
    equal(crossing.range.months[1].allocatedSpendIRR, 1_000_000, "January exact")
    equal(crossing.range.months[1].requests, 2, "January requests")
    expect(!crossing.range.isExact, "one partial month makes the range allocated")
    equal(crossing.range.usage.total.input, 3_000_000, "range tokens = Dec 28 + 29 + Jan 1")
    equal(crossing.range.usage.byModel[model]?.input, 3_000_000, "range per-model tokens")
    equal(crossing.todayToman, 100_000, "menu bar today unchanged by crossing range")

    // Dec 28..Dec 31 only: December partial share, no January.
    let decemberOnly = makeSnapshot(range: SpendRange(fromDay: day(2026, 12, 28), toDay: day(2026, 12, 31)))
    equal(decemberOnly.range.spendToman, 100_000, "December partial only")
    equal(decemberOnly.range.months.map(\.period), ["202612"], "single past month")
    equal(decemberOnly.range.usage.total.input, 2_000_000, "Dec 28-29 tokens")
    expect(!decemberOnly.range.isExact, "partial past month")

    // Dec 1..Dec 31: December is a whole past month → exact reported spend.
    let wholeDecember = makeSnapshot(range: SpendRange(fromDay: day(2026, 12, 1), toDay: day(2026, 12, 31)))
    equal(wholeDecember.range.spendToman, 200_000, "whole December reported")
    expect(wholeDecember.range.isExact, "whole past month is exact")
    equal(wholeDecember.range.usage.total.input, 4_000_000, "whole December tokens")

    // Nov 1..Jan 1: November (no local records) + December + January are all
    // whole → 50,000 + 200,000 + 100,000 = 350,000 Toman, exactly reported.
    let threeMonths = makeSnapshot(
      range: SpendRange(fromDay: day(2026, 11, 1), toDay: day(2027, 1, 1)),
      records: records.filter { $0.timestamp < day(2027, 1, 1) }
    )
    equal(threeMonths.range.months.map(\.period), ["202611", "202612", "202701"], "three months")
    equal(threeMonths.range.spendToman, 350_000, "whole months sum reported spend, even without local records")
    expect(threeMonths.range.isExact, "all whole months → exact")
    equal(threeMonths.range.months[0].allocatedSpendIRR, 500_000, "November exact without records")
    equal(threeMonths.range.months[0].usage.total.input, 0, "November has no local tokens")

    // A partial month with no local token cost contributes 0 (no share to compute).
    let partialNoRecords = makeSnapshot(
      range: SpendRange(fromDay: day(2026, 11, 15), toDay: day(2026, 11, 30)),
      records: records.filter { $0.timestamp < day(2027, 1, 1) }
    )
    equal(partialNoRecords.range.months.map(\.period), ["202611"], "November only")
    equal(partialNoRecords.range.spendToman, 0, "partial month without local records allocates nothing")
    expect(!partialNoRecords.range.isExact, "partial month without records is not exact")

    // A month missing from monthlyUsage counts as zero reported spend.
    let missingMonth = makeSnapshot(range: SpendRange(fromDay: day(2026, 10, 1), toDay: day(2026, 10, 31)))
    equal(missingMonth.range.spendToman, 0, "missing month usage is zero")
    expect(missingMonth.range.isExact, "whole missing month has nothing to allocate")

    // Range in the future collapses to today.
    let futureRange = makeSnapshot(range: SpendRange(fromDay: day(2027, 2, 1), toDay: day(2027, 2, 10)))
    equal(futureRange.range.range.fromDay, day(2027, 1, 1), "future range clamps to today")
    equal(futureRange.range.range.toDay, day(2027, 1, 1), "future range clamps to today")
    equal(futureRange.range.spendToman, 100_000, "future range equals today")

    // Reversed range collapses to its first day.
    let reversedRange = makeSnapshot(range: SpendRange(fromDay: day(2026, 12, 29), toDay: day(2026, 12, 28)))
    equal(reversedRange.range.range.toDay, day(2026, 12, 29), "reversed range clamps to from")
    equal(reversedRange.range.months.count, 1, "reversed range touches one month")
    equal(reversedRange.range.spendToman, 50_000, "Dec 29 alone: 1M of 4M cost → 500,000 IRR = 50,000 Toman")
  }

  static func testConfig() {
    let env = Config.parseEnv("""
    # comment
    export ARVAN_API_KEY="apikey abc-123"
    ARVAN_ACCESS_USER_NAME=opencode
    ARVAN_DOMAIN_NAME = 'personal'
    QUOTED="value with spaces"
    EMPTY=
    INVALID LINE
    """)
    equal(env["ARVAN_API_KEY"], "apikey abc-123", "export + double quotes")
    equal(env["ARVAN_ACCESS_USER_NAME"], "opencode", "plain value")
    equal(env["ARVAN_DOMAIN_NAME"], "personal", "single quotes + spaces")
    equal(env["QUOTED"], "value with spaces", "spaces inside quotes")
    equal(env["EMPTY"], "", "empty value")
    expect(env["INVALID LINE"] == nil, "invalid line ignored")
    expect(env["# comment"] == nil, "comment ignored")

    // No key anywhere → ConfigError.missingAPIKey.
    do {
      _ = try Config.load(environment: [:], envFiles: [])
      expect(false, "load without key should throw")
    } catch {
      expect(error is ConfigError, "missing key throws ConfigError")
    }

    // Bare UUID gets the "apikey " prefix; file values override defaults.
    let tmp = NSTemporaryDirectory() + "ocbw-env-\(getpid())"
    defer { try? FileManager.default.removeItem(atPath: tmp) }
    try? "ARVAN_API_KEY=11111111-2222-3333-4444-555555555555\nARVAN_DOMAIN_NAME=gw\nARVAN_ACCESS_USER_NAME=me\n".write(toFile: tmp, atomically: true, encoding: .utf8)
    do {
      let config = try Config.load(environment: [:], envFiles: [tmp])
      equal(config.apiKey, "apikey 11111111-2222-3333-4444-555555555555", "bare UUID normalized")
      equal(config.domainName, "gw", "domain from file")
      equal(config.accessUserName, "me", "user from file")
      equal(config.envFile, tmp, "used file")
    } catch {
      expect(false, "load with file failed: \(error.localizedDescription)")
    }

    // Process environment wins over the file.
    do {
      let config = try Config.load(environment: ["ARVAN_API_KEY": "apikey from-env"], envFiles: [tmp])
      equal(config.apiKey, "apikey from-env", "env overrides file")
      equal(config.domainName, "gw", "file still fills the rest")
    } catch {
      expect(false, "load with env failed: \(error.localizedDescription)")
    }
  }

  static func testOpenCodeParsing() {
    let json = #"{"tokens":{"input":10,"output":5,"reasoning":2,"cache":{"read":7,"write":3}},"model":{"id":"DeepSeek-V4.1-Flash-1214","providerID":"arvan"},"finish":"tool-calls"}"#
    let record = OpenCodeUsage.parseRecord(data: Data(json.utf8), millis: 1_700_000_000_000)
    equal(record?.model, "DeepSeek-V4.1-Flash-1214", "model id")
    equal(record?.tokens, TokenTotals(input: 10, output: 5, cacheRead: 7, cacheWrite: 3), "tokens incl. cache")
    equal(record?.timestamp, Date(timeIntervalSince1970: 1_700_000_000), "millisecond timestamp")

    let zero = #"{"tokens":{"input":0,"output":0,"cache":{"read":0,"write":0}}}"#
    expect(OpenCodeUsage.parseRecord(data: Data(zero.utf8), millis: 0) == nil, "zero-token record skipped")
    let noTokens = #"{"finish":"error"}"#
    expect(OpenCodeUsage.parseRecord(data: Data(noTokens.utf8), millis: 0) == nil, "missing tokens skipped")
    expect(OpenCodeUsage.parseRecord(data: Data("not json".utf8), millis: 0) == nil, "garbage skipped")
  }

  static func testSQLiteRead() {
    let path = NSTemporaryDirectory() + "ocbw-tests-\(getpid()).sqlite"
    defer { try? FileManager.default.removeItem(atPath: path) }

    var db: OpaquePointer?
    guard sqlite3_open(path, &db) == SQLITE_OK else {
      expect(false, "open temp db")
      return
    }
    sqlite3_exec(db, "CREATE TABLE session_message (time_created INTEGER, data TEXT, type TEXT)", nil, nil, nil)
    sqlite3_exec(db, #"INSERT INTO session_message VALUES (1700000000000, '{"tokens":{"input":10,"output":5,"cache":{"read":7,"write":3}},"model":{"id":"m1"}}', 'assistant')"#, nil, nil, nil)
    sqlite3_exec(db, #"INSERT INTO session_message VALUES (1700000001000, '{"tokens":{"input":99}}', 'user')"#, nil, nil, nil)
    sqlite3_exec(db, #"INSERT INTO session_message VALUES (1700000002000, '{"tokens":{"input":0}}', 'assistant')"#, nil, nil, nil)
    sqlite3_exec(db, #"INSERT INTO session_message VALUES (1700000003000, '{"tokens":{"input":4,"output":0,"cache":{}},"model":{"id":"m2"}}', 'assistant')"#, nil, nil, nil)
    sqlite3_close(db)

    let records = OpenCodeUsage.load(dbPath: path)
    equal(records.count, 2, "only assistant rows with tokens")
    equal(records.first?.model, "m1", "first model")
    equal(records.first?.tokens.input, 10, "first input")
    equal(records.first?.tokens.output, 5, "first output")
    equal(records.first?.tokens.cacheRead, 7, "first cache read")
    equal(records.last?.model, "m2", "second model")
    equal(records.last?.tokens.input, 4, "second input")
    expect(records.first!.timestamp < records.last!.timestamp, "ordered by time")
    expect(OpenCodeUsage.load(dbPath: path + ".missing").isEmpty, "missing db yields no records")
  }
}
