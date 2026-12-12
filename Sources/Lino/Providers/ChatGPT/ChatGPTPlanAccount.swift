import Foundation

public struct ChatGPTPlanIdentity: Sendable, Equatable {
  public let name: String?
  public let email: String?
}

public actor ChatGPTPlanAccount {
  private let appName: String
  private let slot: String
  private let session: URLSession
  private let credentials: any PlanCredentialStore
  private enum Operation: Equatable {
    case idle
    case authorizing
    case replying(Task<AIReply, Error>)
    case signingOut
  }

  private var operation: Operation = .idle

  public init(appName: String, keychainService: String, accountSlot: String = "default") {
    self.init(
      appName: appName, accountSlot: accountSlot, session: ProviderHTTP.session,
      credentials: PlanKeychain(service: keychainService)
    )
  }

  init(
    appName: String, accountSlot: String = "default", session: URLSession,
    credentials: any PlanCredentialStore
  ) {
    self.appName = appName
    self.slot = "chatgpt-plan-account:\(accountSlot)"
    self.session = session
    self.credentials = credentials
  }

  @discardableResult
  public func signIn(
    openAuthorization: @MainActor @Sendable (URL) async throws -> Void
  ) async throws -> ChatGPTPlanIdentity {
    try beginAuthorization()
    defer { operation = .idle }
    let previous = try loadRegistration()
    let host = try credentials.hostID()
    let state = try AuthProtocol.randomValue()
    let nonce = try AuthProtocol.randomValue()
    let verifier = try AuthProtocol.randomValue()
    let listener = try LoopbackCallback(state: state)
    defer { listener.close() }
    let redirect = try await listener.redirectURI()
    let url = try AuthProtocol.authorizeURL(
      appName: appName, hostID: host, clientID: previous?.clientID,
      state: state, nonce: nonce, verifier: verifier, redirect: redirect
    )
    try Task.checkCancellation()
    try await openAuthorization(url)
    let callback = try AuthProtocol.callback(
      try await listener.callback(), expectedState: state, existingClientID: previous?.clientID
    )
    let result: TokenResponse
    do {
      result = try await exchange([
        ("grant_type", "authorization_code"), ("client_id", callback.clientID),
        ("code", callback.code), ("code_verifier", verifier),
        ("redirect_uri", redirect.absoluteString), ("resource", AuthProtocol.resource),
      ])
    } catch AuthExchangeError.signInRequired {
      throw MobileAIError.signInRequired
    }
    guard let idToken = result.idToken else { throw MobileAIError.invalidIdentity }
    let metadata = try await OpenIDMetadata.load(using: session)
    let identity = try await metadata.verify(
      idToken: idToken, audience: callback.clientID, nonce: nonce, using: session
    )
    if let previous, previous.subject != identity.sub { throw MobileAIError.accountMismatch }
    let tokens = try result.validated()
    try Task.checkCancellation()
    try save(
      Registration(
        clientID: callback.clientID, subject: identity.sub, name: identity.name,
        email: identity.email, tokens: tokens
      ))
    return ChatGPTPlanIdentity(name: identity.name, email: identity.email)
  }

  public func signedInAccount() throws -> ChatGPTPlanIdentity? {
    guard let registration = try loadRegistration(), registration.tokens != nil else { return nil }
    return ChatGPTPlanIdentity(name: registration.name, email: registration.email)
  }

  public func signOut() async throws {
    try checkRequest()
    let reply: Task<AIReply, Error>?
    switch operation {
    case .idle: reply = nil
    case .replying(let task): reply = task
    case .authorizing, .signingOut: throw MobileAIError.signInBusy
    }
    operation = .signingOut
    defer { operation = .idle }
    reply?.cancel()
    do {
      try await clearAndRevokeTokens()
    } catch {
      _ = await reply?.result
      throw error
    }
    _ = await reply?.result
  }

  private func clearAndRevokeTokens() async throws {
    guard var registration = try loadRegistration(), let tokens = registration.tokens else {
      return
    }
    // Clear local access before waiting on the network. Keep the registration for the next sign-in.
    registration.tokens = nil
    try save(registration)
    do {
      let metadata = try await OpenIDMetadata.load(using: session)
      let request = AuthProtocol.formRequest(
        metadata.revocationURL,
        [
          ("token", tokens.refreshToken), ("token_type_hint", "refresh_token"),
          ("client_id", registration.clientID),
        ])
      let (_, response) = try await session.data(for: request)
      try ProviderHTTP.check(response)
    } catch {
      throw MobileAIError.revocationUnconfirmed
    }
  }

  func requestReply(_ generate: @escaping @Sendable (String) async throws -> AIReply) async throws
    -> AIReply
  {
    try beginAuthorization()
    let token: String
    do {
      token = try await accessToken()
      try Task.checkCancellation()
    } catch {
      operation = .idle
      throw error
    }
    let task = Task {
      try Task.checkCancellation()
      return try await generate(token)
    }
    operation = .replying(task)
    defer {
      if operation == .replying(task) { operation = .idle }
    }
    return try await withTaskCancellationHandler {
      let result = try await task.value
      try Task.checkCancellation()
      guard operation == .replying(task), !task.isCancelled else { throw CancellationError() }
      return result
    } onCancel: {
      task.cancel()
    }
  }

  private func accessToken() async throws -> String {
    guard var registration = try loadRegistration(), let tokens = registration.tokens else {
      throw MobileAIError.signInRequired
    }
    if tokens.expiresAt.timeIntervalSinceNow > 60 { return tokens.accessToken }
    do {
      let result = try await exchange([
        ("grant_type", "refresh_token"), ("client_id", registration.clientID),
        ("refresh_token", tokens.refreshToken), ("resource", AuthProtocol.resource),
      ])
      let replacement = try result.validated(previous: tokens)
      registration.tokens = replacement
      // Once a refresh may have rotated the credential, persist it before honoring cancellation.
      try save(registration)
      try Task.checkCancellation()
      return replacement.accessToken
    } catch AuthExchangeError.signInRequired {
      registration.tokens = nil
      try save(registration)
      throw MobileAIError.signInRequired
    }
  }

  private func exchange(_ fields: [(String, String)]) async throws -> TokenResponse {
    let request = AuthProtocol.formRequest(AuthProtocol.tokenEndpoint, fields)
    let (data, response) = try await session.data(for: request)
    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode),
      let code = ProviderErrorEnvelope(data)?.error?.code
    {
      let refreshing = fields.contains { $0 == ("grant_type", "refresh_token") }
      let terminalCodes: Set<String> = [
        "invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired",
        "refresh_token_invalidated", "refresh_token_reused",
      ]
      if code == "invalid_grant" || (refreshing && terminalCodes.contains(code)) {
        throw AuthExchangeError.signInRequired
      }
    }
    try ProviderHTTP.check(response, data: data)
    return try JSONDecoder().decode(TokenResponse.self, from: data)
  }

  private func beginAuthorization() throws {
    try checkRequest()
    guard operation == .idle else { throw MobileAIError.signInBusy }
    operation = .authorizing
  }

  private func checkRequest() throws {
    guard !appName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw MobileAIError.invalidConfiguration
    }
    try Task.checkCancellation()
  }

  private func loadRegistration() throws -> Registration? {
    guard let data = try credentials.read(slot) else { return nil }
    return try JSONDecoder().decode(Registration.self, from: data)
  }

  private func save(_ registration: Registration) throws {
    try credentials.write(JSONEncoder().encode(registration), for: slot)
  }
}

private struct Registration: Codable {
  let clientID: String
  let subject: String
  let name: String?
  let email: String?
  var tokens: PlanTokens?
}

private struct PlanTokens: Codable {
  let accessToken: String
  let refreshToken: String
  let scopes: Set<String>
  let expiresAt: Date
}

private struct TokenResponse: Decodable {
  let accessToken: String
  let refreshToken: String?
  let tokenType: String
  let expiresIn: Int
  let idToken: String?
  let scope: String?

  enum CodingKeys: String, CodingKey {
    case accessToken = "access_token", refreshToken = "refresh_token", tokenType = "token_type"
    case expiresIn = "expires_in", idToken = "id_token", scope
  }

  func validated(previous: PlanTokens? = nil) throws -> PlanTokens {
    let scopes =
      self.scope.map { Set($0.split(whereSeparator: \.isWhitespace).map(String.init)) }
      ?? previous?.scopes ?? []
    guard AuthProtocol.planScopes.isSubset(of: scopes) else { throw MobileAIError.accessDenied }
    guard tokenType.lowercased() == "bearer", ProviderHTTP.isVisibleASCII(accessToken),
      let refresh = refreshToken ?? previous?.refreshToken, ProviderHTTP.isVisibleASCII(refresh),
      expiresIn > 0
    else { throw MobileAIError.invalidCredential }
    return PlanTokens(
      accessToken: accessToken, refreshToken: refresh, scopes: scopes,
      expiresAt: Date().addingTimeInterval(TimeInterval(expiresIn))
    )
  }
}

private enum AuthExchangeError: Error { case signInRequired }
