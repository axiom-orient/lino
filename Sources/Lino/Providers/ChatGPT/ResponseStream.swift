import Foundation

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
          response: response, data: payload, envelope: ProviderErrorEnvelope(payload), error: detail,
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
