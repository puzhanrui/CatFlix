import Foundation
import CryptoKit

/// md5 订阅脚本本地缓存（用户要求的"下载 md5 源缓存"，用于切换秒开）。
///
/// - 目录：Application Support/catflix/scriptcache/
/// - 文件：以脚本实际 MD5 命名（`{md5}.js`），同一脚本多地址只存一份。
/// - 索引：UserDefaults `catflix_script_cache_index`，`[地址(lowercased): 上次成功部署的 MD5]`。
/// - 只写成功路径：仅当下载/命中数据通过 MD5 校验后才写入；任何失败分支都不写、不删旧缓存。
/// - 容量：目录总量上限约 120MB，超出按创建时间由旧到新淘汰；被索引引用的文件淘汰时同步清索引。
final class SubscriptionScriptCache {

    static let shared = SubscriptionScriptCache()

    private static let indexKey = "catflix_script_cache_index"
    private static let maxCacheBytes: UInt64 = 120 * 1024 * 1024

    private let defaults: UserDefaults
    private let fileManager = FileManager.default
    private let directory: URL
    /// 缓存可能被多个刷新入口并发触碰，递归锁避免 getter/setter 嵌套死锁。
    private let lock = NSRecursiveLock()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let appSupport = NSSearchPathForDirectoriesInDomains(
            .applicationSupportDirectory, .userDomainMask, true
        ).first ?? NSTemporaryDirectory()
        self.directory = URL(fileURLWithPath: appSupport)
            .appendingPathComponent("catflix", isDirectory: true)
            .appendingPathComponent("scriptcache", isDirectory: true)
    }

    // MARK: - 索引（容错解码，坏数据不 crash）

    private typealias CacheIndex = [String: String]

    private var index: CacheIndex {
        get {
            lock.lock()
            defer { lock.unlock() }
            guard let data = defaults.data(forKey: Self.indexKey),
                  let decoded = try? JSONDecoder().decode(CacheIndex.self, from: data) else { return [:] }
            // 过滤脏值（非 32 位十六进制）并统一 key/value 大小写，坏索引不影响命中判定。
            var clean: CacheIndex = [:]
            for (key, value) in decoded where Self.isValidMD5(value) {
                clean[Self.normalize(key)] = value.lowercased()
            }
            return clean
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            guard let data = try? JSONEncoder().encode(newValue) else { return }
            defaults.set(data, forKey: Self.indexKey)
        }
    }

    /// 该地址上次成功部署的 MD5（来自索引），格式非法视为无。
    func knownMD5(for address: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard let value = index[Self.normalize(address)], Self.isValidMD5(value) else { return nil }
        return value.lowercased()
    }

    /// 缓存命中：索引值 == expected，且 `{expected}.js` 存在且文件实际 MD5 == expected。
    func cachedData(for address: String, expectedMD5: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard Self.isValidMD5(expectedMD5),
              let recorded = index[Self.normalize(address)],
              recorded.lowercased() == expectedMD5.lowercased() else { return nil }
        return validatedData(forMD5: expectedMD5)
    }

    /// 仅按文件自身判定：文件存在且实际 MD5 == 给定值，返回内容。
    /// 供 `.md5` 下载失败时用索引里已知 MD5 做自证兜底。
    func validatedData(forMD5 md5: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard Self.isValidMD5(md5) else { return nil }
        let url = fileURL(forMD5: md5)
        guard let data = try? Data(contentsOf: url), !data.isEmpty,
              Self.md5Hex(data).lowercased() == md5.lowercased() else { return nil }
        return data
    }

    /// 只写成功路径：校验通过后把脚本按实际 MD5 落盘并更新索引，随后做容量保护。
    /// 写盘异常静默忽略，绝不影响主换源流程，也绝不删除已有缓存。
    func store(data: Data, md5: String, for address: String) {
        lock.lock()
        defer { lock.unlock() }
        guard Self.isValidMD5(md5), !data.isEmpty,
              Self.md5Hex(data).lowercased() == md5.lowercased() else { return }
        let normalizedMD5 = md5.lowercased()
        let url = fileURL(forMD5: normalizedMD5)
        do {
            try ensureDirectory()
            if !fileManager.fileExists(atPath: url.path) {
                try data.write(to: url, options: .atomic)
            }
            var updated = index
            updated[Self.normalize(address)] = normalizedMD5
            index = updated
            trimIfNeeded()
        } catch {
            // 缓存只是加速项：写失败不影响已校验通过的脚本继续部署。
        }
    }

    // MARK: - 容量保护

    /// 总量超过上限时按创建时间由旧到新淘汰；若被索引引用则同步清掉对应索引项。
    private func trimIfNeeded() {
        guard let files = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.creationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        var items: [(url: URL, size: UInt64, created: Date)] = []
        var total: UInt64 = 0
        for url in files where url.pathExtension.lowercased() == "js" {
            let values = try? url.resourceValues(forKeys: [.creationDateKey, .fileSizeKey])
            let size = UInt64(max(0, values?.fileSize ?? 0))
            let created = values?.creationDate ?? Date.distantPast
            total += size
            items.append((url, size, created))
        }
        guard total > Self.maxCacheBytes else { return }

        items.sort { $0.created < $1.created }
        var liveMD5s = Set(index.values.map { $0.lowercased() })
        for item in items {
            if total <= Self.maxCacheBytes { break }
            let md5 = item.url.deletingPathExtension().lastPathComponent.lowercased()
            guard Self.isValidMD5(md5) else { continue }
            if fileManager.fileExists(atPath: item.url.path) {
                try? fileManager.removeItem(at: item.url)
                total = total > item.size ? total - item.size : 0
            }
            if liveMD5s.contains(md5) {
                var updated = index
                let keysToDrop = updated.filter { $0.value.lowercased() == md5 }.map { $0.key }
                for key in keysToDrop { updated.removeValue(forKey: key) }
                index = updated
                liveMD5s.remove(md5)
            }
        }
    }

    // MARK: - 展示与手动清理

    /// 缓存目录内脚本文件总字节数（供 UI 展示）。目录不存在或读取失败返回 0。
    var totalSizeBytes: Int64 {
        lock.lock()
        defer { lock.unlock() }
        guard fileManager.fileExists(atPath: directory.path),
              let files = try? fileManager.contentsOfDirectory(
                  at: directory,
                  includingPropertiesForKeys: [.fileSizeKey],
                  options: [.skipsHiddenFiles]
              ) else { return 0 }
        var total: Int64 = 0
        for url in files where url.pathExtension.lowercased() == "js" {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey])
            total += Int64(max(0, values?.fileSize ?? 0))
        }
        return total
    }

    /// 清空脚本缓存：只删缓存目录内的 .js 文件与索引，绝不碰主 index.js / 当前源 / 订阅列表。
    /// 清完后当前正在跑的源照常工作，只是下次切换同一源要重新下载一次。
    func clearCache() {
        lock.lock()
        defer { lock.unlock() }
        if let files = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) {
            for url in files where url.pathExtension.lowercased() == "js" {
                try? fileManager.removeItem(at: url)
            }
        }
        // 目录不存在时也清索引，避免残留脏索引影响命中判定。
        defaults.removeObject(forKey: Self.indexKey)
    }

    /// 人类可读的缓存大小：0 B / 12.3 KB / 11.4 MB。
    static func formattedSize(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "0 B" }
        let value = Double(bytes)
        if value < 1024 {
            return "\(bytes) B"
        } else if value < 1024 * 1024 {
            return String(format: "%.1f KB", value / 1024)
        } else {
            return String(format: "%.1f MB", value / (1024 * 1024))
        }
    }

    // MARK: - 工具

    private func ensureDirectory() throws {
        if !fileManager.fileExists(atPath: directory.path) {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: nil)
        }
    }

    private func fileURL(forMD5 md5: String) -> URL {
        directory.appendingPathComponent("\(md5.lowercased()).js")
    }

    private static func normalize(_ address: String) -> String {
        address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func isValidMD5(_ value: String) -> Bool {
        guard value.count == 32 else { return false }
        for scalar in value.unicodeScalars {
            let v = scalar.value
            let isDigit = v >= 48 && v <= 57
            let isLower = v >= 97 && v <= 102
            let isUpper = v >= 65 && v <= 70
            if !isDigit && !isLower && !isUpper { return false }
        }
        return true
    }

    private static func md5Hex(_ data: Data) -> String {
        let digest = Insecure.MD5.hash(data: data)
        return digest.map { String(format: "%02hhx", $0) }.joined()
    }
}
