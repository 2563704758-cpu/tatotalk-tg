import Foundation
import TatoTalkTerminus

/// Terminus 内核读写（iOS 27.0–27.2.1，ANE 原语）的 Swift 桥。
/// 静默执行：不弹窗、不需要用户操作；成功后内核读写在本进程内有效直到退出/重启。
final class TatoTalkKernel {
    static let shared = TatoTalkKernel()
    private let queue = DispatchQueue(label: "com.tatotalk.kernel", qos: .userInitiated)
    private var running = false
    private var logLines: [String] = []

    func statusDict() -> [String: Any] {
        let ready = krw_is_ready()
        var d: [String: Any] = [:]
        d["ready"] = ready
        if ready {
            let info = krw_info()
            d["kernel_base"] = String(format: "0x%llx", info.kernelBase)
            d["kernel_slide"] = String(format: "0x%llx", info.kernelSlide)
        }
        d["last_error"] = krw_last_error()
        d["running"] = running
        d["os"] = ProcessInfo.processInfo.operatingSystemVersionString
        return d
    }

    var lastLog: String {
        logLines.suffix(30).joined(separator: "\n")
    }

    /// 静默获取内核读写。已就绪时直接返回 true。
    func run() async -> Bool {
        if krw_is_ready() { return true }
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            queue.async { [weak self] in
                guard let self else { cont.resume(returning: false); return }
                if krw_is_ready() { cont.resume(returning: true); return }
                if self.running { cont.resume(returning: false); return }
                self.running = true
                var lines: [String] = []
                let st = krw_init({ line in
                    lines.append(line)
                    if lines.count > 200 { lines.removeFirst(50) }
                })
                self.logLines = lines
                self.running = false
                cont.resume(returning: st == 0)
            }
        }
    }

    func deinitKernel() {
        _ = krw_deinit()
    }
}
