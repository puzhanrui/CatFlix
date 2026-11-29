import SwiftUI

struct DetailView: View {
    let item: VideoItem

    @EnvironmentObject var sourceManager: SourceManager
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var selection: SelectionManager
    @Environment(\.presentationMode) private var presentationMode

    @State private var detail: VodDetail?
    @State private var groups: [PlayGroup] = []
    @State private var selectedLine = 0
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var alertMessage: String?

    private var sourceKey: String { sourceManager.active?.key ?? "" }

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
            Alert(title: Text("提示"), message: Text(message.text), dismissButton: .default(Text("好的")))
        }
        .onAppear {
            AppLogger.shared.setScreen("猫源详情")
            AppLogger.shared.log(.info, "进入详情：\(item.vod_name)",
                                 screen: "猫源详情", operation: "onAppear")
            WatchdogSnapshot.shared.mark(.detailLoad, operation: "详情加载：\(item.vod_name)")
            Task { await load() }
        }
    }

    private struct AlertMessage: Identifiable {
        let id = UUID()
        let text: String
    }

    // MARK: - 顶部剧照

    private var hero: some View {
        ZStack(alignment: .bottomLeading) {
            BackdropImage(url: detail?.vod_pic ?? item.vod_pic)
                .frame(height: 500)

            LinearGradient(
                colors: [
                    Color.black.opacity(0.30),
                    Color.black.opacity(0.10),
                    Color.black.opacity(0.88)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 500)

            VStack(alignment: .leading, spacing: 10) {
                Text(detail?.vod_name ?? item.vod_name)
                    .font(.system(size: 30, weight: .bold, design: .rounded))
                    .foregroundColor(.white)
                    .lineLimit(2)

                HStack(spacing: 8) {
                    InfoTag(text: detail?.type_name ?? item.type_name ?? "影视", color: AppTheme.pink)
                    InfoTag(text: detail?.vod_year ?? item.vod_year ?? "最新", color: AppTheme.blue)
                    InfoTag(text: sourceManager.active?.name ?? "猫源", color: AppTheme.green)
                }

                if let content = detail?.vod_content, !content.isEmpty {
                    Text(content)
                        .font(.footnote)
                        .foregroundColor(.white.opacity(0.78))
                        .lineLimit(3)
                }

                HStack(spacing: 12) {
                    Button {
                        playFirstEpisode()
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "play.fill")
                            Text(firstEpisodeTitle)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                        }
                        .foregroundColor(.black)
                        .padding(.horizontal, 22)
                        .padding(.vertical, 12)
                        .background(Capsule().fill(Color.white))
                    }
                    .buttonStyle(PlainButtonStyle())

                    Button {
                        library.toggleFavorite(item, sourceKey: sourceKey)
                    } label: {
                        Image(systemName: library.isFavorite(item, sourceKey: sourceKey)
                              ? "heart.fill" : "heart")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundColor(library.isFavorite(item, sourceKey: sourceKey)
                                             ? AppTheme.pink : .white)
                            .frame(width: 44, height: 44)
                            .background(Circle().fill(Color.white.opacity(0.20)))
                    }
                    .buttonStyle(PlainButtonStyle())

                    Button {
                        library.toggleWatchlist(item, sourceKey: sourceKey)
                    } label: {
                        Image(systemName: library.isInWatchlist(item, sourceKey: sourceKey)
                              ? "bookmark.fill" : "bookmark")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundColor(library.isInWatchlist(item, sourceKey: sourceKey)
                                             ? AppTheme.orange : .white)
                            .frame(width: 44, height: 44)
                            .background(Circle().fill(Color.white.opacity(0.20)))
                    }
                    .buttonStyle(PlainButtonStyle())
                }
                .padding(.top, 4)
            }
            .padding(20)
            .padding(.bottom, 8)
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
        VStack(alignment: .leading, spacing: 18) {
            if isLoading && detail == nil {
                ProgressView("正在加载详情…")
                    .foregroundColor(AppTheme.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 60)
            } else if let error = errorMessage, detail == nil {
                EmptyStateView(systemImage: "exclamationmark.triangle",
                               title: "详情加载失败",
                               message: error,
                               buttonTitle: "重试") { Task { await load() } }
            } else {
                if let director = detail?.vod_director, !director.isEmpty {
                    SoftCard {
                        HStack(alignment: .top, spacing: 12) {
                            Text("导演").font(.caption).foregroundColor(AppTheme.secondary)
                            Text(director)
                                .font(.subheadline)
                                .foregroundColor(AppTheme.ink)
                            Spacer()
                        }
                    }
                }

                if let actor = detail?.vod_actor, !actor.isEmpty {
                    SoftCard {
                        HStack(alignment: .top, spacing: 12) {
                            Text("主演").font(.caption).foregroundColor(AppTheme.secondary)
                            Text(actor)
                                .font(.subheadline)
                                .foregroundColor(AppTheme.ink)
                                .lineLimit(3)
                            Spacer()
                        }
                    }
                }

                episodeSection
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 36)
    }

    private var episodeSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("选集播放")
                    .font(.title3.weight(.bold))
                    .foregroundColor(AppTheme.ink)
                Spacer()
                if groups.count > 1 {
                    Menu {
                        ForEach(groups.indices, id: \.self) { index in
                            Button(groups[index].name) { selectedLine = index }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(groups[safe: selectedLine]?.name ?? "线路1")
                            Image(systemName: "chevron.down")
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundColor(AppTheme.accent)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(AppTheme.chipFill)
                        .cornerRadius(16)
                    }
                }
            }

            if let group = groups[safe: selectedLine], !group.episodes.isEmpty {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 64, maximum: 88), spacing: 10)],
                    spacing: 10
                ) {
                    ForEach(group.episodes) { episode in
                        Button { play(episode) } label: {
                            Text(episode.name)
                                .font(.caption.weight(.medium))
                                .foregroundColor(AppTheme.ink)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .background(AppTheme.chipFill)
                                .cornerRadius(12)
                        }
                        .buttonStyle(PlainButtonStyle())
                    }
                }
            } else {
                SoftCard {
                    VStack(spacing: 8) {
                        EmptyStateView(systemImage: "rectangle.and.play.rectangle",
                                       title: "暂无播放地址",
                                       message: "该源没有返回可用线路。若从 TMDB 详情桥接而来，可返回详情页用原名重试或换源。")
                        // K7：模态页内先关闭自身，再回到上级（TMDB 详情）重试。
                        Button("返回详情页重试") {
                            presentationMode.wrappedValue.dismiss()
                        }
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(AppTheme.accent)
                    }
                }
            }
        }
    }

    // MARK: - 行为

    private var firstEpisodeTitle: String {
        if let group = groups[safe: selectedLine], let first = group.episodes.first {
            return "开始播放 \(first.name)"
        }
        return "开始播放"
    }

    private func playFirstEpisode() {
        guard let group = groups[safe: selectedLine], let first = group.episodes.first else {
            alertMessage = "该资源暂无播放地址"
            return
        }
        play(first)
    }

    private func play(_ episode: PlayEpisode) {
        let title = detail?.vod_name ?? item.vod_name
        let typeName = detail?.type_name ?? item.type_name
        let image = detail?.vod_pic ?? item.vod_pic
        let episodeName = episode.name
        let vodId = item.vod_id
        let key = sourceKey
        let lineName = groups[safe: selectedLine]?.name ?? ""
        // 导航令牌：每次点播放都成为最新会话；同一详情页连点 A/B 时旧闭包会被作废。
        let navSerial = selection.nextNavigationSerial()

        AppLogger.shared.log(.info, "点播放：\(title) / \(episodeName)",
                             screen: "猫源详情", operation: "play")
        WatchdogSnapshot.shared.mark(.playTapped, operation: "点播放：\(episodeName)")

        // 猫源的 vod_play_url 里放的是 spider 内部 token（不是 URL），
        // 必须先 POST /spider/{key}/3/play {flag:线路名, id:token} 换成真实 m3u8。
        // 之前直接把 token 丢给 AVPlayer，所以"点了没反应/不能播放"。
        Task {
            var raw = episode.url
            // 猫源 /play 返回的防盗链头（Referer/Cookie/UA），一路透传到播放器。
            // 兜底路径已把 headers 存在 episode；token 路径下面会再覆盖。
            var headers = episode.headers
            let isNode = sourceManager.active?.isNodeSource == true
            if isNode, !raw.lowercased().hasPrefix("http") {
                guard let ns = sourceManager.active?.nodeSite else {
                    await MainActor.run { alertMessage = "当前源不是可播放的猫源站点" }
                    return
                }
                let site = NodeCatClient.Site(key: ns.key, name: sourceManager.active?.name ?? "",
                                              type: 3, api: ns.apiPath, searchable: 1, filterable: 1)
                do {
                    guard let play = try await NodeCatClient.shared.playURL(site: site,
                                                                            flag: lineName,
                                                                            id: raw),
                          !play.url.isEmpty else {
                        await MainActor.run {
                            alertMessage = "这条线路没有解析出播放地址。\n常见原因：该线路是网盘资源，需要先在源配置里登录对应网盘账号；换一条线路试试。"
                        }
                        return
                    }
                    raw = play.url
                    headers = play.headers
                } catch {
                    await MainActor.run {
                        alertMessage = "解析播放地址失败：\(error.localizedDescription)\n可以换一条线路再试。"
                    }
                    return
                }
            }

            let result = await PlayResolver.shared.resolve(raw)
            guard let url = URL(string: result.url), url.scheme != nil else {
                await MainActor.run { alertMessage = "播放地址无效：\(result.url.prefix(120))" }
                return
            }
            await MainActor.run {
                let session = PlaybackSession(
                    id: UUID(),
                    url: url,
                    title: title,
                    vodId: vodId,
                    sourceKey: key,
                    episodeName: episodeName,
                    typeName: typeName,
                    image: image
                )
                // P-04/P-05：播放前先让详情模态转场结束，再 UIKit 直 present，
                // 避免 SwiftUI 模态与 UIKit present 叠加（历史崩点）。
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                    // 过期会话连历史记录都不能写，否则会留下用户没看过的片名。
                    guard navSerial == selection.navigationSerial else {
                        AppLogger.shared.log(.info, "丢弃过期播放：\(title)",
                                             screen: "猫源详情", operation: "present")
                        return
                    }
                    library.record(session: session)
                    AppLogger.shared.log(.info, "播放器 present：\(title)",
                                         screen: "猫源详情", operation: "present")
                    WatchdogSnapshot.shared.mark(.playerPresent, operation: "播放器 present：\(title)")
                    PlayerPresenter.present(url: url, title: title, headers: headers) { progress in
                        library.updateProgress(sessionID: session.id, progress: progress)
                    } onClose: {
                        // 播放记录已在打开时写入
                    }
                }
            }
        }
    }

    private func load() async {
        guard let source = sourceManager.active else {
            await MainActor.run {
                isLoading = false
                errorMessage = "请先添加猫源"
            }
            return
        }

        do {
            let (fetchedDetail, fetchedGroups) = try await ApiService.resolvePlayGroups(
                source: source,
                id: item.vod_id
            )
            await MainActor.run {
                detail = fetchedDetail ?? detail
                groups = fetchedGroups
                if selectedLine >= groups.count { selectedLine = 0 }
                isLoading = false
            }
        } catch {
            await MainActor.run {
                isLoading = false
                if detail == nil { errorMessage = error.localizedDescription }
            }
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
