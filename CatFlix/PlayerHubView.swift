import SwiftUI

struct PlayerHubView: View {
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var sourceManager: SourceManager
    @EnvironmentObject var selection: SelectionManager

    @State private var showSources = false

    private let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "M月d日 HH:mm"
        return f
    }()

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 20) {
                header

                if let last = library.history.first {
                    continueCard(last)
                } else {
                    SoftCard {
                        EmptyStateView(systemImage: "play.rectangle.on.rectangle",
                                       title: "还没有播放记录",
                                       message: "从首页挑一部作品，点开就能直接播放。")
                    }
                    .padding(.horizontal, 16)
                }

                recentSection
                sourceCard
            }
            .padding(.bottom, 36)
        }
        .sheet(isPresented: $showSources) {
            SourcesView()
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text("资源")
                    .font(.system(size: 30, weight: .bold, design: .rounded))
                    .foregroundColor(AppTheme.ink)
                Text("上次看到哪里，接着看")
                    .font(.caption)
                    .foregroundColor(AppTheme.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.top, 4)
    }

    private func continueCard(_ entry: HistoryEntry) -> some View {
        VStack(alignment: .leading, spacing: 0) {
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
                ZStack(alignment: .bottomLeading) {
                    BackdropImage(url: entry.image)
                        .frame(height: 230)
                    LinearGradient(
                        colors: [Color.black.opacity(0.05), Color.black.opacity(0.82)],
                        startPoint: .top,
                        endPoint: .bottom
                    )

                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            Image(systemName: "play.circle.fill")
                            Text("继续观看")
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundColor(.white.opacity(0.9))

                        Text(entry.title)
                            .font(.title3.weight(.bold))
                            .foregroundColor(.white)
                            .lineLimit(1)

                        Text(entry.episodeName)
                            .font(.caption)
                            .foregroundColor(.white.opacity(0.82))
                    }
                    .padding(20)
                }
            }
            .buttonStyle(PlainButtonStyle())

            VStack(spacing: 6) {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.gray.opacity(0.18))
                        Capsule()
                            .fill(AppTheme.warmGradient())
                            .frame(width: max(6, geo.size.width * CGFloat(min(max(entry.progress, 0), 1))))
                    }
                }
                .frame(height: 6)

                HStack {
                    Text("已观看 \(Int(entry.progress * 100))%")
                        .font(.caption2)
                        .foregroundColor(AppTheme.secondary)
                    Spacer()
                    Text(dateFormatter.string(from: entry.date))
                        .font(.caption2)
                        .foregroundColor(AppTheme.secondary)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
        }
        .background(
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .fill(AppTheme.cardFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .stroke(Color.white.opacity(0.5), lineWidth: 0.8)
        )
        .shadow(color: Color.black.opacity(0.08), radius: 16, x: 0, y: 8)
        .padding(.horizontal, 16)
    }

    private var recentSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "最近播放", subtitle: "最多显示 8 条")

            if library.history.isEmpty {
                EmptyStateView(systemImage: "clock", title: "暂无记录", message: "播放过的剧集会显示在这里。")
            } else {
                VStack(spacing: 10) {
                    ForEach(library.history.prefix(8)) { entry in
                        HStack(spacing: 12) {
                            BackdropImage(url: entry.image)
                                .frame(width: 50, height: 68)
                                .clipped()
                                .cornerRadius(10)

                            VStack(alignment: .leading, spacing: 3) {
                                Text(entry.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundColor(AppTheme.ink)
                                    .lineLimit(1)
                                Text(entry.episodeName)
                                    .font(.caption2)
                                    .foregroundColor(AppTheme.secondary)
                                    .lineLimit(1)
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
                                Image(systemName: "play.fill")
                                    .font(.caption)
                                    .foregroundColor(AppTheme.accent)
                                    .frame(width: 34, height: 34)
                                    .background(AppTheme.accent.opacity(0.12))
                                    .clipShape(Circle())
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

    /// Deprecated（v25）：导航已移除「资源」tab，本页不再被引用；
    /// 保留 sourceCard 仅为回退备用，勿在新代码中调用。
    private var sourceCard: some View {
        SoftCard {
            HStack(spacing: 14) {
                Image(systemName: "externaldrive")
                    .font(.title2)
                    .foregroundColor(AppTheme.accent)
                    .frame(width: 44, height: 44)
                    .background(AppTheme.accent.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

                VStack(alignment: .leading, spacing: 3) {
                    Text("当前播放源")
                        .font(.caption)
                        .foregroundColor(AppTheme.secondary)
                    Text(sourceManager.active?.name ?? "未设置")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(AppTheme.ink)
                    Text(sourceManager.active?.api ?? "")
                        .font(.caption2)
                        .foregroundColor(AppTheme.secondary)
                        .lineLimit(1)
                }

                Spacer()

                Button {
                    showSources = true
                } label: {
                    Text("切换")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(AppTheme.coolGradient())
                        .cornerRadius(16)
                }
                .buttonStyle(PlainButtonStyle())
            }
        }
        .padding(.horizontal, 16)
    }
}
