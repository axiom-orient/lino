import Foundation
import Security
import Testing

@testable import Lino

@Test func chatGPTAuthorizationKeepsPKCEAndPublicResource() throws {
  let redirect = try #require(URL(string: "http://127.0.0.1:41555/auth/callback"))
  let url = try AuthProtocol.authorizeURL(
    appName: "Sample App", hostID: "urn:uuid:example", clientID: nil, state: "state",
    nonce: "nonce",
    verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk", redirect: redirect
  )
  let items = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
  let fields = Dictionary(
    uniqueKeysWithValues: items.compactMap { item in
      item.value.map { (item.name, $0) }
    })
  #expect(url.host == "auth.openai.com")
  #expect(fields["client_id"] == "dynamic_agent_client")
  #expect(fields["agent_name_hint"] == "Sample App")
  #expect(fields["redirect_uri"] == redirect.absoluteString)
  #expect(fields["resource"] == "https://api.openai.com/v1")
  #expect(fields["code_challenge"] == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
  #expect(fields["nonce"] == "nonce")
}

@Test func callbacksCannotChangeARegistrationOrReplayState() throws {
  let base = "http://127.0.0.1:12701/auth/callback"
  let registered = try AuthProtocol.callback(
    try #require(URL(string: base + "?state=right&code=grant&client_id=oaiapp_member")),
    expectedState: "right", existingClientID: nil
  )
  #expect(registered.clientID == "oaiapp_member")
  let returning = try AuthProtocol.callback(
    try #require(URL(string: base + "?state=right&code=grant")),
    expectedState: "right", existingClientID: "oaiapp_member"
  )
  #expect(returning.code == "grant")
  for query in [
    "?state=wrong&code=x",
    "?state=right&state=right&code=x",
    "?state=right&code=x&client_id=oaiapp_someone_else",
  ] {
    let url = try #require(URL(string: base + query))
    #expect(throws: MobileAIError.invalidCallback) {
      try AuthProtocol.callback(url, expectedState: "right", existingClientID: "oaiapp_member")
    }
  }
}

@Test func loopbackListenerDiscardsWrongStateBeforeAcceptedCallback() async throws {
  let callback = try LoopbackCallback(state: "this-attempt")
  defer { callback.close() }
  let redirect = try await callback.redirectURI()
  #expect(redirect.host == "127.0.0.1")
  #expect((redirect.port ?? 0) > 0)
  let wrong = try #require(URL(string: redirect.absoluteString + "?state=bad&code=ignored"))
  let (_, rejected) = try await URLSession.shared.data(from: wrong)
  #expect((rejected as? HTTPURLResponse)?.statusCode == 400)
  let valid = try #require(
    URL(string: redirect.absoluteString + "?state=this-attempt&code=synthetic"))
  let (_, accepted) = try await URLSession.shared.data(from: valid)
  #expect((accepted as? HTTPURLResponse)?.statusCode == 200)
  #expect(try await callback.callback() == valid)
}

@Test func responseIsTakenOnlyFromACompletedStream() throws {
  let data = """
    :keep-alive
    data: {"type":"response.output_text.delta","delta":"partial"}

    event: response.completed
    data: {"type":"response.completed",
    data: "response":{"model":"plan-model","status":"completed","output":[{"type":"reasoning"},{"type":"message","role":"assistant","content":[{"type":"output_text","text":"완료"}]}]}}


    """.replacingOccurrences(of: "\n", with: "\r\n")
  var parser = ResponseStream()
  var output: [AIReply] = []
  for byte in data.utf8 {
    if let reply = try parser.receive(byte) { output.append(reply) }
  }
  #expect(output == [AIReply(text: "완료", model: "plan-model")])
}

@Test(.timeLimit(.minutes(1))) func openRouterDenialIsBoundToItsSessionPath() async throws {
  let state = try AuthProtocol.randomValue()
  let listener = try LoopbackCallback(state: state, allowsStatelessDenial: true)
  defer { listener.close() }
  let redirect = try await listener.redirectURI()
  #expect(redirect.path == "/auth/callback/\(state)")
  for suffix in [
    "?code=missing-state", "?state=wrong&error=access_denied",
    "?error=access_denied&code=unexpected", "?error=access_denied&error=access_denied",
  ] {
    let invalid = try #require(URL(string: redirect.absoluteString + suffix))
    let (_, response) = try await URLSession.shared.data(from: invalid)
    #expect((response as? HTTPURLResponse)?.statusCode == 400)
  }
  let port = try #require(redirect.port)
  let unbound = try #require(
    URL(string: "http://127.0.0.1:\(port)/auth/callback?error=access_denied"))
  let (_, rejected) = try await URLSession.shared.data(from: unbound)
  #expect((rejected as? HTTPURLResponse)?.statusCode == 400)
  let denial = try #require(URL(string: redirect.absoluteString + "?error=access_denied"))
  let (_, response) = try await URLSession.shared.data(from: denial)
  #expect((response as? HTTPURLResponse)?.statusCode == 200)
  #expect(try await listener.callback() == denial)
  #expect(throws: MobileAIError.accessDenied) {
    try OpenRouterAuthorization.exchange(callback: denial, verifier: "unused")
  }
}

@Test(.timeLimit(.minutes(1))) func openRouterDenialImmediatelyFinishesThePublicLogin() async throws
{
  await #expect(throws: MobileAIError.accessDenied) {
    try await Lino().connectOpenRouter { url in
      let items = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
      let callback = try #require(items.first { $0.name == "callback_url" }?.value)
      let denial = try #require(URL(string: callback + "?error=access_denied"))
      _ = try await URLSession.shared.data(from: denial)
    }
  }
}

@Test(.timeLimit(.minutes(1))) func cancellingLoginStopsWaitingForTheBrowser() async throws {
  let listener = try LoopbackCallback(state: "fixture")
  defer { listener.close() }
  _ = try await listener.redirectURI()
  let pending = Task { try await listener.callback() }
  pending.cancel()
  await #expect(throws: CancellationError.self) { try await pending.value }
}

@Test func truncatedGenerationDoesNotReturnPartialSuccess() throws {
  var parser = ResponseStream()
  for byte in "data: {\"type\":\"response.output_text.delta\",\"delta\":\"partial\"}\n\n".utf8 {
    #expect(try parser.receive(byte) == nil)
  }
  #expect(throws: AIServiceError.self) {
    for byte in "data: {\"type\":\"response.incomplete\"}\n\n".utf8 { _ = try parser.receive(byte) }
  }
}

@Test func openRouterRequestOnlySelectsTheFreeRoute() async throws {
  let config = URLSessionConfiguration.ephemeral
  config.protocolClasses = [OpenRouterPort.self]
  let session = URLSession(configuration: config)
  defer { session.invalidateAndCancel() }
  let answer = try await Lino(session: session).openRouterFree(
    "synthetic prompt", apiKey: "synthetic-key")
  #expect(
    answer
      == AIReply(
        text: "synthetic result", model: "vendor/free-model:free",
        responseID: "gen-fixture", totalTokens: 20, openRouterCost: 0))
}

@Test func openRouterLoginBindsTheExchangeToTheBrowserSession() throws {
  let redirect = try #require(URL(string: "http://127.0.0.1:54212/auth/callback"))
  let url = try OpenRouterAuthorization.url(
    redirect: redirect, state: "run-state", verifier: "verifier")
  #expect(url.host == "openrouter.ai" && url.path == "/auth")
  let items = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
  #expect(items.contains(URLQueryItem(name: "state", value: "run-state")))
  #expect(items.contains(URLQueryItem(name: "expiration", value: "1-hour")))
  #expect(
    items.contains(
      URLQueryItem(
        name: "code_challenge",
        value: AuthProtocol.pkceChallenge(for: "verifier"))))
  let callback = try #require(
    URL(string: redirect.absoluteString + "?state=run-state&code=single-use"))
  let exchange = try OpenRouterAuthorization.exchange(callback: callback, verifier: "verifier")
  #expect(exchange.url?.absoluteString == "https://openrouter.ai/api/v1/auth/keys")
  let body = try #require(exchange.httpBody)
  let payload = try JSONDecoder().decode([String: String].self, from: body)
  #expect(
    payload == ["code": "single-use", "code_verifier": "verifier", "code_challenge_method": "S256"])
  let duplicate = try #require(URL(string: callback.absoluteString + "&code=other"))
  #expect(throws: MobileAIError.invalidCallback) {
    try OpenRouterAuthorization.exchange(callback: duplicate, verifier: "verifier")
  }
}

@Test func paidOpenRouterRequestUsesTheExplicitModel() async throws {
  let config = URLSessionConfiguration.ephemeral
  config.protocolClasses = [OpenRouterPort.self]
  let session = URLSession(configuration: config)
  defer { session.invalidateAndCancel() }
  let answer = try await Lino(session: session).openRouter(
    "paid fixture", model: "vendor/paid-model", apiKey: "synthetic-key", maxCompletionTokens: 32
  )
  #expect(answer.model == "vendor/paid-model")
  #expect(answer.openRouterCost == Decimal(string: "0.000004"))
}

@Test func independentAgentEndpointReceivesTheCallerSelectedModelAndToken() async throws {
  let config = URLSessionConfiguration.ephemeral
  config.protocolClasses = [DirectAgentPort.self]
  let session = URLSession(configuration: config)
  defer { session.invalidateAndCancel() }
  let endpoint = try #require(URL(string: "https://agent.fixture.invalid/v1/chat/completions"))
  let answer = try await Lino(session: session).chatCompletions(
    "agent fixture", endpoint: endpoint, model: "agent-model", bearerToken: "synthetic-agent-token"
  )
  #expect(answer == AIReply(text: "agent result", model: "agent-model"))
}

@Test func agentEndpointsRejectUnencryptedRequestsBeforeDispatch() async throws {
  let endpoint = try #require(URL(string: "http://agent.fixture.invalid/v1/chat/completions"))
  await #expect(throws: MobileAIError.invalidConfiguration) {
    try await Lino().chatCompletions("fixture", endpoint: endpoint, model: "agent-model")
  }
}

@Test(arguments: [false, true])
func cancelledExplicitCallsStopBeforeDispatch(openRouter: Bool) async throws {
  let fixture = AnonymousFixture { _ in
    Issue.record("A cancelled request must not reach a provider")
    return .reply("unexpected", model: "fixture")
  }
  defer { fixture.close() }
  let client = Lino(session: fixture.session)
  let endpoint = try #require(URL(string: "https://provider.fixture.invalid/v1/chat/completions"))
  let pending = Task {
    withUnsafeCurrentTask { $0?.cancel() }
    if openRouter {
      return try await client.openRouterFree("cancelled prompt", apiKey: "fixture-key")
    }
    return try await client.chatCompletions(
      "cancelled prompt", endpoint: endpoint, model: "fixture")
  }
  await #expect(throws: CancellationError.self) { try await pending.value }
  #expect(fixture.requests.isEmpty)
}

@Test func chatGPTPlanUsesAccountCatalogAndPublicStreamingEndpoint() async throws {
  let config = URLSessionConfiguration.ephemeral
  config.protocolClasses = [ResponsesPort.self]
  let session = URLSession(configuration: config)
  defer { session.invalidateAndCancel() }
  let answer = try await Lino(session: session).chatGPTPlan(
    ConversationMessage(role: .user, content: "synthetic prompt"),
    authorizedToken: "synthetic-plan-token"
  )
  #expect(
    answer
      == AIReply(
        text: "verified terminal", model: "visible", responseID: "resp-fixture", totalTokens: 12))
}

@Test(.timeLimit(.minutes(1))) func signOutCancelsReplyBeforeItsNextRemoteRequest() async throws {
  let store = TestPlanStore()
  let data = try JSONSerialization.data(withJSONObject: [
    "clientID": "oaiapp_test", "subject": "test", "name": "Synthetic",
    "tokens": [
      "accessToken": "test-access", "refreshToken": "test-refresh", "scopes": [],
      "expiresAt": Date().timeIntervalSinceReferenceDate + 600,
    ],
  ])
  try store.insert(data, for: "chatgpt-plan-account:default")

  let config = URLSessionConfiguration.ephemeral
  config.protocolClasses = [RevocationPort.self]
  let session = URLSession(configuration: config)
  defer { session.invalidateAndCancel() }
  let account = ChatGPTPlanAccount(appName: "Synthetic", session: session, credentials: store)
  try #require(try await account.signedInAccount()?.name == "Synthetic")
  let started = AsyncStream<Void>.makeStream()
  let reply = Task {
    try await account.requestReply { _ in
      started.continuation.yield()
      try await Task.sleep(for: .seconds(20))
      return AIReply(text: "late", model: "synthetic")
    }
  }
  defer { reply.cancel() }
  var events = started.stream.makeAsyncIterator()
  try #require(await events.next() != nil)
  try await account.signOut()
  await #expect(throws: CancellationError.self) { try await reply.value }
  #expect(try await account.signedInAccount() == nil)
}

@Test(arguments: [
  "invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired",
  "refresh_token_invalidated", "refresh_token_reused",
])
func terminalRefreshFailuresClearTokensAndKeepRegistration(code: String) async throws {
  let (account, store, session) = try refreshAccount(scenario: code)
  defer { session.invalidateAndCancel() }
  for _ in 0..<2 {
    await #expect(throws: MobileAIError.signInRequired) {
      try await account.requestReply { _ in AIReply(text: "unexpected", model: "fixture") }
    }
  }
  #expect(try await account.signedInAccount() == nil)
  let saved = try #require(store.read("chatgpt-plan-account:default"))
  let registration = try #require(JSONSerialization.jsonObject(with: saved) as? [String: Any])
  #expect(registration["clientID"] as? String == "oaiapp_refresh_fixture")
  #expect(registration["subject"] as? String == "fixture-subject")
}

@Test(arguments: ["temporary", "invalid_client", "rotate"])
func refreshPreservesTemporaryFailuresAndPersistsRotatedCredentials(scenario: String) async throws {
  let (account, store, session) = try refreshAccount(scenario: scenario)
  defer { session.invalidateAndCancel() }
  if scenario == "rotate" {
    let reply = try await account.requestReply { token in AIReply(text: token, model: "fixture") }
    #expect(reply.text == "rotated-access")
    let saved = try #require(store.read("chatgpt-plan-account:default"))
    let registration = try #require(JSONSerialization.jsonObject(with: saved) as? [String: Any])
    let tokens = try #require(registration["tokens"] as? [String: Any])
    #expect(tokens["refreshToken"] as? String == "rotated-refresh")
  } else {
    do {
      _ = try await account.requestReply { _ in AIReply(text: "unexpected", model: "fixture") }
      Issue.record("A failed refresh cannot authorize generation")
    } catch let error as AIServiceError {
      #expect(error.reason == .httpStatus(scenario == "temporary" ? 503 : 400))
    }
    #expect(try await account.signedInAccount() != nil)
  }
}

private func refreshAccount(scenario: String) throws -> (
  ChatGPTPlanAccount, TestPlanStore, URLSession
) {
  let store = TestPlanStore()
  let data = try JSONSerialization.data(withJSONObject: [
    "clientID": "oaiapp_refresh_fixture", "subject": "fixture-subject", "name": "Synthetic",
    "tokens": [
      "accessToken": "expired-access", "refreshToken": scenario,
      "scopes": Array(AuthProtocol.planScopes),
      "expiresAt": Date().timeIntervalSinceReferenceDate - 60,
    ],
  ])
  try store.insert(data, for: "chatgpt-plan-account:default")
  let config = URLSessionConfiguration.ephemeral
  config.protocolClasses = [RefreshPort.self]
  let session = URLSession(configuration: config)
  return (
    ChatGPTPlanAccount(appName: "Synthetic", session: session, credentials: store), store, session
  )
}

private final class RefreshPort: URLProtocol, @unchecked Sendable {
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}

  override func startLoading() {
    guard request.url == AuthProtocol.tokenEndpoint, request.httpMethod == "POST",
      let data = try? requestData(request), let form = String(data: data, encoding: .utf8),
      let items = URLComponents(string: "https://fixture.invalid/?" + form)?.queryItems,
      items.contains(URLQueryItem(name: "client_id", value: "oaiapp_refresh_fixture")),
      items.contains(URLQueryItem(name: "grant_type", value: "refresh_token")),
      let scenario = items.first(where: { $0.name == "refresh_token" })?.value
    else {
      client?.urlProtocol(self, didFailWithError: MobileAIError.invalidConfiguration)
      return
    }
    let body: String
    let status: Int
    switch scenario {
    case "rotate":
      status = 200
      body =
        #"{"access_token":"rotated-access","refresh_token":"rotated-refresh","token_type":"Bearer","expires_in":3600}"#
    case "temporary":
      status = 503
      body = #"{"detail":"temporarily unavailable"}"#
    default:
      status = 400
      body =
        scenario == "refresh_token_reused"
        ? #"{"error":{"code":"\#(scenario)"}}"# : #"{"error":"\#(scenario)"}"#
    }
    guard
      let response = HTTPURLResponse(
        url: AuthProtocol.tokenEndpoint, statusCode: status,
        httpVersion: nil, headerFields: ["Content-Type": "application/json"])
    else {
      client?.urlProtocol(self, didFailWithError: MobileAIError.malformedResponse)
      return
    }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(body.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
}

private final class TestPlanStore: PlanCredentialStore, @unchecked Sendable {
  private let lock = NSLock()
  private var values: [String: Data] = [:]

  func read(_ key: String) -> Data? { lock.withLock { values[key] } }

  func insert(_ data: Data, for key: String) throws {
    try lock.withLock {
      guard values[key] == nil else { throw MobileAIError.keychainFailure(errSecDuplicateItem) }
      values[key] = data
    }
  }

  func write(_ data: Data, for key: String) {
    lock.withLock { values[key] = data }
  }
}

private final class RevocationPort: URLProtocol, @unchecked Sendable {
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}

  override func startLoading() {
    guard let url = request.url, url.host == "auth.openai.com" else {
      client?.urlProtocol(self, didFailWithError: MobileAIError.invalidConfiguration)
      return
    }
    let body: String
    switch (request.httpMethod, url.path) {
    case ("GET", "/.well-known/openid-configuration"):
      body =
        #"{"issuer":"https://auth.openai.com","jwks_uri":"https://auth.openai.com/keys","revocation_endpoint":"https://auth.openai.com/revoke"}"#
    case ("POST", "/revoke"):
      body = ""
    default:
      client?.urlProtocol(self, didFailWithError: MobileAIError.invalidConfiguration)
      return
    }
    guard
      let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
    else {
      client?.urlProtocol(self, didFailWithError: MobileAIError.malformedResponse)
      return
    }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(body.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
}
@Test func tokenSignatureAndIdentityAreCheckedBeforeAcceptingAccount() throws {
  let privateKey = try #require(
    SecKeyCreateRandomKey(
      [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048] as CFDictionary, nil
    ))
  let publicKey = try #require(SecKeyCopyPublicKey(privateKey))
  let data = try #require(SecKeyCopyExternalRepresentation(publicKey, nil) as Data?)
  var outer = TestDER(data)
  var values = TestDER(try outer.read(tag: 0x30))
  let modulus = Data(try values.read(tag: 0x02).drop(while: { $0 == 0 }))
  let exponent = try values.read(tag: 0x02)
  let jwks = try JSONSerialization.data(withJSONObject: [
    "keys": [
      ["kid": "test", "kty": "RSA", "alg": "RS256", "n": url64(modulus), "e": url64(exponent)]
    ]
  ])
  let header = Data(#"{"alg":"RS256","kid":"test"}"#.utf8)
  let claims = try JSONSerialization.data(withJSONObject: [
    "iss": "https://auth.openai.com", "aud": "oaiapp_test", "sub": "verified",
    "nonce": "attempt", "exp": Date().timeIntervalSince1970 + 60,
  ])
  let signingInput = url64(header) + "." + url64(claims)
  let signature = try #require(
    SecKeyCreateSignature(
      privateKey, .rsaSignatureMessagePKCS1v15SHA256, Data(signingInput.utf8) as CFData, nil
    ) as Data?)
  let metadata = OpenIDMetadata(
    issuer: "https://auth.openai.com",
    keysURL: try #require(URL(string: "https://auth.openai.com/keys")),
    revocationURL: try #require(URL(string: "https://auth.openai.com/revoke"))
  )
  let token = signingInput + "." + url64(signature)
  #expect(
    try metadata.verify(idToken: token, audience: "oaiapp_test", nonce: "attempt", jwks: jwks).sub
      == "verified")
  #expect(throws: MobileAIError.invalidIdentity) {
    try metadata.verify(idToken: token, audience: "oaiapp_test", nonce: "other", jwks: jwks)
  }
  var forged = signature
  forged[0] ^= 1
  #expect(throws: MobileAIError.invalidIdentity) {
    try metadata.verify(
      idToken: signingInput + "." + url64(forged), audience: "oaiapp_test", nonce: "attempt",
      jwks: jwks
    )
  }
}

private func url64(_ data: Data) -> String {
  data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
    .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
}

private struct TestDER {
  var remaining: [UInt8]

  init(_ bytes: Data) { remaining = Array(bytes) }

  mutating func read(tag: UInt8) throws -> Data {
    try #require(remaining.count >= 2 && remaining.removeFirst() == tag)
    let marker = Int(remaining.removeFirst())
    let length: Int
    if marker >= 128 {
      let count = marker - 128
      try #require((1...2).contains(count) && remaining.count >= count)
      length = remaining.prefix(count).reduce(0) { ($0 << 8) | Int($1) }
      remaining.removeFirst(count)
    } else {
      length = marker
    }
    try #require(remaining.count >= length)
    let value = Data(remaining.prefix(length))
    remaining.removeFirst(length)
    return value
  }
}

private final class OpenRouterPort: URLProtocol, @unchecked Sendable {
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}

  override func startLoading() {
    guard let url = request.url,
      url.absoluteString == "https://openrouter.ai/api/v1/chat/completions",
      request.httpMethod == "POST",
      request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-key",
      let body = try? requestData(request),
      let payload = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
      let model = payload["model"] as? String, payload["models"] == nil,
      (payload["usage"] as? [String: Bool])?["include"] == true,
      let messages = payload["messages"] as? [[String: String]],
      let prompt = messages.first?["content"],
      model == (prompt == "paid fixture" ? "vendor/paid-model" : "openrouter/free"),
      payload["max_completion_tokens"] as? Int == (prompt == "paid fixture" ? 32 : nil),
      let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
    else {
      client?.urlProtocol(self, didFailWithError: MobileAIError.malformedResponse)
      return
    }
    let servedModel = model == "openrouter/free" ? "vendor/free-model:free" : model
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    let cost = model == "openrouter/free" ? "0" : "0.000004"
    let reply =
      #"{"id":"gen-fixture","model":"\#(servedModel)","usage":{"total_tokens":20,"cost":\#(cost)},"choices":[{"finish_reason":"stop","message":{"content":"synthetic result"}}]}"#
    client?.urlProtocol(self, didLoad: Data(reply.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }

}

private final class DirectAgentPort: URLProtocol, @unchecked Sendable {
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}

  override func startLoading() {
    guard let url = request.url,
      url.absoluteString == "https://agent.fixture.invalid/v1/chat/completions",
      request.httpMethod == "POST",
      request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-agent-token",
      let body = try? requestData(request),
      let payload = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
      payload["model"] as? String == "agent-model",
      let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
    else {
      client?.urlProtocol(self, didFailWithError: MobileAIError.malformedResponse)
      return
    }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(
      self,
      didLoad: Data(
        #"{"model":"agent-model","choices":[{"finish_reason":"stop","message":{"content":"agent result"}}]}"#
          .utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
}

private final class ResponsesPort: URLProtocol, @unchecked Sendable {
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}

  override func startLoading() {
    guard let url = request.url, url.scheme == "https", url.host == "api.openai.com",
      request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-plan-token"
    else {
      client?.urlProtocol(self, didFailWithError: MobileAIError.malformedResponse)
      return
    }
    let content: String
    let type: String
    switch (request.httpMethod, url.path) {
    case ("GET", "/v1/models"):
      type = "application/json"
      content =
        #"{"models":[{"visibility":"hidden","slug":"hidden"},{"visibility":"list","slug":"visible"}]}"#
    case ("POST", "/v1/responses"):
      guard let body = try? requestData(request),
        let payload = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
        payload["model"] as? String == "visible", payload["store"] as? Bool == false,
        payload["stream"] as? Bool == true, payload["previous_response_id"] == nil
      else {
        client?.urlProtocol(self, didFailWithError: MobileAIError.malformedResponse)
        return
      }
      type = "text/event-stream"
      content =
        #"data: {"type":"response.completed","response":{"id":"resp-fixture","model":"visible","status":"completed","usage":{"total_tokens":12},"output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"verified terminal"}]}]}}"#
        + "\n\n"
    default:
      client?.urlProtocol(self, didFailWithError: MobileAIError.malformedResponse)
      return
    }
    guard
      let response = HTTPURLResponse(
        url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": type]
      )
    else {
      client?.urlProtocol(self, didFailWithError: MobileAIError.malformedResponse)
      return
    }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(content.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
}
