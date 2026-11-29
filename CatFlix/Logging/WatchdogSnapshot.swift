import Foundation
import Darwin

/// 引擎/播放链路的阶段枚举（看门狗快照的核心字段）。
enum AppPhase: String, Codable {
    case launch
    case homeReady
    case detailLoad
    case engineDeploy
    case engineDlopen
    case engineNodeStart
    case engineHealthWait
    case engineReady
    case playTapped
    case playParsed
    case playerPresent
    case idle
}

/// 落盘的看门狗数据结构。
struct WatchdogState: Codable {
    var phase: AppPhase = .launch
    var lastOperation: String = ""
    var engineState: String = "idle"
    var updatedAt: Date = Date()
}

/// 生命周期标记：每次进入前台写 `active`，正常退出写 `cleanExit`。
enum LifecycleState: String {
    case active
    case cleanExit
}

/// 看门狗快照：在引擎启动的每一阶段原子落盘「最后操作」，
/// 使 Jetsam（SIGKILL 无信号可捕获）被杀后仍能定位卡在哪一步（PRD L03）。
final class WatchdogSnapshot {

    static let shared = WatchdogSnapshot()

    private let queue = DispatchQueue(label: "catflix.watchdog")
    private let stateURL: URL
    private let lifecycleURL: URL
    private var state: WatchdogState

    private init() {
        let base = NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true).first
            ?? FileManager.default.temporaryDirectory.path
        let dir = URL(fileURLWithPath: base)
        stateURL = dir.appendingPathComponent("catflix-watchdog.txt")
        lifecycleURL = dir.appendingPathComponent("catflix-lifecycle.txt")

        if let data = try? Data(contentsOf: stateURL),
           let decoded = try? JSONDecoder().decode(WatchdogState.self, from: data) {
            state = decoded
        } else {
            state = WatchdogState()
        }
    }

    /// 标记阶段（可选更新最后操作 / 引擎状态），原子落盘。
    func mark(_ phase: AppPhase, operation: String? = nil, engineState: String? = nil) {
        queue.sync {
            self.state.phase = phase
            if let op = operation { self.state.lastOperation = op }
            if let es = engineState { self.state.engineState = es }
            self.state.updatedAt = Date()
            persist()
        }
    }

    /// 由 AppLogger 转发的操作上下文；更新内存并落盘，保证 Jetsam 前最后一步可查。
    func recordOperation(_ text: String) {
        queue.sync {
            self.state.lastOperation = text
            self.state.updatedAt = Date()
            persist()
        }
    }

    /// 读取当前快照（供日志导出聚合）。
    func snapshot() -> WatchdogState {
        queue.sync { state }
    }

    /// 写生命周期标记。
    func setLifecycle(_ value: LifecycleState) {
        queue.sync {
            Self.atomicWrite(Data(value.rawValue.utf8), to: lifecycleURL)
        }
    }

    /// 上次是前台 active 且未写 cleanExit → 判定异常退出（误报可接受，仅提示）。
    func wasAbnormalExit() -> Bool {
        guard let text = try? String(contentsOf: lifecycleURL, encoding: .utf8) else { return false }
        return text.trimmingCharacters(in: .whitespacesAndNewlines) == LifecycleState.active.rawValue
    }

    /// 日志清空时复位快照：内存归零 + 删除落盘文件 + 写 cleanExit（防止下次误判异常退出）。
    func reset() {
        queue.sync {
            state = WatchdogState()
            try? FileManager.default.removeItem(at: stateURL)
            Self.atomicWrite(Data(LifecycleState.cleanExit.rawValue.utf8), to: lifecycleURL)
        }
    }

    // MARK: - 内部

    private func persist() {
        guard let data = try? JSONEncoder().encode(state) else { return }
        Self.atomicWrite(data, to: stateURL)
    }

    /// 原子写：写临时文件后 rename 覆盖，杜绝半写文件。
    private static func atomicWrite(_ data: Data, to url: URL) {
        let tmp = url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + ".tmp")
        guard (try? data.write(to: tmp)) != nil else { return }
        tmp.path.withCString { src in
            url.path.withCString { dst in
                _ = rename(src, dst)
            }
        }
    }
}
