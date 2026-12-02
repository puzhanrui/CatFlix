import SwiftUI

/// 订阅地址设置页（多订阅管理）：新增 / 切换 / 左滑删除订阅记录，并展示当前部署状态。
/// 引擎是单脚本实例：点击任意历史记录即通过 refresh(address:) 部署为当前订阅。
@MainActor
struct SubscriptionView: View {

    @Environment(\.presentationMode) private var presentationMode
    @ObservedObject private var manager = SubscriptionManager.shared

    /// 仅作 UI 预填，绝不自动下载；必须点「提交」才触发部署。
    /// 优先预填当前激活地址，老用户无地址时才用默认值。
    @State private var addressInput: String = {
        let saved = SubscriptionManager.shared.state.address
        return saved.isEmpty ? SubscriptionManager.defaultSubscriptionAddress : saved
    }()
    @State private var nameInput: String = ""
    @State private var alertMessage: String?
    @State private var isBusy = false
    /// 正在部署的历史条目（nil 表示正在提交新地址），用于区分行内与按钮的 loading。
    @State private var selectingID: UUID?
    /// 删源二次确认：失败路径绝不删源，只有这次显式确认才调用 restoreBuiltin()。
    @State private var showClearConfirm = false
    /// 左滑重命名：当前正在改名的记录 + 输入框文本（iOS 15 用自定义 sheet 承载输入框）。
    @State private var renamingEntry: SubscriptionEntry?
    @State private var renameText: String = ""
    /// 脚本缓存大小展示（进页面 / 清除后刷新）。
    @State private var cacheSizeText: String = "计算中…"
    /// 清除脚本缓存二次确认。
    @State private var showClearCacheConfirm = false

    private struct AlertMessage: Identifiable {
        let id = UUID()
        let text: String
    }

    /// 重命名弹层：iOS 15 的 Alert 不支持 TextField，改用自定义 sheet。
    private struct RenameSheet: View {
        let entry: SubscriptionEntry
        @Binding var text: String
        let onConfirm: () -> Void
        @Environment(\.presentationMode) private var presentationMode

        var body: some View {
            NavigationView {
                VStack(spacing: 16) {
                    TextField("订阅名称", text: $text)
                        .textFieldStyle(RoundedBorderTextFieldStyle())
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                    Text("给「\(entry.displayName)」换个名字")
                        .font(.caption)
                        .foregroundColor(AppTheme.secondary)
                    Spacer()
                }
                .padding()
                .navigationTitle("重命名订阅")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button("取消") { presentationMode.wrappedValue.dismiss() }
                    }
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("确定") {
                            onConfirm()
                            presentationMode.wrappedValue.dismiss()
                        }
                    }
                }
            }
        }
    }

    // MARK: - Alert 绑定与构造（从 body 拆出，避免 SwiftUI 类型检查超时）

    private var alertMessageBinding: Binding<AlertMessage?> {
        Binding(
            get: { alertMessage.map { AlertMessage(text: $0) } },
            set: { _ in alertMessage = nil }
        )
    }

    private func hintAlert(_ message: AlertMessage) -> Alert {
        Alert(title: Text("提示"), message: Text(message.text),
              dismissButton: .default(Text("好的")))
    }

    private func clearConfirmAlert() -> Alert {
        Alert(
            title: Text("清除订阅"),
            message: Text("将删除已订阅脚本，App 将暂无视频源，确定清除？"),
            primaryButton: .destructive(Text("确定清除")) {
                // 护栏：仅用户显式二次确认才允许删源；失败分支永不走到这里。
                guard SourceSwapGuard.mayClearSubscription(userConfirmed: true) else { return }
                manager.restoreBuiltin()
                alertMessage = "已清除订阅源与站点列表。"
            },
            secondaryButton: .cancel(Text("取消"))
        )
    }

    private func clearCacheConfirmAlert() -> Alert {
        Alert(
            title: Text("清除脚本缓存"),
            message: Text("清除后，下次切换已缓存的源需重新下载约 6~11MB 配置。当前正在使用的源不受影响。确定清除？"),
            primaryButton: .destructive(Text("确定清除")) {
                SubscriptionScriptCache.shared.clearCache()
                refreshCacheSize()
                alertMessage = "已清除脚本缓存。"
            },
            secondaryButton: .cancel(Text("取消"))
        )
    }

    var body: some View {
        NavigationView {
            ZStack {
                AppTheme.pageBackground.ignoresSafeArea()

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 22) {
                        inputCard
                        historySection
                        statusCard
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 36)
                }
            }
            .onAppear { refreshCacheSize() }
            .navigationTitle("设置视频源")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("关闭") { presentationMode.wrappedValue.dismiss() }
                        .tint(AppTheme.blue)
                }
            }
            .alert(item: alertMessageBinding) { message in hintAlert(message) }
            .alert(isPresented: $showClearConfirm) { clearConfirmAlert() }
            .alert(isPresented: $showClearCacheConfirm) { clearCacheConfirmAlert() }
            .sheet(item: $renamingEntry) { entry in
                RenameSheet(entry: entry, text: $renameText) {
                    manager.renameEntry(id: entry.id, to: renameText)
                    renameText = ""
                }
            }
        }
    }

    // MARK: - 顶部输入卡片

    private var inputCard: some View {
        SoftCard {
            VStack(spacing: 0) {
                TextField("视频源地址", text: $addressInput)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .textFieldStyle(PlainTextFieldStyle())
                    .font(.body)
                    .foregroundColor(AppTheme.ink)
                    .padding(.vertical, 14)

                Divider()

                TextField("视频源名称，可不填", text: $nameInput)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .textFieldStyle(PlainTextFieldStyle())
                    .font(.body)
                    .foregroundColor(AppTheme.ink)
                    .padding(.vertical, 14)

                Divider()

                HStack(spacing: 10) {
                    Button {
                        Task { await submit() }
                    } label: {
                        HStack(spacing: 6) {
                            if isBusy && selectingID == nil {
                                ProgressView()
                                    .progressViewStyle(CircularProgressViewStyle(tint: AppTheme.accent))
                            }
                            Text(isBusy && selectingID == nil ? "提交中…" : "提交")
                                .font(.subheadline.weight(.medium))
                                .foregroundColor(AppTheme.accent)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PlainButtonStyle())
                    .disabled(isBusy || addressInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if isBusy && selectingID == nil {
                        Text("下载约 6.6MB 配置并校验 MD5…")
                            .font(.caption2)
                            .foregroundColor(AppTheme.secondary)
                            .lineLimit(1)
                    }
                }
                .padding(.top, 14)
            }
        }
    }

    // MARK: - 历史记录

    private var historySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("历史记录")
                .font(.caption)
                .foregroundColor(AppTheme.secondary)
                .padding(.leading, 4)

            if manager.entries.isEmpty {
                Text("暂无历史记录，添加订阅后会显示在这里")
                    .font(.footnote)
                    .foregroundColor(AppTheme.secondary)
                    .frame(maxWidth: .infinity, minHeight: 72, alignment: .center)
                    .background(historyCardBackground)
            } else {
                VStack(spacing: 0) {
                    ForEach(manager.entries) { entry in
                        historyRow(entry)
                        if entry.id != manager.entries.last?.id {
                            Divider()
                                .padding(.leading, 16)
                        }
                    }
                }
                .background(historyCardBackground)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
        }
    }

    private var historyCardBackground: some View {
        RoundedRectangle(cornerRadius: 16, style: .continuous)
            .fill(AppTheme.cardFill)
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(AppTheme.stroke, lineWidth: 0.8)
            )
    }

    private func historyRow(_ entry: SubscriptionEntry) -> some View {
        // 大小写不敏感比较：去重按 lowercase 命中，但部署用新输入大小写覆盖 state.address，
        // 若按大小写敏感比较会导致同地址不同大小写提交后高亮丢失。
        let currentAddress = manager.state.address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isActive = entry.address.lowercased() == currentAddress
        let isSelecting = isBusy && selectingID == entry.id

        return Button {
            guard !isBusy else { return }
            Task { await select(entry) }
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text(entry.displayName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(AppTheme.ink)
                        .lineLimit(1)

                    if isActive {
                        Text("当前")
                            .font(.caption2.weight(.medium))
                            .foregroundColor(AppTheme.accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(AppTheme.accent.opacity(0.12))
                            .cornerRadius(6)
                    }

                    Spacer(minLength: 0)

                    if isSelecting {
                        ProgressView()
                            .progressViewStyle(CircularProgressViewStyle(tint: AppTheme.accent))
                            .scaleEffect(0.8)
                    }
                }

                Text(entry.address)
                    .font(.caption)
                    .foregroundColor(AppTheme.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
            .background(isActive ? AppTheme.accent.opacity(0.08) : Color.clear)
            .overlay(alignment: .leading) {
                if isActive {
                    Rectangle()
                        .fill(AppTheme.accent)
                        .frame(width: 3)
                        .padding(.vertical, 8)
                }
            }
        }
        .buttonStyle(PlainButtonStyle())
        .disabled(isBusy)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                withAnimation { manager.removeEntry(id: entry.id) }
            } label: {
                Label("删除", systemImage: "trash")
            }
            Button {
                renameText = entry.displayName
                renamingEntry = entry
            } label: {
                Label("重命名", systemImage: "pencil")
            }
            .tint(.blue)
        }
    }

    // MARK: - 当前状态

    private var statusCard: some View {
        SoftCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("当前状态")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(AppTheme.ink)

                statusRows
                statusNotes

                Divider()
                clearCacheButton
                restoreButton

                Text("提交新地址后会立刻切换到新源；订阅脚本为唯一猫源。")
                    .font(.caption2)
                    .foregroundColor(AppTheme.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var statusRows: some View {
        VStack(alignment: .leading, spacing: 12) {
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
            statusRow(title: "脚本缓存", value: cacheSizeText)
        }
    }

    @ViewBuilder
    private var statusNotes: some View {
        // 兼容旧版本持久化的 needsRestart：热重载已是默认路径，此处只做诚实兜底。
        if manager.state.needsRestart {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "arrow.clockwise.circle")
                    .foregroundColor(AppTheme.orange)
                Text("已切换到新源；若站点未变化，请重新提交一次。")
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
    }

    private var restoreButton: some View {
        Button {
            // 不再直接删源：文案改为「清除订阅」，点击必须二次确认（见 body 的 alert）。
            showClearConfirm = true
        } label: {
            Text("清除订阅")
                .font(.subheadline.weight(.medium))
                .foregroundColor(AppTheme.accent)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(AppTheme.chipFill)
                .cornerRadius(12)
        }
        .buttonStyle(PlainButtonStyle())
        .disabled(isBusy)
    }

    private var clearCacheButton: some View {
        Button {
            showClearCacheConfirm = true
        } label: {
            Text("清除脚本缓存")
                .font(.subheadline.weight(.medium))
                .foregroundColor(AppTheme.accent)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(AppTheme.chipFill)
                .cornerRadius(12)
        }
        .buttonStyle(PlainButtonStyle())
        .disabled(isBusy)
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

    // MARK: - 动作

    /// 提交即添加 + 部署（多订阅的核心交互：添加后立刻成为当前订阅）。
    private func submit() async {
        guard !isBusy else { return }
        let address = addressInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = nameInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard manager.addEntry(name: name, address: address) else {
            alertMessage = "订阅地址无效，请填写完整的 http(s) 链接。"
            return
        }
        nameInput = ""
        await deploy(address: address)
    }

    private func select(_ entry: SubscriptionEntry) async {
        await deploy(address: entry.address, entryID: entry.id)
    }

    /// 部署统一走既有 refresh(address:) 流水线；状态字段由它负责更新。
    private func deploy(address: String, entryID: UUID? = nil) async {
        guard !isBusy else { return }
        isBusy = true
        selectingID = entryID
        await manager.refresh(address: address)
        selectingID = nil
        isBusy = false

        if manager.state.needsRestart {
            alertMessage = "已切换到新源。"
        } else if !manager.state.userMessage.isEmpty {
            alertMessage = manager.state.userMessage
        } else if manager.state.status == .success {
            alertMessage = "订阅已更新并部署。"
        } else if !manager.state.errorMessage.isEmpty {
            alertMessage = manager.state.errorMessage
        }
    }

    private func refreshCacheSize() {
        cacheSizeText = SubscriptionScriptCache.formattedSize(
            SubscriptionScriptCache.shared.totalSizeBytes
        )
    }

    private static func displayTime(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        f.timeZone = TimeZone.current
        return f.string(from: date)
    }
}
