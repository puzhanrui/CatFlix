import SwiftUI

/// 图片 URL 构造 + 双域名回退（K4）。
/// apikey / 域名只从 TmdbConfig 读取，其他文件不得硬编码。
enum TmdbImage {
    static func posterURL(_ path: String?, _ size: String = "w342") -> URL? {
        guard let normalized = normalizedPath(path) else { return nil }
        return makeURL(normalized, size: size, base: TmdbConfig.resolvedImageBase())
    }

    static func backdropURL(_ path: String?, _ size: String = "w780") -> URL? {
        guard let normalized = normalizedPath(path) else { return nil }
        return makeURL(normalized, size: size, base: TmdbConfig.resolvedImageBase())
    }

    /// 主域名失效时的备用 URL；与主域名相同时不重复返回。
    static func fallbackURL(_ path: String?, _ size: String, isBackdrop: Bool) -> URL? {
        guard let normalized = normalizedPath(path) else { return nil }
        let primary = isBackdrop
            ? backdropURL(path, size)
            : posterURL(path, size)
        let fallback = makeURL(normalized, size: size,
                               base: TmdbConfig.resolvedImageFallbackBase())
        guard let f = fallback, f != primary else { return nil }
        return f
    }

    /// 按优先级返回候选 URL（主 → 备），path 为空返回空数组由占位图兜底。
    static func candidates(_ path: String?,
                           _ size: String = "w342",
                           isBackdrop: Bool = false) -> [URL] {
        guard let normalized = normalizedPath(path) else { return [] }
        var result: [URL] = []
        if let url = makeURL(normalized, size: size, base: TmdbConfig.resolvedImageBase()) {
            result.append(url)
        }
        if let url = makeURL(normalized, size: size,
                             base: TmdbConfig.resolvedImageFallbackBase()),
           !result.contains(url) {
            result.append(url)
        }
        return result
    }

    private static func normalizedPath(_ path: String?) -> String? {
        guard let raw = path else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return trimmed.hasPrefix("/") ? trimmed : "/" + trimmed
    }

    private static func makeURL(_ path: String, size: String, base: String) -> URL? {
        URL(string: "\(base)/\(size)\(path)")
    }
}

/// 候选 URL 依次尝试的异步图片视图：主域名失败自动切备用，全部失败显示占位。
/// 只使用 iOS 15 的 AsyncImage，不引入新依赖。
struct TmdbRemoteImage: View {
    let urls: [URL]
    var contentMode: ContentMode = .fill
    @State private var index = 0

    var body: some View {
        Group {
            if let url = currentURL {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .aspectRatio(contentMode: contentMode)
                    case .failure:
                        AppTheme.placeholder
                            .onAppear { advance() }
                    default:
                        ZStack {
                            AppTheme.placeholder
                            ProgressView()
                                .progressViewStyle(CircularProgressViewStyle(tint: .white))
                        }
                    }
                }
            } else {
                AppTheme.placeholder
            }
        }
    }

    private var currentURL: URL? {
        guard !urls.isEmpty else { return nil }
        return urls[min(index, urls.count - 1)]
    }

    private func advance() {
        guard index + 1 < urls.count else { return }
        index += 1
    }
}

/// TMDB 海报（固定尺寸）。
struct TmdbPoster: View {
    let path: String?
    var size: String = "w342"
    let width: CGFloat
    let height: CGFloat
    var contentMode: ContentMode = .fill

    var body: some View {
        TmdbRemoteImage(urls: TmdbImage.candidates(path, size),
                        contentMode: contentMode)
            .frame(width: width, height: height)
            .clipped()
    }
}

/// TMDB 背景图（跟随父容器宽度，父级用 .frame(height:) 控制高度）。
struct TmdbBackdrop: View {
    let path: String?
    var size: String = "w780"

    var body: some View {
        GeometryReader { geo in
            TmdbRemoteImage(urls: TmdbImage.candidates(path, size, isBackdrop: true))
                .frame(width: geo.size.width, height: geo.size.height)
        }
    }
}
