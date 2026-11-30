import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var sourceManager: SourceManager
    @EnvironmentObject var selection: SelectionManager
    @AppStorage("appearanceMode") private var appearanceMode = 0
    @AppStorage("catflix_cache_cleared") private var cacheCleared = false
    /// TMDB 自定义接口配置开关的唯一可写点；key 与 TmdbConfig.enabledKey 逐字一致。
    /// true=使用下面接口配置页填的 apikey/代理（没填则用内置默认）；false=强制内置默认接口。
    /// 注意：只切换"用不用自定义配置"，TMDB 功能（首页/搜索/详情/日历）始终可用。
    @AppStorage(TmdbConfig.enabledKey) private var tmdbEnabled = true

    @State private var showSources = false
    @State private var showClearAlert = false
    @State private var showDiagnostics = false
    @State private var showTmdbConfig = false
    @State private var showLogCenter = false
    @State private var showSubscription = false
    @State private var showClearHomeAlert = false
    @State private var homeCacheSize = "0.0 MB"

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 18) {
                header

                SoftCard {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("当前播放源")
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(AppTheme.ink)
                            Spacer()
                            Image(systemName: "externaldrive")
                                .foregroundColor(AppTheme.accent)
                        }

                        Text(sourceManager.active?.name ?? "未设置")
                            .font(.title3.weight(.bold))
                            .foregroundColor(AppTheme.ink)

                        Text(sourceManager.active?.api ?? "还没有添加猫源")
                            .font(.caption)
                            .foregroundColor(AppTheme.secondary)
                            .lineLimit(2)

                        Button {
                            showSources = true
                        } label: {
                            HStack {
                                Text("管理播放源")
                                Spacer()
                                Image(systemName: "chevron.right")
                            }
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(AppTheme.accent)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(AppTheme.accent.opacity(0.10))
                            .cornerRadius(14)
                        }
                        .buttonStyle(PlainButtonStyle())
                    }
                }
                .padding(.horizontal, 16)

                SoftCard {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("外观")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(AppTheme.ink)

                        HStack(spacing: 8) {
                            appearanceButton(title: "跟随系统", value: 0, icon: "gearshape.2")
                            appearanceButton(title: "浅色", value: 1, icon: "sun.max")
                            appearanceButton(title: "深色", value: 2, icon: "moon")
                        }
                    }
                }
                .padding(.horizontal, 16)

                SoftCard {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("TMDB 数据（P1）")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(AppTheme.ink)

                        // v31：把数据源开关合并进「接口配置」这一行——
                        // 左半区 Button 点击进入配置页，右半区 Toggle 独立切换启用状态。
                        // 两者是 HStack 内并列的兄弟视图，点击区不重叠，互不触发。
                        HStack(spacing: 12) {
                            Button {
                                showTmdbConfig = true
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "network")
                                        .font(.system(size: 16, weight: .semibold))
                                        .foregroundColor(AppTheme.accent)
                                        .frame(width: 28)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("接口配置")
                                            .font(.subheadline.weight(.medium))
                                            .foregroundColor(AppTheme.ink)
                                        Text("apikey / API 代理 / 图片域名；关闭则使用内置默认接口")
                                            .font(.caption2)
                                            .foregroundColor(AppTheme.secondary)
                                            .lineLimit(2)
                                    }
                                    Spacer(minLength: 0)
                                }
                            }
                            .buttonStyle(PlainButtonStyle())

                            Toggle("", isOn: $tmdbEnabled)
                                .labelsHidden()
                                .toggleStyle(SwitchToggleStyle(tint: AppTheme.accent))
                        }
                        .padding(.vertical, 8)
                    }
                }
                .padding(.horizontal, 16)

                SoftCard {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("猫源")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(AppTheme.ink)

                        settingRow(icon: "plus.circle", title: "添加猫源",
                                   detail: "粘贴 JSON、单个地址或订阅地址") {
                            showSources = true
                        }
                        settingRow(icon: "trash", title: "清空 JS 缓存",
                                   detail: cacheCleared ? "已清空，下次加载会重新下载脚本" : "脚本更新后可使用") {
                            showClearAlert = true
                        }
                        settingRow(icon: "doc.text.magnifyingglass", title: "引擎诊断日志",
                                   detail: "查看 Node 猫源引擎启动记录（排查闪退）") {
                            // 架构 §6.1：入口保留，改为跳转日志中心并聚合引擎细节。
                            showLogCenter = true
                        }
                        settingRow(icon: "globe", title: "源配置中心",
                                   detail: "打开源引擎自带的 /website 页面配置猫源与订阅") {
                            let serial = selection.nextNavigationSerial()
                            selection.commit(.sourceConfig, for: serial)
                        }
                    }
                }
                .padding(.horizontal, 16)

                // 首页缓存与 JS 脚本缓存语义分离：这里只管 TMDB 推荐快照。
                SoftCard {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("存储")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(AppTheme.ink)

                        HStack(spacing: 12) {
                            Image(systemName: "internaldrive")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundColor(AppTheme.accent)
                                .frame(width: 28)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("首页缓存")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundColor(AppTheme.ink)
                                Text("当前占用 \(homeCacheSize) · 12 小时自动更新")
                                    .font(.caption2)
                                    .foregroundColor(AppTheme.secondary)
                            }
                            Spacer()
                        }
                        .padding(.vertical, 8)

                        settingRow(icon: "trash", title: "清除首页缓存",
                                   detail: "只清首页推荐缓存，不影响 JS 脚本缓存 / 猫源订阅 / 播放记录") {
                            showClearHomeAlert = true
                        }
                    }
                }
                .padding(.horizontal, 16)

                SoftCard {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("诊断与订阅")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(AppTheme.ink)

                        settingRow(icon: "ladybug.fill", title: "日志中心",
                                   detail: "崩溃堆栈 / 最后操作现场，一键复制或分享给开发者") {
                            showLogCenter = true
                        }
                        settingRow(icon: "link.circle", title: "订阅地址",
                                   detail: "填入完整订阅地址自动校验换源；内置源始终兜底") {
                            showSubscription = true
                        }
                    }
                }
                .padding(.horizontal, 16)

                SoftCard {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("关于")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(AppTheme.ink)

                        aboutRow(title: "版本", value: versionText)
                        aboutRow(title: "部署目标", value: "iOS 15.0")
                        aboutRow(title: "播放器", value: "系统 AVPlayer")
                        aboutRow(title: "脚本引擎", value: "JavaScriptCore")

                        Text("支持苹果CMS v10 JSON 接口与 CatVod/drpy JS 爬虫（含 .js.md5 校验）。本应用不提供任何影视内容。")
                            .font(.caption2)
                            .foregroundColor(AppTheme.secondary)
                            .padding(.top, 4)
                    }
                }
                .padding(.horizontal, 16)
            }
            .padding(.bottom, 36)
        }
        .sheet(isPresented: $showSources) {
            SourcesView()
        }
        .sheet(isPresented: $showTmdbConfig) {
            TmdbConfigView()
        }
        .sheet(isPresented: $showDiagnostics) {
            NavigationView {
                ScrollView {
                    Text(NodeRunner.shared.diagnosticLog())
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(AppTheme.ink)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }
                .navigationTitle("引擎诊断日志")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("关闭") { showDiagnostics = false }
                    }
                }
            }
        }
        .sheet(isPresented: $showLogCenter) {
            LogCenterView()
        }
        .sheet(isPresented: $showSubscription) {
            SubscriptionView()
        }
        .alert("清空 JS 缓存？", isPresented: $showClearAlert) {
            Button("取消", role: .cancel) {}
            Button("清空") {
                JSManager.shared.clearCache()
                cacheCleared = true
            }
        } message: {
            Text("下次加载 JS 源时会重新下载脚本并校验 MD5。")
        }
        .alert("清除首页缓存？", isPresented: $showClearHomeAlert) {
            Button("取消", role: .cancel) {}
            Button("清除") {
                CacheStore.shared.clearHome()
                homeCacheSize = CacheStore.shared.formattedHomeSize()
            }
        } message: {
            Text("只清除首页 TMDB 推荐缓存，下次进入首页会重建；不影响 JS 脚本缓存、猫源订阅与播放记录。")
        }
        .onAppear {
            homeCacheSize = CacheStore.shared.formattedHomeSize()
        }
    }

    /// 版本号从 Bundle 读取，禁止硬编码；格式固定 v<marketing> (build <build>)。
    private var versionText: String {
        let marketing = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "未知"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "未知"
        return "v\(marketing) (build \(build))"
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text("设置")
                    .font(.system(size: 30, weight: .bold, design: .rounded))
                    .foregroundColor(AppTheme.ink)
                Text("源、外观与播放器")
                    .font(.caption)
                    .foregroundColor(AppTheme.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.top, 4)
    }

    private func appearanceButton(title: String, value: Int, icon: String) -> some View {
        Button {
            appearanceMode = value
        } label: {
            VStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 18))
                Text(title)
                    .font(.caption2.weight(.medium))
            }
            .foregroundColor(appearanceMode == value ? .white : AppTheme.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(appearanceMode == value ? AppTheme.accent : AppTheme.chipFill)
            )
        }
        .buttonStyle(PlainButtonStyle())
    }

    private func settingRow(icon: String,
                            title: String,
                            detail: String,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(AppTheme.accent)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(AppTheme.ink)
                    Text(detail)
                        .font(.caption2)
                        .foregroundColor(AppTheme.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundColor(AppTheme.secondary)
            }
            .padding(.vertical, 8)
        }
        .buttonStyle(PlainButtonStyle())
    }

    private func aboutRow(title: String, value: String) -> some View {
        HStack {
            Text(title)
                .font(.caption)
                .foregroundColor(AppTheme.secondary)
            Spacer()
            Text(value)
                .font(.caption.weight(.medium))
                .foregroundColor(AppTheme.ink)
        }
    }
}

// MARK: - TMDB 接口配置（P1；值写入 TmdbConfig 的 UserDefaults 覆盖）

struct TmdbConfigView: View {
    @Environment(\.presentationMode) private var presentationMode

    @State private var apiKey = TmdbConfig.resolvedAPIKey()
    @State private var apiBase = TmdbConfig.resolvedAPIBase()
    @State private var imageBase = TmdbConfig.resolvedImageBase()
    @State private var imageFallback = TmdbConfig.resolvedImageFallbackBase()

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("鉴权")) {
                    TextField("apikey", text: $apiKey)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                }
                Section(header: Text("接口代理")) {
                    TextField("API 地址", text: $apiBase)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                }
                Section(header: Text("图片代理")) {
                    TextField("主域名", text: $imageBase)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                    TextField("备用域名", text: $imageFallback)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                }
                Section {
                    Button("恢复默认配置") {
                        TmdbConfig.clearAllOverrides()
                        apiKey = TmdbConfig.resolvedAPIKey()
                        apiBase = TmdbConfig.resolvedAPIBase()
                        imageBase = TmdbConfig.resolvedImageBase()
                        imageFallback = TmdbConfig.resolvedImageFallbackBase()
                    }
                    Text("留空即使用内置默认值。修改后下拉刷新首页即可生效。")
                        .font(.caption2)
                        .foregroundColor(AppTheme.secondary)
                }
            }
            .navigationTitle("TMDB 接口配置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") { presentationMode.wrappedValue.dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("保存") {
                        TmdbConfig.setOverride(key: TmdbConfig.OverrideKey.apiKey, value: apiKey)
                        TmdbConfig.setOverride(key: TmdbConfig.OverrideKey.apiBase, value: apiBase)
                        TmdbConfig.setOverride(key: TmdbConfig.OverrideKey.imageBase, value: imageBase)
                        TmdbConfig.setOverride(key: TmdbConfig.OverrideKey.imageFallback, value: imageFallback)
                        presentationMode.wrappedValue.dismiss()
                    }
                }
            }
        }
    }
}
