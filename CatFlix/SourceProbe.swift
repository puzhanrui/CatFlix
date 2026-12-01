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
}

enum SourceSwapPath: String, Equatable {
    case hotReload
    case coldStart
}
