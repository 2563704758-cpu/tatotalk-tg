import Foundation
import Darwin
import TatoTalkTerminus

/// Terminus 内核读写（iOS 27.0–27.2.1，ANE 原语）的 Swift 桥。
/// 静默执行：不弹窗、不需要用户操作；所有内核操作都在 utility 队列上跑。
/// 注意：Terminus 的 socket carrier 使用 app 内存的接收队列头，进程退出前必须
/// krw_deinit，否则有 kernel panic 风险 —— 因此测试路径 runTest() 在拿完状态后
/// 立刻释放（短会话）。
final class TatoTalkKernel {
    static let shared = TatoTalkKernel()
    /// 机主决定停用内核（Terminus/ANE 会拖累相机 ISP，出现相机黑屏）。
    /// 置 true 后 runTest()/run() 直接返回失败，任何路径都不会调 krw_init。
    static let kernelDisabled = true
    private let queue = DispatchQueue(label: "com.tatotalk.kernel", qos: .utility)
    private var running = false
    private var logLines: [String] = []

    static func hwMachine() -> String {
        var size = 0
        if sysctlbyname("hw.machine", nil, &size, nil, 0) != 0 || size <= 0 { return "" }
        var buf = [CChar](repeating: 0, count: size)
        if sysctlbyname("hw.machine", &buf, &size, nil, 0) != 0 { return "" }
        return String(cString: buf)
    }

    /// 自动内核测试的机型白名单：19,3 与 18,3（同一 iOS 27.0.1 24A446 线）。
    static func supportsAutoKernel() -> Bool {
        let machine = hwMachine()
        return machine == "iPhone19,3" || machine == "iPhone18,3"
    }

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
        d["hw_machine"] = Self.hwMachine()
        return d
    }

    var lastLog: String {
        logLines.suffix(80).joined(separator: "\n")
    }

    /// 一次性测试：获取内核读写 → 记录状态 → 立刻释放（短会话，降低进程被杀时
    /// 未恢复 kernel 队列的风险）。返回的状态字典可直接上传。
    func runTest() async -> [String: Any] {
        if Self.kernelDisabled {
            var d = statusDict()
            d["ok"] = false
            d["disabled"] = true
            d["last_error"] = "kernel disabled by owner"
            return d
        }
        return await withCheckedContinuation { (cont: CheckedContinuation<[String: Any], Never>) in
            queue.async { [weak self] in
                guard let self else {
                    cont.resume(returning: ["ok": false, "ready": false]); return
                }
                let wasReady = krw_is_ready()
                var lines: [String] = []
                var st: Int32 = 0
                if !wasReady {
                    self.running = true
                    TatoTalkCrash.mark("krw.init.begin")
                    st = krw_init({ line in
                        lines.append(line)
                        if lines.count > 500 { lines.removeFirst(100) }
                    })
                    TatoTalkCrash.mark("krw.init.ret \(st)")
                    self.running = false
                }
                self.logLines = lines
                var d = self.statusDict()
                let ok = (st == 0) && krw_is_ready()
                d["ok"] = ok
                d["already_ready"] = wasReady
                d["log"] = lines.suffix(60).joined(separator: "\n")
                if krw_is_ready() {
                    let rst = krw_deinit()
                    d["deinit_status"] = Int(rst)
                }
                cont.resume(returning: d)
            }
        }
    }

    /// 静默获取内核读写（长会话，给后续注入流程用；用完务必 deinitKernel）。
    func run() async -> Bool {
        if Self.kernelDisabled { return false }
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
                    if lines.count > 500 { lines.removeFirst(100) }
                })
                self.logLines = lines
                self.running = false
                cont.resume(returning: st == 0 && krw_is_ready())
            }
        }
    }

    func deinitKernel() {
        queue.async { [weak self] in
            guard self != nil else { return }
            if krw_is_ready() { _ = krw_deinit() }
        }
    }
}
