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

    // 播放会话状态（页面局部，绝不使用 selection 的全局导航令牌）：
    // playSerial 只作废本详情页更早的选集请求；其它页面跳转不会误伤正在解析的播放。
    @State private var playSerial: UInt64 = 0
    /// 当前选中的集（解析中或已打开播放器），用于选集按钮持久高亮。
    @State private var playingEpisodeKey: String?
    @State private var isResolvingPlay = false
    @State private var playTask: Task<Void, Never>?

    // 剧集列表弹层（竞品改版）：纯本地 UI 状态，不参与播放寻址。
    @State private var showEpisodeList = false
    @State private var episodeListAscending = true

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
        .sheet(isPresented: $showEpisodeList) {
            episodeListSheet
        }
        .onAppear {
            AppLogger.shared.setScreen("猫源详情")
            AppLogger.shared.log(.info, "进入详情：\(item.vod_name)",
                                 screen: "猫源详情", operation: "onAppear")
            WatchdogSnapshot.shared.mark(.detailLoad, operation: "详情加载：\(item.vod_name)")
            Task { await load() }
        }
        .onDisappear {
            // 离开详情页时取消在途选集解析，避免旧闭包回来 present 播放器。
            playTask?.cancel()
            playTask = nil
            isResolvingPlay = false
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
                // 剧集列表入口：仿竞品「更多」，点击弹出底部纵向剧集列表。
                Button {
                    showEpisodeList = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "list.bullet")
                        Text("剧集列表")
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundColor(AppTheme.accent)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(AppTheme.chipFill)
                    .cornerRadius(16)
                }
                .buttonStyle(PlainButtonStyle())
            }

            // 轻量解析提示：点选集后立刻出现，不用等网络回包才知道点中了。
            if isResolvingPlay {
                HStack(spacing: 6) {
                    ProgressView()
                        .progressViewStyle(CircularProgressViewStyle(tint: AppTheme.accent))
                        .scaleEffect(0.7)
                    Text("正在解析播放地址…")
                        .font(.caption)
                        .foregroundColor(AppTheme.secondary)
                }
            }

            if let group = groups[safe: selectedLine], !group.episodes.isEmpty {
                Text("共 \(group.episodes.count) 集 · 点「剧集列表」选集")
                    .font(.caption)
                    .foregroundColor(AppTheme.secondary)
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

    // MARK: - 剧集列表弹层

    /// 底部弹出的纵向剧集列表。排序 / 高亮 / 名称清洗均为纯本地 UI 行为，
    /// 不修改数据源、不触碰 play(_:) 与 episodeKey(_:line:) 播放链路。
    private var episodeListSheet: some View {
        NavigationView {
            Group {
                if let group = groups[safe: selectedLine], !group.episodes.isEmpty {
                    ScrollView(.vertical, showsIndicators: false) {
                        LazyVStack(spacing: 10) {
                            HStack {
                                Text(groups[safe: selectedLine]?.name ?? "线路1")
                                    .font(.caption.weight(.semibold))
                                    .foregroundColor(AppTheme.secondary)
                                Spacer()
                                Text("共 \(group.episodes.count) 集")
                                    .font(.caption)
                                    .foregroundColor(AppTheme.secondary)
                            }
                            .padding(.horizontal, 16)
                            .padding(.top, 6)

                            // 用 enumerated 原始序号兜底，保证倒序时集名依然稳定。
                            let ordered = episodeListAscending
                                ? Array(group.episodes.enumerated())
                                : Array(group.episodes.enumerated().reversed())
                            ForEach(ordered, id: \.element.id) { idx, ep in
                                let key = episodeKey(ep, line: selectedLine)
                                let isSelected = playingEpisodeKey == key
                                Button {
                                    showEpisodeList = false
                                    // 先关弹层再起播，留一点缓冲避免 sheet 遮挡播放器 present。
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                                        play(ep)
                                    }
                                } label: {
                                    HStack(spacing: 6) {
                                        if isSelected && isResolvingPlay {
                                            ProgressView()
                                                .progressViewStyle(CircularProgressViewStyle(tint: .white))
                                                .scaleEffect(0.6)
                                        }
                                        Text(cleanEpisodeName(ep.name, index: idx + 1))
                                            .font(.subheadline.weight(isSelected ? .semibold : .medium))
                                            .foregroundColor(isSelected ? .white : AppTheme.ink)
                                            .lineLimit(1)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 12)
                                    .background(Capsule().fill(isSelected ? AppTheme.accent : AppTheme.chipFill))
                                    .overlay(
                                        Capsule().stroke(
                                            isSelected ? AppTheme.accent.opacity(0.65) : AppTheme.stroke,
                                            lineWidth: isSelected ? 1.5 : 0.8
                                        )
                                    )
                                }
                                .buttonStyle(PlainButtonStyle())
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.bottom, 24)
                    }
                } else {
                    EmptyStateView(systemImage: "rectangle.and.play.rectangle",
                                   title: "暂无剧集",
                                   message: "该线路没有返回可用剧集，请切换线路或返回重试。")
                }
            }
            .navigationTitle("剧集列表")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("完成") { showEpisodeList = false }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        episodeListAscending.toggle()
                    } label: {
                        Image(systemName: "arrow.up.arrow.down")
                    }
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }

    // MARK: - 行为

    private var firstEpisodeTitle: String {
        if let group = groups[safe: selectedLine], let first = group.episodes.first {
            // 仅展示文本清洗；play(first) 仍拿原始 PlayEpisode，寻址链路不变。
            return "开始播放 \(cleanEpisodeName(first.name, index: 1))"
        }
        return "开始播放"
    }

    private func playFirstEpisode() {
        guard let group = groups[safe: selectedLine], let first = group.episodes.first else {
            alertMessage = "该资源暂无播放地址"
            return
        }
        // 首播沿用 0.45s 转场缓冲；选集点击省略，尽快出播放器。
        play(first, isInitial: true)
    }

    /// 选集按钮的稳定键：线路 + 集名 + token，避免不同线路或重复 URL 误高亮。
    private func episodeKey(_ episode: PlayEpisode, line: Int) -> String {
        "\(line)|\(episode.name)|\(episode.url)"
    }

    private func play(_ episode: PlayEpisode, isInitial: Bool = false) {
        let key = episodeKey(episode, line: selectedLine)
        // 同一集正在解析中：直接忽略，防止用户狂点堆叠解析与重复 present。
        if isResolvingPlay && playingEpisodeKey == key {
            AppLogger.shared.log(.info, "忽略重复点选：\(episode.name)",
                                 screen: "猫源详情", operation: "play")
            return
        }

        // 页面局部令牌：只作废本详情页更早的选集请求。
        // 绝不调用 selection.nextNavigationSerial()——那是全局路由令牌，别的页面跳转共用。
        playSerial += 1
        let serial = playSerial

        playTask?.cancel()
        playTask = nil
        // 同步反馈：立即高亮该集并显示解析中，不等任何网络回包。
        playingEpisodeKey = key
        isResolvingPlay = true

        let title = detail?.vod_name ?? item.vod_name
        let typeName = detail?.type_name ?? item.type_name
        let image = detail?.vod_pic ?? item.vod_pic
        let episodeName = episode.name
        let vodId = item.vod_id
        let sourceKey = self.sourceKey
        let lineName = groups[safe: selectedLine]?.name ?? ""
        let activeSource = sourceManager.active

        AppLogger.shared.log(.info, "点播放：\(title) / \(episodeName)",
                             screen: "猫源详情", operation: "play")
        WatchdogSnapshot.shared.mark(.playTapped, operation: "点播放：\(episodeName)")

        // 猫源的 vod_play_url 里放的是 spider 内部 token（不是 URL），
        // 必须先 POST /spider/{key}/3/play {flag:线路名, id:token} 换成真实 m3u8。
        playTask = Task {
            var raw = episode.url
            // 猫源 /play 返回的防盗链头（Referer/Cookie/UA），一路透传到播放器。
            var headers = episode.headers
            let isNode = activeSource?.isNodeSource == true
            if isNode, !raw.lowercased().hasPrefix("http") {
                guard let ns = activeSource?.nodeSite else {
                    await MainActor.run {
                        guard serial == playSerial else { return }
                        isResolvingPlay = false
                        playingEpisodeKey = nil
                        alertMessage = "当前源不是可播放的猫源站点"
                    }
                    return
                }
                let site = NodeCatClient.Site(key: ns.key, name: activeSource?.name ?? "",
                                              type: 3, api: ns.apiPath, searchable: 1, filterable: 1)
                do {
                    guard let play = try await NodeCatClient.shared.playURL(site: site,
                                                                            flag: lineName,
                                                                            id: raw),
                          !play.url.isEmpty else {
                        await MainActor.run {
                            guard serial == playSerial else { return }
                            isResolvingPlay = false
                            playingEpisodeKey = nil
                            alertMessage = "这条线路没有解析出播放地址。\n常见原因：该线路是网盘资源，需要先在源配置里登录对应网盘账号；换一条线路试试。"
                        }
                        return
                    }
                    raw = play.url
                    headers = play.headers
                } catch {
                    await MainActor.run {
                        guard serial == playSerial else { return }
                        isResolvingPlay = false
                        playingEpisodeKey = nil
                        alertMessage = "解析播放地址失败：\(error.localizedDescription)\n可以换一条线路再试。"
                    }
                    return
                }
            }

            let result = await PlayResolver.shared.resolve(raw)
            guard let url = URL(string: result.url), url.scheme != nil else {
                await MainActor.run {
                    guard serial == playSerial else { return }
                    isResolvingPlay = false
                    playingEpisodeKey = nil
                    alertMessage = "播放地址无效：\(result.url.prefix(120))"
                }
                return
            }

            await MainActor.run {
                // 局部令牌判定过期：其它页面跳转不会改变 playSerial，播放不再被误杀。
                guard serial == playSerial, !Task.isCancelled else {
                    AppLogger.shared.log(.info, "丢弃过期播放：\(title) serial=\(serial) 当前=\(playSerial)",
                                         screen: "猫源详情", operation: "present")
                    return
                }
                let session = PlaybackSession(
                    id: UUID(),
                    url: url,
                    title: title,
                    vodId: vodId,
                    sourceKey: sourceKey,
                    episodeName: episodeName,
                    typeName: typeName,
                    image: image
                )
                // 一次性 present：进入即清掉解析中标志并释放任务引用，
                // 后续旧闭包因 serial 不匹配直接丢弃，不会二次 present。
                let presentIfCurrent = {
                    // isResolvingPlay 为 false 表示本页已消失或已有新请求接管；
                    // 两者都不得再 present（覆盖首播 0.45s 延迟期间用户退出的场景）。
                    guard serial == self.playSerial, self.isResolvingPlay else {
                        AppLogger.shared.log(.info, "丢弃过期播放：\(title)（present 前）",
                                             screen: "猫源详情", operation: "present")
                        return
                    }
                    self.isResolvingPlay = false
                    self.playTask = nil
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
                // 首播保留 0.45s 让详情模态转场结束；选集时详情页已就位，直接 present。
                if isInitial {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.45,
                                                  execute: presentIfCurrent)
                } else {
                    presentIfCurrent()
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
