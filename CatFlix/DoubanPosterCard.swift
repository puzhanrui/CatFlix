import SwiftUI

/// 豆瓣风格海报卡片：海报 + 片名 + 年份 / 分类角标。纯 UI，无数据职责。
/// 图片沿用工程既有的 AsyncImage 方案（iOS 15 原生），不引入新依赖。
struct DoubanPosterCard: View {
    let item: VideoItem
    var width: CGFloat = 112

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ZStack(alignment: .topTrailing) {
                posterLayer
                    .frame(width: width, height: width * 1.45)
                    .clipped()
                    .cornerRadius(12)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(AppTheme.stroke, lineWidth: 0.8)
                    )

                if let badge = badgeText {
                    Text(badge)
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(AppTheme.pink.opacity(0.92)))
                        .padding(6)
                }
            }
            .shadow(color: Color.black.opacity(0.12), radius: 8, x: 0, y: 4)

            Text(item.vod_name)
                .font(.subheadline.weight(.semibold))
                .foregroundColor(AppTheme.ink)
                .lineLimit(1)

            subtitleView
        }
        .frame(width: width, alignment: .leading)
    }

    /// 右上角角标优先显示 vod_remarks（如「9.2」「更新至10集」）。
    private var badgeText: String? {
        guard let remarks = item.vod_remarks, !remarks.isEmpty else { return nil }
        return remarks
    }

    private var subtitle: String {
        if let year = item.vod_year, !year.isEmpty { return year }
        return item.type_name ?? ""
    }

    @ViewBuilder
    private var subtitleView: some View {
        if !subtitle.isEmpty {
            Text(subtitle)
                .font(.caption2)
                .foregroundColor(AppTheme.secondary)
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private var posterLayer: some View {
        AsyncImage(url: URL(string: item.vod_pic)) { phase in
            switch phase {
            case .success(let image):
                image
                    .resizable()
                    .scaledToFill()
            case .failure:
                ZStack {
                    AppTheme.placeholder
                    Image(systemName: "film")
                        .foregroundColor(.white.opacity(0.85))
                }
            default:
                ZStack {
                    AppTheme.placeholder
                    ProgressView()
                        .progressViewStyle(CircularProgressViewStyle(tint: .white))
                }
            }
        }
    }
}
