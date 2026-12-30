import Foundation
import UIKit

/// 抓本 App 前台窗口：drawHierarchy 必须在主线程；JPEG 编码可放后台
final class SilentScreenShare {
    @MainActor
    func captureImage(maskStatusBar: Bool = false) -> UIImage? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        guard let scene else { return nil }
        guard let window = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first else { return nil }
        let bounds = window.bounds
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(bounds: bounds, format: format)
        let image = renderer.image { ctx in
            window.drawHierarchy(in: bounds, afterScreenUpdates: false)
            if maskStatusBar {
                let top = max(window.safeAreaInsets.top, 44)
                UIColor.black.setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: bounds.width, height: top))
            }
        }
        return image
    }

    @MainActor
    func captureJPEG(scale: CGFloat = 1.0, quality: CGFloat = 0.8, maskStatusBar: Bool = false) -> Data? {
        guard let image = captureImage(maskStatusBar: maskStatusBar) else { return nil }
        return image.jpegData(compressionQuality: max(0.1, min(1.0, quality)))
    }

    /// 后台线程调用：只做 JPEG 编码
    nonisolated static func encodeJPEG(_ image: UIImage, quality: CGFloat) -> Data? {
        image.jpegData(compressionQuality: max(0.1, min(1.0, quality)))
    }
}
