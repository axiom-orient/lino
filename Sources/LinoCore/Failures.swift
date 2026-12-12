import Foundation

public enum MobileAIError: Error, Sendable, Equatable {
  case emptyPrompt
  case invalidCredential
  case invalidConfiguration
  case signInRequired
  case accessDenied
  case signInBusy
  case invalidCallback
  case invalidIdentity
  case accountMismatch
  case authorizationTimedOut
  case callbackUnavailable
  case keychainFailure(Int32)
  case noAvailableModel
  case rateLimited
  case httpStatus(Int)
  case malformedResponse
  case unexpectedInferenceContentType
  case invalidInferenceCompletion
  case inferenceEventTooLarge
  case incompleteResponse
  case noText
  case revocationUnconfirmed
}

public enum AutomaticAIProvider: String, Sendable, CaseIterable {
  case appleOnDevice
  case kilo
  case ovhCloud
  case configured
}

public struct AIProviderFailure: Sendable, Equatable {
  public enum Reason: Sendable, Equatable {
    case unavailable
    case rateLimited
    case contextLimit
    case network
    case invalidResponse
    case httpStatus(Int)
  }

  public let provider: AutomaticAIProvider
  public let reason: Reason
  public let retryAt: Date?
  public let code: String?
  public let requestID: String?
  public let message: String?
  public let routeID: String?

  package init(
    provider: AutomaticAIProvider, reason: Reason, retryAt: Date?, code: String?,
    requestID: String?, message: String?, routeID: String? = nil
  ) {
    self.provider = provider
    self.reason = reason
    self.retryAt = retryAt
    self.code = code
    self.requestID = requestID
    self.message = message
    self.routeID = routeID
  }
}

public enum AutomaticAIError: Error, Sendable, Equatable {
  case invalidHistory
  case conversationBusy
  case refused(provider: AutomaticAIProvider, code: String?)
  case exhausted([AIProviderFailure])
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
