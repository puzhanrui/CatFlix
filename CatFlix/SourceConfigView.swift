import SwiftUI
import WebKit

/// 源配置中心的加载阶段。文件内共享（非嵌套），便于 ConfigWebView 绑定同一状态。
enum SourceConfigPhase {
    case starting
    case loading
    case ready
    case failed(String)

    /// 仅页面加载成功后显示 webView。加载中/失败时用 opacity 隐藏但仍留在视图树里——
    /// 否则 didFinish 无处触发，phase 永远无法从 .loading 进入 .ready。
    var showsWebView: Bool {
        if case .ready = self { return true }
        return false
    }
}

/// v34 需求2：源配置中心。
/// 配置 UI 完全来自 Node 猫源引擎自带的 `GET /website` Web 页面；
/// App 只负责启动引擎 + 用 WKWebView 打开 `NodeRunner.shared.baseURL + "/website"`。
/// 本文件不含任何配置项定义、Cookie 存储或播放注入代码。
struct SourceConfigView: View {
    @EnvironmentObject var selection: SelectionManager

    @State private var phase: SourceConfigPhase = .starting
    @State private var progress: Double = 0
    /// 刷新 / 重试时递增，强制重建 WKWebView，避免旧页面残留状态。
    @State private var webViewID: UInt64 = 0
    /// 配置页路径：内置源在 /website，部分新源改到根路径 "/"；引擎就绪后自动探测确定。
    @State private var configPath: String = "/website"

    /// 唯一配置入口：端口来自 NodeRunner.baseURL，路径由就绪后的探测决定，绝不硬编码端口。
    private var configURL: URL {
        URL(string: NodeRunner.shared.baseURL + configPath)!
    }

    var body: some View {
        NavigationView {
            ZStack {
                AppTheme.pageBackground.ignoresSafeArea()
                content
            }
            .navigationTitle("源配置中心")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("返回") { selection.route = nil }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        reload()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
        }
        .task {
            await start()
        }
    }

    @ViewBuilder
    private var content: some View {
        ZStack {
            ConfigWebView(url: loadURL, phase: $phase, progress: $progress)
                .id(webViewID)
                .opacity(phase.showsWebView ? 1 : 0)
                .allowsHitTesting(phase.showsWebView)

            switch phase {
            case .starting, .loading:
                VStack(spacing: 14) {
                    ProgressView(value: progress)
                        .progressViewStyle(LinearProgressViewStyle(tint: AppTheme.accent))
                        .frame(maxWidth: 240)
                    Text("正在启动源引擎…")
                        .font(.footnote)
                        .foregroundColor(AppTheme.secondary)
                }
            case .failed(let message):
                EmptyStateView(systemImage: "exclamationmark.triangle",
                               title: "源配置中心不可用",
                               message: message,
                               buttonTitle: "重试") {
                    reload()
                }
            case .ready:
                EmptyView()
            }
        }
    }

    /// 引擎未就绪前不发起任何页面请求；进入 .loading 后才把 URL 交给 WKWebView。
    private var loadURL: URL? {
        switch phase {
        case .loading, .ready: return configURL
        case .starting, .failed: return nil
        }
    }

    private func start() async {
        phase = .starting
        progress = 0
        let ok = await NodeRunner.shared.ensureStarted()
        guard ok else {
            phase = .failed("源引擎启动失败，请重试")
            return
        }
        // 引擎已就绪：先探测配置页实际路径，再进入 .loading 把 URL 交给 WKWebView。
        configPath = await detectConfigPath()
        phase = .loading
        webViewID &+= 1
    }

    /// 依次探测 /website 与 /，取第一个返回 200 且为 HTML 配置页的路径。
    /// 都不命中时沿用默认 /website（保持旧行为，不轻易报 failed）。
    /// 只做路径选择与透传，不解析、不注入任何配置内容。
    private func detectConfigPath() async -> String {
        let base = NodeRunner.shared.baseURL
        for path in ["/website", "/"] {
            guard let url = URL(string: base + path) else { continue }
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.cachePolicy = .reloadIgnoringLocalCacheData
            do {
                let (data, resp) = try await Net.session.data(for: request)
                guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { continue }
                let contentType = http.value(forHTTPHeaderField: "Content-Type") ?? ""
                guard contentType.localizedCaseInsensitiveContains("text/html") else { continue }
                // 少量 body 再确认是 HTML 文档，避免把 JSON/纯文本误判为配置页。
                let head = String(decoding: data.prefix(4096), as: UTF8.self).lowercased()
                if head.contains("<!doctype") || head.contains("<html") {
                    return path
                }
            } catch { /* 该路径不可用，继续下一个候选 */ }
        }
        return "/website"
    }

    private func reload() {
        Task { await start() }
    }
}

// MARK: - WKWebView 桥

/// 只做三件事：加载指定 URL、把导航结果回写 phase、把 estimatedProgress 回写 progress。
/// target=_blank 用同一个 webView 重新 load，不新开窗口、不做脚本注入。
struct ConfigWebView: UIViewRepresentable {
    let url: URL?
    @Binding var phase: SourceConfigPhase
    @Binding var progress: Double

    func makeCoordinator() -> Coordinator {
        Coordinator(phase: $phase, progress: $progress)
    }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator

        // KVO：加载进度。回调切主线程再写 @State。
        context.coordinator.progressObservation = webView.observe(
            \.estimatedProgress, options: [.new]
        ) { _, change in
            let value = change.newValue ?? 0
            DispatchQueue.main.async {
                context.coordinator.progress.wrappedValue = value
            }
        }
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        // URL 由「无 → 有」时加载一次；刷新由外层 .id(webViewID) 重建，不重复请求。
        guard let url = url, context.coordinator.loadedURL != url else { return }
        context.coordinator.loadedURL = url
        webView.load(URLRequest(url: url))
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.progressObservation?.invalidate()
        webView.navigationDelegate = nil
        webView.stopLoading()
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var phase: Binding<SourceConfigPhase>
        var progress: Binding<Double>
        var progressObservation: NSKeyValueObservation?
        var loadedURL: URL?

        init(phase: Binding<SourceConfigPhase>, progress: Binding<Double>) {
            self.phase = phase
            self.progress = progress
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            DispatchQueue.main.async {
                self.phase.wrappedValue = .ready
                self.progress.wrappedValue = 1
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            setFailed(error)
        }

        func webView(_ webView: WKWebView,
                     didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: Error) {
            setFailed(error)
        }

        /// target=_blank：新窗口请求直接用同一 webView 打开（简单处理，不引入额外窗口）。
        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            let isLink = navigationAction.navigationType == .linkActivated
            let opensBlank = navigationAction.targetFrame == nil
                || navigationAction.targetFrame?.isMainFrame == false
            if isLink, opensBlank, let targetURL = navigationAction.request.url {
                webView.load(URLRequest(url: targetURL))
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }

        private func setFailed(_ error: Error) {
            DispatchQueue.main.async {
                self.phase.wrappedValue = .failed("页面加载失败：\(error.localizedDescription)")
            }
        }
    }
}
