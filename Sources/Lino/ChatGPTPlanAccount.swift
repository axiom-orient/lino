import CryptoKit
import Foundation
import Security

public struct ChatGPTPlanIdentity: Sendable, Equatable {
  public let name: String?
  public let email: String?
}

public actor ChatGPTPlanAccount {
  private let appName: String
  private let slot: String
  private let session: URLSession
  private let credentials: any PlanCredentialStore
  private var busy = false
  private var activeReply: Task<AIReply, Error>?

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
    try beginOperation()
    defer { busy = false }
    let previous = try loadRegistration()
    let host = try hostID()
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
    try beginOperation(allowActiveReply: true)
    defer { busy = false }
    activeReply?.cancel()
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
    try beginOperation()
    let token: String
    do {
      token = try await accessToken()
      try Task.checkCancellation()
    } catch {
      busy = false
      throw error
    }
    let task = Task { try await generate(token) }
    activeReply = task
    busy = false
    defer { activeReply = nil }
    return try await withTaskCancellationHandler {
      let result = try await task.value
      try Task.checkCancellation()
      guard !task.isCancelled else { throw CancellationError() }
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

  private func beginOperation(allowActiveReply: Bool = false) throws {
    guard !appName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw MobileAIError.invalidConfiguration
    }
    try Task.checkCancellation()
    guard !busy, allowActiveReply || activeReply == nil else { throw MobileAIError.signInBusy }
    busy = true
  }

  private func loadRegistration() throws -> Registration? {
    guard let data = try credentials.read(slot) else { return nil }
    return try JSONDecoder().decode(Registration.self, from: data)
  }

  private func save(_ registration: Registration) throws {
    try credentials.write(JSONEncoder().encode(registration), for: slot)
  }

  private func hostID() throws -> String {
    let key = "chatgpt-plan-host"
    if let data = try credentials.read(key), let id = String(data: data, encoding: .utf8) {
      return id
    }
    let id = "urn:uuid:\(UUID().uuidString.lowercased())"
    do {
      try credentials.insert(Data(id.utf8), for: key)
    } catch MobileAIError.keychainFailure(errSecDuplicateItem) {
      guard let data = try credentials.read(key), let existing = String(data: data, encoding: .utf8)
      else {
        throw MobileAIError.keychainFailure(errSecDuplicateItem)
      }
      return existing
    }
    return id
  }
}

protocol PlanCredentialStore: Sendable {
  func read(_ key: String) throws -> Data?
  func insert(_ data: Data, for key: String) throws
  func write(_ data: Data, for key: String) throws
}

private struct PlanKeychain: PlanCredentialStore {
  let service: String

  private func keychainQuery(_ key: String) throws -> [CFString: Any] {
    guard !service.isEmpty else { throw MobileAIError.invalidConfiguration }
    return [
      kSecClass: kSecClassGenericPassword, kSecAttrService: service,
      kSecAttrAccount: key, kSecUseDataProtectionKeychain: true,
    ]
  }

  func read(_ key: String) throws -> Data? {
    var query = try keychainQuery(key)
    query[kSecReturnData] = true
    query[kSecMatchLimit] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let data = result as? Data else {
      throw MobileAIError.keychainFailure(status)
    }
    return data
  }

  func insert(_ data: Data, for key: String) throws {
    var query = try keychainQuery(key)
    query[kSecValueData] = data
    query[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    let status = SecItemAdd(query as CFDictionary, nil)
    guard status == errSecSuccess else { throw MobileAIError.keychainFailure(status) }
  }

  func write(_ data: Data, for key: String) throws {
    let query = try keychainQuery(key)
    let status = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
    if status == errSecItemNotFound {
      try insert(data, for: key)
    } else if status != errSecSuccess {
      throw MobileAIError.keychainFailure(status)
    }
  }
}

enum AuthProtocol {
  static let issuer = "https://auth.openai.com"
  static let resource = "https://api.openai.com/v1"
  static let tokenEndpoint = ProviderHTTP.fixedURL("\(issuer)/api/accounts/oauth/token")
  static let planScopes: Set<String> = [
    "chatgpt.tokens.use.direct", "resource.invoke", "offline_access",
  ]

  static func randomValue() throws -> String {
    var bytes = [UInt8](repeating: 0, count: 32)
    let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
    guard status == errSecSuccess else { throw MobileAIError.invalidConfiguration }
    return base64URL(Data(bytes))
  }

  static func pkceChallenge(for verifier: String) -> String {
    base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
  }

  static func authorizeURL(
    appName: String, hostID: String, clientID: String?,
    state: String, nonce: String, verifier: String, redirect: URL
  ) throws -> URL {
    var fields = [
      ("client_id", clientID ?? "dynamic_agent_client"),
      ("ext_agent_host_id", hostID),
      ("response_type", "code"), ("redirect_uri", redirect.absoluteString),
      ("resource", resource),
      ("scope", "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"),
      ("state", state), ("nonce", nonce), ("code_challenge_method", "S256"),
      ("code_challenge", pkceChallenge(for: verifier)),
    ]
    if clientID == nil { fields.append(("agent_name_hint", appName)) }
    guard var url = URLComponents(string: "\(issuer)/api/accounts/authorize") else {
      throw MobileAIError.invalidConfiguration
    }
    url.percentEncodedQuery = encoded(fields)
    guard let result = url.url else { throw MobileAIError.invalidConfiguration }
    return result
  }

  static func callback(
    _ url: URL, expectedState: String, existingClientID: String?
  ) throws -> (code: String, clientID: String) {
    guard url.scheme == "http", url.host == "127.0.0.1", url.path == "/auth/callback",
      let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
    else {
      throw MobileAIError.invalidCallback
    }
    var values: [String: String] = [:]
    for item in items {
      guard let value = item.value, values.updateValue(value, forKey: item.name) == nil else {
        throw MobileAIError.invalidCallback
      }
    }
    guard values["state"] == expectedState else { throw MobileAIError.invalidCallback }
    if values["error"] == "access_denied" { throw MobileAIError.accessDenied }
    guard values["error"] == nil, let code = values["code"], ProviderHTTP.isCredential(code),
      let clientID = values["client_id"] ?? existingClientID, clientID != "dynamic_agent_client",
      ProviderHTTP.isCredential(clientID),
      existingClientID == nil || existingClientID == clientID
    else {
      throw MobileAIError.invalidCallback
    }
    return (code, clientID)
  }

  static func formRequest(_ url: URL, _ fields: [(String, String)]) -> URLRequest {
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    request.httpBody = Data(encoded(fields).utf8)
    return request
  }

  private static func encoded(_ fields: [(String, String)]) -> String {
    let allowed = CharacterSet(
      charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    return fields.map { key, value in
      guard let encoded = value.addingPercentEncoding(withAllowedCharacters: allowed) else {
        preconditionFailure("Unable to encode OAuth form field")
      }
      return "\(key)=\(encoded)"
    }
    .joined(separator: "&")
  }

  private static func base64URL(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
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
    guard tokenType.lowercased() == "bearer", ProviderHTTP.isCredential(accessToken),
      let refresh = refreshToken ?? previous?.refreshToken, ProviderHTTP.isCredential(refresh),
      expiresIn > 0
    else { throw MobileAIError.invalidCredential }
    return PlanTokens(
      accessToken: accessToken, refreshToken: refresh, scopes: scopes,
      expiresAt: Date().addingTimeInterval(TimeInterval(expiresIn))
    )
  }
}

private enum AuthExchangeError: Error { case signInRequired }
