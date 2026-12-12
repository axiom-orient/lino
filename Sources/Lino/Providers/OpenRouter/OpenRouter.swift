import Foundation

public struct OpenRouterAccess: Sendable {
  fileprivate let key: String
}

enum OpenRouterAuthorization {
  static let completions = ProviderHTTP.fixedURL("https://openrouter.ai/api/v1/chat/completions")

  static func url(redirect: URL, state: String, verifier: String) throws -> URL {
    guard var components = URLComponents(string: "https://openrouter.ai/auth") else {
      throw MobileAIError.invalidConfiguration
    }
    components.queryItems = [
      URLQueryItem(name: "callback_url", value: redirect.absoluteString),
      URLQueryItem(name: "code_challenge", value: AuthProtocol.pkceChallenge(for: verifier)),
      URLQueryItem(name: "code_challenge_method", value: "S256"),
      URLQueryItem(name: "state", value: state),
      URLQueryItem(name: "expiration", value: "1-hour"),
      URLQueryItem(name: "limit", value: "0.01"),
    ]
    guard let url = components.url else { throw MobileAIError.invalidConfiguration }
    return url
  }

  static func exchange(callback: URL, verifier: String) throws -> URLRequest {
    guard let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems
    else {
      throw MobileAIError.invalidCallback
    }
    let codes = items.filter { $0.name == "code" }
    let errors = items.filter { $0.name == "error" }.map(\.value)
    if !errors.isEmpty {
      guard errors == ["access_denied"], codes.isEmpty else { throw MobileAIError.invalidCallback }
      throw MobileAIError.accessDenied
    }
    guard codes.count == 1, let code = codes.first?.value,
      ProviderHTTP.isVisibleASCII(code)
    else { throw MobileAIError.invalidCallback }
    var request = URLRequest(url: ProviderHTTP.fixedURL("https://openrouter.ai/api/v1/auth/keys"))
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONEncoder().encode([
      "code": code, "code_verifier": verifier, "code_challenge_method": "S256",
    ])
    return request
  }

  struct ExchangeResult: Decodable {
    let key: String
  }
}

extension Lino {
  public func connectOpenRouter(
    openAuthorization: @MainActor @Sendable (URL) async throws -> Void
  ) async throws -> OpenRouterAccess {
    try Task.checkCancellation()
    let state = try AuthProtocol.randomValue()
    let verifier = try AuthProtocol.randomValue()
    let listener = try LoopbackCallback(state: state, allowsStatelessDenial: true)
    defer { listener.close() }
    let redirect = try await listener.redirectURI()
    let url = try OpenRouterAuthorization.url(redirect: redirect, state: state, verifier: verifier)
    try Task.checkCancellation()
    try await openAuthorization(url)
    let callback = try await listener.callback()
    let request = try OpenRouterAuthorization.exchange(callback: callback, verifier: verifier)
    try Task.checkCancellation()
    let (data, response) = try await session.data(for: request)
    try Task.checkCancellation()
    try ProviderHTTP.check(response, data: data)
    let result = try JSONDecoder().decode(OpenRouterAuthorization.ExchangeResult.self, from: data)
    guard ProviderHTTP.isVisibleASCII(result.key) else { throw MobileAIError.invalidCredential }
    try Task.checkCancellation()
    return OpenRouterAccess(key: result.key)
  }

  public func openRouterFree(_ prompt: String, access: OpenRouterAccess) async throws -> AIReply {
    try await openRouterFree(prompt, apiKey: access.key)
  }

  public func openRouter(
    _ prompt: String, model: String, access: OpenRouterAccess, maxCompletionTokens: Int
  ) async throws -> AIReply {
    try await openRouter(
      prompt, model: model, apiKey: access.key, maxCompletionTokens: maxCompletionTokens)
  }

  public func openRouterFree(_ prompt: String, apiKey: String) async throws -> AIReply {
    try await openRouter(prompt, model: "openrouter/free", apiKey: apiKey)
  }

  public func openRouter(_ prompt: String, model: String, apiKey: String) async throws -> AIReply {
    try await chatCompletions(
      prompt, endpoint: OpenRouterAuthorization.completions, model: model, bearerToken: apiKey)
  }

  public func openRouter(_ prompt: String, model: String, apiKey: String, maxCompletionTokens: Int)
    async throws -> AIReply
  {
    guard maxCompletionTokens > 0 else { throw MobileAIError.invalidConfiguration }
    return try await chatCompletions(
      prompt, endpoint: OpenRouterAuthorization.completions, model: model, bearerToken: apiKey,
      maxCompletionTokens: maxCompletionTokens
    )
  }
}
