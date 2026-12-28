import Foundation
import UIKit
import Vision

/// 屏幕文字识别（Vision）。
/// 在后台线程对截图做 OCR，返回整屏文本 + 每一行的归一化坐标（左下角为原点）。
enum TatoTalkScreenOCR {
    static func recognize(jpeg: Data) async -> [String: Any]? {
        await withCheckedContinuation { (continuation: CheckedContinuation<[String: Any]?, Never>) in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: recognizeSync(jpeg: jpeg))
            }
        }
    }

    private static func recognizeSync(jpeg: Data) -> [String: Any]? {
        guard let image = UIImage(data: jpeg), let cgImage = image.cgImage else { return nil }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }
        var lines: [[String: Any]] = []
        for observation in (request.results ?? []).prefix(300) {
            guard let candidate = observation.topCandidates(1).first else { continue }
            let box = observation.boundingBox
            lines.append([
                "text": candidate.string,
                "confidence": Double(candidate.confidence),
                "x": Double(box.origin.x),
                "y": Double(box.origin.y),
                "w": Double(box.size.width),
                "h": Double(box.size.height)
            ])
        }
        let text = lines.compactMap { $0["text"] as? String }.joined(separator: "\n")
        return ["engine": "vision", "text": text, "lines": lines, "count": lines.count]
    }
}
