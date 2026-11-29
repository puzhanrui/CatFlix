import Foundation

/// 首页 TMDB 推荐磁盘缓存（v28）。
/// 只服务 DiscoverView 的首页快照：不碰 JS 脚本缓存、订阅 /config、猫源列表、
/// 收藏 / 历史（后者仍走 UserDefaults）。缓存可重建，故放在 Caches 目录。
final class CacheStore {
    static let shared = CacheStore()

    /// 缓存有效期（秒）：12 小时。过期读到的快照会被删除并返回 nil。
    static let ttl: TimeInterval = 12 * 3600

    private let directoryName = "CatFlixHomeCache"
    private let fileName = "home_feeds_v1.json"

    private var directoryURL: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return caches.appendingPathComponent(directoryName, isDirectory: true)
    }

    private var fileURL: URL {
        directoryURL.appendingPathComponent(fileName, isDirectory: false)
    }

    private init() {}

    /// 写入首页快照（原子写，失败只记日志不影响首页展示）。
    func saveHome(_ snapshot: HomeFeedSnapshot) {
        do {
            try FileManager.default.createDirectory(at: directoryURL,
                                                    withIntermediateDirectories: true,
                                                    attributes: nil)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(snapshot)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            AppLogger.shared.log(.warn,
                                 "首页缓存写入失败：\(error.localizedDescription)",
                                 screen: "缓存", operation: "saveHome")
        }
    }

    /// 读取首页快照；文件不存在 / 解析失败 / 超过 12h 均返回 nil，后两者顺手清理。
    func loadHome() -> HomeFeedSnapshot? {
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard var snapshot = try? decoder.decode(HomeFeedSnapshot.self, from: data) else {
            clearHome()
            return nil
        }
        if Date().timeIntervalSince(snapshot.savedAt) > Self.ttl {
            clearHome()
            return nil
        }
        // 防御异常时间（系统时间回拨）：负差值视为有效，交由下次写入刷新。
        if snapshot.savedAt.timeIntervalSinceNow > 0 { snapshot.savedAt = Date() }
        return snapshot
    }

    /// 缓存目录占用，格式化为 "X.X MB" / "XX KB"；目录不存在时为 "0.0 MB"。
    func formattedHomeSize() -> String {
        let manager = FileManager.default
        guard let enumerator = manager.enumerator(at: directoryURL,
                                                  includingPropertiesForKeys: [.fileSizeKey])
        else { return "0.0 MB" }
        var total: Int64 = 0
        for case let item as URL in enumerator {
            guard let size = try? item.resourceValues(forKeys: [.fileSizeKey]).fileSize else { continue }
            total += Int64(size)
        }
        let kilobytes = Double(total) / 1024
        if kilobytes < 1024 { return String(format: "%.0f KB", kilobytes) }
        return String(format: "%.1f MB", kilobytes / 1024)
    }

    /// 清除首页缓存（仅本模块目录）。
    func clearHome() {
        try? FileManager.default.removeItem(at: directoryURL)
    }
}
