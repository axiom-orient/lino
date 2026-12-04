import Foundation

public struct AIServiceError: Error, Sendable, Equatable {
  public let reason: MobileAIError
  public let statusCode: Int?
  public let code: String?
  public let parameter: String?
  public let message: String?
  public let requestID: String?
  public let responseID: String?
  public let retryAt: Date?
  public let contentType: String?
  public let bodyPrefix: Data?

  init(
    response: HTTPURLResponse?, data: Data? = nil, error: ProviderErrorBody? = nil,
    reason: MobileAIError? = nil, responseID: String? = nil, now: Date = Date()
  ) {
    let envelope = data.flatMap(ProviderErrorEnvelope.init)
    let detail = error ?? envelope?.error
    self.reason = reason ?? Self.classify(status: response?.statusCode, code: detail?.code)
    statusCode = response?.statusCode
    code = detail?.code
    parameter = detail?.param
    message = (detail?.message ?? envelope?.message).map { String($0.prefix(512)) }
    requestID = response?.value(forHTTPHeaderField: "x-request-id")
    self.responseID = responseID
    retryAt = HTTPRetryAfter.date(response?.value(forHTTPHeaderField: "Retry-After"), now: now)
    contentType = response?.value(forHTTPHeaderField: "Content-Type")
    bodyPrefix = data.map { Data($0.prefix(65_536)) }
  }

  private static func classify(status: Int?, code: String?) -> MobileAIError {
    if let numericStatus = code.flatMap(Int.init), (400..<600).contains(numericStatus) {
      return classify(status: numericStatus, code: nil)
    }
    switch code {
    case "rate_limit_exceeded", "subscription_sharing_usage_limit_exceeded":
      return .rateLimited
    case "subscription_sharing_user_not_eligible", "subscription_sharing_route_not_supported",
      "chatpass_v2_scope_not_authorized", "chatpass_v2_invalid_authorization_context":
      return .accessDenied
    case "subscription_sharing_invalid_user": return .invalidCredential
    case "subscription_sharing_usage_unavailable", "subscription_sharing_user_unavailable":
      return .httpStatus(503)
    case "subscription_sharing_unsupported_capability": return .httpStatus(400)
    default: break
    }
    switch status {
    case 401: return .invalidCredential
    case 403: return .accessDenied
    case 429: return .rateLimited
    case let status? where !(200..<300).contains(status): return .httpStatus(status)
    default: return .incompleteResponse
    }
  }
}

struct ProviderErrorBody: Decodable {
  let code: String?
  let message: String?
  let param: String?

  init(code: String?, message: String? = nil, param: String? = nil) {
    self.code = code
    self.message = message
    self.param = param
  }

  init(from decoder: any Decoder) throws {
    if let code = try? decoder.singleValueContainer().decode(String.self) {
      self.init(code: code)
      return
    }
    let values = try decoder.container(keyedBy: CodingKeys.self)
    let code =
      (try? values.decode(String.self, forKey: .code))
      ?? (try? values.decode(Int.self, forKey: .code)).map(String.init)
    self.init(
      code: code, message: try? values.decode(String.self, forKey: .message),
      param: try? values.decode(String.self, forKey: .param))
  }

  private enum CodingKeys: String, CodingKey { case code, message, param }
}

struct ProviderErrorEnvelope {
  let error: ProviderErrorBody?
  let message: String?
  let isRefusal: Bool

  init?(_ data: Data) {
    guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
      return nil
    }
    let choices = object["choices"] as? [[String: Any]] ?? []
    let rawError = ([object] + choices).compactMap { $0["error"] }.first { !($0 is NSNull) }
    error = rawError.map { value in
      let body = value as? [String: Any]
      let code =
        (body?["code"] as? String) ?? (body?["code"] as? Int).map(String.init)
        ?? (value as? String)
      return ProviderErrorBody(
        code: code, message: body?["message"] as? String,
        param: body?["param"] as? String)
    }
    message =
      (object["message"] as? String) ?? (object["detail"] as? String)
      ?? (object["error_description"] as? String)
    isRefusal =
      ["content_policy_violation", "content_filter", "safety_violation"].contains(error?.code ?? "")
      || choices.contains { choice in
        let refusal = (choice["message"] as? [String: Any])?["refusal"]
        return choice["finish_reason"] as? String == "content_filter"
          || (refusal != nil && !(refusal is NSNull))
      }
  }
}

enum ProviderHTTP {
  static let openRouter = fixedURL("https://openrouter.ai/api/v1/chat/completions")
  static let models = fixedURL("https://api.openai.com/v1/models")
  static let responses = fixedURL("https://api.openai.com/v1/responses")

  static func fixedURL(_ value: String) -> URL {
    guard let url = URL(string: value) else { preconditionFailure("Invalid built-in URL") }
    return url
  }

  static let session: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.httpShouldSetCookies = false
    config.timeoutIntervalForRequest = 60
    config.timeoutIntervalForResource = 120
    return URLSession(configuration: config, delegate: RejectRedirects(), delegateQueue: nil)
  }()

  static func request(_ url: URL, token: String) throws -> URLRequest {
    guard isCredential(token) else { throw MobileAIError.invalidCredential }
    var request = URLRequest(url: url)
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    return request
  }

  static func isCredential(_ value: String) -> Bool {
    !value.isEmpty && value.utf8.allSatisfy { $0 > 32 && $0 < 127 }
  }

  static func isSecureEndpoint(_ url: URL) -> Bool {
    url.scheme?.lowercased() == "https" && url.host?.isEmpty == false
      && url.user == nil && url.password == nil && url.query == nil && url.fragment == nil
      && (url.port.map { (1...65_535).contains($0) } ?? true)
      && !url.path.isEmpty && url.path != "/"
  }

  static func check(_ response: URLResponse, data: Data? = nil) throws {
    guard let response = response as? HTTPURLResponse else {
      throw MobileAIError.malformedResponse
    }
    if !(200..<300).contains(response.statusCode)
      || data.flatMap(ProviderErrorEnvelope.init)?.error != nil
    {
      throw AIServiceError(response: response, data: data)
    }
  }

  private final class RejectRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
      _ session: URLSession, task: URLSessionTask,
      willPerformHTTPRedirection response: HTTPURLResponse,
      newRequest request: URLRequest
    ) async -> URLRequest? { nil }
  }
}

enum HTTPRetryAfter {
  static func date(_ value: String?, now: Date) -> Date? {
    guard let value else { return nil }
    if let seconds = TimeInterval(value), seconds.isFinite, seconds >= 0 {
      return now.addingTimeInterval(seconds)
    }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
    return formatter.date(from: value)
  }
}
