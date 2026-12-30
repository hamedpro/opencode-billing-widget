import Foundation

struct ArvanError: Error, LocalizedError, Sendable {
  let status: Int?
  let message: String
  let retryAfter: TimeInterval?

  var errorDescription: String? { message }
  var isRateLimited: Bool { status == 429 || status == 503 }
}

// MARK: - API payloads

private struct Envelope<T: Decodable & Sendable>: Decodable, Sendable {
  let data: T
}

struct WalletInfo: Decodable, Equatable, Sendable {
  let totalBalance: String
  let currentInvoicePrice: String?
  let currency: String?

  var balanceIRR: Double { Double(totalBalance) ?? 0 }
}

struct AIDomain: Decodable, Equatable, Sendable {
  let id: String
  let name: String
  let url: String?
}

struct AccessUser: Decodable, Equatable, Sendable {
  let id: String
  let name: String
  let status: String?
  let budgetIRR: Double?
  let modelIDs: [String]?
}

private struct UsagePayload: Decodable, Sendable {
  struct Quota: Decodable, Sendable {
    let budgetIRR: Double?
  }

  let period: String
  let requests: Int
  let inputTokens: Double?
  let outputTokens: Double?
  let spendMicroIRR: Double
  let quota: Quota?

  var monthly: MonthlyUsage {
    MonthlyUsage(
      period: period,
      requests: requests,
      inputTokens: Int(inputTokens ?? 0),
      outputTokens: Int(outputTokens ?? 0),
      spendMicroIRR: spendMicroIRR,
      budgetIRR: quota?.budgetIRR
    )
  }
}

struct ArvanModel: Decodable, Equatable, Sendable {
  struct PriceEntry: Decodable, Equatable, Sendable {
    let metricKey: String
    let amount: Double
    let totalPrice: String
  }

  let id: String
  let name: String
  let inputMetricKey: String?
  let outputMetricKey: String?
  let cacheReadMetricKey: String?
  let cacheWriteMetricKey: String?
  let shortContextInputMetricKey: String?
  let shortContextOutputMetricKey: String?
  let shortContextCacheReadMetricKey: String?
  let shortContextCacheWriteMetricKey: String?
  let prices: [PriceEntry]

  /// Price in IRR per token for a metric key. Arvan prices are "totalPrice"
  /// IRR for "amount" tokens (typically 1,000,000).
  func pricePerToken(for key: String?) -> Double? {
    guard let key, let entry = prices.first(where: { $0.metricKey == key }), entry.amount > 0,
          let total = Double(entry.totalPrice) else { return nil }
    return total / entry.amount
  }

  private func fuzzyPrice(containing needle: String) -> Double? {
    guard let entry = prices.first(where: { $0.metricKey.contains(needle) }), entry.amount > 0,
          let total = Double(entry.totalPrice) else { return nil }
    return total / entry.amount
  }

  var modelPrice: ModelPrice? {
    let input = pricePerToken(for: inputMetricKey ?? shortContextInputMetricKey) ?? fuzzyPrice(containing: "_in_token")
    let output = pricePerToken(for: outputMetricKey ?? shortContextOutputMetricKey) ?? fuzzyPrice(containing: "_out_token")
    guard let input, let output else { return nil }
    let cacheRead = pricePerToken(for: cacheReadMetricKey ?? shortContextCacheReadMetricKey)
      ?? fuzzyPrice(containing: "caching_read") ?? fuzzyPrice(containing: "_cache_read") ?? 0
    let cacheWrite = pricePerToken(for: cacheWriteMetricKey ?? shortContextCacheWriteMetricKey)
      ?? fuzzyPrice(containing: "caching_write") ?? fuzzyPrice(containing: "_cache_write") ?? 0
    return ModelPrice(input: input, output: output, cacheRead: cacheRead, cacheWrite: cacheWrite)
  }
}

// MARK: - Client

/// Thin read-only client for the ArvanCloud public API (napi).
struct ArvanClient: Sendable {
  static let baseURL = URL(string: "https://napi.arvancloud.ir")!

  let apiKey: String

  func wallet() async throws -> WalletInfo {
    let envelope: Envelope<WalletInfo> = try await get("/resid/v1/wallets/me")
    return envelope.data
  }

  func domains() async throws -> [AIDomain] {
    let envelope: Envelope<[AIDomain]> = try await get("/ai/v1/domains")
    return envelope.data
  }

  func accessUsers(domainID: String) async throws -> [AccessUser] {
    let envelope: Envelope<[AccessUser]> = try await get("/ai/v1/domains/\(domainID)/access-management/users")
    return envelope.data
  }

  func usage(domainID: String, userID: String, period: String? = nil) async throws -> MonthlyUsage {
    var query: [URLQueryItem] = []
    if let period { query.append(URLQueryItem(name: "period", value: period)) }
    let envelope: Envelope<UsagePayload> = try await get(
      "/ai/v1/domains/\(domainID)/access-management/users/\(userID)/usage",
      query: query
    )
    return envelope.data.monthly
  }

  /// Fetches the full model catalogue (120+ models, paginated 100 at a time).
  func models() async throws -> [ArvanModel] {
    var all: [ArvanModel] = []
    var offset = 0
    let limit = 100
    for _ in 0..<20 {
      let page: Envelope<[ArvanModel]> = try await get(
        "/ai/v1/models",
        query: [
          URLQueryItem(name: "limit", value: String(limit)),
          URLQueryItem(name: "offset", value: String(offset)),
        ]
      )
      all.append(contentsOf: page.data)
      if page.data.count < limit { break }
      offset += limit
    }
    return all
  }

  private func get<T: Decodable & Sendable>(_ path: String, query: [URLQueryItem] = []) async throws -> T {
    guard var components = URLComponents(url: Self.baseURL, resolvingAgainstBaseURL: false) else {
      throw ArvanError(status: nil, message: "Invalid Arvan API URL.", retryAfter: nil)
    }
    components.path = path
    if !query.isEmpty { components.queryItems = query }
    guard let url = components.url else {
      throw ArvanError(status: nil, message: "Invalid Arvan API URL.", retryAfter: nil)
    }

    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.timeoutInterval = 15
    request.cachePolicy = .reloadIgnoringLocalCacheData
    request.setValue(apiKey, forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Accept")

    let data: Data
    let response: URLResponse
    do {
      (data, response) = try await URLSession.shared.data(for: request)
    } catch {
      throw ArvanError(status: nil, message: "Arvan is unreachable: \(error.localizedDescription)", retryAfter: nil)
    }

    guard let http = response as? HTTPURLResponse else {
      throw ArvanError(status: nil, message: "Arvan returned an unexpected response.", retryAfter: nil)
    }

    guard (200..<300).contains(http.statusCode) else {
      let retryAfter = (http.value(forHTTPHeaderField: "Retry-After")).flatMap { TimeInterval($0) }
      let detail = Self.serverMessage(from: data)
      let message: String
      switch http.statusCode {
      case 401, 403:
        message = "Arvan rejected the API key (HTTP \(http.statusCode)). Check ARVAN_API_KEY and its roles."
      case 429:
        message = "Arvan rate limit hit (HTTP 429). Backing off."
      default:
        message = "Arvan request failed (HTTP \(http.statusCode))" + (detail.map { ": \($0)" } ?? ".")
      }
      throw ArvanError(status: http.statusCode, message: message, retryAfter: retryAfter)
    }

    do {
      return try JSONDecoder().decode(T.self, from: data)
    } catch {
      throw ArvanError(status: http.statusCode, message: "Unexpected Arvan response for \(path).", retryAfter: nil)
    }
  }

  private static func serverMessage(from data: Data) -> String? {
    guard
      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return nil }
    let raw = (object["message"] as? String) ?? (object["error"] as? String)
    guard let raw, !raw.isEmpty else { return nil }
    let cleaned = raw.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
    return cleaned.count > 140 ? String(cleaned.prefix(140)) + "…" : cleaned
  }
}
