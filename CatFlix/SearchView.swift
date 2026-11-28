import SwiftUI

struct SearchView: View {
    @EnvironmentObject var sourceManager: SourceManager
    @State private var query = ""
    @State private var results: [VideoItem] = []
    @State private var isLoading = false
    @State private var didSearch = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationView {
            VStack {
                if results.isEmpty && !isLoading {
                    if didSearch {
                        Text(errorMessage ?? "没有找到结果").foregroundColor(.secondary).padding()
                    } else if sourceManager.active == nil {
                        Text("请先在「源管理」中添加猫源").foregroundColor(.secondary).padding()
                    } else {
                        Text("输入关键词搜索 \(sourceManager.active?.name ?? "")")
                            .foregroundColor(.secondary).padding()
                    }
                } else {
                    List {
                        ForEach(results) { item in
                            NavigationLink(destination: DetailView(item: item)) {
                                HStack {
                                    AsyncImage(url: URL(string: item.vod_pic)) { phase in
                                        if case .success(let img) = phase {
                                            img.resizable().scaledToFill()
                                        } else {
                                            Color(.systemGray4)
                                        }
                                    }
                                    .frame(width: 50, height: 70)
                                    .clipped()
                                    .cornerRadius(4)
                                    VStack(alignment: .leading) {
                                        Text(item.vod_name).font(.subheadline)
                                        if let remarks = item.vod_remarks, !remarks.isEmpty {
                                            Text(remarks).font(.caption2).foregroundColor(.secondary)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("搜索")
            .searchable(text: $query, prompt: "搜索影视名称")
            .onSubmit(of: .search) { runSearch() }
            .overlay(isLoading ? ProgressView().scaleEffect(1.5) : nil)
        }
        .navigationViewStyle(.stack)
    }

    private func runSearch() {
        let keyword = query.trimmingCharacters(in: .whitespaces)
        guard !keyword.isEmpty, let source = sourceManager.active else { return }
        isLoading = true
        didSearch = true
        results = []
        errorMessage = nil
        Task {
            do {
                let items = try await ApiService.search(source: source, keyword: keyword)
                await MainActor.run { results = items; isLoading = false }
            } catch {
                await MainActor.run {
                    isLoading = false
                    errorMessage = "搜索失败：\(error.localizedDescription)"
                }
            }
        }
    }
}
