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

  static func main() {
    let cal = Billing.calendar()
    testFormatting()
    testWindows(cal)
    testAggregate(cal)
    testSnapshotAllocation(cal)
    testWeekCrossingMonth(cal)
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
    equal(Billing.roundedDownTo50k(504_024), 500_000, "round 504,024 down")
    equal(Billing.roundedDownTo50k(550_000), 550_000, "exact multiple stays")
    equal(Billing.roundedDownTo50k(49_999), 0, "below 50K rounds to zero")
    equal(Billing.roundedDownTo50k(-5), 0, "negative clamps to zero")

    equal(Billing.compact(0), "0")
    equal(Billing.compact(950), "950")
    equal(Billing.compact(1_000), "1K")
    equal(Billing.compact(1_250), "1.25K")
    equal(Billing.compact(17_760), "17.8K")
    equal(Billing.compact(166_000), "166K")
    equal(Billing.compact(1_234_567), "1.23M")
    equal(Billing.compact(48_600_000), "48.6M")

    equal(Billing.grouped(504_024), "504,024")
    equal(Billing.grouped(1_234_567.8), "1,234,568")
    equal(Billing.menuBarTitle(todayToman: 166_123, balanceToman: 504_024.4), "166K · 500K")
    equal(Billing.menuBarTitle(todayToman: 0, balanceToman: 40_000), "0 · 0")

    let line = Billing.tokenLine(TokenTotals(input: 533_000, output: 129_000, cacheRead: 17_760_000, cacheWrite: 0))
    equal(line, "533K in · 129K out · 17.8M cache", "token line")
    equal(Billing.tokenLine(TokenTotals(input: 100, output: 50)), "100 in · 50 out", "token line without cache")
  }

  static func testWindows(_ cal: Calendar) {
    // Thursday 2026-12-31 02:19 in Tehran.
    let thursday = date(2026, 12, 31, 2, 19)
    let w = Billing.windows(now: thursday, calendar: cal)
    equal(w.todayStart, date(2026, 12, 31, 0, 0), "today start")
    equal(w.weekStart, date(2026, 12, 26, 0, 0), "week starts Saturday")
    equal(w.monthStart, date(2026, 12, 1, 0, 0), "month start")
    equal(w.monthEnd, date(2027, 1, 1, 0, 0), "month end")
    equal(w.previousMonthStart, date(2026, 11, 1, 0, 0), "previous month start")
    expect(!w.weekCrossesMonth, "Dec 31 week does not cross month")
    equal(Billing.periodString(for: thursday, calendar: cal), "202612")

    // Sunday belongs to the Saturday that started the week.
    let sunday = date(2026, 12, 27, 10, 0)
    equal(Billing.windows(now: sunday, calendar: cal).weekStart, date(2026, 12, 26, 0, 0), "Sunday week start")

    // Saturday starts a new week the same day.
    let saturday = date(2026, 12, 26, 0, 0)
    equal(Billing.windows(now: saturday, calendar: cal).weekStart, date(2026, 12, 26, 0, 0), "Saturday week start")

    // Friday 2027-01-01: week began Dec 26, which is in December.
    let newYear = date(2027, 1, 1, 12, 0)
    let crossing = Billing.windows(now: newYear, calendar: cal)
    equal(crossing.monthStart, date(2027, 1, 1, 0, 0), "January month start")
    equal(crossing.weekStart, date(2026, 12, 26, 0, 0), "crossing week start")
    equal(crossing.previousMonthEnd, date(2027, 1, 1, 0, 0), "previous month end")
    expect(crossing.weekCrossesMonth, "week crosses month boundary")
    equal(Billing.periodString(for: crossing.weekStart, calendar: cal), "202612", "crossing week is in 202612")
    equal(Billing.periodString(for: newYear, calendar: cal), "202701", "new period is 202701")

    // Tehran midnight differs from UTC midnight.
    let utc = ISO8601DateFormatter().date(from: "2026-12-30T22:49:00Z")!
    let utcWindows = Billing.windows(now: utc, calendar: cal)
    equal(utcWindows.todayStart, date(2026, 12, 31, 0, 0), "UTC evening is already next day in Tehran")
    equal(utcWindows.todayStart.timeIntervalSince1970, 1_798_662_600, "Tehran midnight epoch")
  }

  static func testAggregate(_ cal: Calendar) {
    let model = "DeepSeek-V4.1-Flash-1214"
    func record(_ day: Int, _ month: Int, _ hour: Int, _ input: Int, model: String = model) -> UsageRecord {
      let year = month == 1 ? 2027 : 2026
      return UsageRecord(timestamp: date(year, month, day, hour, 0, calendar: cal), model: model, tokens: TokenTotals(input: input, output: 1, cacheRead: 2, cacheWrite: 3))
    }
    // Friday 2027-01-01 12:00 Tehran. Week = Sat Dec 26 00:00 → now.
    let now = date(2027, 1, 1, 12, 0, calendar: cal)
    let records = [
      record(10, 12, 10, 1_000),   // earlier in December, outside the week
      record(28, 12, 10, 30),      // in December, inside the week
      record(31, 12, 23, 20),      // in December, inside the week
      record(1, 1, 0, 100),        // today, inside January
      record(5, 1, 0, 7),          // future relative to `now`
    ]
    let summary = Billing.aggregate(records: records, now: now, calendar: cal)
    equal(summary.today.total.input, 100, "today input")
    equal(summary.weekInMonth.total.input, 100, "week part in current month")
    equal(summary.weekCarryIn.total.input, 50, "week part in previous month")
    equal(summary.week.total.input, 150, "week total")
    equal(summary.month.total.input, 100, "month total excludes previous month and future")
    equal(summary.previousMonth.total.input, 1_050, "previous month total")
    equal(summary.month.byModel[model]?.input, 100, "per-model month input")
    equal(summary.month.total.output, 1, "output sums per record")
    equal(summary.month.total.cacheRead, 2, "cache read sums per record")
    equal(summary.month.total.cacheWrite, 3, "cache write sums per record")

    // A December-only view (no crossing) has no carry-in.
    let decemberNow = date(2026, 12, 31, 23, 30, calendar: cal)
    let december = Billing.aggregate(records: records, now: decemberNow, calendar: cal)
    expect(december.weekCarryIn.total.isEmpty, "no carry-in when week stays in month")
    equal(december.today.total.input, 20, "Dec 31 is today")
    equal(december.week.total.input, 50, "Dec 30-31 week total")
    equal(december.month.total.input, 1_050, "December month total")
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
    let snap = Billing.snapshot(
      now: now,
      walletIRR: 5_040_244,
      usage: usage,
      previousMonthSpendIRR: nil,
      records: records,
      prices: prices,
      domainName: "personal",
      accessUserName: "opencode",
      calendar: cal
    )

    equal(snap.monthToman, 400_000, "month uses reported spend")
    equal(snap.todayToman, 300_000, "today is 3/4 of month cost")
    equal(snap.weekToman, 400_000, "week is the whole month cost here")
    equal(snap.dbRecordCount, 2, "unpriced model excluded")
    equal(snap.month.byModel["gpt-4o"], nil, "other provider not in breakdown")
    equal(snap.month.modelsSorted(prices: prices), [model], "model order")
    equal(snap.monthRequests, 42, "requests from Arvan")
    equal(snap.walletToman, 504_024.4, "wallet in Toman")
    equal(snap.roundedBalanceToman, 500_000, "wallet rounded to 50K")
    equal(snap.menuBarTitle, "300K · 500K", "menu bar title")
    expect(abs((snap.budgetFraction ?? 0) - 4_000_000.0 / 6_000_000.0) < 1e-9, "budget fraction")
    equal(snap.period, "202612", "period")

    // Without prices the reported month still shows, but day/week cannot be allocated.
    let noPrices = Billing.snapshot(
      now: now,
      walletIRR: 0,
      usage: usage,
      previousMonthSpendIRR: nil,
      records: records,
      prices: [:],
      domainName: "personal",
      accessUserName: "opencode",
      calendar: cal
    )
    equal(noPrices.monthToman, 400_000, "month without prices")
    equal(noPrices.todayToman, 0, "today without prices")
    equal(noPrices.weekToman, 0, "week without prices")
    expect(!noPrices.pricesAvailable, "prices unavailable flag")

    // Zero month cost must not divide by zero.
    let empty = Billing.snapshot(
      now: now,
      walletIRR: 0,
      usage: MonthlyUsage(period: "202612", requests: 0, inputTokens: 0, outputTokens: 0, spendMicroIRR: 0, budgetIRR: nil),
      previousMonthSpendIRR: nil,
      records: [],
      prices: prices,
      domainName: "personal",
      accessUserName: "opencode",
      calendar: cal
    )
    equal(empty.todayToman, 0)
    equal(empty.weekToman, 0)
    equal(empty.monthToman, 0)
    expect(empty.budgetFraction == nil, "no budget fraction without budget")

    // A weekly figure can never be lower than today's.
    let odd = Billing.snapshot(
      now: now,
      walletIRR: 0,
      usage: usage,
      previousMonthSpendIRR: nil,
      records: [records[1]],
      prices: prices,
      domainName: "personal",
      accessUserName: "opencode",
      calendar: cal
    )
    equal(odd.todayToman, 400_000, "single record today is the whole month")
    equal(odd.weekToman, 400_000, "week clamped to at least today")
  }

  static func testWeekCrossingMonth(_ cal: Calendar) {
    let model = "DeepSeek-V4.1-Flash-1214"
    let prices = [model: ModelPrice(input: 1.0, output: 1.0, cacheRead: 0, cacheWrite: 0)]
    // Friday 2027-01-01 12:00 Tehran; the week started Saturday 2026-12-26.
    let now = date(2027, 1, 1, 12, 0, calendar: cal)
    func record(_ day: Int, _ month: Int, _ input: Int) -> UsageRecord {
      let year = month == 1 ? 2027 : 2026
      return UsageRecord(timestamp: date(year, month, day, 10, 0, calendar: cal), model: model, tokens: TokenTotals(input: input))
    }
    let records = [
      record(28, 12, 1_000_000), // carry-in
      record(29, 12, 1_000_000), // carry-in
      record(10, 12, 2_000_000), // earlier in December, outside the week
      record(1, 1, 1_000_000),   // today, in January
    ]
    let usage = MonthlyUsage(period: "202701", requests: 1, inputTokens: 1_000_000, outputTokens: 0, spendMicroIRR: 1_000_000 * 1_000_000, budgetIRR: nil)
    let snap = Billing.snapshot(
      now: now,
      walletIRR: 3_000_000,
      usage: usage,
      previousMonthSpendIRR: 2_000_000,
      records: records,
      prices: prices,
      domainName: "personal",
      accessUserName: "opencode",
      calendar: cal
    )
    // Previous month: 2,000,000 IRR × (2M carry-in cost / 4M total cost) = 1,000,000 IRR.
    // Current month: 1,000,000 IRR entirely in the week and today.
    equal(snap.monthToman, 100_000, "January month spend")
    equal(snap.todayToman, 100_000, "today in January")
    equal(snap.weekToman, 200_000, "week = January part + December carry-in")
    equal(Billing.menuBarTitle(todayToman: snap.todayToman, balanceToman: snap.walletToman), "100K · 300K", "title")

    // Without the previous month's spend the carry-in is simply left out.
    let noPrevious = Billing.snapshot(
      now: now,
      walletIRR: 0,
      usage: usage,
      previousMonthSpendIRR: nil,
      records: records,
      prices: prices,
      domainName: "personal",
      accessUserName: "opencode",
      calendar: cal
    )
    equal(noPrevious.weekToman, 100_000, "week without previous month spend")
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
