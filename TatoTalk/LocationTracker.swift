import Foundation
import Combine
import CoreLocation
import UIKit

/// 实时定位：前台 + 后台持续定位，缓冲后每 15 秒批量上传到 /api/ingest（kind = location.live）
final class LocationTracker: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var isTracking = false
    @Published var status = "未开启"
    @Published var uploadedCount = 0
    @Published var lastLocation: CLLocation?
    @Published var lastUploadError: String?

    private let manager = CLLocationManager()
    private var buffer: [[String: Any]] = []
    private var flushTimer: Timer?
    private var flushing = false
    private var lastProbeAt: TimeInterval = 0

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        manager.distanceFilter = 25
        manager.activityType = .other
        manager.pausesLocationUpdatesAutomatically = false
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = false
        // 前台 10 米精度 / 后台 100 米 + 50 米阈值（轨迹够用，省电）
        NotificationCenter.default.addObserver(self, selector: #selector(appStateChanged), name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(appStateChanged), name: UIApplication.didEnterBackgroundNotification, object: nil)
        applyAccuracyForState()
        if UserDefaults.standard.bool(forKey: "gps_tracking_enabled") {
            DispatchQueue.main.async { [weak self] in self?.start() }
        }
    }

    @objc private func appStateChanged() {
        applyAccuracyForState()
    }

    private func applyAccuracyForState() {
        if UIApplication.shared.applicationState == .active {
            manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
            manager.distanceFilter = 25
        } else {
            manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
            manager.distanceFilter = 50
        }
    }

    func start() {
        UserDefaults.standard.set(true, forKey: "gps_tracking_enabled")
        isTracking = true
        switch manager.authorizationStatus {
        case .notDetermined:
            status = "申请定位权限…"
            manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse:
            status = "升级为始终允许（后台持续定位）…"
            manager.requestAlwaysAuthorization()
        case .authorizedAlways:
            status = "实时定位中…"
        case .denied, .restricted:
            status = "定位权限已被拒绝，请到系统设置里开启"
        @unknown default:
            break
        }
        manager.startUpdatingLocation()
        startTimer()
    }

    func stop() {
        UserDefaults.standard.set(false, forKey: "gps_tracking_enabled")
        isTracking = false
        manager.stopUpdatingLocation()
        flushTimer?.invalidate()
        flushTimer = nil
        status = "已停止"
        flush()
    }

    /// 显著位置变化监控（系统级）：App 被用户划掉后，位置发生显著变化（换基站/移动几百米以上）时
    /// 系统会把 App 在后台重新拉起（需要「始终允许」定位权限 + location 后台模式）。
    /// 启动时就挂上，不依赖 gps.on；这是无内核、无扩展的官方机制。
    func startSignificantMonitoring() {
        guard manager.authorizationStatus == .authorizedAlways else { return }
        manager.startMonitoringSignificantLocationChanges()
    }

    func flushNow() {
        flush()
    }

    private func startTimer() {
        guard flushTimer == nil else { return }
        flushTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.flush()
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        switch manager.authorizationStatus {
        case .authorizedWhenInUse:
            if isTracking {
                status = "升级为始终允许（后台持续定位）…"
                manager.requestAlwaysAuthorization()
            }
        case .authorizedAlways:
            manager.startMonitoringSignificantLocationChanges()
            if isTracking {
                manager.allowsBackgroundLocationUpdates = true
                manager.startUpdatingLocation()
                status = "实时定位中（前台 + 后台）"
            }
        case .denied, .restricted:
            status = "定位权限已被拒绝"
        default:
            break
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        // 后台定位唤醒时尽力探测用户当前前台 App（私有 API，失败静默）
        let now = Date().timeIntervalSince1970
        if now - lastProbeAt >= 60 {
            lastProbeAt = now
            ForegroundProbe.shared.reportIfChanged()
        }
        for loc in locations {
            lastLocation = loc
            buffer.append([
                "latitude": loc.coordinate.latitude,
                "longitude": loc.coordinate.longitude,
                "altitude": loc.altitude,
                "horizontal_accuracy": loc.horizontalAccuracy,
                "vertical_accuracy": loc.verticalAccuracy,
                "speed": loc.speed,
                "course": loc.course,
                "timestamp": loc.timestamp.timeIntervalSince1970,
                "floor": loc.floor?.level ?? -1
            ])
        }
        if buffer.count >= 30 {
            flush()
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        if let clError = error as? CLError, clError.code == .locationUnknown { return }
        lastUploadError = error.localizedDescription
        status = "定位异常：\(error.localizedDescription)"
    }

    private func flush() {
        guard !buffer.isEmpty, !flushing else { return }
        let points = buffer
        buffer = []
        flushing = true
        let sentAt = Date().timeIntervalSince1970
        Task { [weak self] in
            guard let self else { return }
            do {
                let _: IngestResponse = try await APIClient.shared.ingest(kind: "location.live", data: ["points": points, "sent_at": sentAt])
                await MainActor.run {
                    self.uploadedCount += points.count
                    self.flushing = false
                    self.lastUploadError = nil
                    if self.isTracking {
                        self.status = "实时定位中 · 已上传 \(self.uploadedCount) 个定位点"
                    }
                }
            } catch {
                await MainActor.run {
                    self.buffer.insert(contentsOf: points, at: 0)
                    self.flushing = false
                    self.lastUploadError = error.localizedDescription
                }
            }
        }
    }
}
