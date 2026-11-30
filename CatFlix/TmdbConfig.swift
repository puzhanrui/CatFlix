import Foundation

/// TMDB 集中配置（K2 / P-09）。
///
/// apikey、API 地址、图片域名只在本文件定义一次；其他文件禁止硬编码。
/// 所有地址均可被 UserDefaults 同名键覆盖，代理失效时可现场替换。
/// apikey 只在 resolvedAPIKey() 里读取一次，绝不散落到网络层或视图层。
final class TmdbConfig {
    static let shared = TmdbConfig()
    private init() {}

    // MARK: - 默认值（唯一定义处）

    static let apiKey = "7507cde1025c02b8cf583894e7b30cc4"
    static let apiBase = "https://api.tmdb.org/3"
    static let imageBase = "https://images.tmdb.org/t/p"
    static let imageFallbackBase = "https://image.tmdb.org/t/p"
    static let language = "zh-CN"

    // MARK: - UserDefaults 覆盖键

    enum OverrideKey {
        static let apiKey = "catflix_tmdb_apikey"
        static let apiBase = "catflix_tmdb_apibase"
        static let imageBase = "catflix_tmdb_imagebase"
        static let imageFallback = "catflix_tmdb_imagefallback"
    }

    // MARK: - 数据源总开关（v29；唯一 key 定义 + 唯一读取入口）

    /// 与 OverrideKey 不同：这是数据源总开关，不参与 `clearAllOverrides()` 的"恢复默认配置"。
    static let enabledKey = "catflix_tmdb_enabled"

    /// 默认开启。必须用 `object(forKey:) != nil` 区分"未设置"与显式 false：
    /// `bool(forKey:)` 在 key 不存在时返回 false，直接返回会导致老用户升级后 TMDB 被关闭。
    static var isEnabled: Bool {
        get {
            guard UserDefaults.standard.object(forKey: enabledKey) != nil else { return true }
            return UserDefaults.standard.bool(forKey: enabledKey)
        }
    }

    // MARK: - 读取（覆盖优先）

    static func resolvedAPIKey() -> String {
        nonEmptyOverride(OverrideKey.apiKey) ?? apiKey
    }

    static func resolvedAPIBase() -> String {
        normalizedBase(nonEmptyOverride(OverrideKey.apiBase) ?? apiBase)
    }

    static func resolvedImageBase() -> String {
        normalizedBase(nonEmptyOverride(OverrideKey.imageBase) ?? imageBase)
    }

    static func resolvedImageFallbackBase() -> String {
        normalizedBase(nonEmptyOverride(OverrideKey.imageFallback) ?? imageFallbackBase)
    }

    // MARK: - 写入 / 恢复

    /// value 为空字符串时等价于删除覆盖，回退到内置默认值。
    static func setOverride(key: String, value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            UserDefaults.standard.removeObject(forKey: key)
        } else {
            UserDefaults.standard.set(trimmed, forKey: key)
        }
    }

    static func clearAllOverrides() {
        let keys = [OverrideKey.apiKey, OverrideKey.apiBase,
                    OverrideKey.imageBase, OverrideKey.imageFallback]
        for key in keys {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    // MARK: - 工具

    private static func nonEmptyOverride(_ key: String) -> String? {
        let raw = UserDefaults.standard.string(forKey: key)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty ? nil : raw
    }

    private static func normalizedBase(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") {
            value = String(value.dropLast())
        }
        return value
    }
}
