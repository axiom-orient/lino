public actor AIConversation {
  public enum Destination: Sendable, Equatable {
    case automatic
    case appleOnDevice
    case route(AIEndpoint)
  }

  private let client: Lino
  public nonisolated let destination: Destination
  private var busy = false
  public private(set) var messages: [ConversationMessage] = []

  public init(client: Lino = Lino(), destination: Destination = .automatic) {
    self.client = client
    self.destination = destination
  }

  public func send(_ prompt: String) async throws -> AIReply {
    guard !busy else { throw AutomaticAIError.conversationBusy }
    busy = true
    defer { busy = false }
    let reply = try await client.respond(prompt, history: messages, destination: destination)
    try Task.checkCancellation()
    messages.append(ConversationMessage(role: .user, content: prompt))
    messages.append(ConversationMessage(role: .assistant, content: reply.text))
    return reply
  }

  public func reset() throws {
    guard !busy else { throw AutomaticAIError.conversationBusy }
    messages.removeAll()
  }
}
