import SwiftUI

/// 订阅地址设置页：填入完整地址、刷新订阅、恢复内置源、展示三项状态（PRD S01/S02）。
struct SubscriptionView: View {

    @Environment(\.presentationMode) private var presentationMode
    @ObservedObject private var manager = SubscriptionManager.shared

    /// 预填用户的订阅链接（仅 UI 默认值，点「刷新订阅」才会真正下载 6.6MB 配置）。
    @State private var addressInput: String = {
        let saved = SubscriptionManager.shared.state.address
        return saved.isEmpty ? SubscriptionManager.defaultSubscriptionAddress : saved
    }()
    @State private var alertMessage: String?
    @State private var isBusy = false

    private struct AlertMessage: Identifiable {
        let id = UUID()
        let text: String
    }

    var body: some View {
        NavigationView {
            ZStack {
                AppTheme.pageBackground.ignoresSafeArea()

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 18) {
                        SoftCard {
                            VStack(alignment: .leading, spacing: 12) {
                                Text("完整订阅地址")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundColor(AppTheme.ink)

                                Text("已预填你的订阅链接。点「刷新订阅」才会下载约 6.6MB 配置、校验 MD5 并部署；也可改成其它 .md5 / index.js / JSON 地址。")
                                    .font(.caption2)
                                    .foregroundColor(AppTheme.secondary)

                                TextField(SubscriptionManager.defaultSubscriptionAddress, text: $addressInput)
                                    .autocapitalization(.none)
                                    .disableAutocorrection(true)
                                    .textFieldStyle(RoundedBorderTextFieldStyle())

                                HStack(spacing: 12) {
                                    Button {
                                        Task { await refresh() }
                                    } label: {
                                        HStack(spacing: 6) {
                                            if isBusy {
                                                ProgressView()
                                                    .progressViewStyle(CircularProgressViewStyle(tint: .white))
                                            }
                                            Text(isBusy ? "正在下载配置…" : "刷新订阅")
                                        }
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundColor(.white)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 10)
                                        .background(AppTheme.accent)
                                        .cornerRadius(12)
                                    }
                                    .disabled(isBusy || addressInput.trimmingCharacters(in: .whitespaces).isEmpty)

                                    Button {
                                        manager.restoreBuiltin()
                                        alertMessage = "已恢复内置默认源，重启 App 后生效。"
                                    } label: {
                                        Text("恢复内置")
                                            .font(.subheadline.weight(.medium))
                                            .foregroundColor(AppTheme.accent)
                                            .padding(.vertical, 10)
                                            .padding(.horizontal, 14)
                                            .background(AppTheme.chipFill)
                                            .cornerRadius(12)
                                    }
                                }
                                if isBusy {
                                    Text("正在下载约 6.6MB 配置并校验 MD5，请稍候…")
                                        .font(.caption2)
                                        .foregroundColor(AppTheme.secondary)
                                }
                            }
                        }
                        .padding(.horizontal, 16)

                        SoftCard {
                            VStack(alignment: .leading, spacing: 12) {
                                Text("当前状态")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundColor(AppTheme.ink)

                                statusRow(title: "源模式", value: manager.state.mode == .subscription ? "订阅源" : "内置源")
                                statusRow(title: "订阅地址", value: manager.state.address.isEmpty ? "未配置" : manager.state.address)
                                statusRow(title: "校验状态", value: statusText)
                                if let date = manager.state.lastUpdate {
                                    statusRow(title: "上次更新", value: Self.displayTime(date))
                                }
                                if !manager.state.expectedMD5.isEmpty {
                                    statusRow(title: "期望 MD5", value: manager.state.expectedMD5)
                                }
                                if !manager.state.actualMD5.isEmpty {
                                    statusRow(title: "实际 MD5", value: manager.state.actualMD5)
                                }
                                if manager.state.needsRestart {
                                    HStack(alignment: .top, spacing: 8) {
                                        Image(systemName: "arrow.clockwise.circle")
                                            .foregroundColor(AppTheme.orange)
                                        Text("订阅已更新，请重启 App 生效（当前引擎运行中，未做热切换）")
                                            .font(.caption2)
                                            .foregroundColor(AppTheme.secondary)
                                    }
                                }
                                if !manager.state.userMessage.isEmpty {
                                    HStack(alignment: .top, spacing: 8) {
                                        Image(systemName: "info.circle")
                                            .foregroundColor(AppTheme.accent)
                                        Text(manager.state.userMessage)
                                            .font(.caption2)
                                            .foregroundColor(AppTheme.secondary)
                                    }
                                }
                                if !manager.state.errorMessage.isEmpty {
                                    HStack(alignment: .top, spacing: 8) {
                                        Image(systemName: "exclamationmark.triangle")
                                            .foregroundColor(AppTheme.orange)
                                        Text(manager.state.errorMessage)
                                            .font(.caption2)
                                            .foregroundColor(AppTheme.secondary)
                                    }
                                }

                                Text("引擎运行时换源需重启 App 生效；订阅脚本为唯一猫源。")
                                    .font(.caption2)
                                    .foregroundColor(AppTheme.secondary)
                                    .padding(.top, 4)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.horizontal, 16)
                    }
                    .padding(.bottom, 36)
                }
            }
            .navigationTitle("订阅地址")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { presentationMode.wrappedValue.dismiss() }
                }
            }
            .alert(item: Binding(
                get: { alertMessage.map { AlertMessage(text: $0) } },
                set: { _ in alertMessage = nil }
            )) { message in
                Alert(title: Text("提示"), message: Text(message.text),
                      dismissButton: .default(Text("好的")))
            }
        }
    }

    private var statusText: String {
        switch manager.state.status {
        case .none: return "未校验"
        case .verifying: return "校验中…"
        case .success: return "✓ 校验通过"
        case .failed: return "✗ 校验失败"
        }
    }

    private func statusRow(title: String, value: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(title)
                .font(.caption)
                .foregroundColor(AppTheme.secondary)
                .frame(width: 72, alignment: .leading)
            Text(value)
                .font(.caption.weight(.medium))
                .foregroundColor(AppTheme.ink)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
    }

    private func refresh() async {
        guard !isBusy else { return }
        isBusy = true
        await manager.refresh(address: addressInput)
        isBusy = false
        if manager.state.needsRestart {
            alertMessage = "订阅已更新，请重启 App 生效。"
        } else if !manager.state.userMessage.isEmpty {
            alertMessage = manager.state.userMessage
        } else if manager.state.status == .success {
            alertMessage = "订阅已更新并部署。"
        } else if !manager.state.errorMessage.isEmpty {
            alertMessage = manager.state.errorMessage
        }
    }

    private static func displayTime(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        f.timeZone = TimeZone.current
        return f.string(from: date)
    }
}
