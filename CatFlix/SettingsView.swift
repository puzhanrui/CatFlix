import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var sourceManager: SourceManager
    @AppStorage("appearanceMode") private var appearanceMode = 0
    @AppStorage("catflix_cache_cleared") private var cacheCleared = false

    @State private var showSources = false
    @State private var showClearAlert = false
    @State private var showDiagnostics = false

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
                            showDiagnostics = true
                        }
                    }
                }
                .padding(.horizontal, 16)

                SoftCard {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("关于")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(AppTheme.ink)

                        aboutRow(title: "版本", value: "1.1 · REX 风格界面")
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
        .alert("清空 JS 缓存？", isPresented: $showClearAlert) {
            Button("取消", role: .cancel) {}
            Button("清空") {
                JSManager.shared.clearCache()
                cacheCleared = true
            }
        } message: {
            Text("下次加载 JS 源时会重新下载脚本并校验 MD5。")
        }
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
