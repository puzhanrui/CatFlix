import SwiftUI

struct SearchView: View {
    @EnvironmentObject var sourceManager: SourceManager
    @EnvironmentObject var selection: SelectionManager
    @Environment(\.presentationMode) private var presentationMode

    @State private var query = ""
    @State private var results: [VideoItem] = []
    @State private var isLoading = false
    @State private var didSearch = false
    @State private var errorMessage: String?

    var body: some View {
        ZStack(alignment: .top) {
            AppTheme.pageBackground
                .ignoresSafeArea()

            VStack(spacing: 0) {
                searchBar
                content
            }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            Button {
                presentationMode.wrappedValue.dismiss()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(AppTheme.ink)
                    .frame(width: 40, height: 44)
                    .background(AppTheme.cardFill)
                    .clipShape(Circle())
            }
            .buttonStyle(PlainButtonStyle())

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(AppTheme.secondary)
                TextField("搜索片名、演员、年份", text: $query)
                    .textFieldStyle(PlainTextFieldStyle())
                    .submitLabel(.search)
                    .onSubmit { runSearch() }

                if !query.isEmpty {
                    Button {
                        query = ""
                        results = []
                        didSearch = false
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(AppTheme.secondary)
                    }
                    .buttonStyle(PlainButtonStyle())
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(AppTheme.cardFill)
            .cornerRadius(22)

            Button(action: runSearch) {
                Text("搜索")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .background(AppTheme.coolGradient())
                    .cornerRadius(20)
            }
            .buttonStyle(PlainButtonStyle())
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
    }

    @ViewBuilder
    private var content: some View {
        if isLoading {
            ProgressView("正在搜索…")
                .foregroundColor(AppTheme.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 120)
        } else if results.isEmpty {
            if didSearch {
                EmptyStateView(systemImage: "magnifyingglass",
                               title: "没有找到结果",
                               message: errorMessage ?? "换个关键词试试，或者切换其他猫源。",
                               buttonTitle: "重试") { runSearch() }
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "magnifyingglass.circle")
                        .font(.system(size: 36, weight: .light))
                        .foregroundColor(AppTheme.accent)
                    Text("想看什么，搜一下")
                        .font(.headline)
                        .foregroundColor(AppTheme.ink)
                    Text("当前源：\(sourceManager.active?.name ?? "未设置")")
                        .font(.caption)
                        .foregroundColor(AppTheme.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 120)
            }
        } else {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("找到 \(results.count) 部作品")
                        .font(.caption)
                        .foregroundColor(AppTheme.secondary)
                        .padding(.horizontal, 18)

                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 100, maximum: 132), spacing: 16)],
                        spacing: 20
                    ) {
                        ForEach(results) { item in
                            Button {
                                openDetail(item)
                            } label: {
                                PosterCard(item: item, width: 108)
                            }
                            .buttonStyle(PlainButtonStyle())
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                }
                .padding(.bottom, 30)
            }
        }
    }

    private func runSearch() {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return }
        guard let source = sourceManager.active else {
            errorMessage = "请先添加猫源"
            didSearch = true
            return
        }

        isLoading = true
        didSearch = true
        errorMessage = nil
        results = []

        Task {
            do {
                let items = try await ApiService.search(source: source, keyword: keyword)
                await MainActor.run {
                    results = items
                    isLoading = false
                }
            } catch {
                await MainActor.run {
                    isLoading = false
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func openDetail(_ item: VideoItem) {
        presentationMode.wrappedValue.dismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            selection.selectedItem = item
        }
    }
}
