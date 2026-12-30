import Foundation
import SQLite3

/// Reads token usage from OpenCode's local SQLite database. Read-only; never
/// writes to OpenCode's data.
enum OpenCodeUsage {
  static func load(dbPath: String) -> [UsageRecord] {
    var db: OpaquePointer?
    guard FileManager.default.fileExists(atPath: dbPath) else { return [] }
    let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
    guard sqlite3_open_v2(dbPath, &db, flags, nil) == SQLITE_OK, let db else {
      if let db { sqlite3_close(db) }
      return []
    }
    defer { sqlite3_close(db) }
    sqlite3_busy_timeout(db, 1_000)

    let sql = "SELECT time_created, data FROM session_message WHERE type = 'assistant' ORDER BY time_created"
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
      return []
    }
    defer { sqlite3_finalize(statement) }

    var records: [UsageRecord] = []
    while sqlite3_step(statement) == SQLITE_ROW {
      let millis = sqlite3_column_int64(statement, 0)
      guard let text = sqlite3_column_text(statement, 1) else { continue }
      let byteCount = Int(sqlite3_column_bytes(statement, 1))
      let data = Data(bytes: text, count: byteCount)
      if let record = parseRecord(data: data, millis: millis) {
        records.append(record)
      }
    }
    return records
  }

  static func parseRecord(data: Data, millis: Int64) -> UsageRecord? {
    guard
      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let tokens = object["tokens"] as? [String: Any]
    else { return nil }

    let cache = tokens["cache"] as? [String: Any] ?? [:]
    let modelObject = object["model"] as? [String: Any]
    let modelID = modelObject?["id"] as? String ?? "unknown"

    let totals = TokenTotals(
      input: intValue(tokens["input"]),
      output: intValue(tokens["output"]),
      cacheRead: intValue(cache["read"]),
      cacheWrite: intValue(cache["write"])
    )
    guard !totals.isEmpty else { return nil }

    return UsageRecord(
      timestamp: Date(timeIntervalSince1970: Double(millis) / 1_000),
      model: modelID,
      tokens: totals
    )
  }

  private static func intValue(_ raw: Any?) -> Int {
    if let n = raw as? NSNumber { return n.intValue }
    if let s = raw as? String { return Int(s) ?? 0 }
    return 0
  }
}
