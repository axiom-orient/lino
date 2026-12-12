import Foundation

enum Route: Sendable, Hashable {
  case appleOnDevice
  case cloud(AIEndpoint)

  var identity: (provider: AutomaticAIProvider, id: String, quotaKey: String) {
    switch self {
    case .appleOnDevice: (.appleOnDevice, "appleOnDevice", "appleOnDevice")
    case .cloud(let endpoint): (endpoint.provider, endpoint.id, endpoint.quotaKey)
    }
  }
}

extension AIRoutingConfiguration {
  func candidates(pinned: AIEndpoint?) throws -> [Route] {
    let enabled = routes.filter { $0.enabled != false }
    if let pinned {
      guard let active = enabled.first(where: { $0 == pinned }) else {
        throw AIRoutingConfigurationError.superseded
      }
      return [.cloud(active)]
    }
    var result: [Route] = appleOnDevice ? [.appleOnDevice] : []
    result.append(contentsOf: enabled.map(Route.cloud))
    return result
  }
}

struct RouteFailure: Error {
  let reason: AIProviderFailure.Reason
  let retryAt: Date?
  let code: String?
  let requestID: String?
  let message: String?

  init(
    _ reason: AIProviderFailure.Reason, retryAt: Date? = nil, code: String? = nil,
    requestID: String? = nil, message: String? = nil
  ) {
    self.reason = reason
    self.retryAt = retryAt
    self.code = code
    self.requestID = requestID
    self.message = message
  }

  func report(provider: AutomaticAIProvider, routeID: String? = nil, retryAt: Date?) -> AIProviderFailure {
    AIProviderFailure(
      provider: provider, reason: reason, retryAt: retryAt, code: code, requestID: requestID,
      message: message, routeID: routeID)
  }
}
