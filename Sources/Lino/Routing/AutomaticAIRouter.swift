import Foundation

typealias AppleGeneration = @Sendable ([ConversationMessage]) async throws -> AIReply

actor AutomaticAIRouter {
  private let apple: AppleGeneration
  private let cloud: AnonymousCloud
  private let now: @Sendable () -> Date
  private let session: URLSession
  private enum CooldownKey: Hashable {
    case quota(String)
    case route(Route)
  }
  private typealias Cooldown = (reason: AIProviderFailure.Reason, retryAt: Date)
  private var cooldowns: [CooldownKey: Cooldown] = [:]
  private(set) var configuration = AIRoutingConfiguration.bundled
  private var source: AIRoutingConfigurationSource?
  private var refreshInterval: TimeInterval = 300
  private var nextRefreshAt: Date?
  private var lastUpdatedAt: Date?
  private var lastConfigurationError: AIRoutingConfigurationError?
  private var refresh: (id: UUID, task: Task<Void, Error>)?

  init(session: URLSession, apple: @escaping AppleGeneration, now: @escaping @Sendable () -> Date) {
    self.apple = apple
    self.now = now
    self.session = session
    cloud = AnonymousCloud(session: session, now: now)
  }

  deinit { refresh?.task.cancel() }

  func respond(_ messages: [ConversationMessage], pinned: AIEndpoint? = nil) async throws -> AIReply {
    try Task.checkCancellation()
    if source != nil, nextRefreshAt.map({ $0 <= now() }) ?? true, refresh == nil {
      _ = try startConfigurationRefresh()
    }
    let snapshot = configuration
    let configurationError = lastConfigurationError
    let candidates = try snapshot.candidates(pinned: pinned)
    var failures: [AIProviderFailure] = []
    for route in candidates {
      try Task.checkCancellation()
      try requireCurrent(snapshot.revision)
      let (provider, routeID, quotaKey) = route.identity
      let blocked = [cooldowns[.quota(quotaKey)], cooldowns[.route(route)]]
        .compactMap { $0 }.max { $0.retryAt < $1.retryAt }
      if let previous = blocked, previous.retryAt > now() {
        failures.append(
          AIProviderFailure(
            provider: provider, reason: previous.reason, retryAt: previous.retryAt,
            code: nil, requestID: nil, message: nil, routeID: routeID))
        continue
      }
      cooldowns[.quota(quotaKey)] = nil
      cooldowns[.route(route)] = nil
      do {
        let reply: AIReply
        switch route {
        case .appleOnDevice:
          reply = try await apple(messages)
        case .cloud(let endpoint):
          reply = try await cloud.generate(messages, route: endpoint) {
            try await self.requireCurrent(snapshot.revision)
          }
        }
        try Task.checkCancellation()
        if pinned != nil { try requireCurrent(snapshot.revision) }
        guard !reply.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          !reply.model.isEmpty
        else { throw RouteFailure(.invalidResponse) }
        return AIReply(
          text: reply.text, model: reply.model, responseID: reply.responseID,
          tokenCount: reply.tokenCount, openRouterCost: reply.openRouterCost,
          provider: provider, previousFailures: failures,
          routeID: routeID, routingRevision: snapshot.revision,
          routingConfigurationError: configurationError)
      } catch let failure as RouteFailure {
        try Task.checkCancellation()
        // Honor server limits across revisions. A stale local failure cannot silence a new route.
        let shared = failure.reason == .rateLimited || failure.retryAt != nil
        let key: CooldownKey = shared ? .quota(quotaKey) : .route(route)
        let retryAt = failure.reason == .contextLimit ? nil : failure.retryAt ?? now().addingTimeInterval(30)
        if let retryAt, shared || snapshot.revision == configuration.revision,
          retryAt > (cooldowns[key]?.retryAt ?? .distantPast)
        {
          cooldowns[key] = (failure.reason, retryAt)
        }
        try requireCurrent(snapshot.revision)
        failures.append(failure.report(provider: provider, routeID: routeID, retryAt: retryAt))
      } catch {
        try Task.checkCancellation()
        throw error
      }
    }
    throw AutomaticAIError.exhausted(failures)
  }

  private func requireCurrent(_ revision: Int) throws {
    guard revision == configuration.revision else {
      throw AIRoutingConfigurationError.superseded
    }
  }

  func updateConfiguration(_ data: Data) throws {
    try Task.checkCancellation()
    do {
      let candidate = try validatedUpdate(data)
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
      nextRefreshAt: nextRefreshAt, isRefreshing: refresh != nil,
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
    refresh?.task.cancel()
    refresh = nil
  }

  private func startConfigurationRefresh() throws -> Task<Void, Error> {
    guard let source else { throw AIRoutingConfigurationError.noSource }
    guard refresh == nil else {
      throw AIRoutingConfigurationError.refreshInProgress
    }
    let id = UUID()
    let session = session
    let now = now
    let task = Task { [weak self] in
      let result: Result<Data, Error>
      do {
        result = .success(
          try await RoutingConfigurationReader.load(source, session: session, now: now))
      } catch {
        result = .failure(error)
      }
      guard let self else { throw CancellationError() }
      try await self.finishConfigurationRefresh(result, id: id)
    }
    refresh = (id, task)
    return task
  }

  private func finishConfigurationRefresh(_ result: Result<Data, Error>, id: UUID) throws {
    guard refresh?.id == id else { throw AIRoutingConfigurationError.superseded }
    defer { refresh = nil }
    do {
      let data = try result.get()
      try Task.checkCancellation()
      activate(try validatedUpdate(data))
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

  private func validatedUpdate(_ data: Data) throws -> AIRoutingConfiguration {
    let candidate = try AIRoutingConfiguration.decode(data)
    try candidate.validateReplacement(of: configuration)
    try Task.checkCancellation()
    return candidate
  }

  private func activate(_ candidate: AIRoutingConfiguration) {
    let activatedAt = now()
    configuration = candidate
    lastUpdatedAt = activatedAt
    nextRefreshAt = source == nil ? nil : activatedAt.addingTimeInterval(refreshInterval)
    lastConfigurationError = nil
    cooldowns = cooldowns.filter { key, value in
      guard value.retryAt > activatedAt else { return false }
      switch key {
      case .quota: return true
      case .route(.appleOnDevice): return candidate.appleOnDevice
      case .route(.cloud(let endpoint)): return endpoint.enabled != false && candidate.routes.contains(endpoint)
      }
    }
  }
}
