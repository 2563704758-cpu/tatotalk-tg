import Foundation
import UIKit

/// 上次异常崩溃信息落盘；下次启动时上传 diag.crash
enum TatoTalkCrash {
    private static var crashURL: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("tt_last_crash.json")
    }

    static func install() {
        NSSetUncaughtExceptionHandler { ex in
            let info: [String: Any] = [
                "at": Date().timeIntervalSince1970,
                "kind": "exception",
                "name": ex.name.rawValue,
                "reason": ex.reason ?? "",
                "stack": String(ex.callStackSymbols.joined(separator: "\n").prefix(4000)),
            ]
            if let d = try? JSONSerialization.data(withJSONObject: info), let u = crashURL {
                try? d.write(to: u, options: .atomic)
            }
        }
    }

    static func uploadPendingIfAny() async {
        guard let u = crashURL, let d = try? Data(contentsOf: u) else { return }
        guard let obj = try? JSONSerialization.jsonObject(with: d) else { return }
        do {
            _ = try await APIClient.shared.ingest(kind: "diag.crash", data: obj)
            try? FileManager.default.removeItem(at: u)
        } catch {
            // 上传失败保留文件，下次启动再传
        }
    }

    private static func signpost(_ s: String) {}
}
