import SwiftUI

struct DiscoverView: View {
    @EnvironmentObject var sourceManager: SourceManager
    @EnvironmentObject var selection: SelectionManager

    @State private var heroItems: [VideoItem] = []
    @State private var sections: [FeedSection] = []
    @State private var heroIndex = 0
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var catalogClass: VodClass?
    @State private var homeClassList: [VodClass] = []

    private struct FeedSection: Identifiable {
        let id = UUID()
        let title: String
        let items: [VideoItem]
        var classId: String? = nil
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 22) {
                header
                content
            }
            .padding(.bottom, 36)
        }
        .refreshable { await load() }
        .onAppear {
            if heroItems.isEmpty { Task { await load() } }
        }
        .sheet(item: $catalogClass) { cls in
            CatalogView(initialClass: cls)
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text("专属好剧")
                    .font(.system(size: 30, weight: .bold, design: .rounded))
                    .foregroundColor(AppTheme.ink)
                Text(sourceManager.active?.name ?? "未选择播放源")
                    .font(.caption)
                    .foregroundColor(AppTheme.secondary)
            }
            Spacer()
            Image(systemName: "sparkles")
                .font(.title3)
                .foregroundColor(AppTheme.pink)
        }
        .padding(.horizontal, 20)
        .padding(.top, 4)
    }

    @ViewBuilder
    private var content: some View {
        if isLoading && heroItems.isEmpty {
            ProgressView("正在整理你的片库…")
                .foregroundColor(AppTheme.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 120)
        } else if heroItems.isEmpty {
            EmptyStateView(
                systemImage: "tv.and.mediabox",
                title: errorMessage == nil ? "还没有内容" : "加载失败",
                message: errorMessage ?? "先在「设置 → 源管理」添加猫源，首页就会自动铺满海报。",
                buttonTitle: "重新加载"
            ) { Task { await load() } }
            .padding(.horizontal, 8)
        } else {
            heroCarousel
            pageDots
            classStrip

            ForEach(sections) { section in
                sectionView(section)
            }

            SoftCard {
                HStack(spacing: 12) {
                    Image(systemName: "waveform.path.ecg")
                        .font(.title2)
                        .foregroundColor(AppTheme.accent)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("当前源：\(sourceManager.active?.name ?? "—")")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(AppTheme.ink)
                        Text(sourceManager.active?.api ?? "")
                            .font(.caption2)
                            .foregroundColor(AppTheme.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private var heroCarousel: some View {
        TabView(selection: $heroIndex) {
            ForEach(Array(heroItems.enumerated()), id: \.offset) { index, item in
                Button {
                    selection.selectedItem = item
                } label: {
                    ZStack(alignment: .bottomLeading) {
                        BackdropImage(url: item.vod_pic)
                        LinearGradient(
                            colors: [
                                Color.black.opacity(0.02),
                                Color.black.opacity(0.20),
                                Color.black.opacity(0.86)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )

                        VStack(alignment: .leading, spacing: 10) {
                            Text(item.vod_name)
                                .font(.system(size: 28, weight: .bold, design: .rounded))
                                .foregroundColor(.white)
                                .lineLimit(2)

                            HStack(spacing: 8) {
                                InfoTag(text: item.type_name ?? "影视", color: AppTheme.pink)
                                InfoTag(text: item.vod_year ?? "最新", color: AppTheme.blue)
                            }

                            if let remarks = item.vod_remarks, !remarks.isEmpty {
                                Text(remarks)
                                    .font(.footnote)
                                    .foregroundColor(.white.opacity(0.82))
                                    .lineLimit(2)
                            }

                            HStack(spacing: 10) {
                                HStack(spacing: 6) {
                                    Image(systemName: "play.fill")
                                        .font(.caption)
                                    Text("开始播放")
                                        .font(.subheadline.weight(.semibold))
                                }
                                .foregroundColor(.black)
                                .padding(.horizontal, 18)
                                .padding(.vertical, 9)
                                .background(Capsule().fill(Color.white))

                                HStack(spacing: 5) {
                                    Image(systemName: "plus")
                                    Text("查看详情")
                                }
                                .font(.subheadline.weight(.medium))
                                .foregroundColor(.white)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 9)
                                .background(Capsule().fill(Color.white.opacity(0.18)))
                            }
                            .padding(.top, 4)
                        }
                        .padding(20)
                    }
                }
                .buttonStyle(PlainButtonStyle())
                .tag(index)
            }
        }
        .tabViewStyle(PageTabViewStyle(indexDisplayMode: .never))
        .frame(height: 420)
        .clipped()
        .cornerRadius(30)
        .shadow(color: Color.black.opacity(0.18), radius: 18, x: 0, y: 10)
        .padding(.horizontal, 14)
    }

    // 栏目快捷入口（豆瓣这类源首页只有栏目，靠它进入分类）
    @ViewBuilder
    private var classStrip: some View {
        if !homeClassList.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Array(homeClassList.prefix(10))) { cls in
                        Button {
                            catalogClass = cls
                        } label: {
                            Text(cls.type_name)
                                .font(.caption.weight(.semibold))
                                .foregroundColor(AppTheme.ink)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(AppTheme.chipFill)
                                .clipShape(Capsule())
                        }
                        .buttonStyle(PlainButtonStyle())
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    private var pageDots: some View {
        HStack(spacing: 6) {
            ForEach(Array(heroItems.prefix(8).indices), id: \.self) { index in
                Circle()
                    .fill(index == heroIndex ? AppTheme.accent : Color.gray.opacity(0.35))
                    .frame(width: index == heroIndex ? 8 : 6,
                           height: index == heroIndex ? 8 : 6)
                    .animation(.easeInOut, value: heroIndex)
            }
        }
    }

    private func sectionView(_ section: FeedSection) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(
                title: section.title,
                subtitle: "\(section.items.count) 部作品",
                actionTitle: "更多"
            ) {
                catalogClass = VodClass(type_id: section.classId ?? "", type_name: section.title)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(section.items.prefix(14)) { item in
                        Button {
                            selection.selectedItem = item
                        } label: {
                            PosterCard(item: item, width: 112)
                        }
                        .buttonStyle(PlainButtonStyle())
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 4)
            }
        }
    }

    private func load() async {
        await MainActor.run {
            isLoading = heroItems.isEmpty
            errorMessage = nil
        }

        guard let source = sourceManager.active else {
            await MainActor.run {
                isLoading = false
                errorMessage = "请先在「设置 → 源管理」添加猫源"
            }
            return
        }

        do {
            // 1) 首页接口。注意：豆瓣/日期这类源只返回 class（栏目），没有 list，
            //    此时必须继续按栏目取内容，否则首页会一片空白。
            let (latest, classes) = try await ApiService.fetchList(source: source,
                                                                  typeId: nil, page: 1)
            let homeClasses = classes ?? []
            var rows: [FeedSection] = []

            if !latest.isEmpty {
                rows.append(FeedSection(title: "为你推荐", items: Array(latest.prefix(14))))
            }

            for cls in homeClasses.prefix(4) {
                let (items, _) = try await ApiService.fetchList(source: source,
                                                               typeId: cls.type_id, page: 1)
                if !items.isEmpty {
                    rows.append(FeedSection(title: cls.type_name,
                                            items: Array(items.prefix(14)),
                                            classId: cls.type_id))
                }
            }

            // 2) 首页没有 list 时，用栏目内容充当主视觉（豆瓣就是这样）
            var hero = Array(latest.prefix(6))
            if hero.isEmpty {
                hero = Array(rows.flatMap { $0.items }.prefix(6))
            }

            await MainActor.run {
                heroItems = hero
                if heroIndex >= heroItems.count { heroIndex = 0 }
                sections = rows
                homeClassList = homeClasses
                isLoading = false
                if hero.isEmpty && rows.isEmpty {
                    errorMessage = "这个源首页暂时没有内容，可换个源，或在「设置」里刷新站点"
                }
            }
        } catch {
            await MainActor.run {
                isLoading = false
                if heroItems.isEmpty {
                    errorMessage = "加载失败：\(error.localizedDescription)"
                }
            }
        }
    }
}
