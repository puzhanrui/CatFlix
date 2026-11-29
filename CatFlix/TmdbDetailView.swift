import SwiftUI

/// TMDB 详情页（T03 / T04）。
/// 背景/海报/评分/简介/类型/演职员由 TMDB 提供；「播放」经 PlayBridgeService
/// 换成真实猫源条目后，先 dismiss 再进既有 DetailView，避免 present 冲突（P-04/P-05）。
struct TmdbDetailView: View {
    let media: TmdbMedia

    @EnvironmentObject var selection: SelectionManager
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var sourceManager: SourceManager
    @Environment(\.presentationMode) private var presentationMode

    @State private var detail: TmdbDetail?
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var isBridging = false
    @State private var bridgeMessage: String?
    @State private var alertMessage: String?
    @State private var overviewExpanded = false

    private struct AlertMessage: Identifiable {
        let id = UUID()
        let text: String
    }

    var body: some View {
        ZStack(alignment: .top) {
            AppTheme.pageBackground
                .ignoresSafeArea()

            ScrollView(.vertical, showsIndicators: false) {
                hero
                info
            }

            topBar
        }
        .alert(item: Binding(
            get: { alertMessage.map { AlertMessage(text: $0) } },
            set: { _ in alertMessage = nil }
        )) { message in
            Alert(title: Text("提示"), message: Text(message.text),
                  dismissButton: .default(Text("好的")))
        }
        .onAppear {
            AppLogger.shared.setScreen("TMDB详情")
            AppLogger.shared.log(.info, "进入 TMDB 详情：\(media.displayName())",
                                 screen: "TMDB详情", operation: "onAppear")
            Task { await loadDetail() }
        }
    }

    // MARK: - 顶部主视觉

    private var hero: some View {
        ZStack(alignment: .bottomLeading) {
            TmdbBackdrop(path: backdropPath)
                .frame(height: 470)

            LinearGradient(
                colors: [
                    Color.black.opacity(0.28),
                    Color.black.opacity(0.10),
                    Color.black.opacity(0.90)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 470)

            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .bottom, spacing: 16) {
                    TmdbPoster(path: posterPath, width: 104, height: 148)
                        .cornerRadius(12)
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(Color.white.opacity(0.35), lineWidth: 0.8)
                        )

                    VStack(alignment: .leading, spacing: 8) {
                        Text(displayName)
                            .font(.system(size: 26, weight: .bold, design: .rounded))
                            .foregroundColor(.white)
                            .lineLimit(3)

                        HStack(spacing: 8) {
                            if displayRating > 0 {
                                InfoTag(rating: displayRating, color: AppTheme.orange)
                            }
                            InfoTag(text: displayYear, color: AppTheme.blue)
                            InfoTag(text: media.isMovie() ? "电影" : "剧集", color: AppTheme.pink)
                        }
                    }
                }

                if !genreText.isEmpty {
                    Text(genreText)
                        .font(.footnote.weight(.medium))
                        .foregroundColor(.white.opacity(0.82))
                        .lineLimit(2)
                }

                HStack(spacing: 12) {
                    Button {
                        Task { await play() }
                    } label: {
                        HStack(spacing: 8) {
                            if isBridging {
                                ProgressView()
                                    .progressViewStyle(CircularProgressViewStyle(tint: .black))
                            } else {
                                Image(systemName: "play.fill")
                            }
                            Text(isBridging ? "正在匹配播放源…" : "播放")
                                .font(.subheadline.weight(.semibold))
                        }
                        .foregroundColor(.black)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 12)
                        .background(Capsule().fill(Color.white))
                    }
                    .buttonStyle(PlainButtonStyle())
                    .disabled(isBridging)

                    Button {
                        library.toggleWatchlist(media)
                    } label: {
                        Image(systemName: library.isInWatchlist(media) ? "bookmark.fill" : "bookmark")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundColor(library.isInWatchlist(media)
                                             ? AppTheme.orange : .white)
                            .frame(width: 44, height: 44)
                            .background(Circle().fill(Color.white.opacity(0.20)))
                    }
                    .buttonStyle(PlainButtonStyle())
                }
                .padding(.top, 2)
            }
            .padding(20)
        }
    }

    private var topBar: some View {
        HStack {
            Button {
                presentationMode.wrappedValue.dismiss()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 40, height: 40)
                    .background(Circle().fill(Color.black.opacity(0.35)))
            }
            .buttonStyle(PlainButtonStyle())

            Spacer()
        }
        .padding(.horizontal, 18)
        .padding(.top, 10)
    }

    // MARK: - 详情信息

    private var info: some View {
        VStack(alignment: .leading, spacing: 16) {
            if isLoading && detail == nil {
                ProgressView("正在补全 TMDB 详情…")
                    .foregroundColor(AppTheme.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 60)
            } else {
                if let error = errorMessage, detail == nil {
                    SoftCard {
                        HStack(spacing: 10) {
                            Image(systemName: "exclamationmark.triangle")
                                .foregroundColor(AppTheme.orange)
                            Text("详情补全失败：\(error)")
                                .font(.footnote)
                                .foregroundColor(AppTheme.secondary)
                            Spacer()
                            Button("重试") { Task { await loadDetail() } }
                                .font(.footnote.weight(.semibold))
                                .foregroundColor(AppTheme.accent)
                        }
                    }
                }

                if let message = bridgeMessage {
                    SoftCard {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "info.circle")
                                .foregroundColor(AppTheme.accent)
                            Text(message)
                                .font(.footnote)
                                .foregroundColor(AppTheme.ink)
                            Spacer()
                        }
                    }
                }

                overviewCard
                metaCard
                if let credits = detail?.credits, !credits.isEmpty {
                    creditsSection
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 36)
    }

    private var overviewCard: some View {
        SoftCard {
            VStack(alignment: .leading, spacing: 8) {
                Text("简介")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(AppTheme.ink)
                Text(overviewText)
                    .font(.footnote)
                    .foregroundColor(AppTheme.secondary)
                    .lineLimit(overviewExpanded ? nil : 4)
                if overviewText.count > 90 {
                    Button(overviewExpanded ? "收起" : "展开") {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            overviewExpanded.toggle()
                        }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundColor(AppTheme.accent)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var metaCard: some View {
        SoftCard {
            VStack(alignment: .leading, spacing: 10) {
                Text("作品信息")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(AppTheme.ink)
                if !genreText.isEmpty {
                    infoRow(title: "类型", value: genreText)
                }
                if let runtime = detail?.runtime, runtime > 0 {
                    infoRow(title: "片长", value: "\(runtime) 分钟")
                }
                if let seasons = detail?.numberOfSeasons, seasons > 0 {
                    infoRow(title: "季数", value: "\(seasons) 季")
                }
                if let episodes = detail?.numberOfEpisodes, episodes > 0 {
                    infoRow(title: "集数", value: "\(episodes) 集")
                }
                if let status = detail?.status, !status.isEmpty {
                    infoRow(title: "状态", value: status)
                }
                infoRow(title: "评分",
                        value: String(format: "%.1f / 10", displayRating)
                            + "（\(displayVoteCount) 人）")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func infoRow(title: String, value: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(title)
                .font(.caption)
                .foregroundColor(AppTheme.secondary)
                .frame(width: 42, alignment: .leading)
            Text(value)
                .font(.subheadline)
                .foregroundColor(AppTheme.ink)
            Spacer(minLength: 0)
        }
    }

    private var creditsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "演职员", subtitle: "导演与主要演员")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(Array((detail?.credits ?? []).prefix(16)), id: \.id) { credit in
                        VStack(spacing: 6) {
                            TmdbRemoteImage(
                                urls: TmdbImage.candidates(credit.profilePath, "w185")
                            )
                            .frame(width: 58, height: 58)
                            .clipShape(Circle())
                            Text(credit.name)
                                .font(.caption2.weight(.medium))
                                .foregroundColor(AppTheme.ink)
                                .lineLimit(1)
                            Text(credit.job.isEmpty ? (credit.character.isEmpty ? "演员" : credit.character) : credit.job)
                                .font(.caption2)
                                .foregroundColor(AppTheme.secondary)
                                .lineLimit(1)
                        }
                        .frame(width: 72)
                    }
                }
                .padding(.horizontal, 4)
            }
        }
    }

    // MARK: - 行为

    private func loadDetail() async {
        do {
            let fetched = try await TmdbService.shared.fetchDetail(media)
            await MainActor.run {
                detail = fetched
                errorMessage = nil
                isLoading = false
            }
        } catch {
            await MainActor.run {
                errorMessage = error.localizedDescription
                isLoading = false
            }
        }
    }

    @MainActor
    private func play() async {
        guard !isBridging else { return }
        isBridging = true
        bridgeMessage = nil

        AppLogger.shared.log(.info, "点播放（桥接）：\(media.displayName())",
                             screen: "TMDB详情", operation: "play")
        WatchdogSnapshot.shared.mark(.playTapped, operation: "TMDB 点播放：\(media.displayName())")

        let result = await PlayBridgeService.shared.bridge(
            media: media,
            sources: sourceManager.sources,
            onlyActive: false
        )

        isBridging = false
        guard result.matched, let item = result.item, let source = result.source else {
            AppLogger.shared.log(.warn, "桥接未命中：\(result.hint)",
                                 screen: "TMDB详情", operation: "play")
            bridgeMessage = result.hint
            alertMessage = result.hint
            return
        }
        AppLogger.shared.log(.info, "桥接命中：\(source.name) / \(item.vod_name)",
                             screen: "TMDB详情", operation: "play")

        // K6/K7：先关当前模态，转场结束后再设置 route 进入猫源详情。
        sourceManager.setActive(source.key)
        presentationMode.wrappedValue.dismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            selection.selectedItem = item
        }
    }

    // MARK: - 展示辅助

    private var displayName: String { detail?.base.displayName() ?? media.displayName() }

    private var posterPath: String {
        let path = detail?.base.posterPath ?? ""
        return path.isEmpty ? media.posterPath : path
    }

    private var backdropPath: String {
        let path = detail?.base.backdropPath ?? ""
        return path.isEmpty ? media.backdropPath : path
    }

    private var displayRating: Double {
        let value = detail?.base.voteAverage ?? media.voteAverage
        return value > 0 ? value : 0
    }

    private var displayVoteCount: Int {
        detail?.base.voteCount ?? media.voteCount
    }

    private var displayYear: String {
        let year = detail?.base.year() ?? media.year()
        return year == "最新" ? year : year
    }

    private var overviewText: String {
        let text = detail?.base.overview ?? media.overview
        return text.isEmpty ? "TMDB 暂无简介，可点播放后在猫源详情查看更多信息。" : text
    }

    private var genreText: String {
        let names = detail?.genreNames() ?? []
        return names.prefix(5).joined(separator: " · ")
    }
}
