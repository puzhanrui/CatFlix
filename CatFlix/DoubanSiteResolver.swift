import Foundation

/// 豆瓣站点容错匹配 + tab 分类映射。纯逻辑、无网络、无副作用，可独立单测。
struct DoubanSiteResolver {

    /// 站点名归一化：全角竖线 → 半角，去掉首尾空白。
    /// 只做文本归一，不重排、不内置任何站点。
    func normalizedName(_ raw: String) -> String {
        raw.replacingOccurrences(of: "｜", with: "|")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 从订阅导入的源列表里匹配豆瓣站点（/config 原样原序，取首个命中）。
    /// 过滤条件：Node 源、可搜索、非配置页、名字含「豆瓣」。
    /// 优先级：精确「豆瓣|首页」 > 含「首页」 > 任意含「豆瓣」。
    func matchDoubanSource(in sources: [MaoSource]) -> MaoSource? {
        let candidates = sources.filter { source in
            source.isNodeSource
                && source.searchable != 0
                && !source.name.contains("配置")
                && normalizedName(source.name).localizedCaseInsensitiveContains("豆瓣")
        }
        return candidates.first { normalizedName($0.name) == "豆瓣|首页" }
            ?? candidates.first { normalizedName($0.name).contains("首页") }
            ?? candidates.first
    }

    /// 降级路径：从 Node /config 拉取的原始站点清单里匹配，优先级与上面完全一致。
    func matchDoubanSite(in sites: [NodeCatClient.Site]) -> NodeCatClient.Site? {
        let candidates = sites.filter { site in
            (site.searchable ?? 1) != 0
                && !site.name.contains("配置")
                && normalizedName(site.name).localizedCaseInsensitiveContains("豆瓣")
        }
        return candidates.first { normalizedName($0.name) == "豆瓣|首页" }
            ?? candidates.first { normalizedName($0.name).contains("首页") }
            ?? candidates.first
    }

    /// 按 tab 关键词从 class 列表映射 type_id。
    /// 取不到返回 nil，由上层降级使用 home(site:) 的默认列表。
    func resolveCateID(in classes: [VodClass]?, for tab: DoubanTab) -> String? {
        guard let classes = classes else { return nil }
        for keyword in tab.keywords {
            if let hit = classes.first(where: {
                $0.type_name.localizedCaseInsensitiveContains(keyword)
            }), !hit.type_id.isEmpty {
                return hit.type_id
            }
        }
        return nil
    }
}
