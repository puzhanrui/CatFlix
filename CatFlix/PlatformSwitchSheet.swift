import SwiftUI

/// 换平台弹窗（UI 改造第 2 批）：局部 `.sheet`，不是路由级 fullScreenCover。
///
/// 行为约定：
/// - 横向平台标签铺全部源，选中组用 AppTheme.accent 高亮；
/// - `sourceManager.activeKey == group.key` 的当前源显示 ✓ 并高亮描边；
/// - 切换标签只切高亮 / 筛选，不播放、不切 active 源；
/// - 点网格条目 → `onPick(entry)` → 关闭 sheet，由调用方走原详情 / 播放链路。
struct PlatformSwitchSheet: View {
    let groups: [MatchGroup]
    let onPick: (MatchEntry) -> Void

    @EnvironmentObject private var sourceManager: SourceManager
    @Environment(\.presentationMode) private var presentationMode

    @State private var selectedKey: String = ""

    /// 选中组；selectedKey 为空或未命中时回退到第一组。
    private var selectedGroup: MatchGroup? {
        if let hit = groups.first(where: { $0.key == selectedKey }) { return hit }
        return groups.first
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            platformTabs
            grid
        }
        .onAppear {
            if selectedKey.isEmpty {
                selectedKey = selectedGroup?.key ?? ""
            }
        }
    }

    // MARK: - 头部

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("换平台")
                    .font(.title3.weight(.bold))
                    .foregroundColor(AppTheme.ink)
                Text("切换来源查看同一部片子的可用资源")
                    .font(.caption)
                    .foregroundColor(AppTheme.secondary)
            }
            Spacer(minLength: 8)
            Button {
                presentationMode.wrappedValue.dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(AppTheme.ink)
                    .frame(width: 34, height: 34)
                    .background(AppTheme.chipFill)
                    .clipShape(Circle())
            }
            .buttonStyle(PlainButtonStyle())
        }
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .padding(.bottom, 8)
    }

    // MARK: - 横向平台标签

    private var platformTabs: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(groups) { group in
                    platformChip(group)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 4)
        }
    }

    private func platformChip(_ group: MatchGroup) -> some View {
        let selected = group.key == selectedKey
        let isCurrent = sourceManager.activeKey == group.key
        return Button {
            // 只切高亮 / 筛选，不播放、不切 active 源。
            selectedKey = group.key
        } label: {
            HStack(spacing: 5) {
                Text(group.title)
                    .font(.caption.weight(.semibold))
                Text("\(group.rows.count)")
                    .font(.caption2.weight(.bold))
                    .opacity(0.75)
                if isCurrent {
                    Image(systemName: "checkmark")
                        .font(.caption2.weight(.bold))
                        .foregroundColor(AppTheme.accent)
                }
            }
            .foregroundColor(selected ? AppTheme.ink : AppTheme.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(selected ? AppTheme.accent.opacity(0.18) : AppTheme.chipFill)
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .stroke(selected || isCurrent ? AppTheme.accent : AppTheme.stroke,
                            lineWidth: selected ? 1.2 : (isCurrent ? 1.0 : 0.8))
            )
        }
        .buttonStyle(PlainButtonStyle())
    }

    // MARK: - 海报网格

    private var grid: some View {
        ScrollView(.vertical, showsIndicators: false) {
            if let group = selectedGroup {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 100), spacing: 14)],
                    spacing: 18
                ) {
                    ForEach(group.rows) { entry in
                        Button {
                            presentationMode.wrappedValue.dismiss()
                            onPick(entry)
                        } label: {
                            VStack(spacing: 6) {
                                PosterCard(item: entry.item, width: 100)
                                SourceChip(text: entry.sourceLabel)
                            }
                        }
                        .buttonStyle(PlainButtonStyle())
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 8)
                .padding(.bottom, 32)
            } else {
                EmptyStateView(
                    systemImage: "square.stack",
                    title: "暂无可用平台",
                    message: "换个关键词搜索后再试"
                )
                .padding(.top, 40)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
