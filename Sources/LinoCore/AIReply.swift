import Foundation

public struct AIReply: Sendable, Equatable {
  public enum TokenCount: Sendable, Equatable {
    /// Usage returned directly by the provider for this request.
    case reported(Int)
    /// Count of the completed transcript, including earlier turns.
    case transcript(Int)
    /// The provider or OS did not expose a count.
    case unavailable
    /// The answer succeeded but counting the transcript failed.
    case countingFailed
  }

  public let text: String
  public let model: String
  public let responseID: String?
  public let tokenCount: TokenCount
  /// See tokenCount before aggregating. Transcript counts overlap across turns.
  public var totalTokens: Int? {
    switch tokenCount {
    case .reported(let count), .transcript(let count): count
    case .unavailable, .countingFailed: nil
    }
  }
  public let openRouterCost: Decimal?
  public let provider: AutomaticAIProvider?
  public let previousFailures: [AIProviderFailure]
  public let routeID: String?
  public let routingRevision: Int?
  public let routingConfigurationError: AIRoutingConfigurationError?

  package init(
    text: String, model: String, responseID: String? = nil, totalTokens: Int?,
    openRouterCost: Decimal? = nil
  ) {
    self.init(
      text: text, model: model, responseID: responseID,
      tokenCount: totalTokens.map(TokenCount.reported) ?? .unavailable, openRouterCost: openRouterCost)
  }

  package init(
    text: String, model: String, responseID: String? = nil, tokenCount: TokenCount = .unavailable,
    openRouterCost: Decimal? = nil, provider: AutomaticAIProvider? = nil,
    previousFailures: [AIProviderFailure] = [], routeID: String? = nil, routingRevision: Int? = nil,
    routingConfigurationError: AIRoutingConfigurationError? = nil
  ) {
    self.text = text
    self.model = model
    self.responseID = responseID
    self.tokenCount = tokenCount
    self.openRouterCost = openRouterCost
    self.provider = provider
    self.previousFailures = previousFailures
    self.routeID = routeID
    self.routingRevision = routingRevision
    self.routingConfigurationError = routingConfigurationError
  }
}
