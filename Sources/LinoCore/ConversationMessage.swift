import Foundation

public struct ConversationMessage: Sendable, Equatable, Codable {
  public enum Role: String, Sendable, Codable { case user, assistant }

  public let role: Role
  public let content: String

  public init(role: Role, content: String) {
    self.role = role
    self.content = content
  }

  package static func userPrompt(_ prompt: String) throws -> Self {
    guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw MobileAIError.emptyPrompt
    }
    return Self(role: .user, content: prompt)
  }

  package static func request(_ prompt: String, history: [Self]) throws -> [Self] {
    let message = try userPrompt(prompt)
    guard history.count.isMultiple(of: 2),
      history.enumerated().allSatisfy({ index, message in
        message.role == (index.isMultiple(of: 2) ? .user : .assistant)
          && !message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      })
    else { throw AutomaticAIError.invalidHistory }
    return history + [message]
  }
}
