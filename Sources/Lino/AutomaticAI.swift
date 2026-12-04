import Foundation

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

  init(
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

public struct ConversationMessage: Sendable, Equatable, Codable {
  public enum Role: String, Sendable, Codable { case user, assistant }

  public let role: Role
  public let content: String

  public init(role: Role, content: String) {
    self.role = role
    self.content = content
  }

  static func userPrompt(_ prompt: String) throws -> Self {
    try Task.checkCancellation()
    guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw MobileAIError.emptyPrompt
    }
    return Self(role: .user, content: prompt)
  }

  static func request(_ prompt: String, history: [Self]) throws -> [Self] {
    let message = try userPrompt(prompt)
    guard history.count.isMultiple(of: 2),
      history.enumerated().allSatisfy({ index, message in
        message.role == (index.isMultiple(of: 2) ? .user : .assistant)
          && !message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      })
    else { throw AutomaticAIError.invalidHistory }
    return history + [message]
  }
}

public actor AIConversation {
  private let client: Lino
  private var busy = false
  public private(set) var messages: [ConversationMessage] = []

  public init(client: Lino = Lino()) { self.client = client }

  public func send(_ prompt: String) async throws -> AIReply {
    guard !busy else { throw AutomaticAIError.conversationBusy }
    busy = true
    defer { busy = false }
    let reply = try await client.respond(prompt, history: messages)
    try Task.checkCancellation()
    messages.append(ConversationMessage(role: .user, content: prompt))
    messages.append(ConversationMessage(role: .assistant, content: reply.text))
    return reply
  }

  public func reset() throws {
    guard !busy else { throw AutomaticAIError.conversationBusy }
    messages.removeAll()
  }
}

typealias AppleGeneration = @Sendable ([ConversationMessage]) async throws -> AIReply

struct RouteFailure: Error {
  let reason: AIProviderFailure.Reason
  var retryAt: Date?
  var code: String?
  var requestID: String?
  var message: String?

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
}

actor AutomaticAIRouter {
  private let apple: AppleGeneration
  private let cloud: AnonymousCloud
  private let now: @Sendable () -> Date
  private let session: URLSession
  private var cooldowns: [String: AIProviderFailure] = [:]
  private var configuration = AIRoutingConfiguration.bundled
  private var source: AIRoutingConfigurationSource?
  private var refreshInterval: TimeInterval = 300
  private var nextRefreshAt: Date?
  private var lastUpdatedAt: Date?
  private var lastConfigurationError: AIRoutingConfigurationError?
  private var sourceEpoch: UInt64 = 0
  private var refreshingEpoch: UInt64?
  private var refreshTask: Task<Void, Error>?

  init(session: URLSession, apple: @escaping AppleGeneration, now: @escaping @Sendable () -> Date) {
    self.apple = apple
    self.now = now
    self.session = session
    cloud = AnonymousCloud(session: session, now: now)
  }

  deinit { refreshTask?.cancel() }

  func respond(_ messages: [ConversationMessage]) async throws -> AIReply {
    try Task.checkCancellation()
    if source != nil, nextRefreshAt.map({ $0 <= now() }) ?? true, refreshingEpoch != sourceEpoch {
      _ = try startConfigurationRefresh()
    }
    let snapshot = configuration
    let configurationError = lastConfigurationError
    let candidates: [AIEndpoint?] =
      (snapshot.appleOnDevice ? [nil] : [])
      + snapshot.routes.filter { $0.enabled != false }.map(Optional.some)
    var failures: [AIProviderFailure] = []
    for route in candidates {
      try Task.checkCancellation()
      let provider = route?.provider ?? .appleOnDevice
      let routeID = route?.id ?? "appleOnDevice"
      let quotaKey = route?.quotaKey ?? "appleOnDevice"
      if let previous = cooldowns[quotaKey], let retryAt = previous.retryAt, retryAt > now() {
        failures.append(
          AIProviderFailure(
            provider: provider, reason: previous.reason, retryAt: retryAt,
            code: previous.code, requestID: previous.requestID,
            message: previous.message, routeID: routeID))
        continue
      }
      do {
        let reply: AIReply
        if let route {
          reply = try await cloud.generate(messages, route: route)
        } else {
          reply = try await apple(messages)
        }
        try Task.checkCancellation()
        guard !reply.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          !reply.model.isEmpty
        else { throw RouteFailure(.invalidResponse) }
        return AIReply(
          text: reply.text, model: reply.model, responseID: reply.responseID,
          totalTokens: reply.totalTokens, provider: provider, previousFailures: failures,
          routeID: routeID, routingRevision: snapshot.revision,
          routingConfigurationError: configurationError)
      } catch let failure as RouteFailure {
        try Task.checkCancellation()
        let retryAt =
          failure.reason == .contextLimit
          ? nil
          : failure.retryAt ?? now().addingTimeInterval(30)
        let record = AIProviderFailure(
          provider: provider, reason: failure.reason,
          retryAt: retryAt, code: failure.code, requestID: failure.requestID,
          message: failure.message, routeID: routeID)
        if let retryAt, retryAt > (cooldowns[quotaKey]?.retryAt ?? .distantPast) {
          cooldowns[quotaKey] = record
        }
        failures.append(record)
      } catch {
        try Task.checkCancellation()
        throw error
      }
    }
    throw AutomaticAIError.exhausted(failures)
  }

  func updateConfiguration(_ data: Data) throws {
    try Task.checkCancellation()
    do {
      let candidate = try AIRoutingConfiguration.decode(data)
      try checkRevision(candidate)
      try Task.checkCancellation()
      cancelConfigurationRefresh()
      activate(candidate)
    } catch let error as AIRoutingConfigurationError {
      lastConfigurationError = error
      throw error
    }
  }

  func setSource(_ source: AIRoutingConfigurationSource, refreshInterval: TimeInterval) async throws
  {
    try Task.checkCancellation()
    guard refreshInterval.isFinite, (0...86_400).contains(refreshInterval) else {
      throw AIRoutingConfigurationError.invalidRefreshInterval
    }
    try RoutingConfigurationReader.validate(source)
    cancelConfigurationRefresh()
    self.source = source
    self.refreshInterval = refreshInterval
    nextRefreshAt = now()
    try await refreshConfiguration()
  }

  func clearSource() {
    cancelConfigurationRefresh()
    source = nil
    nextRefreshAt = nil
  }

  func configurationStatus() -> AIRoutingConfigurationStatus {
    AIRoutingConfigurationStatus(
      revision: configuration.revision, lastUpdatedAt: lastUpdatedAt,
      nextRefreshAt: nextRefreshAt, isRefreshing: refreshingEpoch == sourceEpoch,
      lastError: lastConfigurationError)
  }

  func refreshConfiguration() async throws {
    try Task.checkCancellation()
    let task = try startConfigurationRefresh()
    try await withTaskCancellationHandler {
      try await task.value
      try Task.checkCancellation()
    } onCancel: {
      task.cancel()
    }
  }

  private func cancelConfigurationRefresh() {
    sourceEpoch &+= 1
    refreshTask?.cancel()
    refreshTask = nil
    refreshingEpoch = nil
  }

  private func startConfigurationRefresh() throws -> Task<Void, Error> {
    guard let source else { throw AIRoutingConfigurationError.noSource }
    guard refreshingEpoch != sourceEpoch else {
      throw AIRoutingConfigurationError.refreshInProgress
    }
    let epoch = sourceEpoch
    let session = session
    let now = now
    refreshingEpoch = epoch
    let task = Task { [weak self] in
      let result: Result<Data, Error>
      do {
        result = .success(
          try await RoutingConfigurationReader.load(source, session: session, now: now))
      } catch {
        result = .failure(error)
      }
      guard let self else { throw CancellationError() }
      try await self.finishConfigurationRefresh(result, epoch: epoch)
    }
    refreshTask = task
    return task
  }

  private func finishConfigurationRefresh(_ result: Result<Data, Error>, epoch: UInt64) throws {
    guard epoch == sourceEpoch else { throw AIRoutingConfigurationError.superseded }
    defer {
      if refreshingEpoch == epoch {
        refreshingEpoch = nil
        refreshTask = nil
      }
    }
    do {
      let data = try result.get()
      try Task.checkCancellation()
      let candidate = try AIRoutingConfiguration.decode(data)
      try checkRevision(candidate)
      activate(candidate)
    } catch {
      if Task.isCancelled { nextRefreshAt = now(); throw CancellationError() }
      let httpFailure = error as? RoutingConfigurationHTTPFailure
      let failure =
        (error as? AIRoutingConfigurationError)
        ?? httpFailure.map { .httpStatus($0.status) }
        ?? .sourceFailure(String(error.localizedDescription.prefix(512)))
      lastConfigurationError = failure
      nextRefreshAt = max(
        now().addingTimeInterval(max(refreshInterval, 30)), httpFailure?.retryAt ?? .distantPast)
      throw failure
    }
  }

  private func checkRevision(_ candidate: AIRoutingConfiguration) throws {
    guard candidate.revision >= configuration.revision else {
      throw AIRoutingConfigurationError.staleRevision
    }
    if candidate.revision == configuration.revision, candidate != configuration {
      throw AIRoutingConfigurationError.conflictingRevision
    }
  }

  private func activate(_ candidate: AIRoutingConfiguration) {
    configuration = candidate
    lastUpdatedAt = now()
    nextRefreshAt = source == nil ? nil : now().addingTimeInterval(refreshInterval)
    lastConfigurationError = nil
    cooldowns = cooldowns.filter { ($0.value.retryAt ?? .distantPast) > now() }
  }
}
