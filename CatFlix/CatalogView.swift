import SwiftUI

struct CatalogView: View {
    let initialClass: VodClass

    @EnvironmentObject var sourceManager: SourceManager
    @EnvironmentObject var selection: SelectionManager
    @Environment(\.presentationMode) private var presentationMode

    @State private var classes: [VodClass] = []
    @State private var selectedClassId: String = ""
    @State private var items: [VideoItem] = []
    @State private var page = 1
    @State private var isLoading = false
    @State private var hasMore = true
    @State private var errorMessage: String?

    var body: some View {
        ZStack(alignment: .top) {
            AppTheme.pageBackground
                .ignoresSafeArea()

            VStack(spacing: 0) {
                header

                if !classes.isEmpty {
                    chips
                }

                content
            }
            .padding(.top, 54)
        }
        .onAppear {
            selectedClassId = initialClass.type_id
            Task {
                await loadClasses()
                await load(reset: true)
            }
        }
    }

    private var header: some View {
        HStack {
            Button {
                presentationMode.wrappedValue.dismiss()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(AppTheme.ink)
                    .frame(width: 40, height: 40)
                    .background(AppTheme.cardFill)
                    .clipShape(Circle())
            }
            .buttonStyle(PlainButtonStyle())

            VStack(alignment: .leading, spacing: 2) {
                Text(initialClass.type_name.isEmpty ? "目录" : initialClass.type_name)
                    .font(.headline)
                    .foregroundColor(AppTheme.ink)
                Text(sourceManager.active?.name ?? "")
                    .font(.caption2)
                    .foregroundColor(AppTheme.secondary)
            }

            Spacer()
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 10)
    }

    private var chips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip(id: "", name: "全部")
                ForEach(classes) { cls in
                    chip(id: cls.type_id, name: cls.type_name)
                }
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 8)
        }
    }

    private func chip(id: String, name: String) -> some View {
        Button {
            guard id != selectedClassId else { return }
            selectedClassId = id
            page = 1
            items = []
            hasMore = true
            Task { await load(reset: true) }
        } label: {
            Text(name)
                .font(.caption.weight(.semibold))
                .foregroundColor(selectedClassId == id ? .white : AppTheme.secondary)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(
                    Capsule()
                        .fill(selectedClassId == id ? AppTheme.accent : AppTheme.chipFill)
                )
        }
        .buttonStyle(PlainButtonStyle())
    }

    @ViewBuilder
    private var content: some View {
        if isLoading && items.isEmpty {
            ProgressView("正在加载…")
                .foregroundColor(AppTheme.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 100)
        } else if let error = errorMessage, items.isEmpty {
            EmptyStateView(systemImage: "exclamationmark.triangle",
                           title: "加载失败",
                           message: error,
                           buttonTitle: "重试") {
                Task { await load(reset: true) }
            }
        } else if items.isEmpty {
            EmptyStateView(systemImage: "square.stack.3d.up",
                           title: "暂无内容",
                           message: "这个分类暂时没有条目，换个分类试试。")
        } else {
            ScrollView(.vertical, showsIndicators: false) {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 98, maximum: 130), spacing: 14)],
                    spacing: 20
                ) {
                    ForEach(items) { item in
                        Button {
                            openDetail(item)
                        } label: {
                            PosterCard(item: item, width: 105)
                        }
                        .buttonStyle(PlainButtonStyle())
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)

                if isLoading {
                    ProgressView().padding()
                } else if hasMore {
                    Button {
                        page += 1
                        Task { await load(reset: false) }
                    } label: {
                        Text("加载更多")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(AppTheme.accent)
                            .padding(.horizontal, 24)
                            .padding(.vertical, 9)
                            .background(AppTheme.chipFill)
                            .cornerRadius(20)
                    }
                    .buttonStyle(PlainButtonStyle())
                    .padding(.vertical, 20)
                }
            }
            .refreshable { await load(reset: true) }
        }
    }

    private func loadClasses() async {
        guard let source = sourceManager.active else { return }
        do {
            let (_, fetched) = try await ApiService.fetchList(source: source, typeId: nil, page: 1)
            if let fetched = fetched, !fetched.isEmpty {
                await MainActor.run { classes = fetched }
            }
        } catch {
            // 分类是可选能力，失败不影响列表
        }
    }

    private func load(reset: Bool) async {
        guard let source = sourceManager.active else {
            await MainActor.run { errorMessage = "请先添加猫源" }
            return
        }
        await MainActor.run {
            isLoading = true
            errorMessage = nil
        }
        do {
            let (newItems, _) = try await ApiService.fetchList(
                source: source,
                typeId: selectedClassId.isEmpty ? nil : selectedClassId,
                page: page
            )
            await MainActor.run {
                if reset { items = newItems } else { items.append(contentsOf: newItems) }
                hasMore = newItems.count >= 20
                isLoading = false
            }
        } catch {
            await MainActor.run {
                isLoading = false
                if items.isEmpty { errorMessage = error.localizedDescription }
            }
        }
    }

    // 分类页是以 sheet 形式盖在首页上的。若直接设置 selectedItem，
    // ContentView 的 fullScreenCover 会在 sheet 还展示时发起 present，
    // iOS 15 会抛 "Attempt to present ... which is already presenting" 直接闪退。
    // 因此先收起 sheet，等转场结束再进详情。
    private func openDetail(_ item: VideoItem) {
        let serial = selection.nextNavigationSerial()
        presentationMode.wrappedValue.dismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            selection.commit(.detail(item), for: serial)
        }
    }
}
