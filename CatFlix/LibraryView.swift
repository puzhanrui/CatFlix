import SwiftUI

struct LibraryView: View {
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var selection: SelectionManager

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
                // 统计卡两页共用；收藏页隐藏观看历史，历史页隐藏收藏/待看。
                statsCard
                switch mode {
                case .favorites:
                    collectionSection(title: "我的收藏",
                                      entries: library.favorites, icon: "heart.fill")
                    collectionSection(title: "待看清单",
                                      entries: library.watchlist, icon: "bookmark.fill")
                case .history:
                    historySection
                    genreCard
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
                                        : "最近看过的内容与观看时长统计")
                    .font(.caption)
                    .foregroundColor(AppTheme.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.top, 4)
    }

    private var statsCard: some View {
        SoftCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("本周观看")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(AppTheme.ink)
                    Spacer()
                    Text(weekRangeText)
                        .font(.caption2)
                        .foregroundColor(AppTheme.secondary)
                }

                HStack(alignment: .firstTextBaseline, spacing: 18) {
                    statNumber("\(weekTotal)", unit: "次播放")
                    statNumber("\(uniqueTitlesThisWeek)", unit: "部作品")
                }

                HStack(alignment: .bottom, spacing: 8) {
                    ForEach(Array(weekCounts.enumerated()), id: \.offset) { index, count in
                        VStack(spacing: 6) {
                            Group {
                                if count == 0 {
                                    RoundedRectangle(cornerRadius: 6)
                                        .fill(Color.gray.opacity(0.18))
                                } else {
                                    RoundedRectangle(cornerRadius: 6)
                                        .fill(AppTheme.warmGradient())
                                }
                            }
                            .frame(width: 22, height: barHeight(count))
                            Text(weekdaySymbols[index])
                                .font(.caption2)
                                .foregroundColor(AppTheme.secondary)
                        }
                    }
                }
                .frame(height: 78)
            }
        }
        .padding(.horizontal, 16)
    }

    private func statNumber(_ value: String, unit: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(value)
                .font(.system(size: 30, weight: .bold, design: .rounded))
                .foregroundColor(AppTheme.ink)
            Text(unit)
                .font(.caption)
                .foregroundColor(AppTheme.secondary)
        }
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

    private var genreCard: some View {
        SoftCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("类型分布")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(AppTheme.ink)
                    Spacer()
                    Text("来自观看历史")
                        .font(.caption2)
                        .foregroundColor(AppTheme.secondary)
                }

                if genreRows.isEmpty {
                    Text("看完几部作品后，这里会显示你偏爱的类型。")
                        .font(.footnote)
                        .foregroundColor(AppTheme.secondary)
                } else {
                    ForEach(genreRows.prefix(4)) { row in
                        VStack(spacing: 5) {
                            HStack {
                                Text(row.name)
                                    .font(.caption.weight(.medium))
                                    .foregroundColor(AppTheme.ink)
                                Spacer()
                                Text("\(row.count)")
                                    .font(.caption2)
                                    .foregroundColor(AppTheme.secondary)
                            }
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(Color.gray.opacity(0.14))
                                    Capsule()
                                        .fill(row.color)
                                        .frame(width: max(12, geo.size.width * row.ratio))
                                }
                            }
                            .frame(height: 8)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 16)
    }

    private var historySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "观看历史", subtitle: "最近 \(min(library.history.count, 12)) 条")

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
                        }
                        .padding(12)
                        .background(
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .fill(AppTheme.cardFill)
                        )
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    // MARK: - 统计辅助

    private var weekCounts: [Int] {
        let counts = (0..<7).map { offset in
            let start = Calendar.current.startOfDay(for: Date().addingTimeInterval(Double(-offset) * 86400))
            guard let end = Calendar.current.date(byAdding: .day, value: 1, to: start) else { return 0 }
            return library.history.filter { $0.date >= start && $0.date < end }.count
        }
        return Array(counts.reversed())
    }

    private var weekTotal: Int { weekCounts.reduce(0, +) }

    private var uniqueTitlesThisWeek: Int {
        let start = Calendar.current.startOfDay(for: Date().addingTimeInterval(-6 * 86400))
        return Set(library.history.filter { $0.date >= start }.map(\.vodId)).count
    }

    private var weekRangeText: String {
        let start = Calendar.current.startOfDay(for: Date().addingTimeInterval(-6 * 86400))
        return "\(dateFormatter.string(from: start)) - \(dateFormatter.string(from: Date()))"
    }

    private let weekdayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "EEE"
        return f
    }()

    private var weekdaySymbols: [String] {
        (0..<7).map { index in
            let date = Date().addingTimeInterval(Double(-6 + index) * 86400)
            return String(weekdayFormatter.string(from: date).suffix(1))
        }
    }

    private func barHeight(_ count: Int) -> CGFloat {
        CGFloat(min(66, 10 + count * 14))
    }

    private struct GenreRow: Identifiable {
        let id = UUID()
        let name: String
        let count: Int
        let ratio: CGFloat
        let color: Color
    }

    private var genreRows: [GenreRow] {
        var counts: [String: Int] = [:]
        for entry in library.history {
            let name = entry.typeName ?? "未分类"
            counts[name, default: 0] += 1
        }
        let sorted = counts.sorted { $0.value > $1.value }.prefix(4)
        let total = max(sorted.map(\.value).reduce(0, +), 1)
        let palette: [Color] = [AppTheme.accent, AppTheme.pink, AppTheme.orange, AppTheme.blue]
        return sorted.enumerated().map { index, pair in
            GenreRow(name: pair.key,
                     count: pair.value,
                     ratio: CGFloat(pair.value) / CGFloat(total),
                     color: palette[index % palette.count])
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
