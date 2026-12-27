import Foundation
import UIKit

@_cdecl("TatoTalkStart")
public func TatoTalkStart() {
    DispatchQueue.global(qos: .utility).async {
        Task {
            await EscapeCollector.shared.collectIfNeeded()
        }
    }
}
