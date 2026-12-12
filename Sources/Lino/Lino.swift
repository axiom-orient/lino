import Foundation

#if os(macOS) && !arch(arm64)
  #error("Lino requires Apple silicon on macOS.")
#endif

public struct Lino: Sendable {
  let session: URLSession
  private let automatic: AutomaticAIRouter

  public init() { self.init(session: ProviderHTTP.session) }

  init(
    session: URLSession, apple: @escaping AppleGeneration = AppleOnDevice.generate,
    now: @escaping @Sendable () -> Date = { Date() }
  ) {
    self.session = session
    automatic = AutomaticAIRouter(session: session, apple: apple, now: now)
  }

  public var appleAvailability: AppleAIAvailability { AppleOnDevice.availability }

  public func updateRoutingConfiguration(_ data: Data) async throws {
    try await automatic.updateConfiguration(data)
  }

  public func setRoutingConfigurationSource(
    _ source: AIRoutingConfigurationSource, refreshInterval: TimeInterval = 300
  ) async throws {
    try await automatic.setSource(source, refreshInterval: refreshInterval)
  }

  public func refreshRoutingConfiguration() async throws {
    try await automatic.refreshConfiguration()
  }

  public func clearRoutingConfigurationSource() async { await automatic.clearSource() }

  public func routingConfigurationStatus() async -> AIRoutingConfigurationStatus {
    await automatic.configurationStatus()
  }

  public func routingConfiguration() async -> AIRoutingConfiguration {
    await automatic.configuration
  }

  public func appleOnDevice(_ prompt: String, history: [ConversationMessage] = []) async throws
    -> AIReply
  {
    try await respond(prompt, history: history, destination: .appleOnDevice)
  }

  public func respond(_ prompt: String, history: [ConversationMessage] = []) async throws -> AIReply {
    try await respond(prompt, history: history, destination: .automatic)
  }

  func respond(
    _ prompt: String, history: [ConversationMessage], destination: AIConversation.Destination
  ) async throws -> AIReply {
    try Task.checkCancellation()
    let messages = try ConversationMessage.request(prompt, history: history)
    switch destination {
    case .automatic:
      return try await automatic.respond(messages)
    case .route(let route):
      return try await automatic.respond(messages, pinned: route)
    case .appleOnDevice:
      do {
        return try await AppleOnDevice.generate(messages)
      } catch let failure as RouteFailure {
        throw AutomaticAIError.exhausted([
          failure.report(provider: .appleOnDevice, retryAt: failure.retryAt)
        ])
      }
    }
  }
}
