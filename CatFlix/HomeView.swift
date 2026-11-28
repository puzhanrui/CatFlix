import SwiftUI

struct HomeView: View {
    @EnvironmentObject var sourceManager: SourceManager
    @State private var classes: [VodClass] = []
    @State private var selectedClassId: String = ""
    @State private var items: [VideoItem] = []
    @State private var page = 1
    @State private var isLoading = false
    @State private var hasMore = true
    @State private var errorMessage: String?

    let columns = [GridItem(.flexible(), spacing: 12),
                   GridItem(.flexible(), spacing: 12)]

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                if !classes.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            classChip(id: "", name: "最新")
                            ForEach(classes) { c in
                                classChip(id: c.type_id, name: c.type_name)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                    }
                }

                if let errorMessage = errorMessage {
                    Spacer()
                    Text(errorMessage).foregroundColor(.red).padding()
                    Spacer()
                } else if items.isEmpty && !isLoading {
                    Spacer()
                    Text("暂无内容，请在「源管理」中添加猫源")
                        .foregroundColor(.secondary)
                    Spacer()
                } else {
                    ScrollView {
                        LazyVGrid(columns: columns, spacing: 12) {
                            ForEach(items) { item in
                                NavigationLink(destination: DetailView(item: item)) {
                                    PosterCard(item: item)
                                }
                                .buttonStyle(PlainButtonStyle())
                            }
                        }
                        .padding(12)

                        if isLoading {
                            ProgressView().padding()
                        } else if hasMore {
                            Button("加载更多") { loadMore() }
                                .padding()
                        }
                    }
                }
            }
            .navigationTitle(sourceManager.active?.name ?? "猫源")
            .navigationBarTitleDisplayMode(.inline)
        }
        .navigationViewStyle(.stack)
        .onAppear { initialLoad() }
    }

    private func classChip(id: String, name: String) -> some View {
        Button(action: { selectClass(id) }) {
            Text(name)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(selectedClassId == id ? Color.accentColor : Color(.systemGray5))
                .foregroundColor(selectedClassId == id ? .white : .primary)
                .cornerRadius(16)
        }
    }

    private func initialLoad() {
        guard sourceManager.active != nil else { return }
        classes = []
        selectedClassId = ""
        items = []
        page = 1
        hasMore = true
        errorMessage = nil
        Task {
            await loadClasses()
            await load(reset: true)
        }
    }

    private func selectClass(_ id: String) {
        selectedClassId = id
        items = []
        page = 1
        hasMore = true
        Task { await load(reset: true) }
    }

    private func loadMore() {
        page += 1
        Task { await load(reset: false) }
    }

    private func loadClasses() async {
        guard let source = sourceManager.active else { return }
        do {
            let (_, classes) = try await ApiService.fetchList(source: source, typeId: nil, page: 1)
            if let classes = classes {
                await MainActor.run { self.classes = classes }
            }
        } catch {
            // 分类可选，获取失败不影响列表
        }
    }

    private func load(reset: Bool) async {
        guard let source = sourceManager.active else { return }
        await MainActor.run { isLoading = true }
        do {
            let (newItems, _) = try await ApiService.fetchList(
                source: source,
                typeId: selectedClassId.isEmpty ? nil : selectedClassId,
                page: page)
            await MainActor.run {
                if reset { items = newItems } else { items.append(contentsOf: newItems) }
                hasMore = newItems.count >= 20
                isLoading = false
                errorMessage = nil
            }
        } catch {
            await MainActor.run {
                isLoading = false
                errorMessage = "加载失败：\(error.localizedDescription)"
            }
        }
    }
}

struct PosterCard: View {
    let item: VideoItem
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            AsyncImage(url: URL(string: item.vod_pic)) { phase in
                switch phase {
                case .success(let image):
                    image.resizable().scaledToFill()
                case .failure:
                    Color(.systemGray4).overlay(
                        Image(systemName: "photo").foregroundColor(.gray))
                default:
                    ProgressView()
                }
            }
            .frame(height: 160)
            .clipped()
            .cornerRadius(8)

            Text(item.vod_name)
                .font(.caption)
                .lineLimit(1)
            if let remarks = item.vod_remarks, !remarks.isEmpty {
                Text(remarks).font(.caption2).foregroundColor(.secondary).lineLimit(1)
            }
        }
    }
}
