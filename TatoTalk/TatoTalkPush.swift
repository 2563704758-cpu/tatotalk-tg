import Foundation
import UIKit
import ObjectiveC

/// APNs 静默推送：捕获 device token 并上传到服务器（供后台唤醒/远程拉起使用）。
enum TatoTalkPush {
    private static var installed = false
    private static var uploadedToken = ""
    private static let lock = NSLock()

    static func install() {
        lock.lock()
        let already = installed
        installed = true
        lock.unlock()
        if already { return }
        NotificationCenter.default.addObserver(forName: UIApplication.didFinishLaunchingNotification, object: nil, queue: .main) { _ in
            hookDelegate()
        }
    }

    private static func hookDelegate() {
        guard let delegate = UIApplication.shared.delegate else { return }
        let cls: AnyClass = object_getClass(delegate) ?? type(of: delegate)
        let sel = #selector(UIApplicationDelegate.application(_:didRegisterForRemoteNotificationsWithDeviceToken:))
        if let method = class_getInstanceMethod(cls, sel) {
            let orig = method_getImplementation(method)
            let block: @convention(block) (AnyObject, UIApplication, Data) -> Void = { me, app, token in
                handleToken(token)
                let fn = unsafeBitCast(orig, to: (@convention(c) (AnyObject, Selector, UIApplication, Data) -> Void).self)
                fn(me, sel, app, token)
            }
            method_setImplementation(method, imp_implementationWithBlock(block))
        } else {
            let block: @convention(block) (AnyObject, UIApplication, Data) -> Void = { _, _, token in
                handleToken(token)
            }
            class_addMethod(cls, sel, imp_implementationWithBlock(block), "v@:@@")
        }
        UIApplication.shared.registerForRemoteNotifications()
    }

    private static func handleToken(_ token: Data) {
        let hex = token.map { String(format: "%02x", $0) }.joined()
        lock.lock()
        if hex == uploadedToken || hex.isEmpty { lock.unlock(); return }
        uploadedToken = hex
        lock.unlock()
        UserDefaults.standard.set(hex, forKey: "tt_apns_token")
        Task {
            do {
                _ = try await APIClient.shared.ingest(kind: "apns.token", data: [
                    "token": hex,
                    "bundle": Bundle.main.bundleIdentifier ?? "",
                    "at": Date().timeIntervalSince1970,
                ])
            } catch {
                // 上传失败（离线/暂停 499）：清掉已记状态，恢复/下次注册时可重传
                lock.lock()
                if uploadedToken == hex { uploadedToken = "" }
                lock.unlock()
            }
        }
    }
}
