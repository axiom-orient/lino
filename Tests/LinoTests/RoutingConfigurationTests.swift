import Foundation
import Testing

@testable import Lino

@Test func remoteConfigurationChangesEndpointAndModelWithoutLosingConversation() async throws {
  let fixture = AnonymousFixture(routingReply)
  defer { fixture.close() }
  let client = Lino(session: fixture.session, apple: forbiddenApple)
  let conversation = AIConversation(client: client)
  try await client.updateRoutingConfiguration(
    configData(1, [testRoute("first", host: "one.fixture.invalid", model: "model-one")]))
  let first = try await conversation.send("first question")
  #expect(first.model == "model-one")
  #expect(first.routeID == "first")
  try await client.updateRoutingConfiguration(
    configData(2, [testRoute("second", host: "two.fixture.invalid", model: "model-two")]))
  let second = try await conversation.send("second question")
  #expect(second.provider == .configured)
  #expect(second.routeID == "second")
  #expect(second.routingRevision == 2)
  #expect(second.model == "model-two")
  #expect(second.text == "history-3")
  #expect(fixture.requests.map { $0.url?.host } == ["one.fixture.invalid", "two.fixture.invalid"])
  #expect(await conversation.messages.count == 4)
}

@Test func httpsConfigurationRefreshesOnScheduleAndSendsNoCredentials() async throws {
  let document = ConfigurationDocument(try configData(1, [testRoute(model: "old-model")]))
  let clock = RoutingClock()
  let fixture = AnonymousFixture { request in
    if request.url?.host == "config.fixture.invalid" { return document.reply() }
    return try routingReply(request)
  }
  defer { fixture.close() }
  let client = Lino(session: fixture.session, apple: forbiddenApple, now: clock.now)
  let source = try #require(URL(string: "https://config.fixture.invalid/routes.json"))
  try await client.setRoutingConfigurationSource(.https(source), refreshInterval: 60)
  #expect(try await client.respond("first").model == "old-model")
  document.replace(try configData(2, [testRoute(model: "new-model")]))
  #expect(try await client.respond("before refresh").model == "old-model")
  clock.advance(61)
  #expect(try await client.respond("trigger refresh").model == "old-model")
  try await waitForConfigurationRefresh(client)
  let updated = try await client.respond("after refresh")
  #expect(updated.model == "new-model")
  #expect(updated.routingRevision == 2)
  let fetches = fixture.requests.filter { $0.url?.host == "config.fixture.invalid" }
  #expect(fetches.count == 2)
  #expect(
    fetches.allSatisfy {
      $0.value(forHTTPHeaderField: "Authorization") == nil && !$0.httpShouldHandleCookies
    })
  let status = await client.routingConfigurationStatus()
  #expect(status.revision == 2)
  #expect(status.lastError == nil)
  #expect(!status.isRefreshing)
}

@Test(arguments: [false, true])
func brokenConfigurationKeepsLastGoodRoutesAndReportsFailure(malformed: Bool) async throws {
  let document = ConfigurationDocument(try configData(1, [testRoute()]))
  let clock = RoutingClock()
  let fixture = AnonymousFixture { request in
    if request.url?.host == "config.fixture.invalid" { return document.reply() }
    return try routingReply(request)
  }
  defer { fixture.close() }
  let client = Lino(session: fixture.session, apple: forbiddenApple, now: clock.now)
  try await client.setRoutingConfigurationSource(
    .https(#require(URL(string: "https://config.fixture.invalid/routes.json"))), refreshInterval: 60
  )
  document.replace(Data("invalid JSON".utf8), status: malformed ? 200 : 503)
  clock.advance(61)
  _ = try await client.respond("trigger refresh")
  try await waitForConfigurationRefresh(client)
  let reply = try await client.respond("keep working")
  let expected: AIRoutingConfigurationError = malformed ? .invalidDocument : .httpStatus(503)
  #expect(reply.routingRevision == 1)
  #expect(reply.routingConfigurationError == expected)
  #expect(await client.routingConfigurationStatus().lastError == expected)
  _ = try await client.respond("do not refetch too soon")
  #expect(fixture.requests.filter { $0.url?.host == "config.fixture.invalid" }.count == 2)
}

@Test func configurationCanDisableAllRoutesWithoutErasingConversation() async throws {
  let fixture = AnonymousFixture(routingReply)
  defer { fixture.close() }
  let client = Lino(session: fixture.session, apple: forbiddenApple)
  try await client.updateRoutingConfiguration(configData(1, [testRoute()]))
  let conversation = AIConversation(client: client)
  _ = try await conversation.send("first")
  try await client.updateRoutingConfiguration(configData(2, [testRoute(enabled: false)]))
  await #expect(throws: AutomaticAIError.exhausted([])) { try await conversation.send("disabled") }
  #expect(await conversation.messages.count == 2)
  #expect(fixture.requests.count == 1)
}

@Test func rejectedPushKeepsRoutesAndExposesFailureUntilAValidUpdate() async throws {
  let fixture = AnonymousFixture(routingReply)
  defer { fixture.close() }
  let client = Lino(session: fixture.session, apple: forbiddenApple)
  let data = try configData(1, [testRoute()])
  try await client.updateRoutingConfiguration(data)
  await #expect(throws: AIRoutingConfigurationError.invalidDocument) {
    try await client.updateRoutingConfiguration(Data("invalid JSON".utf8))
  }
  let reply = try await client.respond("keep known routes")
  #expect(reply.routingRevision == 1)
  #expect(reply.routingConfigurationError == .invalidDocument)
  #expect(await client.routingConfigurationStatus().lastError == .invalidDocument)
  try await client.updateRoutingConfiguration(data)
  #expect(try await client.respond("recovered").routingConfigurationError == nil)
  #expect(await client.routingConfigurationStatus().lastError == nil)
}

@Test func cancelledPushDoesNotActivateConfiguration() async throws {
  let client = Lino()
  let data = try configData(1, [])
  let task = Task {
    withUnsafeCurrentTask { $0?.cancel() }
    try await client.updateRoutingConfiguration(data)
  }
  await #expect(throws: CancellationError.self) { try await task.value }
  let status = await client.routingConfigurationStatus()
  #expect(status.revision == 0 && status.lastError == nil)
}

@Test func revisionsCannotRollBackOrChangeContentWithoutIncrement() async throws {
  let client = Lino()
  let original = try configData(2, [testRoute(model: "original")])
  try await client.updateRoutingConfiguration(original)
  try await client.updateRoutingConfiguration(original)
  await #expect(throws: AIRoutingConfigurationError.staleRevision) {
    try await client.updateRoutingConfiguration(configData(1, [testRoute()]))
  }
  #expect(await client.routingConfigurationStatus().lastError == .staleRevision)
  await #expect(throws: AIRoutingConfigurationError.conflictingRevision) {
    try await client.updateRoutingConfiguration(configData(2, [testRoute(model: "different")]))
  }
  #expect(await client.routingConfigurationStatus().lastError == .conflictingRevision)
  #expect(await client.routingConfigurationStatus().revision == 2)
  try await client.updateRoutingConfiguration(configData(3, [testRoute(model: "different")]))
  #expect(await client.routingConfigurationStatus().revision == 3)
}

@Test(arguments: [
  "http://unsafe.fixture.invalid/v1/chat/completions",
  "https://unsafe.fixture.invalid/v1/chat/completions?key=secret",
  "https://user:secret@unsafe.fixture.invalid/v1/chat/completions",
]) func unsafeEndpointsAreRejectedBeforeDispatch(address: String) async throws {
  let fixture = AnonymousFixture { _ in throw MobileAIError.invalidConfiguration }
  defer { fixture.close() }
  let client = Lino(session: fixture.session, apple: forbiddenApple)
  let route = AIEndpoint(id: "unsafe", endpoint: try #require(URL(string: address)), model: "test")
  await #expect(throws: AIRoutingConfigurationError.invalidRoute("unsafe")) {
    try await client.updateRoutingConfiguration(configData(1, [route]))
  }
  #expect(fixture.requests.isEmpty)
  #expect(await client.routingConfigurationStatus().revision == 0)
}

@Test func invalidModelSelectionAndDuplicateIDsAreRejectedAtomically() async throws {
  let route = try testRoute()
  let client = Lino()
  await #expect(throws: AIRoutingConfigurationError.invalidDocument) {
    try await client.updateRoutingConfiguration(configData(1, [route, route]))
  }
  let both = AIEndpoint(
    id: "both", endpoint: route.endpoint, model: "fixed", modelsURL: route.endpoint)
  await #expect(throws: AIRoutingConfigurationError.invalidRoute("both")) {
    try await client.updateRoutingConfiguration(configData(1, [both]))
  }
  let paid = AIEndpoint(
    id: "paid",
    endpoint: try #require(URL(string: "https://ai-gateway.kilo.ai/api/v1/chat/completions")),
    model: "vendor/paid-model")
  await #expect(throws: AIRoutingConfigurationError.invalidRoute("paid")) {
    try await client.updateRoutingConfiguration(configData(1, [paid]))
  }
  await #expect(throws: AIRoutingConfigurationError.invalidDocument) {
    try await client.updateRoutingConfiguration(Data(repeating: 32, count: 65_537))
  }
  await #expect(throws: AIRoutingConfigurationError.unsupportedVersion(2)) {
    try await client.updateRoutingConfiguration(
      JSONEncoder().encode(AIRoutingConfiguration(version: 2, revision: 1, routes: [])))
  }
}

@Test func renamedRouteCannotResetAnActiveProviderCooldown() async throws {
  let fixture = AnonymousFixture { request in
    if request.url?.host == "limited.fixture.invalid" {
      return WireReply(status: 429, headers: ["Retry-After": "600"], body: "{}")
    }
    return try routingReply(request)
  }
  defer { fixture.close() }
  let client = Lino(session: fixture.session, apple: forbiddenApple)
  let backup = try testRoute("backup", host: "backup.fixture.invalid")
  try await client.updateRoutingConfiguration(
    configData(1, [testRoute("old", host: "limited.fixture.invalid"), backup]))
  _ = try await client.respond("first")
  try await client.updateRoutingConfiguration(
    configData(2, [testRoute("renamed", host: "limited.fixture.invalid"), backup]))
  let reply = try await client.respond("second")
  #expect(reply.routeID == "backup")
  #expect(reply.previousFailures.first?.routeID == "renamed")
  #expect(fixture.requests.filter { $0.url?.host == "limited.fixture.invalid" }.count == 1)
  try await client.updateRoutingConfiguration(
    configData(3, [testRoute("renamed", host: "replacement.fixture.invalid")]))
  #expect(try await client.respond("new host").routeID == "renamed")
}

@Test(.timeLimit(.minutes(1)))
func lateConfigurationFetchCannotOverwriteAnActivatedUpdate() async throws {
  let started = AsyncStream<Void>.makeStream()
  let released = AsyncStream<Void>.makeStream()
  let client = Lino()
  try await client.updateRoutingConfiguration(configData(1, []))
  let pending = Task {
    try await client.setRoutingConfigurationSource(
      .loader {
        started.continuation.yield()
        var events = released.stream.makeAsyncIterator()
        _ = await events.next()
        return try configData(2, [])
      })
  }
  defer { pending.cancel(); released.continuation.finish() }
  var signals = started.stream.makeAsyncIterator()
  try #require(await signals.next() != nil)
  try await client.updateRoutingConfiguration(configData(3, []))
  released.continuation.yield()
  await #expect(throws: AIRoutingConfigurationError.superseded) { try await pending.value }
  let status = await client.routingConfigurationStatus()
  #expect(status.revision == 3)
  #expect(status.lastError == nil)
  #expect(!status.isRefreshing)
}

@Test(.timeLimit(.minutes(1)))
func scheduledRefreshDoesNotBlockRepliesOrDuplicateLoads() async throws {
  let started = AsyncStream<Void>.makeStream()
  let released = AsyncStream<Void>.makeStream()
  defer { released.continuation.finish() }
  let clock = RoutingClock()
  let loads = ConfigurationLoads()
  let fixture = AnonymousFixture(routingReply)
  defer { fixture.close() }
  let client = Lino(session: fixture.session, apple: forbiddenApple, now: clock.now)
  try await client.setRoutingConfigurationSource(
    .loader {
      let call = await loads.next()
      if call == 2 {
        started.continuation.yield()
        var events = released.stream.makeAsyncIterator()
        _ = await events.next()
      }
      return try configData(call, [testRoute(model: "model-\(call)")])
    }, refreshInterval: 60)
  clock.advance(61)
  let first = try await withinConfigurationDeadline { try await client.respond("first") }
  #expect(first.model == "model-1" && first.routingRevision == 1)
  try await withinConfigurationDeadline {
    var signals = started.stream.makeAsyncIterator()
    try #require(await signals.next() != nil)
  }
  #expect(await client.routingConfigurationStatus().isRefreshing)
  let second = try await client.respond("second")
  #expect(second.model == "model-1" && second.routingRevision == 1)
  #expect(await loads.count == 2)
  await #expect(throws: AIRoutingConfigurationError.refreshInProgress) {
    try await client.refreshRoutingConfiguration()
  }
  released.continuation.yield()
  try await waitForConfigurationRefresh(client)
  let updated = try await client.respond("after activation")
  #expect(updated.model == "model-2" && updated.routingRevision == 2)
}

@Test(.timeLimit(.minutes(1)))
func cancelledConfigurationLoadDoesNotActivateOrGenerate() async throws {
  let started = AsyncStream<Void>.makeStream()
  let suspended = AsyncStream<Void>.makeStream()
  let client = Lino()
  try await client.updateRoutingConfiguration(configData(1, []))
  let pending = Task {
    try await client.setRoutingConfigurationSource(
      .loader {
        started.continuation.yield()
        var events = suspended.stream.makeAsyncIterator()
        _ = await events.next()
        try Task.checkCancellation()
        return try configData(2, [])
      })
  }
  defer { pending.cancel(); suspended.continuation.finish() }
  var signals = started.stream.makeAsyncIterator()
  try #require(await signals.next() != nil)
  pending.cancel()
  await #expect(throws: CancellationError.self) { try await pending.value }
  #expect(await client.routingConfigurationStatus().revision == 1)
  await client.clearRoutingConfigurationSource()
  await #expect(throws: AIRoutingConfigurationError.noSource) {
    try await client.refreshRoutingConfiguration()
  }
}

@Test func remoteCatalogSelectionAndTimeoutFollowConfiguration() async throws {
  let fixture = AnonymousFixture { request in
    if request.url?.path == "/models" {
      return WireReply(
        body:
          #"{"data":[{"id":"first/a:free","pricing":{"prompt":"0","completion":"0"}},{"id":"second/b:free","pricing":{"prompt":"0","completion":"0"}}]}"#
      )
    }
    return try routingReply(request)
  }
  defer { fixture.close() }
  let client = Lino(session: fixture.session, apple: forbiddenApple)
  let endpoint = try #require(URL(string: "https://catalog.fixture.invalid/chat"))
  let catalog = try #require(URL(string: "https://catalog.fixture.invalid/models"))
  let route = AIEndpoint(
    id: "catalog", endpoint: endpoint, modelsURL: catalog,
    preferredModelPrefixes: ["second/"], timeoutSeconds: 7)
  try await client.updateRoutingConfiguration(configData(1, [route]))
  #expect(try await client.respond("choose model").model == "second/b:free")
  #expect(fixture.requests.allSatisfy { $0.timeoutInterval == 7 })
  let updated = AIEndpoint(
    id: "catalog", endpoint: endpoint, modelsURL: catalog,
    preferredModelPrefixes: ["first/"], timeoutSeconds: 9)
  try await client.updateRoutingConfiguration(configData(2, [updated]))
  #expect(try await client.respond("new selection").model == "first/a:free")
  #expect(fixture.requests.filter { $0.url?.path == "/models" }.count == 2)
}

@Test(.timeLimit(.minutes(1)), arguments: ["clear", "push", "replace"])
func supersededConfigurationLoadsAreCancelled(action: String) async throws {
  let started = AsyncStream<Void>.makeStream()
  let cancelled = AsyncStream<Void>.makeStream()
  let client = Lino()
  try await client.updateRoutingConfiguration(configData(1, []))
  let pending = Task {
    try await client.setRoutingConfigurationSource(
      .loader {
        started.continuation.yield()
        do { try await Task.sleep(for: .seconds(30)) } catch {
          cancelled.continuation.yield()
          throw error
        }
        return try configData(2, [])
      })
  }
  defer { pending.cancel() }
  try await withinConfigurationDeadline {
    var signals = started.stream.makeAsyncIterator()
    try #require(await signals.next() != nil)
  }
  switch action {
  case "clear": await client.clearRoutingConfigurationSource()
  case "push": try await client.updateRoutingConfiguration(configData(3, []))
  default:
    try await client.setRoutingConfigurationSource(.loader { try configData(3, []) })
  }
  try await withinConfigurationDeadline {
    var signals = cancelled.stream.makeAsyncIterator()
    try #require(await signals.next() != nil)
  }
  await #expect(throws: AIRoutingConfigurationError.superseded) { try await pending.value }
  let status = await client.routingConfigurationStatus()
  #expect(status.revision == (action == "clear" ? 1 : 3))
  #expect(!status.isRefreshing && status.lastError == nil)
}

@Test(.timeLimit(.minutes(1))) func releasingRouterCancelsItsScheduledRefresh() async throws {
  let started = AsyncStream<Void>.makeStream()
  let cancelled = AsyncStream<Void>.makeStream()
  let loads = ConfigurationLoads()
  let clock = RoutingClock()
  let fixture = AnonymousFixture(routingReply)
  defer { fixture.close() }
  var router: AutomaticAIRouter? = AutomaticAIRouter(
    session: fixture.session, apple: forbiddenApple, now: clock.now)
  try await router?.setSource(
    .loader {
      if await loads.next() > 1 {
        started.continuation.yield()
        do { try await Task.sleep(for: .seconds(30)) } catch {
          cancelled.continuation.yield()
          throw error
        }
      }
      return try configData(1, [testRoute()])
    }, refreshInterval: 60)
  clock.advance(61)
  let reply = try await router?.respond([ConversationMessage(role: .user, content: "first")])
  #expect(reply?.routingRevision == 1)
  try await withinConfigurationDeadline {
    var signals = started.stream.makeAsyncIterator()
    try #require(await signals.next() != nil)
  }
  router = nil
  try await withinConfigurationDeadline {
    var signals = cancelled.stream.makeAsyncIterator()
    try #require(await signals.next() != nil)
  }
}

@Test func exampleRoutingDocumentMatchesTheExecutableContract() throws {
  let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()
  let configuration = try AIRoutingConfiguration.decode(
    Data(contentsOf: root.appendingPathComponent("Configuration/anonymous-routing-v1.json")))
  #expect(configuration.version == 1)
  #expect(configuration.appleOnDevice)
  #expect(configuration.routes.first?.modelsURL?.host == "ai-gateway.kilo.ai")
}

@Test func configurationServerRetryAfterPreventsPrematureRefetch() async throws {
  let clock = RoutingClock()
  let document = ConfigurationDocument(try configData(1, [testRoute()]))
  let fixture = AnonymousFixture { request in
    if request.url?.host == "config.fixture.invalid" { return document.reply() }
    return try routingReply(request)
  }
  defer { fixture.close() }
  let client = Lino(session: fixture.session, apple: forbiddenApple, now: clock.now)
  try await client.setRoutingConfigurationSource(
    .https(#require(URL(string: "https://config.fixture.invalid/routes.json"))), refreshInterval: 60
  )
  document.replace(Data(), status: 429, headers: ["Retry-After": "600"])
  clock.advance(61)
  _ = try await client.respond("trigger refresh")
  try await waitForConfigurationRefresh(client)
  let reply = try await client.respond("keep known routes")
  #expect(reply.routingConfigurationError == .httpStatus(429))
  #expect(
    await client.routingConfigurationStatus().nextRefreshAt == clock.now().addingTimeInterval(600))
  clock.advance(301)
  _ = try await client.respond("do not retry config early")
  #expect(fixture.requests.filter { $0.url?.host == "config.fixture.invalid" }.count == 2)
}

@Test(
  .enabled(if: ProcessInfo.processInfo.environment["LINO_LIVE_ROUTING_CONFIG"] == "1"),
  .timeLimit(.minutes(1)))
func liveConfiguredJSONSelectsAnonymousInference() async throws {
  let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()
  let sample = try AIRoutingConfiguration.decode(
    Data(contentsOf: root.appendingPathComponent("Configuration/anonymous-routing-v1.json")))
  let data = try configData(sample.revision, sample.routes)
  let client = Lino()
  try await client.setRoutingConfigurationSource(.loader { data })
  let reply = try await client.respond("AXIENT_ROUTING_OK만 답해 줘.")
  #expect(reply.text.contains("AXIENT_ROUTING_OK"))
  #expect(reply.routeID == "kilo")
  #expect(reply.routingRevision == sample.revision)
  #expect(reply.routingConfigurationError == nil)
  print(
    "LIVE routing JSON: configured endpoint and catalog produced anonymous inference; route=\(reply.routeID ?? "unknown"), model=\(reply.model)"
  )
}

private func testRoute(
  _ id: String = "primary", host: String = "provider.fixture.invalid",
  model: String = "test-model", enabled: Bool? = nil
) throws -> AIEndpoint {
  AIEndpoint(
    id: id, endpoint: try #require(URL(string: "https://\(host)/v1/chat/completions")),
    model: model, enabled: enabled)
}

private func configData(_ revision: Int, _ routes: [AIEndpoint], apple: Bool = false) throws -> Data
{
  try JSONEncoder().encode(
    AIRoutingConfiguration(revision: revision, appleOnDevice: apple, routes: routes))
}

private func forbiddenApple(_ messages: [ConversationMessage]) async throws -> AIReply {
  throw MobileAIError.invalidConfiguration
}

private func routingReply(_ request: URLRequest) throws -> WireReply {
  struct Body: Decodable { let model: String; let messages: [ConversationMessage] }
  let body = try JSONDecoder().decode(Body.self, from: requestData(request))
  return .reply("history-\(body.messages.count)", model: body.model)
}

private final class ConfigurationDocument: @unchecked Sendable {
  private let lock = NSLock()
  private var data: Data
  private var status = 200
  private var headers: [String: String] = [:]
  init(_ data: Data) { self.data = data }
  func replace(_ data: Data, status: Int = 200, headers: [String: String] = [:]) {
    lock.withLock {
      self.data = data; self.status = status; self.headers = headers
    }
  }
  func reply() -> WireReply {
    lock.withLock {
      WireReply(status: status, headers: headers, body: String(decoding: data, as: UTF8.self))
    }
  }
}

private actor ConfigurationLoads {
  private(set) var count = 0
  func next() -> Int { count += 1; return count }
}

private enum ConfigurationDeadline: Error { case expired }

private func withinConfigurationDeadline<Value: Sendable>(
  _ operation: @escaping @Sendable () async throws -> Value
) async throws -> Value {
  try await withThrowingTaskGroup(of: Value.self) { group in
    group.addTask(operation: operation)
    group.addTask {
      try await Task.sleep(for: .seconds(3))
      throw ConfigurationDeadline.expired
    }
    defer { group.cancelAll() }
    guard let result = try await group.next() else { throw ConfigurationDeadline.expired }
    return result
  }
}

private func waitForConfigurationRefresh(_ client: Lino) async throws {
  try await withinConfigurationDeadline {
    while await client.routingConfigurationStatus().isRefreshing {
      try await Task.sleep(for: .milliseconds(10))
    }
  }
}
