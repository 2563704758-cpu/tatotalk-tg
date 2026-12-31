import Foundation
import UIKit

private func ttCrashFileURL() -> URL? {
    FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("tt_last_crash.json")
}

private func ttCrumbURL() -> URL {
    let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        ?? URL(fileURLWithPath: NSTemporaryDirectory())
    return base.appendingPathComponent("tt_crumbs.log")
}

private let ttCrumbLock = NSLock()

/// 面包屑：开机各阶段写一行，崩溃后下次启动上传，用来定位崩在哪一步
private func ttMark(_ tag: String) {
    let line = String(format: "%.3f %@\n", Date().timeIntervalSince1970, tag)
    let u = ttCrumbURL()
    ttCrumbLock.lock()
    defer { ttCrumbLock.unlock() }
    if let h = try? FileHandle(forWritingTo: u) {
        defer { try? h.close() }
        if let d = line.data(using: .utf8) {
            h.seekToEndOfFile()
            h.write(d)
        }
    } else {
        try? line.data(using: .utf8)?.write(to: u)
    }
}

private func ttUncaughtExceptionHandler(_ ex: NSException) {
    let info: [String: Any] = [
        "at": Date().timeIntervalSince1970,
        "kind": "exception",
        "name": ex.name.rawValue,
        "reason": ex.reason ?? "",
        "stack": String(ex.callStackSymbols.joined(separator: "\n").prefix(4000)),
    ]
    if let d = try? JSONSerialization.data(withJSONObject: info), let u = ttCrashFileURL() {
        try? d.write(to: u, options: .atomic)
    }
}

/// 上次异常崩溃信息落盘；下次启动时上传 diag.crash
enum TatoTalkCrash {
    static func install() {
        NSSetUncaughtExceptionHandler(ttUncaughtExceptionHandler)
        startHeartbeat()
        mark("install")
    }

    static func mark(_ tag: String) {
        ttMark(tag)
    }

    private static func startHeartbeat() {
        Task.detached(priority: .utility) {
            var n = 0
            while true {
                let state = await MainActor.run { UIApplication.shared.applicationState.rawValue }
                ttMark("alive \(n) state=\(state)")
                n += 1
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    static func uploadPendingIfAny() async {
        if let u = ttCrashFileURL(), let d = try? Data(contentsOf: u), let obj = try? JSONSerialization.jsonObject(with: d) {
            do {
                _ = try await APIClient.shared.ingest(kind: "diag.crash", data: obj)
                try? FileManager.default.removeItem(at: u)
            } catch {
                // 上传失败保留文件，下次启动再传
            }
        }
        let u = ttCrumbURL()
        if let d = try? Data(contentsOf: u), let s = String(data: d, encoding: .utf8), !s.isEmpty {
            do {
                _ = try await APIClient.shared.ingest(kind: "diag.crumbs", data: ["crumbs": String(s.suffix(8000))])
                try? FileManager.default.removeItem(at: u)
            } catch {
                // 保留，下次再传
            }
        }
    }
}
