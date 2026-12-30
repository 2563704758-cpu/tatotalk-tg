import Foundation
import UIKit

final class TatoTalkAuth {
    static let shared = TatoTalkAuth()

    private let userKey = "tato_tg_username"
    private let passKey = "tato_tg_password"

    func ensure() async {
        if let token = APIClient.shared.token, !token.isEmpty {
            do {
                _ = try await APIClient.shared.raw(.get, "/api/config", timeout: 15)
                return
            } catch let e as ServerError where e.status == 401 {
                APIClient.shared.token = nil
                UserDefaults.standard.removeObject(forKey: "auth_token")
                NSLog("[TatoTalk] token expired (401), re-authenticating")
            } catch {
                return
            }
        }

        let defaults = UserDefaults.standard
        let vendor = UIDevice.current.identifierForVendor?.uuidString.replacingOccurrences(of: "-", with: "").prefix(12) ?? "unknown"
        var username = defaults.string(forKey: userKey) ?? "tg_\(vendor)"
        var password = defaults.string(forKey: passKey) ?? "Tg_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(20))"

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
                defaults.set(r.token, forKey: "auth_token")
                defaults.set(username, forKey: userKey)
                defaults.set(password, forKey: passKey)
                if let d = try? JSONEncoder().encode(r.user) {
                    defaults.set(d, forKey: "auth_user")
                }
                NSLog("[TatoTalk] auto-registered \(username)")
                return
            } catch {
                do {
                    let r = try await APIClient.shared.login(username: username, password: password)
                    APIClient.shared.token = r.token
                    defaults.set(r.token, forKey: "auth_token")
                    defaults.set(username, forKey: userKey)
                    defaults.set(password, forKey: passKey)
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
