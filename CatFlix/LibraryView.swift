import SwiftUI

struct LibraryView: View {
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var selection: SelectionManager

    @State private var showClearHistoryConfirm = false
    /// v30：待确认删除的单条历史 id；nil 表示无待确认项。
    @State private var pendingDeleteID: UUID?

    // v16：同一视图承载「收藏」与「历史」两个 Tab；旧调用 LibraryView() 仍编译。
    var mode: LibraryMode = .favorites

    init(mode: LibraryMode = .favorites) {
        self.mode = mode
    }

    private let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "M月d日"
        return f
    }()

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 20) {
                header
                switch mode {
                case .favorites:
                    collectionSection(title: "我的收藏",
                                      entries: library.favorites, icon: "heart.fill")
                    collectionSection(title: "待看清单",
                                      entries: library.watchlist, icon: "bookmark.fill")
                case .history:
                    // 历史页合并原「资源」tab 的继续观看大图卡。
                    HistoryContinueSection(last: library.history.first)
                    historySection
                }
            }
            .padding(.bottom, 36)
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(mode == .favorites ? "观影中心" : "观看历史")
                    .font(.system(size: 30, weight: .bold, design: .rounded))
                    .foregroundColor(AppTheme.ink)
                Text(mode == .favorites ? "看过、想看、正在追，都在这里"
                                        : "最近看过的内容与观看记录")
                    .font(.caption)
                    .foregroundColor(AppTheme.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.top, 4)
    }

    private func collectionSection(title: String, entries: [LibraryEntry], icon: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: title, subtitle: "\(entries.count) 部作品")

            if entries.isEmpty {
                SoftCard {
                    HStack(spacing: 12) {
                        Image(systemName: icon)
                            .font(.title2)
                            .foregroundColor(AppTheme.pink)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("还没有添加")
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(AppTheme.ink)
                            Text("在详情页点击\(title == "我的收藏" ? "爱心" : "书签")即可加入")
                                .font(.caption)
                                .foregroundColor(AppTheme.secondary)
                        }
                        Spacer()
                    }
                }
                .padding(.horizontal, 16)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 14) {
                        ForEach(entries) { entry in
                            Button {
                                _ = selection.nextNavigationSerial()
                                selection.selectedItem = entry.videoItem
                            } label: {
                                PosterCard(item: entry.videoItem, width: 104)
                            }
                            .buttonStyle(PlainButtonStyle())
                        }
                    }
                    .padding(.horizontal, 16)
                }
            }
        }
    }

    private var historySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                SectionHeader(title: "观看历史", subtitle: "最近 \(min(library.history.count, 12)) 条")
                if !library.history.isEmpty {
                    Button {
                        showClearHistoryConfirm = true
                    } label: {
                        Text("清空")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(AppTheme.orange)
                    }
                    .buttonStyle(PlainButtonStyle())
                }
            }
            .alert("清空观看历史？", isPresented: $showClearHistoryConfirm) {
                Button("取消", role: .cancel) {}
                Button("清空", role: .destructive) {
                    library.clearHistory()
                }
            } message: {
                Text("所有观看记录将被删除，此操作不可恢复。")
            }

            if library.history.isEmpty {
                SoftCard {
                    EmptyStateView(systemImage: "clock.arrow.circlepath",
                                   title: "还没有观看记录",
                                   message: "播放任意一集后，进度会自动记录在这里。")
                }
                .padding(.horizontal, 16)
            } else {
                VStack(spacing: 10) {
                    ForEach(library.history.prefix(12)) { entry in
                        HStack(spacing: 12) {
                            BackdropImage(url: entry.image)
                                .frame(width: 54, height: 74)
                                .clipped()
                                .cornerRadius(10)

                            VStack(alignment: .leading, spacing: 4) {
                                Text(entry.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundColor(AppTheme.ink)
                                    .lineLimit(1)
                                Text("\(entry.episodeName) · \(dateFormatter.string(from: entry.date))")
                                    .font(.caption2)
                                    .foregroundColor(AppTheme.secondary)
                                    .lineLimit(1)

                                GeometryReader { geo in
                                    ZStack(alignment: .leading) {
                                        Capsule().fill(Color.gray.opacity(0.16))
                                        Capsule()
                                            .fill(AppTheme.accent)
                                            .frame(width: geo.size.width * CGFloat(min(max(entry.progress, 0), 1)))
                                    }
                                }
                                .frame(height: 4)
                            }

                            Spacer()

                            Button {
                                guard let url = URL(string: entry.episodeURL), url.scheme != nil else { return }
                                let session = PlaybackSession(
                                    id: UUID(),
                                    url: url,
                                    title: entry.title,
                                    vodId: entry.vodId,
                                    sourceKey: entry.sourceKey,
                                    episodeName: entry.episodeName,
                                    typeName: entry.typeName,
                                    image: entry.image
                                )
                                library.record(session: session)
                                PlayerPresenter.present(url: url, title: entry.title, headers: [:]) { progress in
                                    library.updateProgress(sessionID: session.id, progress: progress)
                                } onClose: {}
                            } label: {
                                Image(systemName: "play.circle.fill")
                                    .font(.title2)
                                    .foregroundColor(AppTheme.accent)
                            }
                            .buttonStyle(PlainButtonStyle())

                            // v30：每条记录都有明确可见的删除入口，不再只依赖隐藏的左滑手势。
                            Button {
                                pendingDeleteID = entry.id
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 17, weight: .medium))
                                    .foregroundColor(AppTheme.orange)
                                    .frame(width: 32, height: 40)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(PlainButtonStyle())
                        }
                        .padding(12)
                        .background(
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .fill(AppTheme.cardFill)
                        )
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                library.removeHistory(id: entry.id)
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
            }
        }
        .alert("删除这条观看记录？", isPresented: Binding(
            get: { pendingDeleteID != nil },
            set: { presented in if !presented { pendingDeleteID = nil } }
        )) {
            Button("取消", role: .cancel) { pendingDeleteID = nil }
            Button("删除", role: .destructive) {
                if let id = pendingDeleteID { library.removeHistory(id: id) }
                pendingDeleteID = nil
            }
        } message: {
            Text("只删除这一条观看记录，不影响其他历史。")
        }
    }
}

private extension LibraryEntry {
    var videoItem: VideoItem {
        VideoItem(vod_id: vodId,
                  vod_name: title,
                  vod_pic: image,
                  type_name: typeName)
    }
}
