import Foundation

// 播放地址二次解析器。
//
// 苹果CMS 采集源返回的 vod_play_url 有两种：
//   1) 直接媒体地址（.../index.m3u8、.../xxx.mp4）——可直接交给 AVPlayer；
//   2) 网页播放页（如 https://v.gsuus.com/play/aM8E0vme）——页面里用
//      DPlayer / hls.js 播放，真实地址藏在脚本中（const vid = '.../index.m3u8'）。
//      直接把网页 URL 喂给 AVPlayer 会黑屏、显示 --:--，甚至崩溃。
//
// 本解析器在播放前把「网页播放页」还原成真实媒体地址：
//   - 先请求地址，看 Content-Type / 内容判断是不是 HTML；
//   - 从 HTML 里按多种常见模式提取 m3u8 / mp4；
//   - 兜底：很多采集站的播放页约定是「播放页 URL + /index.m3u8」，
//     验证返回 #EXTM3U 后采用。
// 所有请求都走 Net.session（trust-all），兼容 iOS 15.3 对新证书链的拒绝。
struct PlayResolver {

    static let shared = PlayResolver()

    // 解析后的结果
    struct Result {
        let url: String          // 最终可播放地址
        let resolved: Bool       // 是否做过二次解析
        let source: String       // 解析来源，便于诊断
    }

    // MARK: - 对外入口

    /// 把可能的网页播放页解析成真实媒体地址。
    /// 任何失败都安全回退到原始 URL，绝不抛错影响播放流程。
    func resolve(_ raw: String) async -> Result {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return Result(url: trimmed, resolved: false, source: "passthrough")
        }

        // 已经是直链媒体：不必再请求一次（既慢又可能触发防盗链）
        let ext = url.path.lowercased()
        if ext.hasSuffix(".m3u8") || ext.hasSuffix(".mp4") || ext.hasSuffix(".m4v") || ext.hasSuffix(".mov") {
            return Result(url: trimmed, resolved: false, source: "direct-ext")
        }

        do {
            let (data, response) = try await Net.session.data(from: url)
            let mime = (response as? HTTPURLResponse)?.allHeaderFields["Content-Type"] as? String ?? ""
            let lower = mime.lowercased()

            // 已经是媒体资源：直接播放
            if lower.contains("mpegurl") || lower.contains("video/") ||
               lower.contains("application/octet-stream") || lower.contains("binary") {
                return Result(url: trimmed, resolved: false, source: "direct-media")
            }

            // 是网页：解析
            if let html = String(data: data, encoding: .utf8), looksLikePlayerPage(html) {
                if let media = extractMediaURL(from: html, base: url) {
                    return Result(url: media, resolved: true, source: "html-script")
                }
                // 兜底约定：播放页 + /index.m3u8
                let candidate = appendIndexM3U8(trimmed)
                if await isM3U8(candidate) {
                    return Result(url: candidate, resolved: true, source: "append-index")
                }
            }
        } catch {
            // 请求失败时也尝试一次兜底约定（TLS/超时等情况）
            let candidate = appendIndexM3U8(trimmed)
            if await isM3U8(candidate) {
                return Result(url: candidate, resolved: true, source: "append-index-fallback")
            }
        }

        return Result(url: trimmed, resolved: false, source: "unresolved")
    }

    // MARK: - 判定 / 提取

    private func looksLikePlayerPage(_ html: String) -> Bool {
        let l = html.lowercased()
        return l.contains("<html") || l.contains("<head") ||
               l.contains("dplayer") || l.contains("hls.js") || l.contains("hls.min")
    }

    /// 从播放页 HTML 中提取真实媒体地址，支持多种常见写法。
    private func extractMediaURL(from html: String, base: URL) -> String? {
        // 1) 绝对 URL（.m3u8 / .mp4）
        if let m = firstMatch(#"https?://[^\s"'<>]+?\.m3u8(?:\?[^\s"'<>]*)?"#, in: html) {
            return m
        }
        if let m = firstMatch(#"https?://[^\s"'<>]+?\.mp4(?:\?[^\s"'<>]*)?"#, in: html) {
            return m
        }

        // 2) 变量赋值形式：const vid = 'xxx' / url: 'xxx' / url = "xxx"
        let assignPatterns = [
            #"(?:const|let|var)\s+\w*(?:url|vid|src|m3u8|play)[a-zA-Z0-9_]*\s*=\s*['"]([^'"]+)['"]"#,
            #"(?:url|src|vid|m3u8|videoUrl|playUrl)\s*[:=]\s*['"]([^'"]+\.(?:m3u8|mp4)[^'"]*)['"]"#
        ]
        for pattern in assignPatterns {
            if let raw = firstMatch(pattern, in: html, capture: 1) {
                if let absolute = absolutize(raw, base: base), absolute.contains(".m3u8") || absolute.contains(".mp4") {
                    return absolute
                }
            }
        }

        // 3) 页面里任意相对路径的 .m3u8
        if let rel = firstMatch(#"['"]([^'"]+\.m3u8(?:\?[^\s"'<>]*)?)['"]"#, in: html, capture: 1),
           let absolute = absolutize(rel, base: base) {
            return absolute
        }

        return nil
    }

    private func firstMatch(_ pattern: String, in text: String, capture: Int = 0) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        guard let match = regex.firstMatch(in: text, options: [], range: range) else { return nil }
        let r = match.range(at: capture)
        guard r.location != NSNotFound else { return nil }
        return ns.substring(with: r)
    }

    private func absolutize(_ raw: String, base: URL) -> String? {
        if raw.hasPrefix("http://") || raw.hasPrefix("https://") { return raw }
        guard let u = URL(string: raw, relativeTo: base) else { return nil }
        return u.absoluteString
    }

    private func appendIndexM3U8(_ raw: String) -> String {
        if raw.hasSuffix("/") { return raw + "index.m3u8" }
        return raw + "/index.m3u8"
    }

    private func isM3U8(_ urlString: String) async -> Bool {
        guard let url = URL(string: urlString) else { return false }
        do {
            let (data, response) = try await Net.session.data(from: url)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(code) else { return false }
            let head = String(data: data.prefix(512), encoding: .utf8) ?? ""
            return head.contains("#EXTM3U")
        } catch {
            return false
        }
    }
}
