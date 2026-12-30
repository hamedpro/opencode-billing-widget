import Foundation

enum ConfigError: LocalizedError {
  case missingAPIKey

  var errorDescription: String? {
    switch self {
    case .missingAPIKey:
      return "ARVAN_API_KEY is not set. Add it to ~/Library/Application Support/OpenCodeBillingWidget/.env (see README)."
    }
  }
}

struct Config: Sendable {
  let apiKey: String
  let domainName: String
  let accessUserName: String
  let opencodeDBPath: String
  let supportDirectory: URL
  let envFile: String?

  static let supportDirectoryPath = ("~/Library/Application Support/OpenCodeBillingWidget" as NSString).expandingTildeInPath

  /// .env lookup order: explicit override, installed config, repo checkout.
  static func envFileCandidates(environment: [String: String] = ProcessInfo.processInfo.environment) -> [String] {
    var paths: [String] = []
    if let override = environment["OCBW_ENV_FILE"], !override.isEmpty {
      paths.append((override as NSString).expandingTildeInPath)
    }
    paths.append(supportDirectoryPath + "/.env")
    paths.append(FileManager.default.currentDirectoryPath + "/.env")
    return paths
  }

  static func load(
    environment: [String: String] = ProcessInfo.processInfo.environment,
    envFiles: [String]? = nil
  ) throws -> Config {
    var fileValues: [String: String] = [:]
    var usedFile: String?
    let candidates = envFiles ?? envFileCandidates(environment: environment)
    for path in candidates where FileManager.default.fileExists(atPath: path) {
      if let values = parseEnvFile(at: path) {
        fileValues = values
        usedFile = path
        break
      }
    }

    func value(_ key: String, default defaultValue: String) -> String {
      if let v = environment[key], !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return v.trimmingCharacters(in: .whitespacesAndNewlines)
      }
      if let v = fileValues[key], !v.isEmpty {
        return v
      }
      return defaultValue
    }

    let rawKey = value("ARVAN_API_KEY", default: "")
    guard !rawKey.isEmpty else { throw ConfigError.missingAPIKey }
    // Panel shows keys as "apikey <uuid>"; accept a bare UUID too.
    let apiKey = rawKey.contains(" ") ? rawKey : "apikey \(rawKey)"
    let dbPath = (value("OPENCODE_DB_PATH", default: "~/.local/share/opencode/opencode.db") as NSString).expandingTildeInPath

    return Config(
      apiKey: apiKey,
      domainName: value("ARVAN_DOMAIN_NAME", default: "personal"),
      accessUserName: value("ARVAN_ACCESS_USER_NAME", default: "opencode"),
      opencodeDBPath: dbPath,
      supportDirectory: URL(fileURLWithPath: supportDirectoryPath, isDirectory: true),
      envFile: usedFile
    )
  }

  /// Minimal .env parser: KEY=VALUE, optional `export`, optional quotes, # comments.
  static func parseEnvFile(at path: String) -> [String: String]? {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
    return parseEnv(text)
  }

  static func parseEnv(_ text: String) -> [String: String] {
    var result: [String: String] = [:]
    for rawLine in text.split(whereSeparator: \.isNewline) {
      var line = rawLine.trimmingCharacters(in: .whitespaces)
      if line.hasPrefix("export ") { line = String(line.dropFirst("export ".count)).trimmingCharacters(in: .whitespaces) }
      guard !line.isEmpty, !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { continue }
      let key = line[..<eq].trimmingCharacters(in: .whitespaces)
      var val = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
      if val.count >= 2, (val.hasPrefix("\"") && val.hasSuffix("\"")) || (val.hasPrefix("'") && val.hasSuffix("'")) {
        val = String(val.dropFirst().dropLast())
      }
      guard !key.isEmpty else { continue }
      result[key] = val
    }
    return result
  }
}
