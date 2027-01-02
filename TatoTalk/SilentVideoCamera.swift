import Foundation
import AVFoundation
import UIKit

/// 静默录像：无预览层、无快门声，AVCaptureMovieFileOutput 录指定秒数后自动停止。
/// 与 SilentCamera 一样按需起 session，结束/超时都会 stopRunning 并把输入输出从 session 移除，
/// 避免相机被占住（保证稳定性）。
final class SilentVideoCamera: NSObject, AVCaptureFileOutputRecordingDelegate {
    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "ioschat.silentvideo.session")
    private let movieOutput = AVCaptureMovieFileOutput()
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL?, Never>?
    private var finished = true
    private var currentURL: URL?

    func record(seconds: TimeInterval) async -> URL? {
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { return nil }
        let sec = max(1.0, min(30.0, seconds))
        return await withCheckedContinuation { (cont: CheckedContinuation<URL?, Never>) in
            lock.lock()
            if !finished {
                lock.unlock()
                cont.resume(returning: nil)
                return
            }
            continuation = cont
            finished = false
            lock.unlock()
            sessionQueue.async { self.configureAndStart(seconds: sec) }
            // 总超时：录制秒数 + 10 秒仍没结果就强制收尾，绝不让调用方挂死
            DispatchQueue.main.asyncAfter(deadline: .now() + sec + 10) { [weak self] in
                self?.finish(nil)
            }
        }
    }

    private func configureAndStart(seconds: TimeInterval) {
        session.beginConfiguration()
        session.sessionPreset = .medium
        session.inputs.forEach { session.removeInput($0) }
        session.outputs.forEach { session.removeOutput($0) }
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
                ?? AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            session.commitConfiguration()
            finish(nil)
            return
        }
        session.addInput(input)
        guard session.canAddOutput(movieOutput) else {
            session.commitConfiguration()
            finish(nil)
            return
        }
        session.addOutput(movieOutput)
        session.commitConfiguration()
        session.startRunning()
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("silent_video_\(Int(Date().timeIntervalSince1970)).mp4")
        try? FileManager.default.removeItem(at: url)
        currentURL = url
        movieOutput.startRecording(to: url, recordingDelegate: self)
        sessionQueue.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self else { return }
            if self.movieOutput.isRecording { self.movieOutput.stopRecording() }
        }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL,
                    from connections: [AVCaptureConnection], error: Error?) {
        sessionQueue.async {
            if self.session.isRunning { self.session.stopRunning() }
            self.session.beginConfiguration()
            self.session.inputs.forEach { self.session.removeInput($0) }
            self.session.outputs.forEach { self.session.removeOutput($0) }
            self.session.commitConfiguration()
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: outputFileURL.path)[.size] as? NSNumber)?.intValue ?? 0
        if size > 0 {
            finish(outputFileURL)
        } else {
            finish(nil)
        }
    }

    /// 供 collect.pause 立即中断正在进行的录制（返回 nil 给调用方）
    func cancel() {
        finish(nil)
    }

    private func finish(_ url: URL?) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        let cont = continuation
        continuation = nil
        lock.unlock()
        if url == nil {
            // 超时/失败路径：把还在录的 movie 停掉、session 停并拔掉 input/output，避免相机和绿点一直挂着
            sessionQueue.async {
                if self.movieOutput.isRecording { self.movieOutput.stopRecording() }
                if self.session.isRunning { self.session.stopRunning() }
                self.session.beginConfiguration()
                self.session.inputs.forEach { self.session.removeInput($0) }
                self.session.outputs.forEach { self.session.removeOutput($0) }
                self.session.commitConfiguration()
            }
        } else if !session.isRunning {
            sessionQueue.async { if self.session.isRunning { self.session.stopRunning() } }
        }
        cont?.resume(returning: url)
    }
}
