import Foundation

#if canImport(FoundationModels)
  import FoundationModels
#endif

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
    #if canImport(FoundationModels)
      if #available(iOS 26, macOS 26, *) {
        switch SystemLanguageModel.default.availability {
        case .available: return .available
        case .unavailable(.deviceNotEligible): return .deviceNotEligible
        case .unavailable(.appleIntelligenceNotEnabled): return .appleIntelligenceNotEnabled
        case .unavailable(.modelNotReady): return .modelNotReady
        @unknown default: return .unavailable
        }
      }
    #endif
    return .unsupportedOS
  }

  static func generate(_ messages: [ConversationMessage]) async throws -> AIReply {
    try Task.checkCancellation()
    guard availability == .available else {
      throw RouteFailure(.unavailable, code: String(describing: availability))
    }
    #if canImport(FoundationModels)
      if #available(iOS 26, macOS 26, *) { return try await generateAvailable(messages) }
    #endif
    throw RouteFailure(.unavailable, code: "unsupportedOS")
  }

  #if canImport(FoundationModels)
    @available(iOS 26, macOS 26, *)
    private static func generateAvailable(_ messages: [ConversationMessage]) async throws -> AIReply
    {
      guard let prompt = messages.last else { throw AutomaticAIError.invalidHistory }
      let entries: [Transcript.Entry] = messages.dropLast().map { message in
        let segments: [Transcript.Segment] = [
          .text(Transcript.TextSegment(content: message.content))
        ]
        switch message.role {
        case .user: return .prompt(Transcript.Prompt(segments: segments))
        case .assistant: return .response(Transcript.Response(assetIDs: [], segments: segments))
        }
      }
      let session = LanguageModelSession(
        model: SystemLanguageModel.default, transcript: Transcript(entries: entries))
      do {
        let response = try await session.respond(to: prompt.content)
        try Task.checkCancellation()
        guard !response.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
          throw RouteFailure(.invalidResponse, code: "empty_apple_response")
        }
        return AIReply(
          text: response.content, model: "apple/system-language-model", provider: .appleOnDevice)
      } catch {
        try Task.checkCancellation()
        throw mapped(error)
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
  #endif
}
