import Foundation

enum ProviderHTTP {
  static func fixedURL(_ value: String) -> URL {
    guard let url = URL(string: value) else { preconditionFailure("Invalid built-in URL") }
    return url
  }

  static let session: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.httpShouldSetCookies = false
    config.urlCache = nil
    config.urlCredentialStorage = nil
    config.timeoutIntervalForRequest = 60
    config.timeoutIntervalForResource = 120
    return URLSession(configuration: config, delegate: RejectRedirects(), delegateQueue: nil)
  }()

  static func request(_ url: URL, token: String) throws -> URLRequest {
    guard isVisibleASCII(token) else { throw MobileAIError.invalidCredential }
    var request = URLRequest(url: url)
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    return request
  }

  static func isVisibleASCII(_ value: String) -> Bool {
    !value.isEmpty && value.utf8.allSatisfy { $0 > 32 && $0 < 127 }
  }

  static func isSecureEndpoint(_ url: URL) -> Bool {
    isSecureURL(url) && !url.path.isEmpty && url.path != "/"
  }

  static func isSecureURL(_ url: URL) -> Bool {
    url.scheme?.lowercased() == "https" && url.host?.isEmpty == false
      && url.user == nil && url.password == nil && url.query == nil && url.fragment == nil
      && (url.port.map { (1...65_535).contains($0) } ?? true)
  }

  static func check(_ response: URLResponse, data: Data? = nil) throws {
    guard let response = response as? HTTPURLResponse else {
      throw MobileAIError.malformedResponse
    }
    let envelope = data.flatMap(ProviderErrorEnvelope.init)
    if !(200..<300).contains(response.statusCode) || envelope?.error != nil {
      throw AIServiceError(response: response, data: data, envelope: envelope)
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
