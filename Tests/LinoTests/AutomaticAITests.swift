import Foundation
import Testing

@testable import Lino

@Test func automaticUsesAppleBeforeContactingAnyCloud() async throws {
  let fixture = AnonymousFixture { _ in throw MobileAIError.invalidConfiguration }
  defer { fixture.close() }
  let client = Lino(
    session: fixture.session, apple: { _ in AIReply(text: "local", model: "apple") })
  let reply = try await client.respond("hello")
  #expect(reply.text == "local")
  #expect(reply.provider == .appleOnDevice)
  #expect(reply.previousFailures.isEmpty)
  #expect(fixture.requests.isEmpty)
}

@Test func automaticPreservesConversationAndSkipsRateLimitedProviders() async throws {
  let clock = RoutingClock()
  let apple = AppleFixture()
  let fixture = AnonymousFixture { request in
    if request.url?.path.hasSuffix("models") == true { return .catalog() }
    if request.url?.host == "ai-gateway.kilo.ai" {
      return WireReply(
        status: 429, headers: ["Retry-After": "90", "x-request-id": "limited-fixture"],
        body: #"{"error":{"code":429}}"#)
    }
    return .reply("continued", model: "ovh-fixture")
  }
  defer { fixture.close() }
  let client = Lino(
    session: fixture.session,
    apple: { messages in
      let call = await apple.next()
      if call == 1 { return AIReply(text: "first reply", model: "apple") }
      throw RouteFailure(.rateLimited, retryAt: clock.now().addingTimeInterval(300))
    }, now: clock.now)
  let conversation = AIConversation(client: client)
  _ = try await conversation.send("first question")
  let second = try await conversation.send("second question")
  #expect(second.provider == .ovhCloud)
  #expect(second.previousFailures.map(\.provider) == [.appleOnDevice, .kilo])
  #expect(second.previousFailures.last?.requestID == "limited-fixture")
  #expect(second.previousFailures.last?.retryAt == clock.now().addingTimeInterval(90))
  _ = try await conversation.send("third question")
  #expect(await apple.count == 2)
  let requests = fixture.requests
  #expect(requests.filter { $0.url?.host == "ai-gateway.kilo.ai" }.count == 2)
  let posts = requests.filter { $0.httpMethod == "POST" }
  #expect(posts.count == 3)
  for request in requests {
    #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
    #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
  }
  let secondTurn = try requestMessages(posts[0])
  #expect(secondTurn.map(\.content) == ["first question", "first reply", "second question"])
  #expect(try requestMessages(posts[1]) == secondTurn)
  #expect(try requestMessages(posts[2]).count == 5)
  #expect(await conversation.messages.count == 6)
}

@Test func exhaustedProvidersWaitForCooldownAndCanRecover() async throws {
  let clock = RoutingClock()
  let initial = clock.now()
  let apple = AppleFixture()
  let fixture = AnonymousFixture { request in
    if clock.now() == initial {
      return WireReply(
        status: 503, headers: ["Retry-After": "120"], body: #"{"error":{"code":"unavailable"}}"#)
    }
    if request.url?.path.hasSuffix("models") == true { return .catalog() }
    return .reply("recovered", model: "liquid/fixture:free")
  }
  defer { fixture.close() }
  let client = Lino(
    session: fixture.session,
    apple: { _ in
      _ = await apple.next()
      throw RouteFailure(.unavailable)
    }, now: clock.now)
  for _ in 0..<2 {
    do {
      _ = try await client.respond("hello")
      Issue.record("Exhausted routes must not return success")
    } catch AutomaticAIError.exhausted(let failures) {
      #expect(failures.count == 3)
      #expect(failures[2].retryAt == initial.addingTimeInterval(120))
    }
  }
  #expect(fixture.requests.count == 2)
  #expect(await apple.count == 1)
  clock.advance(121)
  let reply = try await client.respond("hello")
  #expect(reply.provider == .kilo)
  #expect(reply.text == "recovered")
  #expect(await apple.count == 2)
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
func concurrentCompletionCannotEraseAnotherRequestsCooldown(contextFailure: Bool) async throws {
  let clock = RoutingClock()
  let started = AsyncStream<Void>.makeStream()
  let released = AsyncStream<Void>.makeStream()
  let calls = AppleFixture()
  let fixture = AnonymousFixture { request in
    if request.url?.path.hasSuffix("models") == true { return .catalog() }
    return .reply("cloud", model: "liquid/fixture:free")
  }
  defer { fixture.close() }
  let client = Lino(
    session: fixture.session,
    apple: { messages in
      _ = await calls.next()
      if messages.last?.content == "inflight" {
        started.continuation.yield()
        var signals = released.stream.makeAsyncIterator()
        _ = await signals.next()
        if contextFailure { throw RouteFailure(.contextLimit) }
        return AIReply(text: "local", model: "apple")
      }
      throw RouteFailure(.rateLimited, retryAt: clock.now().addingTimeInterval(300))
    }, now: clock.now)
  let pending = Task { try await client.respond("inflight") }
  defer { pending.cancel(); released.continuation.finish() }
  var signals = started.stream.makeAsyncIterator()
  try #require(await signals.next() != nil)
  _ = try await client.respond("limited")
  released.continuation.yield()
  _ = try await pending.value
  #expect(try await client.respond("after").provider == .kilo)
  #expect(await calls.count == 2)
}

@Test func automaticNeverSelectsPaidOrRestrictedTrialModels() async throws {
  let fixture = AnonymousFixture { request in
    if request.url?.path.hasSuffix("models") == true {
      return WireReply(
        body:
          #"{"data":[{"id":"vendor/paid","pricing":{"prompt":"1","completion":"1"}},{"id":"nvidia/trial:free","pricing":{"prompt":"0","completion":"0"}}]}"#
      )
    }
    guard request.url?.host != "ai-gateway.kilo.ai" else {
      throw MobileAIError.invalidConfiguration
    }
    return .reply("anonymous", model: "ovh-fixture")
  }
  defer { fixture.close() }
  let client = Lino(session: fixture.session, apple: unavailableApple)
  #expect(try await client.respond("hello").provider == .ovhCloud)
  #expect(fixture.requests.filter { $0.httpMethod == "POST" }.count == 1)
}

@Test func appleRefusalStopsWithoutCloudDispatch() async throws {
  let fixture = AnonymousFixture { _ in throw MobileAIError.invalidConfiguration }
  defer { fixture.close() }
  let client = Lino(
    session: fixture.session,
    apple: { _ in
      throw AutomaticAIError.refused(provider: .appleOnDevice, code: "policy")
    })
  await #expect(throws: AutomaticAIError.refused(provider: .appleOnDevice, code: "policy")) {
    try await client.respond("synthetic input")
  }
  #expect(fixture.requests.isEmpty)
}

@Test(arguments: [
  #"{"error":{"code":"content_policy_violation"}}"#,
  #"{"choices":[{"finish_reason":"content_filter"}]}"#,
  #"{"choices":[{"message":{"refusal":"refused"}}]}"#,
]) func cloudRefusalStopsWithoutTryingAnotherProvider(body: String) async throws {
  let fixture = AnonymousFixture { request in
    if request.url?.path.hasSuffix("models") == true { return .catalog() }
    return WireReply(body: body)
  }
  defer { fixture.close() }
  let client = Lino(session: fixture.session, apple: unavailableApple)
  await #expect(
    throws: AutomaticAIError.refused(
      provider: .kilo,
      code: body.contains("content_policy")
        ? "content_policy_violation" : "content_filter")
  ) {
    try await client.respond("synthetic input")
  }
  #expect(fixture.requests.allSatisfy { $0.url?.host == "ai-gateway.kilo.ai" })
}

@Test func partialCloudOutputIsNotCommittedBeforeFailover() async throws {
  let fixture = AnonymousFixture { request in
    if request.url?.path.hasSuffix("models") == true { return .catalog() }
    if request.url?.host == "ai-gateway.kilo.ai" {
      return .reply("discard partial", model: "liquid/fixture:free", finish: "length")
    }
    return .reply("complete", model: "ovh-fixture")
  }
  defer { fixture.close() }
  let conversation = AIConversation(
    client: Lino(session: fixture.session, apple: unavailableApple))
  let reply = try await conversation.send("question")
  #expect(reply.text == "complete")
  #expect(reply.previousFailures.last?.code == "incomplete_chat_response")
  #expect(await conversation.messages.map(\.content) == ["question", "complete"])
}

@Test func invalidHistoryFailsBeforeAnyProviderRuns() async throws {
  let fixture = AnonymousFixture { _ in throw MobileAIError.invalidConfiguration }
  defer { fixture.close() }
  let apple = AppleFixture()
  let client = Lino(
    session: fixture.session,
    apple: { _ in
      _ = await apple.next()
      return AIReply(text: "unexpected", model: "fixture")
    })
  await #expect(throws: AutomaticAIError.invalidHistory) {
    try await client.respond(
      "hello", history: [ConversationMessage(role: .assistant, content: "orphan")])
  }
  #expect(await apple.count == 0)
  #expect(fixture.requests.isEmpty)
}

@Test(.timeLimit(.minutes(1))) func cancellationKeepsHistoryAndPreventsCloudFailover() async throws
{
  let started = AsyncStream<Void>.makeStream()
  let apple = AppleFixture()
  let fixture = AnonymousFixture { _ in throw MobileAIError.invalidConfiguration }
  defer { fixture.close() }
  let client = Lino(
    session: fixture.session,
    apple: { _ in
      if await apple.next() == 1 {
        started.continuation.yield()
        try await Task.sleep(for: .seconds(20))
      }
      return AIReply(text: "next answer", model: "apple")
    })
  let conversation = AIConversation(client: client)
  let pending = Task { try await conversation.send("cancelled question") }
  defer { pending.cancel() }
  var signals = started.stream.makeAsyncIterator()
  try #require(await signals.next() != nil)
  await #expect(throws: AutomaticAIError.conversationBusy) {
    try await conversation.send("concurrent question")
  }
  await #expect(throws: AutomaticAIError.conversationBusy) { try await conversation.reset() }
  pending.cancel()
  await #expect(throws: CancellationError.self) { try await pending.value }
  #expect(await conversation.messages.isEmpty)
  #expect(fixture.requests.isEmpty)
  _ = try await conversation.send("next question")
  #expect(await conversation.messages.map(\.content) == ["next question", "next answer"])
}

@Test(
  .enabled(if: ProcessInfo.processInfo.environment["LINO_LIVE_APPLE"] == "1"),
  .timeLimit(.minutes(1)))
func liveAppleGeneratesAndReplaysHistory() async throws {
  let client = Lino()
  try #require(client.appleAvailability == .available)
  let firstPrompt = "Remember the label AXIENT_CEDAR_47. Reply OK."
  let first = try await client.appleOnDevice(firstPrompt)
  let second = try await client.appleOnDevice(
    "What label did I ask you to remember? Reply with only that label.",
    history: [
      ConversationMessage(role: .user, content: firstPrompt),
      ConversationMessage(role: .assistant, content: first.text),
    ])
  #expect(second.provider == .appleOnDevice)
  #expect(second.text.contains("AXIENT_CEDAR_47"))
  print("LIVE Apple: on-device generation and history replay observed")
}

@Test func datedRetryAfterIsHonoredAcrossCalls() async throws {
  let clock = RoutingClock()
  let expected = try #require(ISO8601DateFormatter().date(from: "2030-01-01T00:00:00Z"))
  let fixture = AnonymousFixture { request in
    if request.url?.path.hasSuffix("models") == true { return .catalog() }
    if request.url?.host == "ai-gateway.kilo.ai" {
      return WireReply(
        status: 429, headers: ["Retry-After": "Tue, 01 Jan 2030 00:00:00 GMT"],
        body: #"{"error":{"message":"Anonymous quota exhausted"}}"#)
    }
    return .reply("continued", model: "ovh-fixture")
  }
  defer { fixture.close() }
  let client = Lino(session: fixture.session, apple: unavailableApple, now: clock.now)
  let first = try await client.respond("hello")
  #expect(first.previousFailures.last?.retryAt == expected)
  #expect(first.previousFailures.last?.message == "Anonymous quota exhausted")
  _ = try await client.respond("again")
  #expect(fixture.requests.filter { $0.url?.host == "ai-gateway.kilo.ai" }.count == 2)
}

@Test func networkTimeoutMovesToTheNextProvider() async throws {
  let fixture = AnonymousFixture { request in
    if request.url?.host == "ai-gateway.kilo.ai" { throw URLError(.timedOut) }
    return .reply("continued", model: "ovh-fixture")
  }
  defer { fixture.close() }
  let client = Lino(session: fixture.session, apple: unavailableApple)
  let reply = try await client.respond("hello")
  #expect(reply.provider == .ovhCloud)
  #expect(reply.previousFailures.last?.reason == .network)
  #expect(fixture.requests.allSatisfy { $0.timeoutInterval == 20 })
}

@Test(
  .enabled(if: ProcessInfo.processInfo.environment["LINO_LIVE_KILO"] == "1"),
  .timeLimit(.minutes(1)))
func liveKiloReplaysHistory() async throws {
  try await liveAnonymousCloudReplay(.kilo)
}

@Test(
  .enabled(if: ProcessInfo.processInfo.environment["LINO_LIVE_OVH"] == "1"),
  .timeLimit(.minutes(1)))
func liveOVHReplaysHistory() async throws {
  try await liveAnonymousCloudReplay(.ovhCloud)
}

private func liveAnonymousCloudReplay(_ provider: AutomaticAIProvider) async throws {
  let cloud = AnonymousCloud(session: ProviderHTTP.session, now: { Date() })
  let reply = try await cloud.generate(
    [
      ConversationMessage(role: .user, content: "내 여행지 암호는 AXIENT_MAPLE_73이야. 기억해 줘."),
      ConversationMessage(role: .assistant, content: "기억할게요."),
      ConversationMessage(role: .user, content: "내 여행지 암호가 뭐였지? 암호만 답해 줘."),
    ],
    route: #require(AIRoutingConfiguration.bundled.routes.first(where: { $0.provider == provider }))
  )
  #expect(reply.text.contains("AXIENT_MAPLE_73"))
  #expect(reply.responseID != nil)
  print(
    "LIVE \(provider.rawValue): anonymous inference and history replay observed; model=\(reply.model)"
  )
}

private func unavailableApple(_ messages: [ConversationMessage]) async throws -> AIReply {
  throw RouteFailure(.unavailable, code: "fixture_unavailable")
}

private actor AppleFixture {
  private(set) var count = 0
  func next() -> Int { count += 1; return count }
}

final class RoutingClock: @unchecked Sendable {
  private let lock = NSLock()
  private var date = Date(timeIntervalSince1970: 1_800_000_000)
  func now() -> Date { lock.withLock { date } }
  func advance(_ seconds: TimeInterval) { lock.withLock { date.addTimeInterval(seconds) } }
}

struct WireReply: Sendable {
  var status = 200
  var headers: [String: String] = [:]
  let body: String

  static func catalog() -> Self {
    Self(
      body:
        #"{"data":[{"id":"vendor/paid","pricing":{"prompt":"1","completion":"1"}},{"id":"liquid/fixture:free","pricing":{"prompt":"0.0","completion":"0"}}]}"#
    )
  }

  static func reply(_ text: String, model: String, finish: String = "stop") -> Self {
    let data = try! JSONSerialization.data(withJSONObject: [
      "id": "fixture-id", "model": model,
      "choices": [["finish_reason": finish, "message": ["role": "assistant", "content": text]]],
    ])
    return Self(body: String(decoding: data, as: UTF8.self))
  }
}

struct AnonymousFixture {
  let session: URLSession
  private let id: String
  private let log: RequestLog
  var requests: [URLRequest] { log.requests }

  init(_ handler: @escaping @Sendable (URLRequest) throws -> WireReply) {
    id = UUID().uuidString
    log = RequestLog()
    let log = log
    AnonymousFixtureProtocol.registry.set(id) { request in
      log.append(request)
      return try handler(request)
    }
    let config = URLSessionConfiguration.ephemeral
    config.httpAdditionalHeaders = ["X-Lino-Fixture": id]
    config.protocolClasses = [AnonymousFixtureProtocol.self]
    session = URLSession(configuration: config)
  }

  func close() {
    session.invalidateAndCancel()
    AnonymousFixtureProtocol.registry.remove(id)
  }
}

private final class RequestLog: @unchecked Sendable {
  private let lock = NSLock()
  private var values: [URLRequest] = []
  var requests: [URLRequest] { lock.withLock { values } }
  func append(_ request: URLRequest) { lock.withLock { values.append(request) } }
}

private final class FixtureRegistry: @unchecked Sendable {
  private let lock = NSLock()
  private var values: [String: @Sendable (URLRequest) throws -> WireReply] = [:]
  func set(_ id: String, handler: @escaping @Sendable (URLRequest) throws -> WireReply) {
    lock.withLock { values[id] = handler }
  }
  func remove(_ id: String) { lock.withLock { _ = values.removeValue(forKey: id) } }
  func handler(_ id: String) -> (@Sendable (URLRequest) throws -> WireReply)? {
    lock.withLock { values[id] }
  }
}

private final class AnonymousFixtureProtocol: URLProtocol, @unchecked Sendable {
  static let registry = FixtureRegistry()
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}

  override func startLoading() {
    do {
      guard let url = request.url,
        let id = request.value(forHTTPHeaderField: "X-Lino-Fixture"),
        let handler = Self.registry.handler(id)
      else { throw MobileAIError.invalidConfiguration }
      let reply = try handler(request)
      let response = try #require(
        HTTPURLResponse(
          url: url, statusCode: reply.status, httpVersion: nil,
          headerFields: reply.headers))
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
      client?.urlProtocolDidFinishLoading(self)
    } catch { client?.urlProtocol(self, didFailWithError: error) }
  }
}

func requestData(_ request: URLRequest) throws -> Data {
  var data = request.httpBody
  if data == nil, let stream = request.httpBodyStream {
    stream.open()
    defer { stream.close() }
    var bytes = Data()
    var buffer = [UInt8](repeating: 0, count: 1_024)
    while stream.hasBytesAvailable {
      let count = stream.read(&buffer, maxLength: buffer.count)
      guard count >= 0 else { throw MobileAIError.malformedResponse }
      if count == 0 { break }
      bytes.append(contentsOf: buffer.prefix(count))
    }
    data = bytes
  }
  return try #require(data)
}

func requestMessages(_ request: URLRequest) throws -> [ConversationMessage] {
  struct Body: Decodable { let messages: [ConversationMessage] }
  return try JSONDecoder().decode(Body.self, from: requestData(request)).messages
}
