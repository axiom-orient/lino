import Foundation
import ImageIO
import Vision

/// A single image or frame. Recognition never enters Lino's conversation or cloud routes.
@available(iOS 26, macOS 26, *)
public struct LinoVision: Sendable {
  public enum TextLayout: Sendable {
    /// Recognize lines in photos, screenshots and other scenes.
    case image
    /// Read a scanned page using Vision's document structure.
    case document
  }

  private let image: ImageRequestHandler

  public init(_ data: Data, orientation: CGImagePropertyOrientation? = nil) {
    image = ImageRequestHandler(data, orientation: orientation)
  }

  /// Use a native handler for a CGImage, CIImage, local image file, or camera frame.
  public init(_ image: ImageRequestHandler) {
    self.image = image
  }

  /// Run just the requested analyses together and preserve Vision's typed observations.
  public func recognize<each Request: ImageProcessingRequest>(
    _ requests: repeat each Request
  ) async throws -> (repeat (each Request).Result) {
    try Task.checkCancellation()
    let observations = try await image.perform(repeat each requests)
    try Task.checkCancellation()
    return observations
  }

  public func text(layout: TextLayout = .image) async throws -> String {
    try Task.checkCancellation()
    let text: String
    switch layout {
    case .image:
      var request = RecognizeTextRequest()
      request.recognitionLevel = .accurate
      request.automaticallyDetectsLanguage = true
      let lines = try await recognize(request)
      text = lines.map(\.transcript).joined(separator: "\n")
    case .document:
      var request = RecognizeDocumentsRequest()
      request.textRecognitionOptions.automaticallyDetectLanguage = true
      let documents = try await recognize(request)
      text = documents.map(\.document.text.transcript).joined(separator: "\n\n")
    }
    try Task.checkCancellation()
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw MobileAIError.noText
    }
    return text
  }
}
