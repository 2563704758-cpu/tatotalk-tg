import Foundation
import CryptoKit

/// 照片/视频去重：按内容 sha256 记录，已上传过的同一内容不再重复上传
final class PhotoDedupe: @unchecked Sendable {
    static let shared = PhotoDedupe()
    private let lock = NSLock()
    private var hashes = Set<String>()
    private var loaded = false
    private var dirty = false
    private var order: [String] = []
    private let url: URL? = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("tt_photo_hashes.txt")

    func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func seen(_ h: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        load()
        return hashes.contains(h)
    }

    func add(_ h: String) {
        lock.lock(); defer { lock.unlock() }
        load()
        if hashes.insert(h).inserted {
            order.append(h)
            dirty = true
            if order.count > 20000 {
                let drop = order.count - 20000
                for k in order.prefix(drop) { hashes.remove(k) }
                order.removeFirst(drop)
            }
        }
    }

    /// 批量落盘（collect 结束时调用一次）
    func flush() {
        lock.lock(); defer { lock.unlock() }
        guard dirty else { return }
        dirty = false
        guard let url else { return }
        try? order.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    private func load() {
        if loaded { return }
        loaded = true
        if let url, let s = try? String(contentsOf: url, encoding: .utf8) {
            order = s.split(separator: "\n").map(String.init)
            hashes = Set(order)
        }
    }
}
