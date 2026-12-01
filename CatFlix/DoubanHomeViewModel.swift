import Foundation
import SwiftUI

/// 豆瓣首页数据层：懒加载站点解析、三 tab 列表、分页、错误与重试。
/// 所有 Node 引擎与猫源客户端调用都收敛在本文件，HomeView.swift 不含任何相关符号。
/// 所有 @Published 更新均由 @MainActor 方法完成，iOS 15.3 / Swift 5.9 兼容。
final class DoubanHomeViewModel: ObservableObject {

    // MARK: - 对外状态

    @Published private(set) var items: [VideoItem] = []
    @Published private(set) var classes: [VodClass] = []
    @Published private(set) var currentTab: DoubanTab = .hot
    @Published private(set) var isLoading = false
    @Published private(set) var isLoadingMore = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var siteUnavailable = false
    @Published private(set) var page = 1
    @Published private(set) var hasMore = false

    // MARK: - 私有依赖

    private let resolver = DoubanSiteResolver()
    private let sourceManager = SourceManager.shared
    private let client = NodeCatClient.shared

    /// 已解析的站点；nil 表示尚未解析或确认没有豆瓣站点。
    private var site: NodeCatClient.Site?
    /// 每个 tab 从 home(site:) 的 class 列表解析出的 type_id；nil 表示降级用 home 默认列表。
    private var cateIDs: [DoubanTab: String] = [:]
    private var initialLoaded = false
    /// 请求代次：tab 切换 / 刷新后丢弃过期异步结果，避免旧列表串台。
    private var generation: UInt64 = 0

    // MARK: - 公开行为

    /// 首次进入豆瓣视图时触发；已完成首次加载则直接返回，避免重复启动 Node。
    @MainActor
    func loadIfNeeded() async {
        guard !initialLoaded else { return }
        await loadInitial()
    }

    /// 切换 tab：重置分页并拉取对应分类。首次加载未完成时沿用进行中的 home 结果。
    @MainActor
    func selectTab(_ tab: DoubanTab) async {
        guard tab != currentTab else { return }
        currentTab = tab
        page = 1
        items = []
        hasMore = false
        errorMessage = nil
        siteUnavailable = false
        if !initialLoaded {
            await loadInitial()
        } else {
            let gen = generation + 1
            generation = gen
            isLoading = true
            // fetchList 不管理 isLoading：defer 保证成功/失败/过期三条路径都复位。
            // 仅当代次仍属本次请求才复位，避免快速连点 tab 误清新请求的 loading。
            defer { if generation == gen { isLoading = false } }
            await fetchList(cateID: cateIDs[tab], page: 1)
        }
    }

    /// 下拉刷新：站点未解析时走完整解析，否则按当前 tab 重新拉第一页。
    @MainActor
    func refresh() async {
        guard !isLoading else { return }
        generation += 1
        page = 1
        errorMessage = nil
        siteUnavailable = false
        if site == nil || !initialLoaded {
            initialLoaded = false
            await loadInitial()
        } else {
            await fetchList(cateID: cateIDs[currentTab], page: 1)
        }
    }

    /// 错误态 / 空态的重试入口。
    @MainActor
    func retry() async {
        await refresh()
    }

    /// 加载下一页，按 vod_id 去重后追加。
    @MainActor
    func loadMore() async {
        guard initialLoaded, !siteUnavailable, !isLoading, !isLoadingMore, hasMore else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        await fetchList(cateID: cateIDs[currentTab], page: page + 1)
    }

    // MARK: - 私有编排

    /// 懒加载起点：优先复用订阅源站点（并 setActive 保证详情同源）；
    /// 未命中才启动 Node 读 /config；两者都未命中进入空态，绝不内置兜底数据。
    @MainActor
    private func loadInitial() async {
        guard !isLoading else { return }
        isLoading = true
        errorMessage = nil
        siteUnavailable = false
        let gen = generation
        defer { isLoading = false }

        guard let resolved = await ensureSite() else {
            site = nil
            items = []
            classes = []
            hasMore = false
            siteUnavailable = true
            return
        }
        guard gen == generation else { return }
        site = resolved

        do {
            let home = try await client.home(site: resolved)
            guard gen == generation else { return }
            classes = home.classes ?? []
            for tab in DoubanTab.allCases {
                cateIDs[tab] = resolver.resolveCateID(in: home.classes, for: tab)
            }
            initialLoaded = true
            if let cateID = cateIDs[currentTab] {
                await fetchList(cateID: cateID, page: 1)
            } else {
                // 分类未命中：直接用 home 默认列表，且不提供分页。
                items = home.items
                page = 1
                hasMore = false
            }
        } catch {
            guard gen == generation else { return }
            // 失败保留错误提示，不清空已解析站点，可重试。
            items = []
            hasMore = false
            errorMessage = error.localizedDescription
        }
    }

    /// 站点解析：SourceManager.sources 优先，未命中才走 Node 降级。
    @MainActor
    private func ensureSite() async -> NodeCatClient.Site? {
        if let source = resolver.matchDoubanSource(in: sourceManager.sources),
           let nodeSite = source.nodeSite {
            // DetailView 取 sourceManager.active?.key，命中后必须 setActive 使列表与详情同源。
            sourceManager.setActive(source.key)
            return NodeCatClient.Site(key: nodeSite.key,
                                      name: source.name,
                                      type: 3,
                                      api: nodeSite.apiPath,
                                      searchable: source.searchable,
                                      filterable: 1)
        }
        guard await NodeRunner.shared.ensureStarted() else { return nil }
        let sites = (try? await client.fetchSites()) ?? []
        return resolver.matchDoubanSite(in: sites)
    }

    /// 拉列表：命中 cateID 走 category，未命中降级 home 默认列表（忽略页码）。
    @MainActor
    private func fetchList(cateID: String?, page: Int) async {
        guard let site = site else { return }
        let gen = generation
        let shouldAppend = page > 1
        do {
            let result: (items: [VideoItem], classes: [VodClass]?)
            if let cateID = cateID, !cateID.isEmpty {
                result = try await client.category(site: site, cateId: cateID, page: page)
            } else {
                result = try await client.home(site: site)
            }
            guard gen == generation else { return }

            if classes.isEmpty, let fetched = result.classes {
                classes = fetched
                for tab in DoubanTab.allCases where cateIDs[tab] == nil {
                    cateIDs[tab] = resolver.resolveCateID(in: fetched, for: tab)
                }
            }

            if shouldAppend {
                var seen = Set(items.map { $0.vod_id })
                let appended = result.items.filter { seen.insert($0.vod_id).inserted }
                items.append(contentsOf: appended)
            } else {
                items = result.items
            }
            self.page = (cateID?.isEmpty == false) ? page : 1
            // 常见猫源分页大小 20；不足 20 视为到底，避免无效翻页。
            hasMore = (cateID?.isEmpty == false) && result.items.count >= 20
            errorMessage = nil
        } catch {
            guard gen == generation else { return }
            // 失败保留旧数据，只提示可重试。
            errorMessage = error.localizedDescription
        }
    }
}
