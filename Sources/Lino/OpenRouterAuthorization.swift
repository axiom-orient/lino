import Foundation

public struct OpenRouterAccess: Sendable {
  let key: String
}

enum OpenRouterAuthorization {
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
      ProviderHTTP.isCredential(code)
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
