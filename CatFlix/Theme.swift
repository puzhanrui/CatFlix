import SwiftUI
import UIKit

// MARK: - 全局视觉规范（柔和渐变背景 + 毛玻璃卡片 + 圆角海报）
// T05：深浅两套协调配色。沿用品牌紫并提亮；全部用 UIColor trait provider 动态解析，
// 随 CatFlixApp.preferredColorScheme（跟随系统/浅/深 三档）自动切换，视图主体零改。

private protocol Palette {
    var ink: UIColor { get }
    var secondary: UIColor { get }
    var pageBgTop: UIColor { get }
    var pageBgMid: UIColor { get }
    var pageBgBottom: UIColor { get }
    var accent: UIColor { get }
    var cardFill: UIColor { get }
    var chipFill: UIColor { get }
    var stroke: UIColor { get }
}

private struct LightPalette: Palette {
    var ink = UIColor(hex: "17151B")
    var secondary = UIColor(hex: "77717F")
    var pageBgTop = UIColor(hex: "F8F6FC")
    var pageBgMid = UIColor(hex: "FDEDF4")
    var pageBgBottom = UIColor(hex: "F5F8FF")
    var accent = UIColor(hex: "6C5CE7")
    var cardFill = UIColor.secondarySystemBackground.withAlphaComponent(0.82)
    var chipFill = UIColor.tertiarySystemBackground.withAlphaComponent(0.9)
    var stroke = UIColor.white.withAlphaComponent(0.55)
}

private struct DarkPalette: Palette {
    var ink = UIColor(hex: "F5F3F7")
    var secondary = UIColor(hex: "A9A3B2")
    var pageBgTop = UIColor(hex: "0E0E12")
    var pageBgMid = UIColor(hex: "17151B")
    var pageBgBottom = UIColor(hex: "1A1820")
    var accent = UIColor(hex: "8B7CF6") // 品牌紫提亮
    var cardFill = UIColor(hex: "1F1D24")
    var chipFill = UIColor(hex: "2A2732")
    var stroke = UIColor.white.withAlphaComponent(0.12)
}

enum AppTheme {
    /// 按当前 trait 选深浅色板。
    private static func palette(_ trait: UITraitCollection) -> Palette {
        if trait.userInterfaceStyle == .dark {
            return DarkPalette()
        }
        return LightPalette()
    }

    /// 动态色：随系统/手动外观自动切换。
    private static func dynamic(_ pick: @escaping (Palette) -> UIColor) -> Color {
        Color(uiColor: UIColor { trait in pick(palette(trait)) })
    }

    static var ink: Color { dynamic { $0.ink } }
    static var secondary: Color { dynamic { $0.secondary } }
    static var accent: Color { dynamic { $0.accent } }
    static var cardFill: Color { dynamic { $0.cardFill } }
    static var chipFill: Color { dynamic { $0.chipFill } }
    /// 卡片/海报描边（深色降到 0.12）。
    static var stroke: Color { dynamic { $0.stroke } }

    // 语义保留色（评分/类型标签），深色下适度提亮以保持对比。
    static var pink: Color { Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(hex: "FF8FB0") : UIColor(hex: "FF6B9A") }) }
    static var orange: Color { Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(hex: "FFB974") : UIColor(hex: "FF9F43") }) }
    static var blue: Color { Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(hex: "79ACFF") : UIColor(hex: "4A8CFF") }) }
    static var green: Color { Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(hex: "5FDCAA") : UIColor(hex: "35C78A") }) }

    static var pageBackground: LinearGradient {
        LinearGradient(
            colors: [
                dynamic { $0.pageBgTop },
                dynamic { $0.pageBgMid },
                dynamic { $0.pageBgBottom }
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    static var placeholder: LinearGradient {
        LinearGradient(
            colors: [
                Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(hex: "2A2732") : UIColor(hex: "D9D3E8") }),
                Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(hex: "332E3C") : UIColor(hex: "EADCEA") })
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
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

extension UIColor {
    convenience init(hex: String) {
        let clean = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var raw: UInt64 = 0
        Scanner(string: clean).scanHexInt64(&raw)
        let r: CGFloat
        let g: CGFloat
        let b: CGFloat
        let a: CGFloat
        switch clean.count {
        case 6:
            r = CGFloat((raw >> 16) & 0xFF) / 255
            g = CGFloat((raw >> 8) & 0xFF) / 255
            b = CGFloat(raw & 0xFF) / 255
            a = 1
        case 8:
            r = CGFloat((raw >> 24) & 0xFF) / 255
            g = CGFloat((raw >> 16) & 0xFF) / 255
            b = CGFloat((raw >> 8) & 0xFF) / 255
            a = CGFloat(raw & 0xFF) / 255
        default:
            r = 0.5; g = 0.5; b = 0.5; a = 1
        }
        self.init(red: r, green: g, blue: b, alpha: a)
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
                    .stroke(AppTheme.stroke, lineWidth: 0.8)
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
    /// 角标样式：TMDB 走「★评分」，猫源走「vod_remarks 原文」，无角标则标题下补一行。
    private let badgeStyle: BadgeStyle

    private enum BadgeStyle {
        case rating
        case remarks
        case none
    }

    init(item: VideoItem, width: CGFloat = 112) {
        self.item = item
        self.width = width
        self.tmdbPath = nil
        // 猫源海报：remarks 非空即在右上角展示原文胶囊（如「更新至218」「55集」）。
        self.badgeStyle = (item.vod_remarks?.isEmpty == false) ? .remarks : .none
    }

    /// TMDB 适配重载：仅展示用 VideoItem（K5），图片与评角标来自 TmdbMedia。
    /// 角标行为（黑色半透明 ★评分胶囊）保持原样，不受猫源新角标影响。
    init(tmdb: TmdbMedia, width: CGFloat = 112) {
        self.item = tmdb.toVideoItem()
        self.width = width
        self.tmdbPath = tmdb.posterPath
        self.badgeStyle = .rating
    }

    /// TMDB 映射的 vod_remarks 形如 "★ 8.7"，用作右上角评分角标。
    private var ratingText: String? {
        guard case .rating = badgeStyle,
              let remarks = item.vod_remarks, remarks.hasPrefix("★") else { return nil }
        let value = String(remarks.dropFirst()).trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : value
    }

    /// 猫源海报右上角角标：直接展示 vod_remarks 原文（如「更新至218」「55集」）。
    private var badgeRemarksText: String? {
        guard case .remarks = badgeStyle,
              let remarks = item.vod_remarks, !remarks.isEmpty else { return nil }
        return remarks
    }

    /// 角标已占用时，标题下方不再重复显示 remarks。
    private var hasOverlayBadge: Bool {
        switch badgeStyle {
        case .rating: return ratingText != nil
        case .remarks: return badgeRemarksText != nil
        case .none: return false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            posterLayer
                .frame(width: width, height: width * 1.42)
                .clipped()
                .cornerRadius(14)
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(AppTheme.stroke, lineWidth: 0.8)
                )
                .overlay(alignment: .topTrailing) {
                    badgeOverlay
                }
                .shadow(color: Color.black.opacity(0.12), radius: 8, x: 0, y: 4)

            Text(item.vod_name)
                .font(.subheadline.weight(.semibold))
                .foregroundColor(AppTheme.ink)
                .lineLimit(1)

            if !hasOverlayBadge, let remarks = item.vod_remarks, !remarks.isEmpty {
                Text(remarks)
                    .font(.caption2)
                    .foregroundColor(AppTheme.secondary)
                    .lineLimit(1)
            }
        }
        .frame(width: width, alignment: .leading)
    }

    @ViewBuilder
    private var badgeOverlay: some View {
        switch badgeStyle {
        case .rating:
            if let rating = ratingText {
                Text(rating)
                    .font(.caption2.weight(.bold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.black.opacity(0.62)))
                    .padding(6)
            }
        case .remarks:
            if let remarks = badgeRemarksText {
                Text(remarks)
                    .font(.caption2.weight(.bold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(AppTheme.orange))
                    .padding(6)
            }
        case .none:
            EmptyView()
        }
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

// MARK: - 来源标签 chip（v16 匹配资源页，图 3 红色系观感）
/// 只用 AppTheme 色板派生，深色自动协调，不硬编码UIColor/Color。
struct SourceChip: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption2.weight(.bold))
            .foregroundColor(AppTheme.pink)
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(AppTheme.pink.opacity(0.14))
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .stroke(AppTheme.pink.opacity(0.38), lineWidth: 0.8)
            )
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
