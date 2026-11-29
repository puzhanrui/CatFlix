import SwiftUI

/// 匹配资源条目行（v16 / T02，观感参照图 3）。
/// 「猫源真实条目 + 来源 + 源标签 chip」，整行可点即播；只用 AppTheme 色板。
struct MatchResourceRow: View {
    let entry: MatchEntry
    var onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 12) {
                posterLayer
                    .frame(width: 46, height: 64)
                    .clipped()
                    .cornerRadius(8)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(AppTheme.stroke, lineWidth: 0.8)
                    )

                VStack(alignment: .leading, spacing: 7) {
                    Text(entry.item.vod_name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(AppTheme.ink)
                        .lineLimit(1)

                    HStack(spacing: 8) {
                        SourceChip(text: entry.sourceLabel)
                        Text(entry.source.name)
                            .font(.caption2)
                            .foregroundColor(AppTheme.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }

                    if let remarks = entry.item.vod_remarks, !remarks.isEmpty {
                        Text(remarks)
                            .font(.caption2)
                            .foregroundColor(AppTheme.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 0)

                Image(systemName: "play.circle.fill")
                    .font(.title3)
                    .foregroundColor(AppTheme.accent)
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(AppTheme.cardFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(AppTheme.stroke, lineWidth: 0.8)
            )
        }
        .buttonStyle(PlainButtonStyle())
    }

    @ViewBuilder
    private var posterLayer: some View {
        AsyncImage(url: URL(string: entry.item.vod_pic)) { phase in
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
