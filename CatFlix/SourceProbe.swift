import Foundation

/// 就绪探针判据（与 engine-boot.js `probeSourceReady` 完全同语义）。
/// 唯一判据：statusCode==200 + 响应头 tag 匹配 + body 为合法 JSON（不强制非空）。
/// 抽成纯函数是为了让沙箱内的单测能覆盖 200+tag / 404 / 无 tag 三态，
/// 避免 Swift 与 JS 两套标准再次分叉（架构 §9 共享知识）。
struct SourceProbeVerdict {
    var ready: Bool
    var reason: String
}

enum SourceProbe {
    /// 所有订阅源必有的路由；/health 与 / 对订阅源均 404。
    static let path = "/config"
    /// 轮询间隔（毫秒），与 JS SOURCE_PROBE_INTERVAL_MS 一致。
    static let intervalMs = 200
    /// 总超时（毫秒），与 JS SOURCE_PROBE_TIMEOUT_MS 一致（QA Bug4：12s→10s）。
    static let timeoutMs = 10_000

    /// 纯判据：仅当期望 tag 为空（旧版 engine-boot 未注入）时 fail-open；
    /// 实际 tag 为空但期望非空 → tag_mismatch，与 JS probeSourceReady 完全对称。
    static func evaluate(statusCode: Int,
                         actualTag: String,
                         expectedTag: String,
                         isValidJSON: Bool) -> SourceProbeVerdict {
        guard statusCode == 200 else {
            return SourceProbeVerdict(ready: false, reason: "status=\(statusCode)")
        }
        guard isValidJSON else {
            return SourceProbeVerdict(ready: false, reason: "invalid_json")
        }
        if expectedTag.isEmpty {
            return SourceProbeVerdict(ready: true, reason: "tag_absent")
        }
        guard actualTag == expectedTag else {
            return SourceProbeVerdict(ready: false, reason: "tag_mismatch")
        }
        return SourceProbeVerdict(ready: true, reason: "tag_match")
    }

    /// /config body 只校验 JSON 合法，不强制非空（空站点源不应误判失败）。
    static func isValidJSON(_ data: Data) -> Bool {
        guard (try? JSONSerialization.jsonObject(with: data)) != nil else { return false }
        return true
    }
}

/// 换源路径决策护栏：把这些不变量收敛成可单测的纯函数，
/// 供 SubscriptionManager / SubscriptionView 在关键处真正调用（而非只写注释）。
enum SourceSwapGuard {
    /// 唯一事实源是控制端点心跳。engineState 故意不参与，
    /// 回归用例：state=.failed 但 controlAlive=true → 仍只走热重载。
    static func chooseReloadPath(controlAlive: Bool) -> SourceSwapPath {
        controlAlive ? .hotReload : .coldStart
    }

    /// Safe Mode 的空站点或失败响应绝不允许清空用户源列表。
    static func mayReplaceSources(reloadOK: Bool, siteCount: Int) -> Bool {
        reloadOK && siteCount > 0
    }

    /// 删源只能由「清除订阅」的二次确认触发，失败路径恒为 false。
    static func mayClearSubscription(userConfirmed: Bool) -> Bool {
        userConfirmed
    }

    // MARK: - v61 BugFix 新增护栏（全部为可单测纯函数）

    /// v61-② 换源幂等判定：目标脚本 MD5 == 当前部署脚本 MD5 → 「已是当前源」no-op 成功。
    /// 任一侧为空一律返回 false（不吞真切换），避免历史脏状态把有效换源误判为 no-op。
    static func isNoopSwitch(targetMD5: String, deployedMD5: String) -> Bool {
        guard !targetMD5.isEmpty, !deployedMD5.isEmpty else { return false }
        return targetMD5.lowercased() == deployedMD5.lowercased()
    }

    /// v61-③ 并发准入：在途换源时一律合并本次提交（不再抛 reloadBusy）。
    /// 合并后由在途 worker 依 nextQueuedAddress 调度最新意图，原子性不变。
    static func admitReload(inFlight: Bool) -> ReloadAdmission {
        inFlight ? .coalesce : .execute
    }

    /// v61-③ 队列调度：在途 worker 完成后，返回下一个应执行的地址。
    /// pending 为 nil 或与刚完成地址相同 → 去重后无需再执行（狂点同一源静默）；
    /// pending 不同 → latest-wins，执行用户最后一次意图。
    static func nextQueuedAddress(pending: String?, completed: String) -> String? {
        guard let pending = pending, pending != completed else { return nil }
        return pending
    }

    /// v61-① 清单对齐判据：引擎 /config 返回非空站点才允许重建 SourceManager 清单。
    /// 与 mayReplaceSources 同语义，单独命名以表达「清单与引擎脚本对齐」意图。
    static func mayAlignSourcesFromEngine(siteCount: Int) -> Bool {
        siteCount > 0
    }

    /// v61-② 换源成功文案：区分「已是当前源」（幂等 no-op）与「已切换到新源」。
    static func swapSuccessMessage(isNoop: Bool, siteCount: Int) -> String {
        isNoop ? "已是当前源，已重新加载；\(siteCount) 个站点"
               : "已切换到新源；\(siteCount) 个站点"
    }
}

enum SourceSwapPath: String, Equatable {
    case hotReload
    case coldStart
}

/// v61-③ 并发准入结果：execute = 本调用成为 worker；coalesce = 合并进队列静默返回。
enum ReloadAdmission: Equatable {
    case execute
    case coalesce
}
