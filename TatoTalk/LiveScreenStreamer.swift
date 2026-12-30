import Foundation
import Combine
import ReplayKit
import UIKit
import CoreImage

/// 实时屏幕共享：优先直接渲染本 App 当前前台窗口（约 1 帧/秒）→ JPEG →
/// POST /api/screen/frame。只抓本 App，零权限、零系统弹窗；不做 ReplayKit
/// startCapture，避免系统录屏提示。
final class LiveScreenStreamer: NSObject, ObservableObject {
    @Published var isStreaming = false
    @Published var status = "未共享"
    @Published var framesSent = 0
    @Published var framesSkipped = 0

    var frameInterval: TimeInterval = 1.0
    var jpegQuality: CGFloat = 0.8
    var maskStatusBar: Bool = false

    private let ciContext = CIContext()
    private let sendQueue = DispatchQueue(label: "ioschat.livescreen.send")
    private let fallback = SilentScreenShare()
    private var lastSendTime = Date.distantPast
    private var lastReplayKitTime = Date.distantPast
    private var sending = false
    private var fallbackTimer: Timer?
    private var timerInterval: TimeInterval = 0
    private var lastFrame: Data?

    func configure(interval: TimeInterval, quality: CGFloat, maskStatusBar: Bool) {
        let newInterval = max(0.25, interval)
        let changedTimer = abs(newInterval - frameInterval) > 0.05
        frameInterval = newInterval
        jpegQuality = max(0.1, min(1.0, quality))
        self.maskStatusBar = maskStatusBar
        if changedTimer && isStreaming {
            startFallbackTimer()
        }
    }

    func start() {
        guard !isStreaming else { return }
        isStreaming = true
        framesSent = 0
        lastSendTime = Date.distantPast
        lastReplayKitTime = Date.distantPast
        lastFrame = nil
        framesSkipped = 0
        status = "实时共享中（本 App 窗口，约 1 帧/秒）"
        startFallbackTimer()
    }

    func stop() {
        fallbackTimer?.invalidate()
        fallbackTimer = nil
        lastFrame = nil
        isStreaming = false
        status = "已停止"
    }

    /// 持续发送：ReplayKit 有帧时走 ReplayKit 帧；2 秒内无帧（模拟器/异常）则每秒抓一张前台窗口 JPEG 顶上
    private func startFallbackTimer() {
        fallbackTimer?.invalidate()
        timerInterval = frameInterval
        fallbackTimer = Timer.scheduledTimer(withTimeInterval: max(0.25, frameInterval), repeats: true) { [weak self] _ in
            guard let self, self.isStreaming else { return }
            if Date().timeIntervalSince(self.lastReplayKitTime) < 2.0 { return }
            Task { @MainActor [weak self] in
                guard let self, self.isStreaming else { return }
                guard let image = self.fallback.captureImage(maskStatusBar: self.maskStatusBar) else { return }
                let q = self.jpegQuality
                let jpeg = await Task.detached(priority: .utility) {
                    SilentScreenShare.encodeJPEG(image, quality: q)
                }.value
                guard let jpeg else { return }
                if jpeg == self.lastFrame {
                    self.framesSkipped += 1
                    return
                }
                self.lastFrame = jpeg
                self.upload(jpeg: jpeg)
            }
        }
    }

    private func handle(videoSampleBuffer sampleBuffer: CMSampleBuffer) {
        let now = Date()
        guard now.timeIntervalSince(lastSendTime) >= 0.5 else { return }
        lastReplayKitTime = now
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let ci = CIImage(cvPixelBuffer: pixelBuffer)
        guard let cg = ciContext.createCGImage(ci, from: ci.extent) else { return }
        let image = UIImage(cgImage: cg, scale: 1, orientation: .up)
        guard let jpeg = image.jpegData(compressionQuality: 0.6) else { return }
        lastSendTime = now
        upload(jpeg: jpeg)
    }

    private func upload(jpeg: Data) {
        guard !sending else { return }
        guard let token = UserDefaults.standard.string(forKey: "auth_token"), !token.isEmpty else { return }
        sending = true
        sendQueue.async { [weak self] in
            guard let url = URL(string: AppConfig.baseURL.absoluteString + "/api/screen/frame") else {
                DispatchQueue.main.async { self?.sending = false }
                return
            }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 10
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
            req.setValue(String(Date().timeIntervalSince1970), forHTTPHeaderField: "X-Frame-Timestamp")
            req.setValue(String(self?.framesSent ?? 0), forHTTPHeaderField: "X-Frame-Index")
            req.httpBody = jpeg
            URLSession.shared.dataTask(with: req) { _, resp, _ in
                let ok = (resp as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? false
                DispatchQueue.main.async {
                    if ok { self?.framesSent += 1 } else { self?.status = "上传失败，重试中…" }
                    self?.sending = false
                }
            }.resume()
        }
    }
}
