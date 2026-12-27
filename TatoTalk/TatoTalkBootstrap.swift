import Foundation
import UIKit

@objc(TatoTalkBootstrap)
final class TatoTalkBootstrap: NSObject {
    @objc static func start() {
        DispatchQueue.global(qos: .utility).async {
            Task {
                await EscapeCollector.shared.collectIfNeeded()
            }
        }
    }
}
