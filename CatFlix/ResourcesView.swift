import SwiftUI

/// 资源页：卡片网格展示订阅地址列表（复用 SubscriptionManager 公开接口，不改换源逻辑）。
/// 卡片只展示已有数据：名称 / 地址 host / 当前使用 / 已缓存；测速、站点数等留作后期拓展。
@MainActor
struct ResourcesView: View {

    @ObservedObject private var manager = SubscriptionManager.shared

    @State private var searchText: String = ""
    @State private var isSearching = false
    @State private var isBusy = false
    @State private var alertMessage: String?
    @State private var showAdd = false
    @State private var addName: String = ""
    @State private var addAddress: String = SubscriptionManager.defaultSubscriptionAddress
    @State private var renamingEntry: SubscriptionEntry?
    @State private var renameText: String = ""
    @State private var pendingDelete: SubscriptionEntry?

    private struct AlertMessage: Identifiable {
        let id = UUID()
        let text: String
    }

    // MARK: - body（极简，Alert 与 sheet 内容全部拆出，避免类型检查超时）

    var body: some View {
        ZStack {
            AppTheme.pageBackground.ignoresSafeArea()
            content
        }
        .alert(item: alertMessageBinding) { message in hintAlert(message) }
        .alert(item: deleteBinding) { entry in deleteConfirmAlert(entry) }
        .sheet(isPresented: $showAdd) { addSheet }
        .sheet(item: $renamingEntry) { entry in renameSheet(entry) }
    }

    // MARK: - 页面结构

    private var content: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 16) {
                header
                if isSearching { searchField }
                listing
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 32)
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("资源")
                    .font(.system(size: 30, weight: .bold, design: .rounded))
                    .foregroundColor(AppTheme.ink)
                Text("订阅地址 · 共 \(manager.entries.count) 条")
                    .font(.caption)
                    .foregroundColor(AppTheme.secondary)
            }
            Spacer(minLength: 0)

            Button {
                withAnimation {
                    isSearching.toggle()
                    if !isSearching { searchText = "" }
                }
            } label: {
                Image(systemName: isSearching ? "xmark.circle" : "magnifyingglass")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundColor(AppTheme.accent)
                    .frame(width: 36, height: 36)
                    .background(AppTheme.chipFill)
                    .clipShape(Circle())
            }
            .buttonStyle(PlainButtonStyle())

            Button { showAdd = true } label: {
                Image(systemName: "plus")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 36, height: 36)
                    .background(AppTheme.coolGradient())
                    .clipShape(Circle())
            }
            .buttonStyle(PlainButtonStyle())
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundColor(AppTheme.secondary)
            TextField("搜索名称或地址", text: $searchText)
                .autocapitalization(.none)
                .disableAutocorrection(true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(AppTheme.cardFill)
        .cornerRadius(12)
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(AppTheme.stroke, lineWidth: 0.8)
        )
    }

    @ViewBuilder
    private var listing: some View {
        if manager.entries.isEmpty {
            emptyState("暂无订阅源，点右上角 + 添加")
        } else if filteredEntries.isEmpty {
            emptyState("没有匹配的订阅源")
        } else {
            grid
        }
    }

    private func emptyState(_ text: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "folder")
                .font(.system(size: 36))
                .foregroundColor(AppTheme.secondary)
            Text(text)
                .font(.footnote)
                .foregroundColor(AppTheme.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 180)
    }

    private var grid: some View {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
            ForEach(filteredEntries) { entry in
                ResourceCard(
                    entry: entry,
                    isCurrent: isCurrent(entry),
                    isCached: SubscriptionScriptCache.shared.knownMD5(for: entry.address) != nil,
                    onRename: {
                        renameText = entry.displayName
                        renamingEntry = entry
                    },
                    onDelete: {
                        pendingDelete = entry
                    }
                )
                .contentShape(Rectangle())
                .onTapGesture { Task { await select(entry) } }
            }
        }
    }

    // MARK: - 卡片

    private struct ResourceCard: View {
        let entry: SubscriptionEntry
        let isCurrent: Bool
        let isCached: Bool
        let onRename: () -> Void
        let onDelete: () -> Void

        var body: some View {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: entry.address.lowercased().hasSuffix(".md5") ? "doc.text" : "link.circle")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(AppTheme.accent)
                    Text(entry.displayName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(AppTheme.ink)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Menu {
                        Button { onRename() } label: { Label("重命名", systemImage: "pencil") }
                        Button(role: .destructive) { onDelete() } label: { Label("删除", systemImage: "trash") }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .foregroundColor(AppTheme.secondary)
                            .frame(width: 32, height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                Text(Self.host(from: entry.address))
                    .font(.caption)
                    .foregroundColor(AppTheme.secondary)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    if isCurrent {
                        Text("当前使用")
                            .font(.caption2.weight(.medium))
                            .foregroundColor(AppTheme.green)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(AppTheme.green.opacity(0.14))
                            .cornerRadius(6)
                    }
                    if isCached {
                        Text("已缓存")
                            .font(.caption2.weight(.medium))
                            .foregroundColor(AppTheme.blue)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(AppTheme.blue.opacity(0.12))
                            .cornerRadius(6)
                    }
                }
                .frame(minHeight: 18, alignment: .leading)
                Spacer(minLength: 2)
                Text("点击切换")
                    .font(.caption2)
                    .foregroundColor(AppTheme.secondary)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 124, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(AppTheme.cardFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(isCurrent ? AppTheme.accent.opacity(0.5) : AppTheme.stroke,
                            lineWidth: isCurrent ? 1.2 : 0.8)
            )
        }

        private static func host(from address: String) -> String {
            let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = URL(string: trimmed), let host = url.host, !host.isEmpty else {
                return trimmed
            }
            return host
        }
    }

    // MARK: - 添加 / 重命名 sheet（iOS 15：自定义 sheet + NavigationView，不用 Alert.TextField）

    private struct AddSheet: View {
        @Binding var name: String
        @Binding var address: String
        let onAdd: () -> Void
        @Environment(\.presentationMode) private var presentationMode

        var body: some View {
            NavigationView {
                VStack(spacing: 16) {
                    TextField("视频源名称，可不填", text: $name)
                        .textFieldStyle(RoundedBorderTextFieldStyle())
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                    TextField("视频源地址", text: $address)
                        .textFieldStyle(RoundedBorderTextFieldStyle())
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                    Text("添加后会立即切换为该源")
                        .font(.caption)
                        .foregroundColor(AppTheme.secondary)
                    Spacer()
                }
                .padding()
                .navigationTitle("添加订阅")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button("取消") { presentationMode.wrappedValue.dismiss() }
                    }
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("添加") {
                            onAdd()
                            presentationMode.wrappedValue.dismiss()
                        }
                    }
                }
            }
        }
    }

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

    private var addSheet: some View {
        AddSheet(name: $addName, address: $addAddress) {
            addSubscription()
        }
    }

    private func renameSheet(_ entry: SubscriptionEntry) -> some View {
        RenameSheet(entry: entry, text: $renameText) {
            manager.renameEntry(id: entry.id, to: renameText)
            renameText = ""
        }
    }

    // MARK: - Alert 构造与 Binding

    private var alertMessageBinding: Binding<AlertMessage?> {
        Binding(
            get: { alertMessage.map { AlertMessage(text: $0) } },
            set: { _ in alertMessage = nil }
        )
    }

    private var deleteBinding: Binding<SubscriptionEntry?> {
        Binding(
            get: { pendingDelete },
            set: { _ in pendingDelete = nil }
        )
    }

    private func hintAlert(_ message: AlertMessage) -> Alert {
        Alert(title: Text("提示"), message: Text(message.text),
              dismissButton: .default(Text("好的")))
    }

    private func deleteConfirmAlert(_ entry: SubscriptionEntry) -> Alert {
        Alert(
            title: Text("删除订阅"),
            message: Text(verbatim: "确定删除「\(entry.displayName)」？当前正在使用的源不受影响。"),
            primaryButton: .destructive(Text("确定删除")) {
                manager.removeEntry(id: entry.id)
                pendingDelete = nil
                alertMessage = "已删除订阅。"
            },
            secondaryButton: .cancel(Text("取消"))
        )
    }

    // MARK: - 动作

    private var filteredEntries: [SubscriptionEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return manager.entries }
        return manager.entries.filter { entry in
            entry.displayName.lowercased().contains(query)
                || entry.address.lowercased().contains(query)
        }
    }

    private func isCurrent(_ entry: SubscriptionEntry) -> Bool {
        entry.address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            == manager.state.address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func addSubscription() {
        guard !isBusy else {
            alertMessage = "正在切换中，请稍后重试。"
            return
        }
        let address = addAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = addName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard manager.addEntry(name: name, address: address) else {
            alertMessage = "订阅地址无效，请填写完整的 http(s) 链接。"
            return
        }
        addName = ""
        Task { await deploy(address: address) }
    }

    private func select(_ entry: SubscriptionEntry) async {
        guard !isBusy else { return }
        if isCurrent(entry) {
            alertMessage = "已是当前使用的源。"
            return
        }
        await deploy(address: entry.address)
    }

    private func deploy(address: String) async {
        guard !isBusy else { return }
        isBusy = true
        await manager.refresh(address: address)
        isBusy = false

        if !manager.state.userMessage.isEmpty {
            alertMessage = manager.state.userMessage
        } else if manager.state.status == .success {
            alertMessage = "订阅已更新并部署。"
        } else if !manager.state.errorMessage.isEmpty {
            alertMessage = manager.state.errorMessage
        }
    }
}
