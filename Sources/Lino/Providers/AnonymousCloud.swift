import Foundation

actor AnonymousCloud {
  private final class Selection: Sendable {
    let id: String
    let expiresAt: Date

    init(id: String, expiresAt: Date) {
      self.id = id
      self.expiresAt = expiresAt
    }
  }

  private let session: URLSession
  private let now: @Sendable () -> Date
  private var selectedModels: [AIEndpoint: Selection] = [:]

  init(session: URLSession, now: @escaping @Sendable () -> Date) {
    self.session = session
    self.now = now
  }

  func generate(
    _ messages: [ConversationMessage], route: AIEndpoint,
    beforeDispatch: @Sendable () async throws -> Void = {}
  ) async throws -> AIReply {
    let selection: Selection? = if route.model == nil { try await freeModel(for: route) } else { nil }
    guard let model = route.model ?? selection?.id else { throw MobileAIError.invalidConfiguration }
    try Task.checkCancellation()
    var request = URLRequest(url: route.endpoint)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.httpBody = try JSONEncoder().encode(Request(model: model, messages: messages))
    // Catalog lookup can suspend while the host removes or replaces the destination.
    try await beforeDispatch()
    let data: Data
    do {
      data = try await perform(request, route: route)
    } catch {
      // A delayed failure must not evict a newer selection for the same endpoint.
      if let selection, selectedModels[route] === selection, !Task.isCancelled {
        selectedModels[route] = nil
      }
      throw error
    }
    let response: ChatResponse
    do { response = try JSONDecoder().decode(ChatResponse.self, from: data) } catch {
      throw RouteFailure(.invalidResponse, code: "invalid_chat_response")
    }
    guard response.choices.count == 1, let choice = response.choices.first else {
      throw RouteFailure(.invalidResponse)
    }
    if choice.message.refusal != nil || choice.finishReason == "content_filter" {
      throw AutomaticAIError.refused(provider: route.provider, code: "content_filter")
    }
    guard choice.finishReason == "stop", let text = choice.message.content,
      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      !response.model.isEmpty
    else { throw RouteFailure(.invalidResponse, code: "incomplete_chat_response") }
    return AIReply(
      text: text, model: response.model, responseID: response.id,
      totalTokens: response.usage?.totalTokens)
  }

  private func freeModel(for route: AIEndpoint) async throws -> Selection {
    if let cached = selectedModels[route], cached.expiresAt > now() { return cached }
    guard let url = route.modelsURL else {
      throw MobileAIError.invalidConfiguration
    }
    let data = try await perform(URLRequest(url: url), route: route)
    if let cached = selectedModels[route], cached.expiresAt > now() { return cached }
    let catalog: Catalog
    do { catalog = try JSONDecoder().decode(Catalog.self, from: data) } catch {
      throw RouteFailure(.invalidResponse, code: "invalid_model_catalog")
    }
    guard let id = catalog.freeModelID(for: route) else {
      throw RouteFailure(.unavailable, code: "no_anonymous_free_model")
    }
    let date = now()
    if selectedModels.count >= 64 {
      selectedModels = selectedModels.filter { $0.value.expiresAt > date }
      if selectedModels.count >= 64,
        let oldest = selectedModels.min(by: { $0.value.expiresAt < $1.value.expiresAt })
      {
        selectedModels[oldest.key] = nil
      }
    }
    let selection = Selection(id: id, expiresAt: date.addingTimeInterval(300))
    selectedModels[route] = selection
    return selection
  }

  private func perform(_ original: URLRequest, route: AIEndpoint) async throws -> Data {
    try Task.checkCancellation()
    var request = original
    request.timeoutInterval = route.timeoutSeconds ?? 20
    request.httpShouldHandleCookies = false
    let provider = route.provider
    let data: Data
    let response: URLResponse
    do { (data, response) = try await session.data(for: request) } catch {
      try Task.checkCancellation()
      if let error = error as? URLError, error.code != .cancelled {
        throw RouteFailure(.network, code: "url_error_\(error.errorCode)")
      }
      throw error
    }
    try Task.checkCancellation()
    guard let http = response as? HTTPURLResponse else { throw RouteFailure(.invalidResponse) }
    let envelope = ProviderErrorEnvelope(data)
    let error = envelope?.error
    let code = error?.code
    let message = (error?.message ?? envelope?.message).map {
      String($0.prefix(512))
    }
    if envelope?.isRefusal == true {
      throw AutomaticAIError.refused(provider: provider, code: code ?? "content_filter")
    }
    let requestID = http.value(forHTTPHeaderField: "x-request-id")
    if http.statusCode == 429 || code == "429" || code == "rate_limit_exceeded" {
      let delay = route.rateLimitCooldownSeconds ?? 60
      let retry =
        HTTPRetryAfter.date(http.value(forHTTPHeaderField: "Retry-After"), now: now())
        ?? now().addingTimeInterval(delay)
      throw RouteFailure(
        .rateLimited, retryAt: retry, code: code, requestID: requestID, message: message)
    }
    if code == "context_length_exceeded" {
      throw RouteFailure(.contextLimit, code: code, requestID: requestID, message: message)
    }
    guard (200..<300).contains(http.statusCode), error == nil else {
      let reason: AIProviderFailure.Reason =
        (200..<300).contains(http.statusCode)
        ? .invalidResponse : .httpStatus(http.statusCode)
      throw RouteFailure(
        reason,
        retryAt: HTTPRetryAfter.date(http.value(forHTTPHeaderField: "Retry-After"), now: now()),
        code: code, requestID: requestID, message: message)
    }
    return data
  }

  private struct Request: Encodable {
    let model: String
    let messages: [ConversationMessage]
    let maxTokens = 1_024
    let stream = false

    enum CodingKeys: String, CodingKey {
      case model, messages, stream
      case maxTokens = "max_tokens"
    }
  }

  private struct Catalog: Decodable {
    struct Model: Decodable {
      struct Pricing: Decodable {
        let prompt: String
        let completion: String

        var isFree: Bool {
          let zero = /0(?:\.0+)?(?:[eE][+-]?[0-9]+)?/
          return prompt.wholeMatch(of: zero) != nil && completion.wholeMatch(of: zero) != nil
        }
      }
      let id: String
      let pricing: Pricing?
    }
    let data: [Model]

    func freeModelID(for route: AIEndpoint) -> String? {
      let free = data.filter {
        $0.id.utf8.count <= 256 && ProviderHTTP.isVisibleASCII($0.id)
          && $0.id.hasSuffix(":free") && !$0.id.hasPrefix("nvidia/")
          && !(route.excludedModelPrefixes ?? []).contains(where: $0.id.hasPrefix)
          && $0.pricing?.isFree == true
      }
      for prefix in route.preferredModelPrefixes ?? [] {
        if let model = free.first(where: { $0.id.hasPrefix(prefix) }) { return model.id }
      }
      return free.first?.id
    }
  }
}
