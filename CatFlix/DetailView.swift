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
    /// 续播集：依据观看历史在本剧全部线路里匹配到的「上次播放集」。
    /// 主按钮文案 / 起播目标 / 选集高亮均以此为准；nil 表示无历史，回退第 1 集。
    @State private var resumeMatch: ResumeMatch?
    @State private var isResolvingPlay = false
    @State private var playTask: Task<Void, Never>?
    /// 自动换线路的实时进度提示（逐条线路更新）。
    @State private var resolveHint: String?

    // 剧集列表弹层（竞品改版）：纯本地 UI 状态，不参与播放寻址。
    @State private var showEpisodeList = false
    @State private var episodeListAscending = true

    private var sourceKey: String { sourceManager.active?.key ?? "" }

    /// 单条线路解析的竞速上限：超时即放弃该线路，继续下一条。
    private static let lineResolveTimeout: TimeInterval = 15
    /// /play 错误文案里代表「需要登录 / 去配置中心」的关键词（小写比较）。
    private static let loginKeywords = ["登录", "未登录", "配置中心", "请先去配置中心", "login"]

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
                  primaryButton: .default(Text("好的")),
                  secondaryButton: .default(Text("去配置中心")) {
                      // 与设置页「源配置中心」入口完全一致的导航写法：
                      // 只走 selection 令牌提交，不触碰 SourceConfigView。
                      let serial = selection.nextNavigationSerial()
                      selection.commit(.sourceConfig, for: serial)
                  })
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
            resolveHint = nil
        }
        // 历史在 present 时写入（library.record）；监听其变化，确保「选集播放 → 退出播放器」
        // 后即使本页未重新走 load()/onAppear，主按钮也能立刻反映最新续播集。
        .onReceive(library.$history) { history in
            refreshResumeState(history: history)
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

            // 轻量解析提示：点选集后立刻出现，自动换线路时显示当前尝试的线路。
            if isResolvingPlay {
                HStack(spacing: 6) {
                    ProgressView()
                        .progressViewStyle(CircularProgressViewStyle(tint: AppTheme.accent))
                        .scaleEffect(0.7)
                    Text(resolveHint ?? "正在解析播放地址…")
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
        // 命中续播集：主按钮改为「继续播放」，仅做展示文案清洗，不参与寻址。
        if let resume = resumeMatch {
            return "继续播放 \(cleanEpisodeName(resume.episode.name, index: resume.index))"
        }
        if let group = groups[safe: selectedLine], let first = group.episodes.first {
            // 仅展示文本清洗；play(first) 仍拿原始 PlayEpisode，寻址链路不变。
            return "开始播放 \(cleanEpisodeName(first.name, index: 1))"
        }
        return "开始播放"
    }

    private func playFirstEpisode() {
        // 命中续播集：切到其所在线路，让 play(_:) 锁定到正确的集并让列表高亮一致。
        // selectedLine 为 @State，同一次调用内赋值后读取即生效，play(_:) 内取到的是新值。
        if let resume = resumeMatch {
            selectedLine = resume.line
            play(resume.episode, isInitial: true)
            return
        }
        guard let group = groups[safe: selectedLine], let first = group.episodes.first else {
            alertMessage = "该资源暂无播放地址"
            return
        }
        // 首播沿用 0.45s 转场缓冲；选集点击省略，尽快出播放器。
        play(first, isInitial: true)
    }

    /// 依据 item.vod_id + sourceKey 取本剧最近一条播放历史，
    /// 在全部线路里匹配出续播集并同步高亮。groups 未加载时安全返回空。
    private func refreshResumeState(history: [HistoryEntry]) {
        let match = findResumeMatch(history: history,
                                    groups: groups,
                                    vodId: item.vod_id,
                                    sourceKey: sourceKey)
        // 进度回写会频繁触发 onReceive；值未变时不重复赋值，避免无谓重绘。
        if resumeMatch != match {
            resumeMatch = match
        }

        // 初始加载（尚无用户点选）时，让续播集在剧集列表里高亮并切到所在线路；
        // 用户已在解析 / 点选其它集时不覆盖其当前高亮，仅更新主按钮文案。
        guard playingEpisodeKey == nil, let resolved = match else { return }
        selectedLine = resolved.line
        playingEpisodeKey = episodeKey(resolved.episode, line: resolved.line)
    }

    /// 从历史里找本剧最近一次播放，并在所有线路里匹配对应的 PlayEpisode。
    /// 匹配优先级：episodeURL 精确 > 原始 episodeName 精确；
    /// 换源 / node 源 token 变化导致 URL 对不上时靠集名兜底，全部落空返回 nil（回退第 1 集）。
    private func findResumeMatch(history: [HistoryEntry],
                                 groups: [PlayGroup],
                                 vodId: String,
                                 sourceKey: String) -> ResumeMatch? {
        // 同一部剧多条历史只取最近一条（history 已按 date 降序，仍显式取 max 兜底）。
        guard let record = history.filter({ $0.vodId == vodId && $0.sourceKey == sourceKey })
                .max(by: { $0.date < $1.date }) else {
            return nil
        }
        let targetURL = record.episodeURL
        let targetName = record.episodeName

        // ① 按 URL 跨全部线路精确匹配。
        if !targetURL.isEmpty {
            for (line, group) in groups.enumerated() {
                for (idx, ep) in group.episodes.enumerated() where ep.url == targetURL {
                    return ResumeMatch(line: line, index: idx + 1, episode: ep)
                }
            }
        }
        // ② URL 匹配不到时按原始集名匹配（红线：episodeKey 仍用原始名，这里不改寻址）。
        if !targetName.isEmpty {
            for (line, group) in groups.enumerated() {
                for (idx, ep) in group.episodes.enumerated() where ep.name == targetName {
                    return ResumeMatch(line: line, index: idx + 1, episode: ep)
                }
            }
        }
        return nil
    }

    /// 选集按钮的稳定键：线路 + 集名 + token，避免不同线路或重复 URL 误高亮。
    private func episodeKey(_ episode: PlayEpisode, line: Int) -> String {
        "\(line)|\(episode.name)|\(episode.url)"
    }

    /// 选集起播：锁定一份线路快照，从当前线路开始环形尝试，任一条成功即 present。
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

        // 同步 UI：先高亮、先给反馈，不等任何网络回包。
        playingEpisodeKey = key
        isResolvingPlay = true
        resolveHint = nil

        // 锁快照：后续环形尝试只读这份不可变数据，用户中途切线路不影响本次寻址。
        let snapshot = groups
        let n = snapshot.count
        let startLine = selectedLine
        let lockedIdx = snapshot[safe: startLine]?.episodes.firstIndex(of: episode)
            ?? snapshot[safe: startLine]?.episodes.firstIndex(where: { $0.url == episode.url })
            ?? 0

        let title = detail?.vod_name ?? item.vod_name
        let typeName = detail?.type_name ?? item.type_name
        let image = detail?.vod_pic ?? item.vod_pic
        let episodeName = episode.name
        let vodId = item.vod_id
        let sourceKey = self.sourceKey
        let activeSource = sourceManager.active
        let isNode = activeSource?.isNodeSource == true
        let site: NodeCatClient.Site? = activeSource?.nodeSite.map { ns in
            NodeCatClient.Site(key: ns.key,
                               name: activeSource?.name ?? "",
                               type: 3,
                               api: ns.apiPath,
                               searchable: 1,
                               filterable: 1)
        }
        let ctx = PlayContext(site: site,
                              isNode: isNode,
                              title: title,
                              typeName: typeName,
                              image: image,
                              episodeName: episodeName,
                              vodId: vodId,
                              sourceKey: sourceKey,
                              isInitial: isInitial)

        AppLogger.shared.log(.info, "点播放：\(title) / \(episodeName)",
                             screen: "猫源详情", operation: "play")
        WatchdogSnapshot.shared.mark(.playTapped, operation: "点播放：\(episodeName)")

        playTask = Task {
            var failures: [PlayFailure] = []
            var skipped = 0

            guard n > 0 else {
                await MainActor.run {
                    finishAllLinesFailed(serial: serial, totalLines: n,
                                         skipped: skipped, failures: failures)
                }
                return
            }

            // 环形编排：从用户点选的线路开始，依次尝试全部 n 条线路（含起点）。
            for step in 0..<n {
                guard serial == playSerial, !Task.isCancelled else {
                    AppLogger.shared.log(.info, "自动换线路丢弃过期请求：\(title) serial=\(serial) 当前=\(playSerial)",
                                         screen: "猫源详情", operation: "play")
                    return
                }

                let cursor = (startLine + step) % n
                guard let group = snapshot[safe: cursor] else { continue }
                // 同一集在不同线路的位置可能不同：优先按锁定的下标，其次按原始 URL 兜底。
                guard let ep = group.episodes[safe: lockedIdx] ?? group.episodes.last else {
                    failures.append(PlayFailure(reason: .emptyAddress,
                                                lineIndex: cursor,
                                                lineName: group.name,
                                                detail: "该线路没有可用剧集"))
                    skipped += 1
                    continue
                }

                await MainActor.run {
                    guard serial == playSerial, !Task.isCancelled else { return }
                    let suffix = skipped > 0 ? "（已跳过\(skipped)条）" : ""
                    resolveHint = "正在尝试线路 \(step + 1)/\(n)：\(group.name)…" + suffix
                }

                let outcome = await resolveLine(cursor, episode: ep,
                                                lineName: group.name, ctx: ctx)
                switch outcome {
                case .success(let url, let headers):
                    await MainActor.run {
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
                        presentIfCurrent(session: session, url: url, headers: headers,
                                         serial: serial, isInitial: ctx.isInitial)
                    }
                    // 成功分支唯一 present 出口，立即退出环形循环。
                    return

                case .failure(let failure):
                    failures.append(failure)
                    skipped += 1

                case .cancelled:
                    return
                }
            }

            await MainActor.run {
                finishAllLinesFailed(serial: serial, totalLines: n,
                                     skipped: skipped, failures: failures)
            }
        }
    }

    /// 单条线路纯解析：不含任何 UI 状态读写 / alert / MainActor.run。
    /// node 源的 spider token 先经 /play 换成真实地址，再统一走 PlayResolver。
    private func tryLine(_ lineIndex: Int,
                         episode: PlayEpisode,
                         lineName: String,
                         ctx: PlayContext) async -> LineOutcome {
        var raw = episode.url
        // 猫源 /play 返回的防盗链头（Referer/Cookie/UA），一路透传到播放器。
        var headers = episode.headers

        if ctx.isNode, !raw.lowercased().hasPrefix("http") {
            guard let site = ctx.site else {
                return .failure(PlayFailure(reason: .nonNodeSource,
                                            lineIndex: lineIndex,
                                            lineName: lineName,
                                            detail: "当前源不是可播放的猫源站点"))
            }
            do {
                guard let play = try await NodeCatClient.shared.playURL(site: site,
                                                                        flag: lineName,
                                                                        id: raw),
                      !play.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return .failure(PlayFailure(reason: .emptyAddress,
                                                lineIndex: lineIndex,
                                                lineName: lineName,
                                                detail: "/play 未返回播放地址"))
                }
                raw = play.url
                headers = play.headers
            } catch {
                if Self.isNeedsLogin(error) {
                    return .failure(PlayFailure(reason: .needsLogin,
                                                lineIndex: lineIndex,
                                                lineName: lineName,
                                                detail: error.localizedDescription))
                }
                if case NodeError.http(let code, _, _) = error, code == 403 {
                    return .failure(PlayFailure(reason: .forbidden,
                                                lineIndex: lineIndex,
                                                lineName: lineName,
                                                detail: "HTTP 403"))
                }
                return .failure(PlayFailure(reason: .network,
                                            lineIndex: lineIndex,
                                            lineName: lineName,
                                            detail: error.localizedDescription))
            }
        }

        if Task.isCancelled { return .cancelled }

        let result = await PlayResolver.shared.resolve(raw)
        if Task.isCancelled { return .cancelled }

        guard let url = URL(string: result.url), url.scheme != nil else {
            return .failure(PlayFailure(reason: .invalidURL,
                                        lineIndex: lineIndex,
                                        lineName: lineName,
                                        detail: String(result.url.prefix(80))))
        }
        return .success(url: url, headers: headers)
    }

    /// 15s 竞速：解析子任务与超时子任务赛跑，先返回的非 nil 结果胜出。
    private func resolveLine(_ lineIndex: Int,
                             episode: PlayEpisode,
                             lineName: String,
                             ctx: PlayContext) async -> LineOutcome {
        // 只把 Sendable 值类型捕获进子任务闭包，避免 @Sendable 闭包捕获页面状态。
        let timeoutNs = UInt64(Self.lineResolveTimeout * 1_000_000_000)
        let timeoutText = "超过 \(Int(Self.lineResolveTimeout)) 秒"
        return await withTaskGroup(of: LineOutcome?.self) { group in
            defer { group.cancelAll() }

            group.addTask {
                let outcome = await tryLine(lineIndex, episode: episode,
                                            lineName: lineName, ctx: ctx)
                return Task.isCancelled ? LineOutcome.cancelled : outcome
            }

            group.addTask {
                try? await Task.sleep(nanoseconds: timeoutNs)
                guard !Task.isCancelled else { return nil }
                return LineOutcome.failure(PlayFailure(
                    reason: .timeout,
                    lineIndex: lineIndex,
                    lineName: lineName,
                    detail: timeoutText
                ))
            }

            while let outcome = await group.next() {
                if let outcome { return outcome }
            }
            return .cancelled
        }
    }

    /// 全部线路失败的统一收尾：只弹一次 alert，并释放解析中状态与任务引用。
    @MainActor
    private func finishAllLinesFailed(serial: UInt64,
                                      totalLines: Int,
                                      skipped: Int,
                                      failures: [PlayFailure]) {
        guard serial == playSerial, !Task.isCancelled else {
            AppLogger.shared.log(.info, "自动换线路丢弃过期请求（收尾）",
                                 screen: "猫源详情", operation: "play")
            return
        }
        isResolvingPlay = false
        resolveHint = nil
        playTask = nil
        playingEpisodeKey = nil
        let lines = failures.map { Self.failureText($0) }.joined(separator: "\n")
        alertMessage = "已尝试全部\(totalLines)条线路，仍无法播放（已跳过\(skipped)条）：\n"
            + lines
            + "\n\n建议前往「设置 → 源配置中心」检查登录状态、防盗链 Referer 与线路配置后重试。"
    }

    /// 一次性 present：校验放在真正弹出的那一刻，覆盖首播 0.45s 延迟期间退出的场景。
    @MainActor
    private func presentIfCurrent(session: PlaybackSession,
                                  url: URL,
                                  headers: [String: String],
                                  serial: UInt64,
                                  isInitial: Bool) {
        let title = session.title
        let presentBody = {
            // isResolvingPlay 为 false 表示本页已消失或已有新请求接管，两者都不得再 present。
            guard serial == self.playSerial, self.isResolvingPlay, !Task.isCancelled else {
                AppLogger.shared.log(.info, "丢弃过期播放：\(title)（present 前）",
                                     screen: "猫源详情", operation: "present")
                return
            }
            self.isResolvingPlay = false
            self.resolveHint = nil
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
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: presentBody)
        } else {
            presentBody()
        }
    }

    /// 失败原因归一化文案：每条线路一行，含线路序号 + 线路名 + 具体原因。
    private static func failureText(_ f: PlayFailure) -> String {
        let tag = "线路\(f.lineIndex + 1)「\(f.lineName)」"
        let detail = (f.detail ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = detail.isEmpty ? "" : "（\(String(detail.prefix(120)))）"
        switch f.reason {
        case .timeout:
            return "\(tag)：解析超时（超过 \(Int(lineResolveTimeout)) 秒），已跳过。"
        case .needsLogin:
            return "\(tag)：需要先登录网盘 / 站点账号" + suffix + "，已跳过。"
        case .emptyAddress:
            return "\(tag)：没有解析出播放地址（可能是网盘资源）" + suffix + "，已跳过。"
        case .forbidden:
            return "\(tag)：播放地址拒绝访问（403），请检查 Referer / Cookie" + suffix + "，已跳过。"
        case .invalidURL:
            return "\(tag)：播放地址无效" + suffix + "，已跳过。"
        case .nonNodeSource:
            return "\(tag)：当前源不是可播放的猫源站点" + suffix + "，已跳过。"
        case .network:
            return "\(tag)：网络或接口请求失败" + suffix + "，已跳过。"
        }
    }

    /// need-login 关键词匹配：统一小写后比较，兼容中英文错误文案。
    private static func isNeedsLogin(_ error: Error) -> Bool {
        let text = error.localizedDescription.lowercased()
        return loginKeywords.contains { keyword in
            text.contains(keyword.lowercased())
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
                // 剧集数据到位后再算续播：URL/集名匹配依赖 groups，过早计算必然落空。
                refreshResumeState(history: library.history)
            }
        } catch {
            await MainActor.run {
                isLoading = false
                if detail == nil { errorMessage = error.localizedDescription }
            }
        }
    }
}

// MARK: - 续播集（详情页主按钮 / 选集高亮）

/// 从观看历史匹配到的续播集：所在线路 + 1-based 序号 + 剧集本体。
private struct ResumeMatch: Equatable {
    let line: Int
    let index: Int
    let episode: PlayEpisode
}

// MARK: - 自动换线路的内部类型（纯值类型，可安全跨 Task 边界传递）

private enum LineOutcome: Sendable {
    case success(url: URL, headers: [String: String])
    case failure(PlayFailure)
    case cancelled
}

private struct PlayFailure: Sendable {
    enum Reason: String, Sendable {
        case timeout
        case needsLogin
        case emptyAddress
        case forbidden
        case invalidURL
        case nonNodeSource
        case network
    }

    let reason: Reason
    let lineIndex: Int
    let lineName: String
    let detail: String?
}

private struct PlayContext: Sendable {
    let site: NodeCatClient.Site?
    let isNode: Bool
    let title: String
    let typeName: String?
    let image: String
    let episodeName: String
    let vodId: String
    let sourceKey: String
    let isInitial: Bool
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
