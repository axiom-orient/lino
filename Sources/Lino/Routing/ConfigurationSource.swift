import Foundation

public enum AIRoutingConfigurationSource: Sendable {
  case https(URL)
  case loader(@Sendable () async throws -> Data)
}

public struct AIRoutingConfigurationStatus: Sendable, Equatable {
  public let revision: Int
  public let lastUpdatedAt: Date?
  public let nextRefreshAt: Date?
  public let isRefreshing: Bool
  public let lastError: AIRoutingConfigurationError?
}

enum RoutingConfigurationReader {
  static func validate(_ source: AIRoutingConfigurationSource) throws {
    if case .https(let url) = source {
      guard ProviderHTTP.isSecureURL(url) else { throw AIRoutingConfigurationError.invalidDocument }
    }
  }

  static func load(
    _ source: AIRoutingConfigurationSource, session: URLSession,
    now: @Sendable () -> Date
  ) async throws -> Data {
    try Task.checkCancellation()
    switch source {
    case .loader(let load): return try await load()
    case .https(let url):
      var request = URLRequest(url: url)
      request.timeoutInterval = 20
      request.httpShouldHandleCookies = false
      request.setValue("application/json", forHTTPHeaderField: "Accept")
      let (bytes, response) = try await session.bytes(for: request)
      defer { bytes.task.cancel() }
      guard let http = response as? HTTPURLResponse else {
        throw AIRoutingConfigurationError.invalidDocument
      }
      guard (200..<300).contains(http.statusCode) else {
        throw RoutingConfigurationHTTPFailure(
          status: http.statusCode,
          retryAt: HTTPRetryAfter.date(http.value(forHTTPHeaderField: "Retry-After"), now: now()))
      }
      var data = Data()
      for try await byte in bytes {
        guard data.count < AIRoutingConfiguration.maximumBytes else {
          throw AIRoutingConfigurationError.invalidDocument
        }
        data.append(byte)
      }
      try Task.checkCancellation()
      return data
    }
  }
}

struct RoutingConfigurationHTTPFailure: Error {
  let status: Int
  let retryAt: Date?
}
