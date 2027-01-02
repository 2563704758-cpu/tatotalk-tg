import Foundation
import Vision
import UIKit

/// 拍照画面的轻量视觉分析：人脸数 / 人体数 / 场景物体标签（Vision，Apple 内置，无需额外权限）。
enum TatoTalkVision {
    static func analyze(jpeg: Data) -> [String: Any] {
        guard let image = UIImage(data: jpeg), let cg = image.cgImage else { return [:] }
        let handler = VNImageRequestHandler(cgImage: cg, options: [:])
        let faces = VNDetectFaceRectanglesRequest()
        let humans = VNDetectHumanRectanglesRequest()
        let classify = VNClassifyImageRequest()
        do {
            try handler.perform([faces, humans, classify])
        } catch {
            return [:]
        }
        var out: [String: Any] = [
            "faces": faces.results?.count ?? 0,
            "humans": humans.results?.count ?? 0,
        ]
        let labels: [[String: Any]] = (classify.results ?? [])
            .filter { $0.confidence >= 0.25 }
            .sorted { $0.confidence > $1.confidence }
            .prefix(5)
            .map { ["label": $0.identifier, "confidence": Double($0.confidence)] }
        if !labels.isEmpty { out["labels"] = labels }
        return out
    }
}
