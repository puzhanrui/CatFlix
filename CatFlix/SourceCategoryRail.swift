import SwiftUI

/// v40 搜索页左侧分类栏（竞品图 1:1 重做）。
///
/// 视觉规格（只改视觉，不改数据 / 不改点击筛选行为）：
/// - 近黑底色 + 纵向紧凑列表，行高 36pt、行间距 1pt，无横向分隔线。
/// - 选中项（默认「全部」）：品牌蓝实心圆角胶囊，白字 + 紧跟白色小字括号数字「(count)」。
/// - 未选中项：完全透明背景、无边框、无描边；浅色文字 + 紧跟橙色实心胶囊数字徽标（白字）。
/// - 文字与徽标同处一行，源名最多 5 字符完整显示，空间不足时 minimumScaleFactor 兜底。
///
/// `categories` 由调用方派生传入（「全部」已置顶），`selectedKey == category.key` 语义保持不变。
/// 兼容 iOS 15.3 / Swift 5.9，不使用 iOS 17 API。
struct SourceCategoryRail: View {
    let categories: [(key: String?, title: String, count: Int)]
    @Binding var selectedKey: String?
    /// v50：「全部」行括号内的自定义文本（如 "93/95"）；nil 时回退到 count。
    /// 只作用于 key == nil 的「全部」行，各源分组的标签与角标完全保持原样。
    var allBracketText: String? = nil

    // MARK: - 竞品图取色与尺寸
    /// 左栏近黑底（覆盖宿主视图的 chipFill 底，保持一整块深色）。
    private let railBackground = Color(hex: "101014")
    /// 选中胶囊品牌蓝。
    private let selectedBlue = Color(hex: "2F6BF5")
    /// 未选中数字徽标固定橙。
    private let badgeOrange = Color(hex: "F5A524")
    /// 单行高度：36pt 对齐竞品约 36pt 行距。
    private let rowHeight: CGFloat = 36
    /// 紧凑行间距（无分隔线，靠间距切分行）。
    private let rowSpacing: CGFloat = 1
    /// 选中胶囊圆角。
    private let selectedRadius: CGFloat = 11

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(spacing: rowSpacing) {
                // 用下标做 id：groupKey 可空且源名可能重复，title 不能作为稳定标识。
                ForEach(Array(categories.enumerated()), id: \.offset) { _, category in
                    row(category)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 6)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(railBackground)
    }

    @ViewBuilder
    private func row(_ category: (key: String?, title: String, count: Int)) -> some View {
        let selected = selectedKey == category.key
        // v50：「全部」未完成时用 X/Y 覆盖括号内容；其余行仍显示该源条数，角标语义不变。
        let bracket = (category.key == nil ? allBracketText : nil) ?? "\(category.count)"
        Button {
            selectedKey = category.key
        } label: {
            HStack(spacing: 4) {
                Text(category.title)
                    .font(.system(size: 14, weight: selected ? .semibold : .medium))
                    // 左栏底色固定近黑，文字也固定白色系，避免浅色主题下黑字黑底不可见。
                    .foregroundColor(Color.white.opacity(0.92))
                    .lineLimit(1)
                    // v51：0.8→0.65，长源名优先整体缩小而非截断（配合 railWidth 132 + label 前 6 字）。
                    .minimumScaleFactor(0.65)
                    .multilineTextAlignment(.leading)

                if selected {
                    // 蓝底上的括号数字：纯白小字，与标题同排紧跟。
                    Text("(\(bracket))")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                } else {
                    // 未选中：橙色实心胶囊数字徽标，白字，紧贴文字右侧。
                    Text(bracket)
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(badgeOrange))
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: rowHeight, alignment: .leading)
            .background(
                Group {
                    if selected {
                        RoundedRectangle(cornerRadius: selectedRadius, style: .continuous)
                            .fill(selectedBlue)
                    } else {
                        // 未选中态：完全透明，无描边 / 无填充。
                        Color.clear
                    }
                }
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
    }
}
