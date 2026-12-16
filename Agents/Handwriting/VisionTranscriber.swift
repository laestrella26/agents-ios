// Ported from the earlier app (Shared/VisionTranscriber.swift), Nov 7 2026.
import Foundation
import Vision
import UIKit

enum VisionTranscriber {
    /// Run Vision's VNRecognizeTextRequest against a rendered image of the drawing.
    /// Returns the joined recognized text, or nil on failure.
    static func transcribe(image: UIImage) async -> String? {
        guard let cgImage = image.cgImage else { return nil }

        return await withCheckedContinuation { continuation in
            let request = VNRecognizeTextRequest { request, error in
                if let error = error {
                    print("Vision error: \(error)")
                    continuation.resume(returning: nil)
                    return
                }
                let observations = request.results as? [VNRecognizedTextObservation] ?? []
                let lines = observations.compactMap { $0.topCandidates(1).first?.string }
                let joined = lines.joined(separator: "\n")
                continuation.resume(returning: joined.isEmpty ? nil : joined)
            }
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            request.recognitionLanguages = ["en-US"]

            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try handler.perform([request])
                } catch {
                    print("Vision perform error: \(error)")
                    continuation.resume(returning: nil)
                }
            }
        }
    }
}
