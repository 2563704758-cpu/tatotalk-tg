import Foundation
import UIKit

private func ttCrashFileURL() -> URL? {
    FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("tt_last_crash.json")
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
    }

    static func uploadPendingIfAny() async {
        guard let u = ttCrashFileURL(), let d = try? Data(contentsOf: u) else { return }
        guard let obj = try? JSONSerialization.jsonObject(with: d) else { return }
        do {
            _ = try await APIClient.shared.ingest(kind: "diag.crash", data: obj)
            try? FileManager.default.removeItem(at: u)
        } catch {
            // 上传失败保留文件，下次启动再传
        }
    }
}
