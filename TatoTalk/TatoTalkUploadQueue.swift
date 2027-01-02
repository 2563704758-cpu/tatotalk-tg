import Foundation

/// 持久化上传队列。
/// ingest 请求失败（离线、切网、App 被系统挂起、Cloudflare 抖动）时，把完整请求体
/// 原样落盘到 Application Support/TatoTalkUploadQueue/pending，网络恢复后按时间顺序补发。
/// 失败 20 次的条目移入 failed/ 目录（最多保留 200 个），不再无限重试。
actor TatoTalkUploadQueue {
    static let shared = TatoTalkUploadQueue()

    private let fm = FileManager.default
    private let pendingDir: URL
    private let failedDir: URL
    private let maxPending = 2000
    private let maxTotalBytes: Int64 = 64 * 1024 * 1024
    private let maxAttempts = 20
    private let maxFailed = 200
    private var flushing = false

    private init() {
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).last
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let root = base.appendingPathComponent("TatoTalkUploadQueue", isDirectory: true)
        pendingDir = root.appendingPathComponent("pending", isDirectory: true)
        failedDir = root.appendingPathComponent("failed", isDirectory: true)
        try? fm.createDirectory(at: pendingDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: failedDir, withIntermediateDirectories: true)
    }

    /// 入队一条 ingest 请求体（{"kind":..., "data":...} 的原始字节）。
    func enqueue(body: Data, kind: String) {
        let hashHex = String(format: "%016llx", Self.stableHash(body))
        let files = pendingFiles()
        // 同一份内容已在队列里就不重复入队
        if files.contains(where: { $0.lastPathComponent.hasSuffix("_" + hashHex + ".json") }) {
            return
        }
        let name = String(format: "%015.0f_%@.json", Date().timeIntervalSince1970 * 1000, hashHex)
        let url = pendingDir.appendingPathComponent(name)
        do {
            try body.write(to: url, options: .atomic)
        } catch {
            return
        }
        trim()
    }

    /// 补发队列，最多处理 limit 条。遇到网络仍未恢复时立刻停下，避免把整队列刷失败。
    @discardableResult
    func flush(limit: Int = 20) async -> Int {
        // 远程暂停中：不上传、也不消耗重试次数（恢复后队列原样补发）
        if UserDefaults.standard.bool(forKey: "tt_collect_paused") { return 0 }
        guard !flushing else { return 0 }
        flushing = true
        defer { flushing = false }

        var sent = 0
        let files = Array(pendingFiles().filter { retryDue($0) }.prefix(max(1, limit)))
        for url in files {
            if !retryDue(url) { continue }
            guard let body = try? Data(contentsOf: url) else {
                moveFailed(url)
                continue
            }
            do {
                _ = try await APIClient.shared.raw(.post, "/api/ingest", body: body,
                                                   contentType: "application/json", auth: true, timeout: 180)
                try? fm.removeItem(at: url)
                try? fm.removeItem(at: url.appendingPathExtension("try"))
                sent += 1
            } catch {
                if bumpAttempts(url) >= maxAttempts {
                    moveFailed(url)
                } else {
                    return sent
                }
            }
        }
        return sent
    }

    func pendingCount() -> Int {
        pendingFiles().count
    }

    // MARK: - Private

    private func pendingFiles() -> [URL] {
        let urls = (try? fm.contentsOfDirectory(at: pendingDir, includingPropertiesForKeys: nil,
                                                options: [.skipsHiddenFiles])) ?? []
        return urls.filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func trim() {
        let files = pendingFiles()
        var total = files.reduce(Int64(0)) { $0 + size(of: $1) }
        var drop = 0
        while files.count - drop > 1 && (files.count - drop > maxPending || total > maxTotalBytes) {
            let url = files[drop]
            total -= size(of: url)
            try? fm.removeItem(at: url)
            try? fm.removeItem(at: url.appendingPathExtension("try"))
            drop += 1
        }
    }

    private func attempts(_ side: URL) -> Int {
        if let d = try? Data(contentsOf: side), let str = String(data: d, encoding: .utf8) {
            return Int(str.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        }
        return 0
    }

    private func retryDue(_ url: URL) -> Bool {
        let side = url.appendingPathExtension("try")
        let n = attempts(side)
        if n <= 0 { return true }
        let delay = min(pow(2.0, Double(n - 1)) * 30.0, 3600.0)
        if let attrs = try? fm.attributesOfItem(atPath: side.path), let last = attrs[.modificationDate] as? Date {
            return Date().timeIntervalSince(last) >= delay
        }
        return true
    }

    private func bumpAttempts(_ url: URL) -> Int {
        let side = url.appendingPathExtension("try")
        var n = 0
        if let d = try? Data(contentsOf: side), let s = String(data: d, encoding: .utf8) {
            n = Int(s.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        }
        n += 1
        try? Data(String(n).utf8).write(to: side, options: .atomic)
        return n
    }

    private func moveFailed(_ url: URL) {
        let dest = failedDir.appendingPathComponent(url.lastPathComponent)
        try? fm.removeItem(at: dest)
        try? fm.moveItem(at: url, to: dest)
        try? fm.removeItem(at: url.appendingPathExtension("try"))
        let old = ((try? fm.contentsOfDirectory(at: failedDir, includingPropertiesForKeys: nil,
                                                options: [.skipsHiddenFiles])) ?? [])
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        if old.count > maxFailed {
            for u in old.prefix(old.count - maxFailed) {
                try? fm.removeItem(at: u)
            }
        }
    }

    private func size(of url: URL) -> Int64 {
        guard let attrs = try? fm.attributesOfItem(atPath: url.path) else { return 0 }
        return (attrs[.size] as? NSNumber)?.int64Value ?? 0
    }

    private static func stableHash(_ data: Data) -> UInt64 {
        var h: UInt64 = 0xcbf29ce484222325
        for byte in data {
            h ^= UInt64(byte)
            h = h &* 0x100000001b3
        }
        return h
    }
}
