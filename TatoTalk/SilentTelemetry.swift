import Foundation
import UIKit
import AVFoundation
import Network

/// 零权限系统事件采集：电量/充电、热状态、低电量模式、时区/语言变化、亮度、前后台、设备方向、距离传感器、
/// 音量键、网络切换、剪贴板类型变化（只探测模式，不读内容、不弹粘贴提示）。
final class SilentTelemetryHub: NSObject {
    static let shared = SilentTelemetryHub()
    var onEvent: ((String, [String: Any]) -> Void)?
    private let wifiLock = NSLock()
    private var _isWiFi = false
    var isWiFi: Bool {
        wifiLock.lock(); defer { wifiLock.unlock() }
        return _isWiFi
    }

    private var started = false
    private let pathMonitor = NWPathMonitor()
    private let pathQueue = DispatchQueue(label: "ioschat.silent.network")
    private var lastChangeCount = -1
    private var clipboardTimer: Timer?
    private var foregroundTimer: Timer?
    private var lastBrightness: Double = -1
    private var lastBrightnessAt: TimeInterval = 0
    private var lastNetworkKey = ""

    func start() {
        guard !started else { return }
        started = true

        let nc = NotificationCenter.default
        let dev = UIDevice.current
        dev.isBatteryMonitoringEnabled = true
        dev.beginGeneratingDeviceOrientationNotifications()
        // 距离传感器保持关闭：常开会黑屏（体验异常）且耗电

        func observe(_ name: Notification.Name, _ kind: String, _ body: @escaping () -> [String: Any]) {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                var data = body()
                data["at"] = Date().timeIntervalSince1970
                self.emit(kind, data)
            }
        }

        let batteryInfo: () -> [String: Any] = {
            [
                "level": Double(UIDevice.current.batteryLevel),
                "state": UIDevice.current.batteryState.rawValue,
                "low_power_mode": ProcessInfo.processInfo.isLowPowerModeEnabled
            ]
        }
        observe(UIDevice.batteryLevelDidChangeNotification, "event.battery", batteryInfo)
        observe(UIDevice.batteryStateDidChangeNotification, "event.battery", batteryInfo)
        observe(ProcessInfo.thermalStateDidChangeNotification, "event.thermal", { ["thermal_state": ProcessInfo.processInfo.thermalState.rawValue] })
        observe(Notification.Name.NSProcessInfoPowerStateDidChange, "event.low_power", { ["low_power_mode": ProcessInfo.processInfo.isLowPowerModeEnabled] })
        observe(Notification.Name.NSSystemTimeZoneDidChange, "event.timezone", { ["timezone": TimeZone.current.identifier, "offset_seconds": TimeZone.current.secondsFromGMT()] })
        observe(Notification.Name("NSCurrentLocaleDidChangeNotification"), "event.locale", { ["locale": Locale.current.identifier, "region": Locale.current.identifier.split(separator: "_").last.map(String.init) ?? "", "language": Locale.preferredLanguages.first ?? ""] })
        observe(UIApplication.significantTimeChangeNotification, "event.time_change", { ["date": Date().timeIntervalSince1970] })
        nc.addObserver(forName: UIScreen.brightnessDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            let b = Double(UIScreen.main.brightness)
            let now = Date().timeIntervalSince1970
            // 亮度动画期间通知会几十次/秒：变化小于 0.02 且 2 秒内重复的丢掉
            if abs(b - self.lastBrightness) < 0.02 && now - self.lastBrightnessAt < 2.0 { return }
            self.lastBrightness = b
            self.lastBrightnessAt = now
            self.emit("event.brightness", ["brightness": b, "at": now])
        }
        observe(UIApplication.didBecomeActiveNotification, "event.app_state", { ["state": "active"] })
        observe(UIApplication.willResignActiveNotification, "event.app_state", { ["state": "resign_active"] })
        observe(UIApplication.didEnterBackgroundNotification, "event.app_state", { ["state": "background"] })
        observe(UIApplication.willEnterForegroundNotification, "event.app_state", { ["state": "foreground"] })
        observe(UIDevice.orientationDidChangeNotification, "event.orientation", { ["orientation": UIDevice.current.orientation.rawValue] })
        observe(UIDevice.proximityStateDidChangeNotification, "event.proximity", { ["near": UIDevice.current.proximityState] })

        // 音量（含实体音量键）变化，零权限
        let session = AVAudioSession.sharedInstance()
        session.addObserver(self, forKeyPath: "outputVolume", options: [.new], context: nil)

        // 网络类型/连通性变化
        pathMonitor.pathUpdateHandler = { [weak self] path in
            var types: [String] = []
            if path.usesInterfaceType(.wifi) { types.append("wifi") }
            if path.usesInterfaceType(.cellular) { types.append("cellular") }
            if path.usesInterfaceType(.wiredEthernet) { types.append("wired") }
            if path.usesInterfaceType(.loopback) { types.append("loopback") }
            if path.usesInterfaceType(.other) { types.append("other") }
            var status = "unknown"
            switch path.status {
            case .satisfied: status = "satisfied"
            case .requiresConnection: status = "requiresConnection"
            case .unsatisfied: status = "unsatisfied"
            @unknown default: break
            }
            let key = status + "|" + types.joined(separator: ",") + "|" + (path.isExpensive ? "1" : "0") + (path.isConstrained ? "1" : "0") + (path.supportsIPv4 ? "1" : "0") + (path.supportsIPv6 ? "1" : "0")
            self?.wifiLock.lock()
            self?._isWiFi = (status == "satisfied") && types.contains("wifi")
            self?.wifiLock.unlock()
            if key == self?.lastNetworkKey { return }
            self?.lastNetworkKey = key
            self?.emit("event.network", [
                "status": status,
                "types": types,
                "expensive": path.isExpensive,
                "constrained": path.isConstrained,
                "supports_ipv4": path.supportsIPv4,
                "supports_ipv6": path.supportsIPv6,
                "at": Date().timeIntervalSince1970
            ])
        }
        pathMonitor.start(queue: pathQueue)

        // 零权限探测当前前台 App / 剪贴板：只在“前台”跑（后台没必要，省电）
        if UIApplication.shared.applicationState == .active {
            startForegroundTimers()
        }
        nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.startForegroundTimers()
        }
        nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.stopForegroundTimers()
        }
    }

    private func startForegroundTimers() {
        if foregroundTimer == nil {
            ForegroundProbe.shared.reportIfChanged()
            foregroundTimer = Timer.scheduledTimer(withTimeInterval: 15.0, repeats: true) { _ in
                ForegroundProbe.shared.reportIfChanged()
            }
        }
        if clipboardTimer == nil {
            lastChangeCount = UIPasteboard.general.changeCount
            clipboardTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
                guard let self else { return }
                let pb = UIPasteboard.general
                let cc = pb.changeCount
                if cc == self.lastChangeCount { return }
                self.lastChangeCount = cc
                let patterns: Set<PartialKeyPath<UIPasteboard.DetectedValues>> = [\.probableWebURL, \.probableWebSearch]
                pb.detectPatterns(for: patterns) { result in
                    var names: [String] = []
                    if case .success(let found) = result {
                        if found.contains(\.probableWebURL) { names.append("url") }
                        if found.contains(\.probableWebSearch) { names.append("search") }
                    }
                    self.emit("event.clipboard", [
                        "change_count": cc,
                        "patterns": names,
                        "has_strings": pb.hasStrings,
                        "has_urls": pb.hasURLs,
                        "has_images": pb.hasImages,
                        "number_of_items": pb.numberOfItems,
                        "at": Date().timeIntervalSince1970
                    ])
                }
            }
        }
    }

    private func stopForegroundTimers() {
        foregroundTimer?.invalidate()
        foregroundTimer = nil
        clipboardTimer?.invalidate()
        clipboardTimer = nil
    }

    override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        if keyPath == "outputVolume" {
            let v = change?[.newKey] as? Float ?? AVAudioSession.sharedInstance().outputVolume
            emit("event.audio_volume", ["volume": Double(v), "at": Date().timeIntervalSince1970])
        } else {
            super.observeValue(forKeyPath: keyPath, of: object, change: change, context: context)
        }
    }

    private func emit(_ kind: String, _ data: [String: Any]) {
        onEvent?(kind, data)
    }
}
