import SwiftUI

/// v34 搜索页「猫源」结果排版：左侧分类栏（按源分组）+ 右侧双列海报网格。
///
/// 职责边界：纯展示 + onPick 回调，不含任何搜索 / 播放 / 路由逻辑；
/// 数据源就是调用方传入的 MatchCollection（值类型），增量刷新由外部 maoResults 驱动。
/// 观感只用 AppTheme 色板，兼容 Swift 5.9 / iOS 15.3。
struct MaoSearchBoardView: View {
    /// 当前快照（条目顺序沿用 MatchCollector 排序，可信源在前）。
    let collection: MatchCollection
    /// 点条目回调：由调用方执行切源 + 提交详情。
    let onPick: (MatchEntry) -> Void
    /// 参与搜索的站点数；<= 0 时回退到 collection.sourceCount。
    var searchingSiteCount: Int = 0

    /// nil = 全部；非空时只看该 groupKey 的条目。
    @State private var selectedGroupKey: String?

    /// 88pt 时 5 字符源名（如「热播|秒播」）+ 橙色数字徽标同排会截断；
    /// 加宽到 114pt 后文字与徽标可完整同排显示（v40 竞品图对齐，唯一其余改动）。
    private let railWidth: CGFloat = 114
    private let gridSpacing: CGFloat = 16
    private let gridInset: CGFloat = 12

    var body: some View {
        VStack(spacing: 0) {
            progressHeader
            HStack(spacing: 0) {
                SourceCategoryRail(categories: categories, selectedKey: $selectedGroupKey)
                    .frame(width: railWidth)
                    .frame(maxHeight: .infinity)
                    .background(AppTheme.chipFill.opacity(0.45))
                    .overlay(
                        Rectangle()
                            .fill(AppTheme.stroke)
                            .frame(width: 0.8),
                        alignment: .trailing
                    )

                GeometryReader { geo in
                    gridArea(width: geo.size.width)
                }
                .background(AppTheme.cardFill.opacity(0.25))
            }
        }
        // 新一批增量到达时回到「全部」，避免停留在已消失的源分组上。
        .onChange(of: collection.entries.count) { _ in
            selectedGroupKey = nil
        }
    }

    // MARK: - 派生数据

    /// 「全部」置顶，其后是 collection.groupedModels() 的各组。
    private var categories: [(key: String?, title: String, count: Int)] {
        var result: [(key: String?, title: String, count: Int)] = [
            (nil, "全部", collection.entries.count)
        ]
        for group in collection.groupedModels() {
            result.append((group.key, group.title, group.rows.count))
        }
        return result
    }

    private var visibleEntries: [MatchEntry] {
        guard let key = selectedGroupKey else { return collection.entries }
        return collection.entries.filter { $0.groupKey == key }
    }

    private var siteCount: Int {
        searchingSiteCount > 0 ? searchingSiteCount : collection.sourceCount
    }

    // MARK: - 子视图

    private var progressHeader: some View {
        HStack(spacing: 8) {
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.caption)
                .foregroundColor(AppTheme.accent)
            Text("正在搜索 \(siteCount) 个站点… 已找到 \(collection.entries.count) 条")
                .font(.caption)
                .foregroundColor(AppTheme.secondary)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private func gridArea(width totalWidth: CGFloat) -> some View {
        // 双列等宽：可用宽度 - 左右 inset - 列间距，再除以 2；给下限防极小屏。
        let colW = max(72, (totalWidth - gridInset * 2 - gridSpacing) / 2)
        ScrollView(.vertical, showsIndicators: false) {
            LazyVGrid(
                columns: [GridItem(.fixed(colW)), GridItem(.fixed(colW))],
                spacing: gridSpacing
            ) {
                ForEach(visibleEntries) { entry in
                    Button {
                        onPick(entry)
                    } label: {
                        PosterCard(item: entry.item, width: colW)
                    }
                    .buttonStyle(PlainButtonStyle())
                }
            }
            .padding(.horizontal, gridInset)
            .padding(.top, 4)
            .padding(.bottom, 30)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
