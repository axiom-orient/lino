import Foundation

extension Lino {
  public func chatGPTPlan(_ prompt: String, account: ChatGPTPlanAccount) async throws -> AIReply {
    try Task.checkCancellation()
    let message = try ConversationMessage.userPrompt(prompt)
    return try await account.requestReply { token in
      try await chatGPTPlan(message, authorizedToken: token)
    }
  }

  func chatGPTPlan(_ message: ConversationMessage, authorizedToken token: String) async throws
    -> AIReply
  {
    try Task.checkCancellation()
    let catalogRequest = try ProviderHTTP.request(PlanRequest.models, token: token)
    let (data, catalogResponse) = try await session.data(for: catalogRequest)
    try Task.checkCancellation()
    try ProviderHTTP.check(catalogResponse, data: data)
    let catalog = try JSONDecoder().decode(ModelCatalog.self, from: data)
    guard let model = catalog.models.first(where: { $0.visibility == "list" && !$0.slug.isEmpty })
    else {
      throw MobileAIError.noAvailableModel
    }

    try Task.checkCancellation()
    var request = try ProviderHTTP.request(PlanRequest.responses, token: token)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
    request.httpBody = try JSONEncoder().encode(PlanRequest(model: model.slug, input: [message]))
    try Task.checkCancellation()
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
      throw AIServiceError(
        response: http, data: body, envelope: ProviderErrorEnvelope(body),
        reason: .unexpectedInferenceContentType)
    }
    var parser = ResponseStream(response: http)
    for try await byte in bytes {
      if let result = try parser.receive(byte) {
        try Task.checkCancellation()
        _ = try AIReply.checkedText(result.text, model: result.model)
        return result
      }
    }
    try Task.checkCancellation()
    throw MobileAIError.incompleteResponse
  }
}

private struct PlanRequest: Encodable {
  static let models = ProviderHTTP.fixedURL("https://api.openai.com/v1/models")
  static let responses = ProviderHTTP.fixedURL("https://api.openai.com/v1/responses")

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
