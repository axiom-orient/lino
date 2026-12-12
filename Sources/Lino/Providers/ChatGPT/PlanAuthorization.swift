import Foundation

extension AuthProtocol {
  static let issuer = "https://auth.openai.com"
  static let resource = "https://api.openai.com/v1"
  static let tokenEndpoint = ProviderHTTP.fixedURL("\(issuer)/api/accounts/oauth/token")
  static let planScopes: Set<String> = [
    "chatgpt.tokens.use.direct", "resource.invoke", "offline_access",
  ]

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
    guard values["error"] == nil, let code = values["code"], ProviderHTTP.isVisibleASCII(code),
      let clientID = values["client_id"] ?? existingClientID, clientID != "dynamic_agent_client",
      ProviderHTTP.isVisibleASCII(clientID),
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
}
