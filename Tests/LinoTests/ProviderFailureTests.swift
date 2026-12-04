import Foundation
import Testing

@testable import Lino

@Test(arguments: [
  ("subscription_sharing_usage_limit_exceeded", MobileAIError.rateLimited),
  ("subscription_sharing_usage_unavailable", .httpStatus(503)),
  ("subscription_sharing_user_not_eligible", .accessDenied),
  ("subscription_sharing_unsupported_capability", .httpStatus(400)),
  ("unknown_provider_error", .incompleteResponse),
])
func nestedStreamErrorsPreserveRecoveryAndDiagnostics(code: String, reason: MobileAIError) throws {
  let url = try #require(URL(string: "https://api.openai.com/v1/responses"))
  let response = try #require(
    HTTPURLResponse(
      url: url, statusCode: 200, httpVersion: nil,
      headerFields: [
        "x-request-id": "request-fixture", "Retry-After": "120",
        "Content-Type": "text/event-stream",
      ]))
  var parser = ResponseStream(response: response)
  let payload =
    #"{"type":"response.failed","response":{"id":"resp-failed","error":{"code":"\#(code)","message":"provider diagnostic","param":"tools"}}}"#
  let started = Date()
  do {
    for byte in ("data: " + payload + "\n\n").utf8 { _ = try parser.receive(byte) }
    Issue.record("A failed response must throw before returning any text")
  } catch let error as AIServiceError {
    #expect(error.reason == reason)
    #expect(error.statusCode == 200)
    #expect(error.code == code && error.parameter == "tools")
    #expect(error.message == "provider diagnostic")
    #expect(error.requestID == "request-fixture" && error.responseID == "resp-failed")
    #expect(error.contentType == "text/event-stream")
    #expect(error.bodyPrefix == Data(payload.utf8))
    #expect(try #require(error.retryAt) >= started.addingTimeInterval(120))
  }
}

@Test(arguments: [false, true])
func topLevelStreamErrorsSupportBothErrorShapes(nested: Bool) throws {
  var parser = ResponseStream()
  let fields = #""code":"rate_limit_exceeded","message":"retry later","param":"model""#
  let payload = nested ? #"{"type":"error","error":{\#(fields)}}"# : #"{"type":"error",\#(fields)}"#
  do {
    for byte in ("data: " + payload + "\n\n").utf8 { _ = try parser.receive(byte) }
    Issue.record("An error event cannot produce a successful reply")
  } catch let error as AIServiceError {
    #expect(error.reason == .rateLimited && error.parameter == "model")
    #expect(error.retryAt == nil)
  }
}

@Test(arguments: ["http-quota", "http-admission", "wrong-mime", "stream-failure"])
func chatGPTServiceBoundaryPreservesHTTPAndStreamFailures(scenario: String) async throws {
  let config = URLSessionConfiguration.ephemeral
  config.protocolClasses = [DiagnosticPort.self]
  let session = URLSession(configuration: config)
  defer { session.invalidateAndCancel() }
  do {
    _ = try await Lino(session: session).chatGPTPlan(
      ConversationMessage(role: .user, content: "synthetic diagnostic"), authorizedToken: scenario)
    Issue.record("The provider failure must reach the caller")
  } catch let error as AIServiceError {
    #expect(error.requestID == "fixture-\(scenario)")
    #expect(error.bodyPrefix?.isEmpty == false)
    switch scenario {
    case "http-quota":
      #expect(error.reason == .rateLimited && error.statusCode == 429)
      #expect(error.code == "subscription_sharing_usage_limit_exceeded")
      #expect(error.retryAt == nil)
    case "http-admission":
      #expect(error.reason == .httpStatus(503) && error.statusCode == 503)
      #expect(error.code == nil && error.message == "direct route unavailable")
    case "wrong-mime":
      #expect(error.reason == .unexpectedInferenceContentType && error.statusCode == 200)
      #expect(error.contentType == "application/json")
    default:
      #expect(error.reason == .httpStatus(503) && error.statusCode == 200)
      #expect(error.code == "subscription_sharing_usage_unavailable")
    }
  }
}

@Test(arguments: [
  ("http-budget", MobileAIError.httpStatus(402), 402),
  ("choice-failure", .httpStatus(503), 200),
  ("unrecognized-error", .incompleteResponse, 200),
])
func explicitOpenRouterNeverAcceptsEmbeddedErrorsOrPartialOutput(
  scenario: String, reason: MobileAIError, status: Int
) async throws {
  let config = URLSessionConfiguration.ephemeral
  config.protocolClasses = [DiagnosticPort.self]
  let session = URLSession(configuration: config)
  defer { session.invalidateAndCancel() }
  do {
    _ = try await Lino(session: session).openRouterFree(
      "synthetic diagnostic", apiKey: scenario)
    Issue.record("Provider errors cannot be returned as partial success")
  } catch let error as AIServiceError {
    #expect(error.requestID == "fixture-\(scenario)")
    #expect(error.reason == reason)
    #expect(error.statusCode == status)
  }
}

private final class DiagnosticPort: URLProtocol, @unchecked Sendable {
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}

  override func startLoading() {
    guard let url = request.url,
      let token = request.value(forHTTPHeaderField: "Authorization"), token.hasPrefix("Bearer ")
    else {
      client?.urlProtocol(self, didFailWithError: MobileAIError.invalidCredential)
      return
    }
    let scenario = String(token.dropFirst(7))
    var status = 200
    var type = "application/json"
    let body: String
    if url.path == "/v1/models" {
      body = #"{"models":[{"slug":"fixture-model","visibility":"list"}]}"#
    } else {
      switch scenario {
      case "http-quota":
        status = 429
        body =
          #"{"error":{"code":"subscription_sharing_usage_limit_exceeded","message":"app limit"}}"#
      case "http-admission":
        status = 503
        body = #"{"detail":"direct route unavailable"}"#
      case "http-budget":
        status = 402
        body = #"{"error":{"code":402,"message":"budget exhausted"}}"#
      case "choice-failure":
        body =
          #"{"model":"fixture","detail":{"unexpected":"shape"},"choices":[{"finish_reason":"stop","message":{"content":"partial"},"error":{"code":503,"message":"provider unavailable","param":[]}}]}"#
      case "unrecognized-error":
        body =
          #"{"error":["unexpected"],"model":"fixture","choices":[{"finish_reason":"stop","message":{"content":"partial"}}]}"#
      case "stream-failure":
        type = "text/event-stream"
        body =
          #"data: {"type":"response.failed","response":{"error":{"code":"subscription_sharing_usage_unavailable"}}}"#
          + "\n\n"
      default:
        body = #"{"detail":"unexpected JSON response"}"#
      }
    }
    guard
      let response = HTTPURLResponse(
        url: url, statusCode: status, httpVersion: nil,
        headerFields: ["Content-Type": type, "x-request-id": "fixture-\(scenario)"])
    else {
      client?.urlProtocol(self, didFailWithError: MobileAIError.malformedResponse)
      return
    }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(body.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
}
