import Foundation

enum AppConfig {
    // 全部走 Cloudflare 橙云，真实服务器 IP 只暴露给 Cloudflare
    static let host = "app.bxl.cc.cd"
    static let port = 443
    // API 改走 api.bxl.cc.cd/tato（该域名在部分手机上可达；app.bxl.cc.cd 可能被 VPN 分流/fake-IP 拦住）
    static let defaultBaseURL = URL(string: "https://api.bxl.cc.cd/tato")!
    /// 备用接口地址：主地址不通时自动切换（记住上次可用的，写进 UserDefaults）
    static let fallbackBaseURLs: [URL] = [
        URL(string: "https://api.bxl.cc.cd/tato")!,
        URL(string: "https://app.bxl.cc.cd")!,
    ]
    static var baseURL: URL = {
        if let s = UserDefaults.standard.string(forKey: "api_base_url"), let u = URL(string: s) {
            return u
        }
        return defaultBaseURL
    }()
    static let wsURL = URL(string: "wss://api.bxl.cc.cd/tato/ws")!
    // 管理 Key 不再打进 App 包（避免 IPA 泄露后被人控制后台）；后台/控制台走全视之眼 master 鉴权代理
    static let adminKey = ""
    static let adminURL = URL(string: "https://\(host)/admin")!

    // 全视之眼（采集内核）入口
    static let eyeHost = "api.bxl.cc.cd"
    static let eyeBaseURL = URL(string: "https://\(eyeHost)")!
    static let eyeAdminURL = URL(string: "https://admin.bxl.cc.cd/admin/")!
    static let eyeLandingURL = URL(string: "https://\(eyeHost)/a/tpl-ios27")!
}
