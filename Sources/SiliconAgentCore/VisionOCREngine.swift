import Foundation
import Vision
import CoreVideo

/// Apple Vision 原生硬件加速 OCR 引擎（直接消费 IOSurface CVPixelBuffer，支持中英文与代码识别）
public final class VisionOCREngine: Sendable {
    public let recognitionLanguages: [String]
    public let usesAccurateLevel: Bool

    public init(
        recognitionLanguages: [String] = ["zh-Hans", "en-US"],
        usesAccurateLevel: Bool = true
    ) {
        self.recognitionLanguages = recognitionLanguages
        self.usesAccurateLevel = usesAccurateLevel
    }

    public func recognizeText(from pixelBuffer: CVPixelBuffer) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = usesAccurateLevel ? .accurate : .fast
        request.recognitionLanguages = recognitionLanguages
        request.usesLanguageCorrection = true

        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, options: [:])
        try handler.perform([request])

        guard let observations = request.results else { return "" }
        let lines = observations.compactMap { $0.topCandidates(1).first?.string }
        return lines.joined(separator: "\n")
    }
}
