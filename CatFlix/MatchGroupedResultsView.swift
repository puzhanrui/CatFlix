import SwiftUI

/// 匹配结果分组展示（UI 改造第 2 批共享组件）。
///
/// 职责边界：只负责「进度文案 + 源筛选栏 + 按源分组的结果行 + 换平台弹窗」的展示与回调，
/// 不含任何播放 / 路由逻辑——点条目的去向完全由调用方通过 `onPick` 决定
/// （匹配资源页走 play(entry)，搜索页走 openMaoDetail(entry)）。
///
/// 观感只使用 AppTheme 色板 + SoftCard / SectionHeader / PosterCard / SourceChip / EmptyStateView，
/// 不硬编码颜色；Swift 兼容 iOS 15.3。
struct MatchGroupedResultsView: View {
    /// 已收集完成的匹配结果（值类型，内部按 groupKey 归组）。
    let collection: MatchCollection
    /// 点条目回调：由调用方执行切源 + 详情 / 播放。
    let onPick: (MatchEntry) -> Void
    /// 参与搜索的站点数（真机约 92）；<= 0 时回退到 collection.sourceCount。
    var searchingSiteCount: Int = 0
    /// 自定义进度文案；nil 时自动生成「正在搜索 N 个站点… 已找到 M 条」。
    var progressText: String? = nil

    /// 超过该组数时筛选栏折叠，显示「还有 M 个源」。
    /// v33：默认展开源数 6→8，让更多源直接出现在筛选栏（配合全量结果）。
    private let collapseThreshold = 8

    @State private var filterGroupKey: String?
    @State private var filterExpanded = false
    @State private var showPlatformSheet = false

    var body: some View {
        VStack(spacing: 10) {
            progressHeader
            filterBar
            groupedList
        }
        // 换平台是局部 sheet，不是路由级 fullScreenCover；不改全局 present 权威。
        .sheet(isPresented: $showPlatformSheet) {
            PlatformSwitchSheet(groups: allGroups) { entry in
                showPlatformSheet = false
                onPick(entry)
            }
        }
        .onChange(of: collection.entries.count) { _ in
            // 新一批结果到达时重置筛选，避免停留在已消失的源分组上。
            filterGroupKey = nil
            filterExpanded = false
        }
    }

    // MARK: - 派生数据

    private var siteCount: Int {
        searchingSiteCount > 0 ? searchingSiteCount : collection.sourceCount
    }

    private var allGroups: [MatchGroup] {
        collection.groupedModels()
    }

    /// 当前应展示的分组：优先遵循筛选；未筛选时超过阈值则折叠。
    private var visibleGroups: [MatchGroup] {
        let groups = allGroups
        if let key = filterGroupKey {
            return groups.filter { $0.key == key }
        }
        if filterExpanded || groups.count <= collapseThreshold {
            return groups
        }
        return Array(groups.prefix(collapseThreshold))
    }

    // MARK: - 进度行

    private var progressHeader: some View {
        HStack(spacing: 8) {
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.caption)
                .foregroundColor(AppTheme.accent)
            Text(progressText ?? "正在搜索 \(siteCount) 个站点… 已找到 \(collection.entries.count) 条")
                .font(.caption)
                .foregroundColor(AppTheme.secondary)
                .lineLimit(1)
            Spacer(minLength: 6)
            Button {
                showPlatformSheet = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "square.on.square")
                    Text("换平台")
                }
                .font(.caption.weight(.semibold))
                .foregroundColor(AppTheme.accent)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(AppTheme.accent.opacity(0.10))
                .clipShape(Capsule())
            }
            .buttonStyle(PlainButtonStyle())
            .disabled(allGroups.isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
    }

    // MARK: - 源筛选栏

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                filterChip(title: "全部", count: collection.entries.count, key: nil)
                ForEach(allGroups) { group in
                    filterChip(title: group.title, count: group.rows.count, key: group.key)
                }
                if !filterExpanded && allGroups.count > collapseThreshold {
                    Button {
                        filterExpanded = true
                    } label: {
                        Text("还有 \(allGroups.count - collapseThreshold) 个源")
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(AppTheme.accent)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(AppTheme.chipFill)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(PlainButtonStyle())
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 2)
        }
    }

    private func filterChip(title: String, count: Int, key: String?) -> some View {
        let selected = filterGroupKey == key
        return Button {
            filterGroupKey = key
        } label: {
            HStack(spacing: 5) {
                Text(title)
                    .font(.caption.weight(.semibold))
                Text("\(count)")
                    .font(.caption2.weight(.bold))
                    .foregroundColor(selected ? AppTheme.ink : AppTheme.secondary)
            }
            .foregroundColor(selected ? AppTheme.ink : AppTheme.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(selected ? AppTheme.accent.opacity(0.18) : AppTheme.chipFill)
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .stroke(selected ? AppTheme.accent.opacity(0.5) : AppTheme.stroke,
                            lineWidth: 0.8)
            )
        }
        .buttonStyle(PlainButtonStyle())
    }

    // MARK: - 分组结果

    private var groupedList: some View {
        ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(alignment: .leading, spacing: 18) {
                ForEach(visibleGroups) { group in
                    groupSection(group)
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 36)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func groupSection(_ group: MatchGroup) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "externaldrive.fill")
                    .font(.caption)
                    .foregroundColor(AppTheme.accent)
                Text(group.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(AppTheme.ink)
                    .lineLimit(1)
                Text("\(group.rows.count) 条")
                    .font(.caption2)
                    .foregroundColor(AppTheme.secondary)
                Spacer(minLength: 0)
            }

            ForEach(group.rows) { entry in
                MatchResourceRow(entry: entry) {
                    onPick(entry)
                }
            }
        }
    }
}
