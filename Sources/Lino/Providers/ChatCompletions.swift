import Foundation

extension Lino {
  public func chatCompletions(
    _ prompt: String, endpoint: URL, model: String, bearerToken: String? = nil
  ) async throws -> AIReply {
    try await chatCompletions(
      prompt, endpoint: endpoint, model: model, bearerToken: bearerToken,
      maxCompletionTokens: nil)
  }

  func chatCompletions(
    _ prompt: String, endpoint: URL, model: String, bearerToken: String?, maxCompletionTokens: Int?
  ) async throws -> AIReply {
    try Task.checkCancellation()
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
    let isOpenRouter = endpoint == OpenRouterAuthorization.completions
    request.httpBody = try JSONEncoder().encode(
      ChatRequest(
        model: model, messages: [message], maxCompletionTokens: maxCompletionTokens,
        usage: isOpenRouter ? .init() : nil
      ))
    try Task.checkCancellation()
    let (data, response) = try await session.data(for: request)
    try Task.checkCancellation()
    try ProviderHTTP.check(response, data: data)
    let output = try JSONDecoder().decode(ChatResponse.self, from: data)
    guard let answer = output.choices.first, answer.finishReason == "stop" else {
      throw MobileAIError.incompleteResponse
    }
    let text = try AIReply.checkedText(answer.message.content, model: output.model)
    return AIReply(
      text: text, model: output.model, responseID: output.id,
      totalTokens: output.usage?.totalTokens,
      openRouterCost: isOpenRouter ? output.usage?.cost : nil)
  }
}

extension AIReply {
  static func checkedText(_ text: String?, model: String) throws -> String {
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
