import SwiftUI
import UIKit

// MARK: - 全局视觉规范（参考 REX：柔和渐变背景 + 毛玻璃卡片 + 圆角海报）
enum AppTheme {
    static let ink = Color(hex: "17151B")
    static let secondary = Color(hex: "77717F")
    static let accent = Color(hex: "6C5CE7")
    static let pink = Color(hex: "FF6B9A")
    static let orange = Color(hex: "FF9F43")
    static let blue = Color(hex: "4A8CFF")
    static let green = Color(hex: "35C78A")

    static var pageBackground: LinearGradient {
        LinearGradient(
            colors: [
                Color(hex: "F8F6FC"),
                Color(hex: "FDEDF4"),
                Color(hex: "F5F8FF")
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    static var placeholder: LinearGradient {
        LinearGradient(
            colors: [Color(hex: "D9D3E8"), Color(hex: "EADCEA")],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    static var cardFill: Color {
        Color(uiColor: UIColor.secondarySystemBackground.withAlphaComponent(0.82))
    }

    static var chipFill: Color {
        Color(uiColor: UIColor.tertiarySystemBackground.withAlphaComponent(0.9))
    }

    static func warmGradient() -> LinearGradient {
        LinearGradient(colors: [Color(hex: "FFB36B"), Color(hex: "FF6B9A")],
                       startPoint: .leading, endPoint: .trailing)
    }

    static func coolGradient() -> LinearGradient {
        LinearGradient(colors: [Color(hex: "6C5CE7"), Color(hex: "4A8CFF")],
                       startPoint: .leading, endPoint: .trailing)
    }
}

extension Color {
    init(hex: String) {
        let clean = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var raw: UInt64 = 0
        Scanner(string: clean).scanHexInt64(&raw)

        let r: Double
        let g: Double
        let b: Double
        let a: Double

        switch clean.count {
        case 3:
            r = Double((raw >> 8) & 0xF) * 17 / 255
            g = Double((raw >> 4) & 0xF) * 17 / 255
            b = Double(raw & 0xF) * 17 / 255
            a = 1
        case 6:
            r = Double((raw >> 16) & 0xFF) / 255
            g = Double((raw >> 8) & 0xFF) / 255
            b = Double(raw & 0xFF) / 255
            a = 1
        case 8:
            r = Double((raw >> 24) & 0xFF) / 255
            g = Double((raw >> 16) & 0xFF) / 255
            b = Double((raw >> 8) & 0xFF) / 255
            a = Double(raw & 0xFF) / 255
        default:
            r = 0.5; g = 0.5; b = 0.5; a = 1
        }

        self.init(.sRGB, red: r, green: g, blue: b, opacity: a)
    }
}

// MARK: - 通用卡片
struct SoftCard<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        content
            .padding(18)
            .background(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(AppTheme.cardFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .stroke(Color.white.opacity(0.55), lineWidth: 0.8)
            )
            .shadow(color: Color.black.opacity(0.06), radius: 14, x: 0, y: 6)
    }
}

// MARK: - 区块标题
struct SectionHeader: View {
    let title: String
    var subtitle: String? = nil
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.title3.weight(.bold))
                    .foregroundColor(AppTheme.ink)
                if let subtitle = subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundColor(AppTheme.secondary)
                }
            }
            Spacer(minLength: 8)
            if let actionTitle = actionTitle, let action = action {
                Button(action: action) {
                    HStack(spacing: 2) {
                        Text(actionTitle)
                        Image(systemName: "chevron.right")
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundColor(AppTheme.accent)
                }
                .buttonStyle(PlainButtonStyle())
            }
        }
    }
}

// MARK: - 海报卡片
struct PosterCard: View {
    let item: VideoItem
    var width: CGFloat = 112
    // 非空时图片走 TmdbImage 双域名回退（K4）；为空则沿用猫源原图。
    private let tmdbPath: String?

    init(item: VideoItem, width: CGFloat = 112) {
        self.item = item
        self.width = width
        self.tmdbPath = nil
    }

    /// TMDB 适配重载：仅展示用 VideoItem（K5），图片与评角标来自 TmdbMedia。
    init(tmdb: TmdbMedia, width: CGFloat = 112) {
        self.item = tmdb.toVideoItem()
        self.width = width
        self.tmdbPath = tmdb.posterPath
    }

    /// TMDB 映射的 vod_remarks 形如 "★ 8.7"，用作右上角评分角标。
    private var ratingText: String? {
        guard let remarks = item.vod_remarks, remarks.hasPrefix("★") else { return nil }
        let value = String(remarks.dropFirst()).trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : value
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            posterLayer
                .frame(width: width, height: width * 1.42)
                .clipped()
                .cornerRadius(14)
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(Color.white.opacity(0.35), lineWidth: 0.8)
                )
                .overlay(alignment: .topTrailing) {
                    if let rating = ratingText {
                        Text(rating)
                            .font(.caption2.weight(.bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.black.opacity(0.62)))
                            .padding(6)
                    }
                }
                .shadow(color: Color.black.opacity(0.12), radius: 8, x: 0, y: 4)

            Text(item.vod_name)
                .font(.subheadline.weight(.semibold))
                .foregroundColor(AppTheme.ink)
                .lineLimit(1)

            if ratingText == nil, let remarks = item.vod_remarks, !remarks.isEmpty {
                Text(remarks)
                    .font(.caption2)
                    .foregroundColor(AppTheme.secondary)
                    .lineLimit(1)
            }
        }
        .frame(width: width, alignment: .leading)
    }

    @ViewBuilder
    private var posterLayer: some View {
        if let path = tmdbPath {
            TmdbPoster(path: path, width: width, height: width * 1.42)
        } else {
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
}

// MARK: - 剧照背景
struct BackdropImage: View {
    let url: String
    var blurred: Bool = false

    var body: some View {
        AsyncImage(url: URL(string: url)) { phase in
            switch phase {
            case .success(let image):
                image
                    .resizable()
                    .scaledToFill()
                    .blur(radius: blurred ? 18 : 0)
                    .clipped()
            case .failure:
                AppTheme.placeholder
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

// MARK: - 小标签
struct InfoTag: View {
    let text: String
    var color: Color = AppTheme.accent

    init(text: String, color: Color = AppTheme.accent) {
        self.text = text
        self.color = color
    }

    /// TMDB 适配重载：评分角标。
    init(rating: Double, color: Color = AppTheme.orange) {
        self.text = String(format: "★ %.1f", rating)
        self.color = color
    }

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
            Text(text)
                .font(.caption2.weight(.medium))
                .foregroundColor(AppTheme.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(AppTheme.chipFill)
        .cornerRadius(12)
    }
}

// MARK: - 空状态
struct EmptyStateView: View {
    let systemImage: String
    let title: String
    let message: String
    var buttonTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 34, weight: .light))
                .foregroundColor(AppTheme.accent)
                .padding(18)
                .background(Circle().fill(AppTheme.accent.opacity(0.10)))

            Text(title)
                .font(.headline)
                .foregroundColor(AppTheme.ink)

            Text(message)
                .font(.footnote)
                .foregroundColor(AppTheme.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)

            if let buttonTitle = buttonTitle, let action = action {
                Button(action: action) {
                    Text(buttonTitle)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 22)
                        .padding(.vertical, 9)
                        .background(AppTheme.coolGradient())
                        .cornerRadius(20)
                }
                .buttonStyle(PlainButtonStyle())
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
    }
}
