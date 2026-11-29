import SwiftUI

/// 「继续观看」大图卡：从 PlayerHubView.continueCard 提取为共享组件，
/// 供历史（含资源）页复用。播放逻辑与原 continueCard 完全一致：
/// library.record(session:) → PlayerPresenter.present → 进度回写。
struct HistoryContinueSection: View {
    @EnvironmentObject var library: LibraryStore

    let last: HistoryEntry?

    private let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "M月d日 HH:mm"
        return f
    }()

    var body: some View {
        Group {
            if let entry = last {
                continueCard(entry)
            } else {
                SoftCard {
                    EmptyStateView(systemImage: "play.rectangle.on.rectangle",
                                   title: "还没有播放记录",
                                   message: "从首页挑一部作品，点开就能直接播放。")
                }
                .padding(.horizontal, 16)
            }
        }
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
}
