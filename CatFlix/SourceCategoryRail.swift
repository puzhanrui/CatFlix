import SwiftUI

/// v34 搜索页左侧分类栏：纵向列出「全部」+ 各猫源分组，选中态品牌紫高亮 + 描边。
/// 只负责选择，不改数据；categories 由调用方派生并传入（「全部」已置顶）。
struct SourceCategoryRail: View {
    let categories: [(key: String?, title: String, count: Int)]
    @Binding var selectedKey: String?

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(spacing: 6) {
                // 用下标做 id：groupKey 可空且源名可能重复，title 不能作为稳定标识。
                ForEach(Array(categories.enumerated()), id: \.offset) { _, category in
                    row(category)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 8)
        }
    }

    @ViewBuilder
    private func row(_ category: (key: String?, title: String, count: Int)) -> some View {
        let selected = selectedKey == category.key
        Button {
            selectedKey = category.key
        } label: {
            VStack(spacing: 5) {
                Text(category.title)
                    .font(.caption2.weight(selected ? .bold : .medium))
                    .foregroundColor(selected ? AppTheme.accent : AppTheme.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, minHeight: 30, alignment: .center)

                Text("\(category.count)")
                    .font(.caption2.weight(.bold))
                    .foregroundColor(selected ? .white : AppTheme.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(selected ? AppTheme.accent : AppTheme.chipFill))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .padding(.horizontal, 4)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(selected ? AppTheme.accent.opacity(0.12) : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(selected ? AppTheme.accent.opacity(0.6) : AppTheme.stroke,
                            lineWidth: selected ? 1.2 : 0.8)
            )
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(PlainButtonStyle())
    }
}
