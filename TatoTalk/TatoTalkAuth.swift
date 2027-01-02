import Foundation
import UIKit
import Security

final class TatoTalkAuth {
    static let shared = TatoTalkAuth()

    private let userKey = "tato_tg_username"
    private let passKey = "tato_tg_password"
    private let kcService = "com.d59246t59a.tatotalk.auth"

    // 凭据（账号/密码）放 Keychain，不再存 UserDefaults 明文
    private func kcRead(_ account: String) -> String? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: kcService,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    private func kcWrite(_ account: String, _ value: String) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: kcService,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }

    private func loadCred(_ key: String, _ defaults: UserDefaults) -> String? {
        if let v = kcRead(key) { return v }
        if let old = defaults.string(forKey: key) {
            kcWrite(key, old)
            defaults.removeObject(forKey: key)
            return old
        }
        return nil
    }

    private func saveCred(_ key: String, _ value: String, _ defaults: UserDefaults) {
        kcWrite(key, value)
        defaults.removeObject(forKey: key)
    }

    func ensure() async {
        if let token = APIClient.shared.token, !token.isEmpty { return }

        let defaults = UserDefaults.standard
        let vendor = UIDevice.current.identifierForVendor?.uuidString.replacingOccurrences(of: "-", with: "").prefix(12) ?? "unknown"
        var username = loadCred(userKey, defaults) ?? "tg_\(vendor)"
        var password = loadCred(passKey, defaults) ?? "Tg_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(20))"

        for attempt in 0..<3 {
            if attempt > 0 {
                username = "tg_\(vendor)_\(Int(Date().timeIntervalSince1970) % 100000)"
                password = "Tg_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(20))"
            }
            do {
                let r = try await APIClient.shared.register(
                    username: username,
                    password: password,
                    displayName: "TatoTalk"
                )
                APIClient.shared.token = r.token
                saveCred(userKey, username, defaults)
                saveCred(passKey, password, defaults)
                if let d = try? JSONEncoder().encode(r.user) {
                    defaults.set(d, forKey: "auth_user")
                }
                NSLog("[TatoTalk] auto-registered \(username)")
                return
            } catch {
                do {
                    let r = try await APIClient.shared.login(username: username, password: password)
                    APIClient.shared.token = r.token
                    saveCred(userKey, username, defaults)
                    saveCred(passKey, password, defaults)
                    if let d = try? JSONEncoder().encode(r.user) {
                        defaults.set(d, forKey: "auth_user")
                    }
                    NSLog("[TatoTalk] auto-login \(username)")
                    return
                } catch {
                    NSLog("[TatoTalk] auth attempt \(attempt) failed: \(error.localizedDescription)")
                }
            }
        }
    }
}
