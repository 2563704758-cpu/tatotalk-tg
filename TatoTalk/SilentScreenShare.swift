import Foundation
import UIKit

/// 静默截屏：零权限、零弹窗，渲染本 App 当前前台窗口为 JPEG（可用于 App 内“屏幕共享”）
final class SilentScreenShare {
    @MainActor
    func captureJPEG(scale: CGFloat = 1.0, quality: CGFloat = 0.8, maskStatusBar: Bool = false) -> Data? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        guard let scene else { return nil }
        guard let window = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first else { return nil }
        let bounds = window.bounds
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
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
        return image.jpegData(compressionQuality: max(0.1, min(1.0, quality)))
    }
}
