import Foundation
import FoundationModels

public enum AppleAIAvailability: Sendable, Equatable {
  case available
  case unsupportedOS
  case deviceNotEligible
  case appleIntelligenceNotEnabled
  case modelNotReady
  case unavailable
}

enum AppleOnDevice {
  static var availability: AppleAIAvailability {
    guard #available(iOS 26, macOS 26, *) else { return .unsupportedOS }
    return availability(of: .default)
  }

  @available(iOS 26, macOS 26, *)
  private static func availability(of model: SystemLanguageModel) -> AppleAIAvailability {
    switch model.availability {
    case .available: return .available
    case .unavailable(.deviceNotEligible): return .deviceNotEligible
    case .unavailable(.appleIntelligenceNotEnabled): return .appleIntelligenceNotEnabled
    case .unavailable(.modelNotReady): return .modelNotReady
    @unknown default: return .unavailable
    }
  }

  static func generate(_ messages: [ConversationMessage]) async throws -> AIReply {
    try Task.checkCancellation()
    guard #available(iOS 26, macOS 26, *) else {
      throw RouteFailure(.unavailable, code: "unsupportedOS")
    }
    let model = SystemLanguageModel.default
    let readiness = availability(of: model)
    guard readiness == .available else {
      throw RouteFailure(.unavailable, code: String(describing: readiness))
    }
    do {
      return try await generate(messages, with: model)
    } catch {
      try Task.checkCancellation()
      throw mapped(error)
    }
  }

  @available(iOS 26, macOS 26, *)
  private static func generate(
    _ messages: [ConversationMessage], with model: SystemLanguageModel
  ) async throws -> AIReply {
    guard let prompt = messages.last, prompt.role == .user else {
      throw AutomaticAIError.invalidHistory
    }
    let entries: [Transcript.Entry] = messages.map { message in
      let segments: [Transcript.Segment] = [
        .text(Transcript.TextSegment(content: message.content))
      ]
      switch message.role {
      case .user: return .prompt(Transcript.Prompt(segments: segments))
      case .assistant: return .response(Transcript.Response(assetIDs: [], segments: segments))
      }
    }
    if #available(iOS 26.4, macOS 26.4, *) {
      let count = try await model.tokenCount(for: entries)
      guard count < model.contextSize else { throw RouteFailure(.contextLimit) }
    }
    try Task.checkCancellation()
    // The input budget includes the new prompt. Only committed history seeds the session.
    let session = LanguageModelSession(model: model, transcript: Transcript(entries: entries.dropLast()))
    let response = try await session.respond(to: prompt.content)
    try Task.checkCancellation()
    guard !response.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw RouteFailure(.invalidResponse, code: "empty_apple_response")
    }
    let count = try await tokenCount(for: response, session: session, model: model)
    try Task.checkCancellation()
    return AIReply(
      text: response.content, model: "apple/system-language-model",
      tokenCount: count, provider: .appleOnDevice)
  }

  @available(iOS 26, macOS 26, *)
  private static func tokenCount(
    for response: LanguageModelSession.Response<String>, session: LanguageModelSession,
    model: SystemLanguageModel
  ) async throws -> AIReply.TokenCount {
    #if canImport(FoundationModels, _version: 2)
      if #available(iOS 27, macOS 27, *) {
        return .reported(response.usage.totalTokenCount)
      }
    #endif
    guard #available(iOS 26.4, macOS 26.4, *) else { return .unavailable }
    do {
      return .transcript(try await model.tokenCount(for: session.transcript))
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      // Metering failure must not trigger a second generation.
      return .countingFailed
    }
  }

  @available(iOS 26, macOS 26, *)
  private static func mapped(_ error: any Error) -> any Error {
    #if canImport(FoundationModels, _version: 2)
      if #available(iOS 27, macOS 27, *) {
        if let failure = error as? LanguageModelError {
          switch failure {
          case .guardrailViolation, .refusal:
            return AutomaticAIError.refused(provider: .appleOnDevice, code: "apple_policy")
          case .contextSizeExceeded: return RouteFailure(.contextLimit)
          case .rateLimited(let info): return RouteFailure(.rateLimited, retryAt: info.resetDate)
          case .timeout: return RouteFailure(.unavailable, code: "apple_timeout")
          case .unsupportedLanguageOrLocale:
            return RouteFailure(.unavailable, code: "unsupported_locale")
          default: return error
          }
        }
        if error is SystemLanguageModel.Error {
          return RouteFailure(.unavailable, code: "assets_unavailable")
        }
      }
    #endif
    if let failure = error as? LanguageModelSession.GenerationError {
      switch failure {
      case .guardrailViolation, .refusal:
        return AutomaticAIError.refused(provider: .appleOnDevice, code: "apple_policy")
      case .exceededContextWindowSize: return RouteFailure(.contextLimit)
      case .assetsUnavailable, .unsupportedLanguageOrLocale: return RouteFailure(.unavailable)
      case .rateLimited, .concurrentRequests: return RouteFailure(.rateLimited)
      case .decodingFailure: return RouteFailure(.invalidResponse)
      default: return error
      }
    }
    return error
  }
}
