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
      guard model.count <= 256, ProviderHTTP.isVisibleASCII(model), !model.hasPrefix("nvidia/") else {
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
          $0.count <= 128 && ProviderHTTP.isVisibleASCII($0)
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

  func validateReplacement(of current: Self) throws {
    guard revision >= current.revision else { throw AIRoutingConfigurationError.staleRevision }
    guard revision != current.revision || self == current else {
      throw AIRoutingConfigurationError.conflictingRevision
    }
  }

  static let bundled = Self(revision: 0, routes: [
    AIEndpoint(
      id: "kilo", endpoint: ProviderHTTP.fixedURL("https://ai-gateway.kilo.ai/api/v1/chat/completions"),
      modelsURL: ProviderHTTP.fixedURL("https://ai-gateway.kilo.ai/api/v1/models"),
      preferredModelPrefixes: ["liquid/"], rateLimitCooldownSeconds: 3_600, rateLimitScope: .provider),
    AIEndpoint(
      id: "ovhCloud",
      endpoint: ProviderHTTP.fixedURL("https://oai.endpoints.kepler.ai.cloud.ovh.net/v1/chat/completions"),
      model: "gemma-4-26b-a4b", rateLimitCooldownSeconds: 60, rateLimitScope: .model),
  ])
}
