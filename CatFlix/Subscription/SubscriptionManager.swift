import Foundation
import Combine
import CryptoKit

// MARK: - 订阅状态数据

enum VerifyStatus: String, Codable {
    case none
    case verifying
    case success
    case failed
}

enum SourceMode: String, Codable {
    case builtin
    case subscription
}

struct SubscriptionState: Codable {
    var address: String = ""
    var lastUpdate: Date? = nil
    var status: VerifyStatus = .none
    var expectedMD5: String = ""
    var actualMD5: String = ""
    var mode: SourceMode = .builtin
    var errorMessage: String = ""
    /// 兼容旧版本持久化的字段：热重载是默认路径，新流程恒为 false。
    /// UI 保留该分支仅为兼容历史状态，不再产生新的提示。
    var needsRestart: Bool = false
    /// 用户可见的换源结果说明（部署成功但站点列表拉取失败等场景）。
    var userMessage: String = ""

    enum CodingKeys: String, CodingKey {
        case address, lastUpdate, status, expectedMD5, actualMD5, mode, errorMessage
        case needsRestart, userMessage
    }

    init() {}

    /// 自定义解码：新增字段用 decodeIfPresent + 默认值，兼容旧版本持久化的 SubscriptionState。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        address = (try? c.decode(String.self, forKey: .address)) ?? ""
        lastUpdate = try? c.decode(Date.self, forKey: .lastUpdate)
        status = (try? c.decode(VerifyStatus.self, forKey: .status)) ?? .none
        expectedMD5 = (try? c.decode(String.self, forKey: .expectedMD5)) ?? ""
        actualMD5 = (try? c.decode(String.self, forKey: .actualMD5)) ?? ""
        mode = (try? c.decode(SourceMode.self, forKey: .mode)) ?? .builtin
        errorMessage = (try? c.decode(String.self, forKey: .errorMessage)) ?? ""
        needsRestart = (try? c.decode(Bool.self, forKey: .needsRestart)) ?? false
        userMessage = (try? c.decode(String.self, forKey: .userMessage)) ?? ""
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(address, forKey: .address)
        try c.encode(lastUpdate, forKey: .lastUpdate)
        try c.encode(status, forKey: .status)
        try c.encode(expectedMD5, forKey: .expectedMD5)
        try c.encode(actualMD5, forKey: .actualMD5)
        try c.encode(mode, forKey: .mode)
        try c.encode(errorMessage, forKey: .errorMessage)
        try c.encode(needsRestart, forKey: .needsRestart)
        try c.encode(userMessage, forKey: .userMessage)
    }
}

/// 一条可持久化的订阅记录（名称 + 地址）。
/// 引擎是单脚本实例：列表只负责管理与快速切换，任何时刻只有 state.address 那一条处于部署状态。
struct SubscriptionEntry: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var name: String = ""
    var address: String = ""

    enum CodingKeys: String, CodingKey {
        case id, name, address
    }

    init(id: UUID = UUID(), name: String = "", address: String = "") {
        self.id = id
        self.name = name
        self.address = address
    }

    /// 自定义解码：旧数据缺字段时逐字段兜底，避免整条记录丢失。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        address = (try? c.decode(String.self, forKey: .address)) ?? ""
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(address, forKey: .address)
    }

    /// 列表展示名：用户名称优先，为空时从 URL 派生。
    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? Self.derivedName(from: address) : trimmed
    }

    /// 从地址派生可读名称：优先取路径末段（去掉 .md5 / .js），否则用 host。
    static func derivedName(from address: String) -> String {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let host = url.host, !host.isEmpty else {
            return trimmed.isEmpty ? "未命名订阅" : trimmed
        }
        var last = url.lastPathComponent
        if last.lowercased().hasSuffix(".md5") { last = String(last.dropLast(4)) }
        if last.lowercased().hasSuffix(".js") { last = String(last.dropLast(3)) }
        return last.isEmpty ? host : last
    }
}

/// 订阅地址分类结果。
struct SubscriptionDescriptor {
    enum Kind {
        case md5       // *.md5 直链：需下载校验值 + 同目录 index.js
        case js        // index.js 直链：下载后尝试同路径 .md5
        case json      // JSON 订阅：复用 SourceManager.parseSources
    }
    let kind: Kind
    let md5URL: URL?
    let jsURL: URL?
    let jsonURL: URL?
}

enum SubscriptionError: LocalizedError {
    case invalidAddress
    case downloadFailed(String)
    case md5Missing
    case md5Mismatch(expected: String, actual: String)
    /// v61 起不再抛出：并发提交改为合并 / 排队（见 claimReloadSlot），保留仅为兼容旧引用。
    case reloadBusy

    var errorDescription: String? {
        switch self {
        case .invalidAddress:
            return "订阅地址无效。请填写完整的 http(s) 链接。"
        case .downloadFailed(let detail):
            return "下载失败：\(detail)。请检查网络或地址是否失效。"
        case .md5Missing:
            return "未找到校验文件，已按未校验模式部署。若播放异常请换用 .md5 完整地址。"
        case .md5Mismatch(let expected, let actual):
            return "校验未通过（期望 \(expected)，实际 \(actual)）。订阅源未变更，可稍后重试。"
        case .reloadBusy:
            return "上一次换源仍在进行中，请稍后再试。"
        }
    }
}

/// 完整订阅地址管理：三格式兼容 + MD5 校验 + 部署 + 状态持久化（PRD S01/S02）。
/// 用户要求：不内置猫源，订阅脚本是唯一猫源；脚本部署成功后拉 /config 生成 node:// 源。
final class SubscriptionManager: ObservableObject {

    static let shared = SubscriptionManager()

    /// 订阅页输入框预填的默认值（仅 UI 预填，绝不自动下载；必须用户点「刷新订阅」才触发）。
    static let defaultSubscriptionAddress = "https://9280.kstore.vip/cat/index.js.md5"

    @Published var state: SubscriptionState
    /// 多条订阅记录（名称 + 地址），独立持久化，不参与单地址部署链路。
    @Published var entries: [SubscriptionEntry] = []

    private let stateKey = "catflix_subscription_state"
    private let modeKey = "catflix_source_mode"
    private let entriesKey = "catflix_subscription_entries"

    /// 启动期 / 搜索期补偿拉 /config 的并发合并任务，避免重复拉源、重复重启引擎。
    private var sourcesReadyTask: Task<Void, Never>?

    /// v61-③ 换源串行门：相同地址合并、不同地址 latest-wins，取代旧的 reloadBusy 直接拒绝。
    /// 仍只做同步置位/复位，绝不跨 await 持有 NSLock（原子性不变，只是不再"连点全失败"）。
    private let reloadGate = NSLock()
    private var reloadInFlight = false
    /// 在途 worker 结束后待执行的地址；后来者覆盖前者 = 用户最后一次意图优先。
    private var pendingReloadAddress: String? = nil

    /// v61-③ 准入：true = 本调用成为 worker；false = 已合并进队列，静默返回不报错。
    private func claimReloadSlot(address: String) -> Bool {
        reloadGate.lock()
        defer { reloadGate.unlock() }
        switch SourceSwapGuard.admitReload(inFlight: reloadInFlight) {
        case .execute:
            reloadInFlight = true
            return true
        case .coalesce:
            // 相同地址去重、不同地址覆盖，统一交给在途 worker 收尾后调度。
            pendingReloadAddress = address
            return false
        }
    }

    /// v61-③ 收尾：取出待办并调度；队列为空或与刚完成地址相同则释放门。
    private func drainReloadSlot(completedAddress: String) {
        reloadGate.lock()
        let next = SourceSwapGuard.nextQueuedAddress(pending: pendingReloadAddress,
                                                     completed: completedAddress)
        pendingReloadAddress = nil
        if next == nil {
            reloadInFlight = false
            reloadGate.unlock()
            return
        }
        // 保持 reloadInFlight = true，另起串行 Task 执行最新意图（同一时刻只有一个 reload）。
        reloadGate.unlock()
        let queued = next!
        Task { [weak self] in
            guard let self = self else { return }
            await self.runQueuedReload(address: queued)
        }
    }

    /// v61-③ 在途 worker 收尾后执行最新排队地址（仍在同一个串行门内）。
    @MainActor
    private func runQueuedReload(address: String) async {
        defer { drainReloadSlot(completedAddress: address) }
        guard let descriptor = Self.classify(address: address),
              descriptor.kind != .json else { return }
        do {
            switch descriptor.kind {
            case .md5:
                try await performScriptSwap(md5URL: descriptor.md5URL, jsURL: descriptor.jsURL,
                                            requireMD5: true, address: address)
            case .js:
                try await performScriptSwap(md5URL: descriptor.md5URL, jsURL: descriptor.jsURL,
                                            requireMD5: false, address: address)
            case .json:
                break
            }
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            updateState { s in
                s.status = .failed
                s.errorMessage = message
                s.needsRestart = false
            }
            log("排队换源失败：\(message)", level: .error)
        }
    }

    private init() {
        if let data = UserDefaults.standard.data(forKey: stateKey),
           let decoded = try? JSONDecoder().decode(SubscriptionState.self, from: data) {
            state = decoded
        } else {
            state = SubscriptionState()
        }

        // 必须在 loadEntries() 之前取原始 data 判断 key 是否存在：
        // 只有 entries key 从未写入过（真老用户）才把 state.address 迁成一条历史记录。
        // key 已存在但值为空数组 = 用户主动删空，绝不迁移，否则删除记录会在重启后"复活"。
        let hasStoredEntries = UserDefaults.standard.data(forKey: entriesKey) != nil
        loadEntries()
        // 覆盖安装迁移：老版本只有单地址（state.address），自动生成一条历史记录，
        // 保证升级后历史不丢；state.address 本身及其驱动的部署链路保持不变。
        if !hasStoredEntries && entries.isEmpty {
            let savedAddress = state.address.trimmingCharacters(in: .whitespacesAndNewlines)
            if !savedAddress.isEmpty {
                entries = [SubscriptionEntry(name: "我的订阅", address: savedAddress)]
                persistEntries()
            }
        }
    }

    /// 当前源模式（NodeRunner.deployRuntime 读取，避免循环依赖）。
    var currentSourceMode: SourceMode {
        let raw = UserDefaults.standard.string(forKey: modeKey) ?? ""
        return SourceMode(rawValue: raw) ?? state.mode
    }

    /// 供设置页 / 换源逻辑查询引擎当前状态（线程安全访问器）。
    var engineState: NodeRunnerState { NodeRunner.shared.engineState }

    // MARK: - 分类

    /// 根据地址形态分类：.md5 直链 / index.js 直链 / JSON 订阅。
    static func classify(address: String) -> SubscriptionDescriptor? {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else { return nil }

        let lowered = trimmed.lowercased()
        if lowered.hasSuffix(".md5") {
            let jsString = String(trimmed.dropLast(4)) // 去掉 .md5
            return SubscriptionDescriptor(kind: .md5,
                                          md5URL: URL(string: trimmed),
                                          jsURL: URL(string: jsString),
                                          jsonURL: nil)
        }
        if lowered.hasSuffix(".js") {
            return SubscriptionDescriptor(kind: .js,
                                          md5URL: URL(string: trimmed + ".md5"),
                                          jsURL: url,
                                          jsonURL: nil)
        }
        // 其余按 JSON 订阅处理（可能无扩展名 / .json 订阅地址）。
        return SubscriptionDescriptor(kind: .json, md5URL: nil, jsURL: nil, jsonURL: url)
    }

    // MARK: - 多订阅列表管理（不触碰单地址部署流水线）

    /// 新增一条订阅；同地址已存在时不重复添加（名称非空则更新名称）。
    /// - Returns: 地址合法且已落入列表返回 true；地址为空或非法返回 false。
    @MainActor
    @discardableResult
    func addEntry(name: String, address: String) -> Bool {
        let trimmedAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAddress.isEmpty, Self.classify(address: trimmedAddress) != nil else { return false }

        let key = trimmedAddress.lowercased()
        if let index = entries.firstIndex(where: { $0.address.lowercased() == key }) {
            if !trimmedName.isEmpty, entries[index].name != trimmedName {
                entries[index].name = trimmedName
                persistEntries()
            }
            return true
        }
        entries.append(SubscriptionEntry(name: trimmedName, address: trimmedAddress))
        persistEntries()
        return true
    }

    /// 删除一条历史记录。若删除的是当前激活地址，不动 state.address / 引擎 / 源列表，
    /// 当前部署的订阅继续可用，仅从历史中移除。
    @MainActor
    func removeEntry(id: UUID) {
        guard entries.contains(where: { $0.id == id }) else { return }
        entries.removeAll { $0.id == id }
        persistEntries()
    }

    /// 重命名一条历史记录（空名回退为从地址派生的名称，保持 displayName 逻辑）。
    /// 只改列表里的 name，不触碰 state.address / 部署链路 / 源列表 / 引擎。
    @MainActor
    func renameEntry(id: UUID, to name: String) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty
            ? SubscriptionEntry.derivedName(from: entries[index].address)
            : trimmed
        guard entries[index].name != finalName else { return }
        entries[index].name = finalName
        persistEntries()
    }

    /// 从 UserDefaults 恢复列表：过滤空地址、按地址去重（大小写不敏感），保持原有顺序。
    private func loadEntries() {
        guard let data = UserDefaults.standard.data(forKey: entriesKey),
              let decoded = try? JSONDecoder().decode([SubscriptionEntry].self, from: data) else { return }
        var seen = Set<String>()
        var normalized: [SubscriptionEntry] = []
        for item in decoded {
            let address = item.address.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !address.isEmpty else { continue }
            guard seen.insert(address.lowercased()).inserted else { continue }
            var entry = item
            entry.address = address
            normalized.append(entry)
        }
        entries = normalized
    }

    private func persistEntries() {
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: entriesKey)
        }
    }

    // MARK: - 刷新

    /// 下载 → 校验 → 部署。任何失败都保留已部署源，写入中文错误。
    @MainActor
    func refresh(address: String) async {
        log("收到订阅提交：地址=\(address)", level: .info)
        guard let descriptor = Self.classify(address: address) else {
            updateState { s in
                s.address = address
                s.status = .failed
                s.errorMessage = SubscriptionError.invalidAddress.errorDescription ?? ""
            }
            log("订阅地址无效：\(address)", level: .warn)
            return
        }

        state.address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        state.status = .verifying
        state.errorMessage = ""
        state.userMessage = ""
        state.needsRestart = false
        persist()
        log("[订阅提交] 开始刷新订阅：\(descriptor.kind)", level: .info)

        do {
            switch descriptor.kind {
            case .json:
                try await refreshJSON(url: descriptor.jsonURL!)
            case .md5:
                try await refreshScript(md5URL: descriptor.md5URL, jsURL: descriptor.jsURL, requireMD5: true)
            case .js:
                try await refreshScript(md5URL: descriptor.md5URL, jsURL: descriptor.jsURL, requireMD5: false)
            }
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            updateState { s in
                s.status = .failed
                s.errorMessage = message
            }
            log("订阅刷新失败：\(message)", level: .error)
        }
    }

    /// JSON 订阅：整体替换为解析出的源列表，标记为订阅模式（不部署脚本）。
    private func refreshJSON(url: URL) async throws {
        let (data, response) = try await Net.session.data(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw SubscriptionError.downloadFailed("服务器返回异常状态")
        }
        let text = String(data: data, encoding: .utf8) ?? ""
        let sources = try SourceManager.parseSources(from: text)
        guard !sources.isEmpty else { throw SubscriptionError.invalidAddress }
        await MainActor.run {
            SourceManager.shared.replaceAllSources(sources)
        }
        updateState { s in
            s.status = .success
            s.mode = .subscription
            s.lastUpdate = Date()
            s.errorMessage = ""
            s.expectedMD5 = ""
            s.actualMD5 = ""
            s.needsRestart = false
            s.userMessage = "订阅源已导入，共 \(sources.count) 个"
        }
        log("JSON 订阅导入成功，共 \(sources.count) 个源", level: .info)
    }

    /// 失败统一话术：绝不暗示"已修好"，也不诱导用户点「清除订阅」。
    private static let loadFailedMessage = "新源加载失败，已保持当前源不变；可重新提交或稍后再试"

    /// 脚本订阅（.md5 / index.js）：下载 → 校验 → 暂存 → 心跳分叉 → 成功确认后才提交。
    ///
    /// 【锁定不变量 · 所有失败分支禁止破坏】
    /// ① 主 index.js 永远是上一版 confirmed-good；失败只允许 discardStagedScript()。
    /// ② commitScript() 全工程仅两处成功路径：热重载 ok:true 之后、进程真死的冷启动。
    /// ③ 失败绝不写 mode / engineState，也绝不把清单清空；v61 起允许用引擎实际
    ///    /config 站点「对齐」清单（只重建、0 站点保留旧清单），以修复清单与脚本不同源。
    /// ④ isControlAlive() 是选分支唯一事实源，engineState（failed/starting/ready）不参与。
    /// v61-③ 脚本换源入口：并发合并 / 排队后才进入真正的部署流水线，不再抛 reloadBusy。
    private func refreshScript(md5URL: URL?, jsURL: URL?, requireMD5: Bool) async throws {
        let requestedAddress = state.address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard claimReloadSlot(address: requestedAddress) else {
            // 不再报"上一次换源仍在进行中"：被合并的请求由在途 worker 统一兑现。
            log("[订阅提交] 换源进行中，本次请求已合并（latest-wins）：\(requestedAddress)", level: .info)
            return
        }
        defer { drainReloadSlot(completedAddress: requestedAddress) }
        try await performScriptSwap(md5URL: md5URL, jsURL: jsURL,
                                    requireMD5: requireMD5, address: requestedAddress)
    }

    /// v61-① 真正的脚本部署流水线。address 由入口捕获为局部常量，
    /// 避免并发提交覆盖 state.address 后让在途 worker 读到别人的地址（串味）。
    @MainActor
    private func performScriptSwap(md5URL: URL?, jsURL: URL?,
                                   requireMD5: Bool, address: String) async throws {
        guard let jsURL = jsURL else { throw SubscriptionError.invalidAddress }
        // 缓存 key 用入口捕获的地址（小写），不再读 state.address。
        let cache = SubscriptionScriptCache.shared

        // 1) 期望 MD5（.md5 直链必须；index.js 直链尝试同路径 .md5）
        var expected: String? = nil
        if let murl = md5URL {
            log("[订阅提交] 正在下载 .md5 校验文件", level: .info)
            do {
                let (mdata, mresp) = try await Net.session.data(from: murl)
                if let mh = mresp as? HTTPURLResponse, (200..<300).contains(mh.statusCode),
                   let raw = String(data: mdata, encoding: .utf8) {
                    let hex = Self.firstMD5Hex(in: raw)
                    if hex != nil { expected = hex }
                }
            } catch {
                // .md5 下载失败：交给下面的本地缓存兜底，暂不抛错。
            }
        }
        // md5Missing 兜底：.md5 下载失败 / 内容无校验值时，查该地址缓存索引里已知 MD5，
        // 并要求本地缓存文件自证（文件实际 MD5 == 已知 MD5）。仅当缓存也没有才抛 md5Missing。
        // 只对 requireMD5 生效；index.js 直链保持原有"无校验下载"语义。
        if expected == nil && requireMD5 {
            if let known = cache.knownMD5(for: address),
               cache.validatedData(forMD5: known) != nil {
                expected = known
                log("[订阅提交] .md5 下载失败，改用本地缓存校验值：\(known)", level: .warn)
            }
        }
        if requireMD5 && expected == nil {
            throw SubscriptionError.md5Missing
        }
        log("[订阅提交] 期望 MD5=\(expected ?? "未取得")", level: .info)

        // 2) 缓存命中判定：索引值 == expected 且缓存文件实际 MD5 == expected → 秒切，跳过 11MB 下载。
        var scriptData: Data? = nil
        if let expected = expected, let cached = cache.cachedData(for: address, expectedMD5: expected) {
            scriptData = cached
            log("[订阅提交] 缓存命中，跳过下载（秒切）", level: .info)
        }

        // 2b) 缓存未命中 → 原网络下载（约 6.6MB，耗时数秒属正常）
        if scriptData == nil {
            log("[订阅提交] 开始下载配置（约 6.6MB），请稍候", level: .info)
            let (downloaded, response) = try await Net.session.data(from: jsURL)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw SubscriptionError.downloadFailed("脚本下载返回异常状态")
            }
            guard !downloaded.isEmpty else { throw SubscriptionError.downloadFailed("脚本内容为空") }
            log("[订阅提交] 配置下载完成：\(downloaded.count) bytes", level: .info)
            scriptData = downloaded
        }
        guard let data = scriptData else { throw SubscriptionError.downloadFailed("脚本内容为空") }

        // 3) 校验（缓存命中同样保留，成本极低）
        let actual = Self.md5Hex(data)
        if let expected = expected {
            guard expected.lowercased() == actual.lowercased() else {
                throw SubscriptionError.md5Mismatch(expected: expected, actual: actual)
            }
        }
        log("[订阅提交] MD5 校验通过：\(actual)", level: .info)

        // 3b) 只写成功路径：下载/命中且校验通过后才落缓存；任何失败分支都不写、不删已有缓存。
        cache.store(data: data, md5: actual, for: address)

        let previousMD5 = state.actualMD5

        // 4) 只写暂存脚本 pkg/index.next.js；主 index.js 保持不变作为回滚基准。
        do {
            try NodeRunner.shared.stageScript(data)
        } catch {
            throw SubscriptionError.downloadFailed("写入本地脚本失败：\(error.localizedDescription)")
        }
        let staged = NodeRunner.shared.stagedScriptPath()

        // 5) 唯一分叉：控制端点心跳 = 进程级真相。engineState 哪怕 failed/starting 也一律热重载。
        let controlAlive = await NodeRunner.shared.isControlAlive()
        let path = SourceSwapGuard.chooseReloadPath(controlAlive: controlAlive)
        log("[订阅提交] 分叉依据 isControlAlive=\(controlAlive) → \(path.rawValue)（engineState 不参与）", level: .info)
        if path == .hotReload {
            try await hotSwap(staged: staged, expected: expected, actual: actual, previousMD5: previousMD5)
        } else {
            try await coldSwap(staged: staged, expected: expected, actual: actual)
        }
    }

    /// 失败分支唯一收口：只改状态文案，绝不删主脚本 / 清源列表 / 改 mode / 碰引擎状态。
    private func markLoadFailed(expected: String?, deployedMD5: String,
                                detail: String?, message: String) {
        updateState { s in
            s.status = .failed
            s.expectedMD5 = expected ?? ""
            s.actualMD5 = deployedMD5
            s.needsRestart = false
            s.userMessage = message
            if let detail = detail, !detail.isEmpty {
                s.errorMessage = detail
            } else {
                s.errorMessage = message
            }
        }
        log("[订阅提交] \(message)；详情=\(detail ?? "无")", level: .error)
    }

    /// 进程活着：唯一路径 = 热重载。无论 engineState 是 failed / starting / ready。
    ///
    /// v61-① 根因修复：废弃旧 suspiciousUnchanged 回滚（仅凭"站点 key 集合相同 + MD5 相同"
    /// 就判定未生效，且回滚分支只改文案、不重建清单 → 清单停留在旧源、引擎跑新源 → 404）。
    /// 新不变量：以「引擎实际 /config 站点」为清单唯一真相源——reload ok 且站点非空即成功，
    /// 无条件重建清单；失败分支也尝试对齐（Safe Mode 空站点保留旧清单），杜绝两条路径分叉。
    private func hotSwap(staged: String, expected: String?, actual: String,
                         previousMD5: String) async throws {
        // v61-①② 当前部署脚本 MD5 以磁盘主 index.js 为准，内存记录值仅作兜底。
        let deployedMD5 = NodeRunner.shared.deployedScriptMD5() ?? previousMD5

        let result = await NodeRunner.shared.reload(
            scriptPath: staged,
            generation: NodeRunner.shared.reloadGeneration
        )
        guard result.ok else {
            NodeRunner.shared.discardStagedScript()
            // v62：换源失败时回滚由宿主完成——用旧脚本「新起一个 Worker」（不是进程内
            // require 假重载），新 Worker 天然加载的是旧源。alignSourcesWithEngine 再拉
            // 一次 /config，天然对齐到回滚后 Worker 的站点；0 站点（Safe Mode）则保留旧清单。
            await alignSourcesWithEngine()
            let detail = result.state == "safe_mode"
                ? "\(result.error ?? Self.loadFailedMessage)（引擎进入安全模式：主脚本与源列表均未变）"
                : (result.state == "rolled_back"
                    ? "\(result.error ?? Self.loadFailedMessage)（已用旧脚本新起 Worker 回滚）"
                    : result.error)
            markLoadFailed(expected: expected, deployedMD5: deployedMD5,
                           detail: detail, message: Self.loadFailedMessage)
            return
        }

        // 二次确认：reload 报 ok 后仍要求 /config 返回站点；Safe Mode 空站点不得清空列表。
        let newSites: [NodeCatClient.Site]
        do {
            newSites = try await NodeCatClient.shared.fetchAllSites()
        } catch {
            NodeRunner.shared.discardStagedScript()
            await alignSourcesWithEngine()
            markLoadFailed(expected: expected, deployedMD5: deployedMD5,
                           detail: "/config 拉取失败：\(error.localizedDescription)",
                           message: Self.loadFailedMessage)
            return
        }
        guard SourceSwapGuard.mayReplaceSources(reloadOK: result.ok,
                                                siteCount: newSites.count) else {
            NodeRunner.shared.discardStagedScript()
            markLoadFailed(expected: expected, deployedMD5: deployedMD5,
                           detail: "/config 返回 0 个站点（疑似 Safe Mode）",
                           message: Self.loadFailedMessage)
            return
        }

        // ✅ 成功路径 #1（全工程仅两处之一）：确认后才覆盖主 index.js。
        do {
            try NodeRunner.shared.commitScript()
        } catch {
            NodeRunner.shared.discardStagedScript()
            await alignSourcesWithEngine()
            markLoadFailed(expected: expected, deployedMD5: deployedMD5,
                           detail: "提交新脚本失败：\(error.localizedDescription)",
                           message: Self.loadFailedMessage)
            return
        }

        // v61-① 成功路径也统一收口：清单 = 引擎实际 /config 站点（与失败分支同一收口）。
        await alignSourcesWithEngine(sites: newSites)
        let nodeSources = Self.nodeSources(from: newSites)
        UserDefaults.standard.set(SourceMode.subscription.rawValue, forKey: modeKey)
        // v61-② 幂等：目标脚本 MD5 == 旧部署脚本 MD5 → "已是当前源" no-op 成功，
        // 不再误报"该源未能热切换"；站点集合恰好相同的两个不同源也不再被误判回滚。
        let isNoop = SourceSwapGuard.isNoopSwitch(targetMD5: actual, deployedMD5: deployedMD5)
        updateState { s in
            s.status = .success
            s.mode = .subscription
            s.lastUpdate = Date()
            s.expectedMD5 = expected ?? ""
            s.actualMD5 = actual
            s.errorMessage = ""
            s.needsRestart = false
            s.userMessage = SourceSwapGuard.swapSuccessMessage(isNoop: isNoop,
                                                              siteCount: nodeSources.count)
        }
        // v62：runID 每次换源必变，是「确实新起了一个 Worker」的取证凭据。
        log("[订阅提交] 换源成功：generation=\(result.generation)，workerTag=\(result.instanceTag)，站点 \(nodeSources.count) 个，幂等=\(isNoop)", level: .info)
    }

    /// v61-① 单一真相源收口：用引擎实际 /config 站点重建 SourceManager 清单。
    /// 任何换源分支（成功 / reload 失败 / 提交失败）结束后都调用，保证清单与引擎当前脚本同源。
    /// - Parameter sites: 已拉取的站点；nil 时现场 GET /config（不触发 ensureStarted）。
    /// - Returns: 是否真的替换了清单；0 站点（Safe Mode）或拉取失败时保留现有源并返回 false。
    @MainActor
    private func alignSourcesWithEngine(sites: [NodeCatClient.Site]? = nil) async -> Bool {
        let resolved: [NodeCatClient.Site]
        if let sites = sites {
            resolved = sites
        } else {
            do {
                // 用 fetchAllSitesIfReady：绝不调 ensureStarted，避免误入 performStart →
                // reload(主 index.js) 交叉覆盖待换脚本（v60 已验证的关键不变量）。
                resolved = try await NodeCatClient.shared.fetchAllSitesIfReady()
            } catch {
                log("[清单对齐] /config 拉取失败，保留现有源：\(error.localizedDescription)", level: .warn)
                return false
            }
        }
        guard SourceSwapGuard.mayAlignSourcesFromEngine(siteCount: resolved.count) else {
            log("[清单对齐] /config 返回 0 个站点（Safe Mode），保留现有源", level: .warn)
            return false
        }
        let nodeSources = Self.nodeSources(from: resolved)
        SourceManager.shared.replaceAllSources(nodeSources)
        SourceManager.shared.setActive(Self.firstActivatableKey(nodeSources))
        // v58 保留：换源后旧源失败 / 空结果冷却立即失效，新源首轮搜索全量参与。
        MatchCollector.resetSearchCooldown()
        return true
    }

    /// 进程真死：冷启动路径。commit 只在确认心跳不可达之后发生（成功路径 #2）。
    private func coldSwap(staged: String, expected: String?, actual: String) async throws {
        // 先置 mode，确保 deployRuntime() 不会用 bundle 覆盖刚提交的订阅脚本。
        UserDefaults.standard.set(SourceMode.subscription.rawValue, forKey: modeKey)
        do {
            try NodeRunner.shared.commitScript()
        } catch {
            NodeRunner.shared.discardStagedScript()
            throw SubscriptionError.downloadFailed("写入本地脚本失败：\(error.localizedDescription)")
        }
        updateState { s in
            s.status = .success
            s.mode = .subscription
            s.lastUpdate = Date()
            s.expectedMD5 = expected ?? ""
            s.actualMD5 = actual
            s.errorMessage = ""
        }

        do {
            SourceManager.shared.purgeLegacyJSSources()
            // resetForSourceSwap 仅在已确认控制端点不可达的冷启动路径调用。
            await NodeRunner.shared.resetForSourceSwap()
            let started = await NodeRunner.shared.ensureStarted()
            guard started else {
                updateState { s in
                    s.status = .failed
                    s.needsRestart = false
                    s.userMessage = Self.loadFailedMessage
                    s.errorMessage = Self.loadFailedMessage
                }
                log("冷启动引擎未就绪，已保留当前源列表", level: .error)
                return
            }

            let sites = try await NodeCatClient.shared.fetchAllSites()
            guard SourceSwapGuard.mayReplaceSources(reloadOK: true, siteCount: sites.count) else {
                updateState { s in
                    s.needsRestart = false
                    s.userMessage = "新源已加载但未返回站点，已保留现有站点；可稍后再试"
                }
                log("冷启动 /config 返回 0 个站点，保留现有源列表", level: .warn)
                return
            }
            let nodeSources = Self.nodeSources(from: sites)
            await MainActor.run {
                SourceManager.shared.replaceAllSources(nodeSources)
                SourceManager.shared.setActive(Self.firstActivatableKey(nodeSources))
                // v58：冷启动换源成功后清空旧源冷却。
                MatchCollector.resetSearchCooldown()
            }
            updateState { s in
                s.needsRestart = false
                s.userMessage = "已切换到新源；\(nodeSources.count) 个站点"
            }
            log("[订阅提交] 冷启动换源完成：\(nodeSources.count) 个订阅站点", level: .info)
        } catch {
            updateState { s in
                s.needsRestart = false
                s.userMessage = Self.loadFailedMessage
                s.errorMessage = error.localizedDescription
            }
            log("订阅站点加载失败（主脚本保留）：\(error.localizedDescription)", level: .warn)
        }
    }

    /// /config 站点 → node:// 源。全量站点含 searchable=0 的配置站点。
    private static func nodeSources(from sites: [NodeCatClient.Site]) -> [MaoSource] {
        sites.map { site in
            MaoSource(key: "node_\(site.key)",
                      name: site.name,
                      api: "node://\(site.key)|\(site.api)",
                      searchable: Int(site.searchable ?? 1),
                      isPreset: false)
        }
    }

    /// 激活源必须跳过配置站点，否则首页播放异常。
    private static func firstActivatableKey(_ sources: [MaoSource]) -> String {
        sources.first(where: { !$0.isConfigSite })?.key ?? sources.first?.key ?? ""
    }

    /// 【删源唯一入口】清除订阅：无内置源可回退——清订阅标记、停引擎、清空源列表。
    /// 只由 SubscriptionView「清除订阅」按钮经二次确认后调用；
    /// 所有失败分支（reload 失败 / Safe Mode / MD5 不匹配）严禁调用本方法。
    func restoreBuiltin() {
        NodeRunner.shared.restoreBuiltinSource()
        UserDefaults.standard.set(SourceMode.builtin.rawValue, forKey: modeKey)
        Task { await NodeRunner.shared.resetForSourceSwap() }
        SourceManager.shared.replaceAllSources([])
        updateState { s in
            s.status = .none
            s.mode = .builtin
            s.address = ""
            s.expectedMD5 = ""
            s.actualMD5 = ""
            s.errorMessage = ""
            s.lastUpdate = nil
            s.needsRestart = false
            s.userMessage = ""
        }
        log("已清除订阅源并停止引擎（无内置源可回退），请重新配置订阅", level: .info)
    }

    func isBuiltin() -> Bool {
        // 覆盖安装 / 状态迁移兜底：用户填过订阅地址但 mode 仍是 builtin 时按订阅模式处理，
        // 避免 MatchCollector 的 builtin 守卫误杀搜索（此时脚本可能已在沙盒里正常运行）。
        if !state.address.isEmpty { return false }
        return currentSourceMode == .builtin
    }

    /// 启动补偿入口（首屏预热后 / 猫源搜索前调用）：订阅模式下确保 /config 站点与引擎同源。
    /// v63 根因修复：旧实现「已有 node:// 源直接 return」会漏掉冷启动场景——磁盘主脚本
    /// 已被订阅源（如 douer）覆盖，但持久化清单仍是上一个源（kstore），引擎与清单不同源 →
    /// 搜索用旧源 siteKey 打新源 19788 全部 404。改为：只要有订阅地址就强制用引擎 /config
    /// 重建清单；无订阅地址时沿用「仅无 node 源才补」的旧语义。0 站点（Safe Mode）仍保留旧源。
    /// 并发调用复用同一 Task；失败不清源、不崩溃。
    @MainActor
    func ensureSubscriptionSourcesReady() async {
        // v63：有订阅地址 ≠ 清单已同源，必须继续对齐；仅无地址的纯内置模式才用旧早退。
        if state.address.isEmpty {
            if SourceManager.shared.sources.contains(where: { $0.isNodeSource }) { return }
        }
        if let task = sourcesReadyTask {
            await task.value
            return
        }
        let task = Task {
            await self.performSourcesCompensation()
        }
        sourcesReadyTask = task
        await task.value
        sourcesReadyTask = nil
    }

    @MainActor
    private func performSourcesCompensation() async {
        // v63：只要引擎 ready 就无条件拉 /config 并对齐清单（单一真相源 = 引擎实际站点）。
        // 0 站点（Safe Mode）在下方守卫拦截，绝不清空用户现有源列表。
        do {
            // 引擎已 ready 时 ensureStarted 走 waitReady + instanceTag 校验，安全复用；
            // 引擎未起时会按需拉起，覆盖"预热失败、搜索时才启动"的场景。
            let started = await NodeRunner.shared.ensureStarted()
            guard started else {
                log("启动补偿：引擎未就绪，未拉 /config（脚本可能尚未部署）", level: .warn)
                return
            }
            let sites = try await NodeCatClient.shared.fetchAllSites()
            // Safe Mode 下 /config 返回 {"video":{"sites":[]}}：0 站点时绝不 replaceAllSources，
            // 否则会把用户旧源列表清空（架构 §1.5 Swift 配合项）。
            guard SourceSwapGuard.mayReplaceSources(reloadOK: true, siteCount: sites.count) else {
                // 区分"脚本没跑"（上面 started=false）与"脚本跑了但 /config 无站点"。
                log("启动补偿：脚本已运行但 /config 返回 0 个站点（保留现有源）", level: .warn)
                return
            }
            let nodeSources = Self.nodeSources(from: sites)
            let changed = nodeSources.map(\.key) != SourceManager.shared.sources.map(\.key)
            SourceManager.shared.replaceAllSources(nodeSources)
            SourceManager.shared.setActive(Self.firstActivatableKey(nodeSources))
            // v63：日志区分「同源幂等」与「冷启动纠偏」，便于 QA 取证不同源清单已重建。
            log(changed
                ? "启动补偿：冷启动纠偏，按引擎 /config 重建 \(nodeSources.count) 个订阅站点"
                : "启动补偿：清单已同源（\(nodeSources.count) 个站点），无需重建", level: .info)
        } catch {
            log("启动补偿：/config 拉取失败（保留现有源）：\(error.localizedDescription)", level: .warn)
        }
    }

    /// v57 搜索自愈专用：从当前引擎重新拉 /config 并重建站点清单。
    /// 仅当 sites 非空才替换，Safe Mode 空站点绝不覆盖用户现有源。
    /// - Returns: 实际注入的站点数；0 表示引擎仍无可用站点（路由未就绪 / Safe Mode）。
    @MainActor
    func refreshSitesFromEngine() async -> Int {
        do {
            let sites = try await NodeCatClient.shared.fetchAllSites()
            guard SourceSwapGuard.mayReplaceSources(reloadOK: true, siteCount: sites.count) else {
                log("搜索自愈：/config 仍返回 0 个站点（Safe Mode），保留现有源", level: .warn)
                return 0
            }
            let nodeSources = Self.nodeSources(from: sites)
            SourceManager.shared.replaceAllSources(nodeSources)
            SourceManager.shared.setActive(Self.firstActivatableKey(nodeSources))
            log("搜索自愈：从 /config 重建 \(nodeSources.count) 个站点", level: .info)
            return nodeSources.count
        } catch {
            log("搜索自愈：/config 拉取失败（保留现有源）：\(error.localizedDescription)", level: .warn)
            return 0
        }
    }

    // MARK: - 内部

    private func updateState(_ block: (inout SubscriptionState) -> Void) {
        var s = state
        block(&s)
        state = s
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(state) {
            UserDefaults.standard.set(data, forKey: stateKey)
        }
    }

    private static func md5Hex(_ data: Data) -> String {
        let digest = Insecure.MD5.hash(data: data)
        return digest.map { String(format: "%02hhx", $0) }.joined()
    }

    /// 从校验文件内容里提取第一段 32 位十六进制（容忍换行/空格/前后缀）。
    private static func firstMD5Hex(in text: String) -> String? {
        let pattern = "[0-9a-fA-F]{32}"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, options: [],
                                           range: NSRange(location: 0, length: (text as NSString).length)) else {
            return nil
        }
        return (text as NSString).substring(with: match.range)
    }

    private func log(_ message: String, level: LogLevel) {
        AppLogger.shared.log(level, message, screen: "设置", operation: "订阅")
    }
}
