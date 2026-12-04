import Foundation

public struct AIEndpoint: Codable, Sendable, Hashable {
  public enum RateLimitScope: String, Codable, Sendable { case provider, model }

  public let id: String
  public let endpoint: URL
  public let model: String?
  public let modelsURL: URL?
  public let enabled: Bool?
  public let preferredModelPrefixes: [String]?
  public let excludedModelPrefixes: [String]?
  public let timeoutSeconds: TimeInterval?
  public let rateLimitCooldownSeconds: TimeInterval?
  public let rateLimitScope: RateLimitScope?

  public init(
    id: String, endpoint: URL, model: String? = nil, modelsURL: URL? = nil,
    enabled: Bool? = nil, preferredModelPrefixes: [String]? = nil,
    excludedModelPrefixes: [String]? = nil, timeoutSeconds: TimeInterval? = nil,
    rateLimitCooldownSeconds: TimeInterval? = nil, rateLimitScope: RateLimitScope? = nil
  ) {
    self.id = id
    self.endpoint = endpoint
    self.model = model
    self.modelsURL = modelsURL
    self.enabled = enabled
    self.preferredModelPrefixes = preferredModelPrefixes
    self.excludedModelPrefixes = excludedModelPrefixes
    self.timeoutSeconds = timeoutSeconds
    self.rateLimitCooldownSeconds = rateLimitCooldownSeconds
    self.rateLimitScope = rateLimitScope
  }

  var provider: AutomaticAIProvider {
    switch endpoint.host?.lowercased() {
    case "ai-gateway.kilo.ai", "api.kilo.ai": .kilo
    case "oai.endpoints.kepler.ai.cloud.ovh.net": .ovhCloud
    default: .configured
    }
  }

  var quotaKey: String {
    let origin =
      provider == .kilo
      ? "kilo"
      : "https://\(endpoint.host?.lowercased() ?? ""):\(endpoint.port ?? 443)"
    return rateLimitScope == .model ? "\(origin)/model/\(model ?? "")" : origin
  }

  func validate() throws {
    let idCharacters = CharacterSet(
      charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._")
    guard !id.isEmpty, id.count <= 64, id != "appleOnDevice",
      id.unicodeScalars.allSatisfy(idCharacters.contains), ProviderHTTP.isSecureEndpoint(endpoint),
      (model == nil) != (modelsURL == nil)
    else { throw AIRoutingConfigurationError.invalidRoute(id) }
    if let model {
      guard model.count <= 256, ProviderHTTP.isCredential(model), !model.hasPrefix("nvidia/") else {
        throw AIRoutingConfigurationError.invalidRoute(id)
      }
      if provider == .kilo, !model.hasSuffix(":free") {
        throw AIRoutingConfigurationError.invalidRoute(id)
      }
    }
    if let modelsURL, !ProviderHTTP.isSecureEndpoint(modelsURL) {
      throw AIRoutingConfigurationError.invalidRoute(id)
    }
    if rateLimitScope == .model, model == nil { throw AIRoutingConfigurationError.invalidRoute(id) }
    for prefixes in [preferredModelPrefixes ?? [], excludedModelPrefixes ?? []] {
      guard prefixes.count <= 16,
        prefixes.allSatisfy({
          $0.count <= 128 && ProviderHTTP.isCredential($0)
        })
      else { throw AIRoutingConfigurationError.invalidRoute(id) }
    }
    guard (1...60).contains(timeoutSeconds ?? 20),
      (1...86_400).contains(rateLimitCooldownSeconds ?? 60)
    else { throw AIRoutingConfigurationError.invalidRoute(id) }
  }
}

public struct AIRoutingConfiguration: Codable, Sendable, Equatable {
  public let version: Int
  public let revision: Int
  public let appleOnDevice: Bool
  public let routes: [AIEndpoint]

  public init(version: Int = 1, revision: Int, appleOnDevice: Bool = true, routes: [AIEndpoint]) {
    self.version = version
    self.revision = revision
    self.appleOnDevice = appleOnDevice
    self.routes = routes
  }

  static let maximumBytes = 65_536

  static func decode(_ data: Data) throws -> Self {
    guard data.count <= maximumBytes else { throw AIRoutingConfigurationError.invalidDocument }
    let configuration: Self
    do { configuration = try JSONDecoder().decode(Self.self, from: data) } catch {
      throw AIRoutingConfigurationError.invalidDocument
    }
    guard configuration.version == 1 else {
      throw AIRoutingConfigurationError.unsupportedVersion(configuration.version)
    }
    guard configuration.revision >= 1, configuration.routes.count <= 32,
      Set(configuration.routes.map(\.id)).count == configuration.routes.count
    else { throw AIRoutingConfigurationError.invalidDocument }
    for route in configuration.routes { try route.validate() }
    return configuration
  }

  static var bundled: Self {
    let specifications = [
      (
        "kilo", "https://ai-gateway.kilo.ai/api/v1/chat/completions", nil as String?,
        "https://ai-gateway.kilo.ai/api/v1/models" as String?, 3_600.0
      ),
      (
        "ovhCloud", "https://oai.endpoints.kepler.ai.cloud.ovh.net/v1/chat/completions",
        "gemma-4-26b-a4b" as String?, nil as String?, 60.0
      ),
    ]
    let routes = specifications.map { id, address, model, catalog, delay in
      return AIEndpoint(
        id: id, endpoint: ProviderHTTP.fixedURL(address), model: model,
        modelsURL: catalog.map(ProviderHTTP.fixedURL),
        preferredModelPrefixes: id == "kilo" ? ["liquid/"] : nil,
        rateLimitCooldownSeconds: delay, rateLimitScope: id == "ovhCloud" ? .model : .provider)
    }
    return Self(revision: 0, routes: routes)
  }

}

public enum AIRoutingConfigurationError: Error, Sendable, Equatable {
  case invalidDocument
  case unsupportedVersion(Int)
  case invalidRoute(String)
  case invalidRefreshInterval
  case noSource
  case refreshInProgress
  case superseded
  case staleRevision
  case conflictingRevision
  case httpStatus(Int)
  case sourceFailure(String)
}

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
      guard url.scheme?.lowercased() == "https", url.host?.isEmpty == false,
        url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
        url.port.map({ (1...65_535).contains($0) }) ?? true
      else { throw AIRoutingConfigurationError.invalidDocument }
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
