import Foundation
import CryptoKit

/// 照片/视频去重：按内容 sha256 记录，已上传过的同一内容不再重复上传
final class PhotoDedupe {
    static let shared = PhotoDedupe()
    private var hashes = Set<String>()
    private var loaded = false
    private let url: URL? = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("tt_photo_hashes.txt")

    func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func seen(_ h: String) -> Bool {
        load()
        return hashes.contains(h)
    }

    func add(_ h: String) {
        load()
        if hashes.insert(h).inserted { save() }
    }

    private func load() {
        if loaded { return }
        loaded = true
        if let url, let s = try? String(contentsOf: url, encoding: .utf8) {
            hashes = Set(s.split(separator: "\n").map(String.init))
        }
    }

    private func save() {
        guard let url else { return }
        if hashes.count > 20000 { hashes = Set(hashes.prefix(20000)) }
        try? hashes.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }
}
