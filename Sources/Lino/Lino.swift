import Foundation

public struct AIReply: Sendable, Equatable {
  public let text: String
  public let model: String
  public let responseID: String?
  public let totalTokens: Int?
  public let openRouterCost: Decimal?
  public let provider: AutomaticAIProvider?
  public let previousFailures: [AIProviderFailure]
  public let routeID: String?
  public let routingRevision: Int?
  public let routingConfigurationError: AIRoutingConfigurationError?

  init(
    text: String, model: String, responseID: String? = nil, totalTokens: Int? = nil,
    openRouterCost: Decimal? = nil, provider: AutomaticAIProvider? = nil,
    previousFailures: [AIProviderFailure] = [], routeID: String? = nil, routingRevision: Int? = nil,
    routingConfigurationError: AIRoutingConfigurationError? = nil
  ) {
    self.text = text
    self.model = model
    self.responseID = responseID
    self.totalTokens = totalTokens
    self.openRouterCost = openRouterCost
    self.provider = provider
    self.previousFailures = previousFailures
    self.routeID = routeID
    self.routingRevision = routingRevision
    self.routingConfigurationError = routingConfigurationError
  }
}

public enum MobileAIError: Error, Sendable, Equatable {
  case emptyPrompt
  case invalidCredential
  case invalidConfiguration
  case signInRequired
  case accessDenied
  case signInBusy
  case invalidCallback
  case invalidIdentity
  case accountMismatch
  case authorizationTimedOut
  case callbackUnavailable
  case keychainFailure(Int32)
  case noAvailableModel
  case rateLimited
  case httpStatus(Int)
  case malformedResponse
  case unexpectedInferenceContentType
  case invalidInferenceCompletion
  case inferenceEventTooLarge
  case incompleteResponse
  case noText
  case revocationUnconfirmed
}

public struct Lino: Sendable {
  private let session: URLSession
  private let automatic: AutomaticAIRouter

  public init() { self.init(session: ProviderHTTP.session) }

  init(
    session: URLSession, apple: @escaping AppleGeneration = AppleOnDevice.generate,
    now: @escaping @Sendable () -> Date = { Date() }
  ) {
    self.session = session
    automatic = AutomaticAIRouter(session: session, apple: apple, now: now)
  }

  public var appleAvailability: AppleAIAvailability { AppleOnDevice.availability }

  public func updateRoutingConfiguration(_ data: Data) async throws {
    try await automatic.updateConfiguration(data)
  }

  public func setRoutingConfigurationSource(
    _ source: AIRoutingConfigurationSource, refreshInterval: TimeInterval = 300
  ) async throws {
    try await automatic.setSource(source, refreshInterval: refreshInterval)
  }

  public func refreshRoutingConfiguration() async throws {
    try await automatic.refreshConfiguration()
  }

  public func clearRoutingConfigurationSource() async { await automatic.clearSource() }

  public func routingConfigurationStatus() async -> AIRoutingConfigurationStatus {
    await automatic.configurationStatus()
  }

  public func appleOnDevice(_ prompt: String, history: [ConversationMessage] = []) async throws
    -> AIReply
  {
    let messages = try ConversationMessage.request(prompt, history: history)
    do { return try await AppleOnDevice.generate(messages) } catch let failure as RouteFailure {
      throw AutomaticAIError.exhausted([
        AIProviderFailure(
          provider: .appleOnDevice, reason: failure.reason, retryAt: failure.retryAt,
          code: failure.code, requestID: failure.requestID, message: failure.message)
      ])
    }
  }

  public func respond(_ prompt: String, history: [ConversationMessage] = []) async throws -> AIReply
  {
    let messages = try ConversationMessage.request(prompt, history: history)
    return try await automatic.respond(messages)
  }

  public func connectOpenRouter(
    openAuthorization: @MainActor @Sendable (URL) async throws -> Void
  ) async throws -> OpenRouterAccess {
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
    try ProviderHTTP.check(response, data: data)
    let result = try JSONDecoder().decode(OpenRouterAuthorization.ExchangeResult.self, from: data)
    guard ProviderHTTP.isCredential(result.key) else { throw MobileAIError.invalidCredential }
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
      prompt, endpoint: ProviderHTTP.openRouter, model: model, bearerToken: apiKey)
  }

  public func openRouter(_ prompt: String, model: String, apiKey: String, maxCompletionTokens: Int)
    async throws -> AIReply
  {
    guard maxCompletionTokens > 0 else { throw MobileAIError.invalidConfiguration }
    return try await chatCompletions(
      prompt, endpoint: ProviderHTTP.openRouter, model: model, bearerToken: apiKey,
      maxCompletionTokens: maxCompletionTokens
    )
  }

  public func chatCompletions(
    _ prompt: String, endpoint: URL, model: String, bearerToken: String? = nil
  ) async throws -> AIReply {
    try await chatCompletions(
      prompt, endpoint: endpoint, model: model, bearerToken: bearerToken,
      maxCompletionTokens: nil)
  }

  private func chatCompletions(
    _ prompt: String, endpoint: URL, model: String, bearerToken: String?, maxCompletionTokens: Int?
  ) async throws -> AIReply {
    let message = try ConversationMessage.userPrompt(prompt)
    guard ProviderHTTP.isSecureEndpoint(endpoint),
      !model.isEmpty, model == model.trimmingCharacters(in: .whitespacesAndNewlines)
    else {
      throw MobileAIError.invalidConfiguration
    }
    var request =
      if let bearerToken {
        try ProviderHTTP.request(endpoint, token: bearerToken)
      } else {
        URLRequest(url: endpoint)
      }
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    let isOpenRouter = endpoint == ProviderHTTP.openRouter
    request.httpBody = try JSONEncoder().encode(
      ChatRequest(
        model: model, messages: [message], maxCompletionTokens: maxCompletionTokens,
        usage: isOpenRouter ? .init() : nil
      ))
    let (data, response) = try await session.data(for: request)
    try Task.checkCancellation()
    try ProviderHTTP.check(response, data: data)
    let output = try JSONDecoder().decode(ChatResponse.self, from: data)
    guard let answer = output.choices.first, answer.finishReason == "stop" else {
      throw MobileAIError.incompleteResponse
    }
    let text = try checkedText(answer.message.content, model: output.model)
    return AIReply(
      text: text, model: output.model, responseID: output.id,
      totalTokens: output.usage?.totalTokens,
      openRouterCost: isOpenRouter ? output.usage?.cost : nil)
  }

  public func chatGPTPlan(_ prompt: String, account: ChatGPTPlanAccount) async throws -> AIReply {
    let message = try ConversationMessage.userPrompt(prompt)
    return try await account.requestReply { token in
      try await chatGPTPlan(message, authorizedToken: token)
    }
  }

  func chatGPTPlan(_ message: ConversationMessage, authorizedToken token: String) async throws
    -> AIReply
  {
    try Task.checkCancellation()
    let catalogRequest = try ProviderHTTP.request(ProviderHTTP.models, token: token)
    let (data, catalogResponse) = try await session.data(for: catalogRequest)
    try ProviderHTTP.check(catalogResponse, data: data)
    let catalog = try JSONDecoder().decode(ModelCatalog.self, from: data)
    guard let model = catalog.models.first(where: { $0.visibility == "list" && !$0.slug.isEmpty })
    else {
      throw MobileAIError.noAvailableModel
    }

    try Task.checkCancellation()
    var request = try ProviderHTTP.request(ProviderHTTP.responses, token: token)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
    request.httpBody = try JSONEncoder().encode(PlanRequest(model: model.slug, input: [message]))
    let (bytes, response) = try await session.bytes(for: request)
    defer { bytes.task.cancel() }
    guard let http = response as? HTTPURLResponse else { throw MobileAIError.malformedResponse }
    if !(200..<300).contains(http.statusCode) || http.mimeType?.lowercased() != "text/event-stream"
    {
      var body = Data()
      for try await byte in bytes {
        body.append(byte)
        if body.count >= 65_536 { break }
      }
      try Task.checkCancellation()
      try ProviderHTTP.check(http, data: body)
      throw AIServiceError(response: http, data: body, reason: .unexpectedInferenceContentType)
    }
    var parser = ResponseStream(response: http)
    for try await byte in bytes {
      if let result = try parser.receive(byte) {
        try Task.checkCancellation()
        _ = try checkedText(result.text, model: result.model)
        return result
      }
    }
    try Task.checkCancellation()
    throw MobileAIError.incompleteResponse
  }

  private func checkedText(_ text: String?, model: String) throws -> String {
    guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw MobileAIError.noText
    }
    guard !model.isEmpty else { throw MobileAIError.malformedResponse }
    return text
  }
}

private struct ChatRequest: Encodable {
  struct Usage: Encodable { let include = true }
  let model: String
  let messages: [ConversationMessage]
  let maxCompletionTokens: Int?
  let usage: Usage?

  enum CodingKeys: String, CodingKey {
    case model, messages, usage
    case maxCompletionTokens = "max_completion_tokens"
  }
}

private struct PlanRequest: Encodable {
  let model: String
  let input: [ConversationMessage]
  let store = false
  let stream = true
}

private struct ModelCatalog: Decodable {
  struct Model: Decodable {
    let slug: String
    let visibility: String?
  }

  let models: [Model]
}

struct ChatResponse: Decodable {
  struct Choice: Decodable {
    struct Message: Decodable {
      let content: String?
      let refusal: String?
    }
    let message: Message
    let finishReason: String?

    enum CodingKeys: String, CodingKey {
      case message
      case finishReason = "finish_reason"
    }
  }

  let id: String?
  let model: String
  let choices: [Choice]
  let usage: ReplyUsage?
}

struct ReplyUsage: Decodable {
  let totalTokens: Int?
  let cost: Decimal?

  enum CodingKeys: String, CodingKey {
    case totalTokens = "total_tokens"
    case cost
  }
}

struct ResponseStream {
  private let response: HTTPURLResponse?
  private var line = Data()
  private var payload = Data()
  private var afterCR = false

  init(response: HTTPURLResponse? = nil) { self.response = response }

  mutating func receive(_ byte: UInt8) throws -> AIReply? {
    if byte == 10 && afterCR {
      afterCR = false
      return nil
    }
    afterCR = byte == 13
    if byte == 10 || byte == 13 {
      defer { line.removeAll(keepingCapacity: true) }
      return try readLine()
    }
    guard line.count < 1_048_576 else { throw MobileAIError.inferenceEventTooLarge }
    line.append(byte)
    return nil
  }

  private mutating func readLine() throws -> AIReply? {
    if line.isEmpty {
      guard !payload.isEmpty else { return nil }
      defer { payload.removeAll(keepingCapacity: true) }
      let event = try JSONDecoder().decode(ResponseEvent.self, from: payload)
      switch event.type {
      case "response.completed":
        let completion = try JSONDecoder().decode(CompletionEvent.self, from: payload)
        guard let response = completion.response, response.status == "completed" else {
          throw MobileAIError.invalidInferenceCompletion
        }
        let text = response.output.filter { $0.type == "message" && $0.role == "assistant" }
          .flatMap { $0.content ?? [] }.filter { $0.type == "output_text" }
          .compactMap(\.text).joined()
        return AIReply(
          text: text, model: response.model, responseID: response.id,
          totalTokens: response.usage?.totalTokens)
      case "response.failed", "response.incomplete", "error":
        let detail =
          event.response?.error ?? event.error
          ?? event.code.map {
            ProviderErrorBody(code: $0, message: event.message, param: event.param)
          }
        throw AIServiceError(
          response: response, data: payload, error: detail,
          responseID: event.response?.id)
      default:
        return nil
      }
    }
    guard line.starts(with: "data:".utf8) else { return nil }
    var data = line.dropFirst(5)
    if data.first == 32 { data = data.dropFirst() }
    guard payload.count + data.count + 1 <= 1_048_576 else {
      throw MobileAIError.inferenceEventTooLarge
    }
    if !payload.isEmpty { payload.append(10) }
    payload.append(contentsOf: data)
    return nil
  }

  private struct ResponseEvent: Decodable {
    struct Response: Decodable {
      let id: String?
      let error: ProviderErrorBody?
    }
    let type: String
    let response: Response?
    let error: ProviderErrorBody?
    let code: String?
    let message: String?
    let param: String?
  }

  private struct CompletionEvent: Decodable {
    struct Response: Decodable {
      struct Item: Decodable {
        struct Content: Decodable {
          let type: String
          let text: String?
        }
        let type: String
        let role: String?
        let content: [Content]?
      }
      let id: String?
      let model: String
      let status: String
      let output: [Item]
      let usage: ReplyUsage?
    }
    let response: Response?
  }
}
