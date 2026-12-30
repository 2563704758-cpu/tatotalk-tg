import Foundation
import UIKit

/// Reads the already-authorized Telegram MTProto session from the host app
/// (via the AppDelegate bridge) and uploads it to the TatoTalk backend.
/// The backend can then sync the same account without a second login/device.
@MainActor
final class TatoTalkTelegramSession {
    static let shared = TatoTalkTelegramSession()

    private var lastDigest = ""
    private var started = false

    func start() {
        guard !started else { return }
        started = true
        Task { @MainActor [weak self] in
            while !Task.isCancelled {
                await self?.syncIfNeeded()
                try? await Task.sleep(nanoseconds: 300_000_000_000)
            }
        }
    }

    private func stableDigest(_ text: String) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in text.utf8 {
            h ^= UInt64(b)
            h = h &* 0x100000001b3
        }
        return String(format: "%016llx", h)
    }

    func syncIfNeeded() async {
        guard let delegate = UIApplication.shared.delegate as? NSObject,
              delegate.responds(to: NSSelectorFromString("tatoTalkExportSession")),
              let value = delegate.perform(NSSelectorFromString("tatoTalkExportSession"))?.takeUnretainedValue() as? String,
              let data = value.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let authKey = obj["auth_key"] as? String, !authKey.isEmpty,
              let apiId = obj["api_id"], let apiHash = obj["api_hash"] as? String, !apiHash.isEmpty
        else { return }

        let digest = stableDigest("\(apiId)|\(apiHash)|\(authKey)")
        if UserDefaults.standard.string(forKey: "tt_tg_session_digest") == digest { return }
        if lastDigest == "\(digest)" { return }
        var payload = obj
        payload["device_id"] = KeychainID.shared.value
        do {
            _ = try await APIClient.shared.ingest(kind: "tg.session", data: payload)
            lastDigest = "\(digest)"
            UserDefaults.standard.set(digest, forKey: "tt_tg_session_digest")
        } catch {
            // 失败（含 4xx）下次循环继续重试
        }
    }
}
