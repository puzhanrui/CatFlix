import Foundation
import UIKit

/// 日志导出器：聚合运行日志 + 崩溃报告 + 看门狗快照 + 引擎诊断日志，
/// 统一脱敏后提供「一键复制」与「系统分享面板」双通道（PRD L04）。
final class LogExporter {

    static let shared = LogExporter()

    private init() {}

    /// 聚合全文（脱敏）。崩溃段置顶，其后按时间排序的运行日志/引擎细节。
    func buildText() -> String {
        var sections: [String] = []

        // 空态判定：清空后（无崩溃 / 无运行日志 / 无诊断 / 看门狗为初始态）返回空，
        // 让 LogCenterView 显示「暂无日志」而不是残留的默认看门狗段（QA BUG-1）。
        let runLogForEmptyCheck = AppLogger.shared.exportRedacted()
        let diagForEmptyCheck = NodeRunner.shared.diagnosticLog()
        let wdForEmptyCheck = WatchdogSnapshot.shared.snapshot()
        let watchdogIsPristine = wdForEmptyCheck.phase == .launch
            && wdForEmptyCheck.lastOperation.isEmpty
            && wdForEmptyCheck.engineState == "idle"
        if CrashReporter.lastReport() == nil,
           runLogForEmptyCheck.isEmpty,
           diagForEmptyCheck.isEmpty,
           watchdogIsPristine {
            return ""
        }

        // 1) 崩溃报告（最醒目）
        if let report = CrashReporter.lastReport() {
            var crash = "====== 崩溃报告 ======\n"
            crash += "时间：\(Self.displayTime(report.timestamp))\n"
            crash += "类型：\(report.kind)\n"
            crash += "原因：\(report.reason)\n"
            crash += "最后页面/阶段：\(report.lastScreen)\n"
            crash += "最后操作：\(report.lastOperation)\n"
            if !report.backtrace.isEmpty {
                crash += "堆栈（端上地址，需用 dSYM 符号化）：\n\(report.backtrace)\n"
            }
            sections.append(crash)
        }

        // 2) 看门狗快照（Jetsam 定位关键）——复用空态检查已读取的值
        let wf = ISO8601DateFormatter()
        var watchdog = "====== 最后现场快照 ======\n"
        watchdog += "阶段：\(wdForEmptyCheck.phase.rawValue)\n"
        watchdog += "引擎状态：\(wdForEmptyCheck.engineState)\n"
        watchdog += "最后操作：\(wdForEmptyCheck.lastOperation)\n"
        watchdog += "更新时间：\(wf.string(from: wdForEmptyCheck.updatedAt))\n"
        sections.append(watchdog)

        // 3) 运行日志（已脱敏）——复用空态检查已读取的值
        if !runLogForEmptyCheck.isEmpty {
            sections.append("====== 运行日志 ======\n" + runLogForEmptyCheck)
        }

        // 4) 引擎诊断日志（引擎细节，统一聚合，避免两处查找）——复用空态检查已读取的值
        if !diagForEmptyCheck.isEmpty {
            sections.append("====== 引擎诊断 ======\n" + diagForEmptyCheck)
        }

        let full = sections.joined(separator: "\n\n")
        // 二次兜底脱敏：确保聚合进来的引擎日志等也经过统一处理。
        let redacted = LogRedactor.redact(full)
        return Self.capped(redacted, limit: 30_000)
    }

    /// 限长：超长文本保留头部 + 尾部 + 中间省略提示，按 Character 截取避免中文 UTF-8 截断。
    private static func capped(_ text: String, limit: Int) -> String {
        let count = text.count
        guard count > limit else { return text }
        let headCount = 22_000
        let tailCount = 6_000
        let head = String(text.prefix(headCount))
        let tail = String(text.suffix(tailCount))
        return head + "\n…（日志过长已省略中间部分）…\n" + tail
    }

    /// 写分享文件到 Documents（UIFileSharing 可见），返回 URL。
    @discardableResult
    func writeShareFile() -> URL {
        let base = NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true).first
            ?? FileManager.default.temporaryDirectory.path
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let name = "catflix-export-\(formatter.string(from: Date())).txt"
        let url = URL(fileURLWithPath: base).appendingPathComponent(name)
        try? buildText().write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// 系统分享面板（iOS 15 API，UIKit 桥接）。
    func presentShare(from viewController: UIViewController? = nil) {
        let url = writeShareFile()
        let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if let viewController = viewController {
            activity.popoverPresentationController?.sourceView = viewController.view
            activity.popoverPresentationController?.sourceRect = CGRect(x: 0, y: 0, width: 1, height: 1)
            viewController.present(activity, animated: true)
        } else if let top = Self.topViewController() {
            activity.popoverPresentationController?.sourceView = top.view
            activity.popoverPresentationController?.sourceRect = CGRect(x: 0, y: 0, width: 1, height: 1)
            top.present(activity, animated: true)
        }
    }

    /// 一键复制全文到剪贴板。返回是否成功；设置前先清旧值、限长、主线程执行，
    /// 避免部分 iOS 15 上覆盖超长旧值触发剪贴板服务异常。
    @discardableResult
    func copyToPasteboard() -> Bool {
        let text = buildText()
        guard !text.isEmpty else { return false }

        var succeeded = false
        let setBlock = {
            let board = UIPasteboard.general
            board.string = nil          // 先清理旧值，避免覆盖超长内容时崩溃
            board.string = text
            succeeded = (board.string == text)
        }
        if Thread.isMainThread {
            setBlock()
        } else {
            DispatchQueue.main.sync(execute: setBlock)
        }
        if !succeeded {
            // 降级：写入分享文件，用户可改用系统分享导出。
            writeShareFile()
        }
        return succeeded
    }

    /// 清空全部日志：运行日志 / 引擎诊断 / 崩溃报告 / 看门狗快照。
    func clearAll() {
        AppLogger.shared.clear()
        NodeRunner.shared.clearDiagnosticLog()
        CrashReporter.clearReport()
        WatchdogSnapshot.shared.reset()
    }

    // MARK: - 内部

    private static func displayTime(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        f.timeZone = TimeZone.current
        return f.string(from: date)
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        for scene in scenes {
            for window in scene.windows where window.isKeyWindow {
                var top = window.rootViewController
                while let presented = top?.presentedViewController, !presented.isBeingDismissed {
                    top = presented
                }
                return top
            }
        }
        return nil
    }
}
